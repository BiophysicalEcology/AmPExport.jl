// ast_json.cc -- dump the Octave parse tree of a .m file as JSON.
//
// Build:  mkoctfile ast_json.cc
// Use:    s = ast_json ("/path/to/file.m");
//
// The file is parsed with Octave's own parser (octave::parse_fcn_file),
// never evaluated.  Every node is an object with "type", node specific
// fields, and "line"/"col" (1-based, 0 when Octave has no position).

#include <octave/oct.h>
#include <octave/interpreter.h>
#include <octave/parse.h>
#include <octave/pt-all.h>
#include <octave/pt-walk.h>
#include <octave/ov-usr-fcn.h>
#include <octave/ov-fcn-handle.h>
#include <octave/comment-list.h>
#include <octave/oct-env.h>
#include <octave/file-ops.h>

#include <charconv>
#include <dlfcn.h>
#include <set>
#include <cmath>
#include <string>
#include <typeinfo>
#include <cxxabi.h>

namespace
{
  // ---------------------------------------------------------------- JSON

  class json_writer
  {
  public:

    std::string out;

    void open_obj () { sep (); out += '{'; m_first.push_back (true); }
    void close_obj () { out += '}'; m_first.pop_back (); }
    void open_arr () { sep (); out += '['; m_first.push_back (true); }
    void close_arr () { out += ']'; m_first.pop_back (); }

    void key (const char *k)
    {
      sep ();
      str_raw (k);
      out += ':';
      m_after_key = true;
    }

    void str (const std::string& s) { sep (); str_raw (s); }
    void num (double d)
    {
      sep ();
      char buf[64];
      auto r = std::to_chars (buf, buf + sizeof (buf), d);
      out.append (buf, r.ptr);
    }
    void integer (long long i) { sep (); out += std::to_string (i); }
    void boolean (bool b) { sep (); out += (b ? "true" : "false"); }
    void null () { sep (); out += "null"; }

    // Convenience key/value pairs.
    void kv (const char *k, const std::string& s) { key (k); str (s); }
    void kv (const char *k, const char *s) { key (k); str (s); }
    void kv_int (const char *k, long long i) { key (k); integer (i); }
    void kv_bool (const char *k, bool b) { key (k); boolean (b); }

  private:

    std::vector<bool> m_first;
    bool m_after_key = false;

    void sep ()
    {
      if (m_after_key)
        {
          m_after_key = false;
          return;
        }
      if (! m_first.empty ())
        {
          if (m_first.back ())
            m_first.back () = false;
          else
            out += ',';
        }
    }

    void str_raw (const std::string& s)
    {
      out += '"';
      for (unsigned char c : s)
        {
          switch (c)
            {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
              if (c < 0x20 || c == 0x7f)
                {
                  char buf[8];
                  snprintf (buf, sizeof (buf), "\\u%04x", c);
                  out += buf;
                }
              else
                out += c;   // UTF-8 passes through; invalid bytes fixed below
            }
        }
      out += '"';
    }
  };

  // Replace invalid UTF-8 sequences (Latin-1 comments are common in the
  // AmP files) by decoding each stray byte as Latin-1, so the JSON stays
  // valid UTF-8.
  std::string sanitize_utf8 (const std::string& s)
  {
    std::string r;
    r.reserve (s.size ());
    size_t i = 0, n = s.size ();
    while (i < n)
      {
        unsigned char c = s[i];
        int len = 0;
        if (c < 0x80) len = 1;
        else if ((c >> 5) == 0x6) len = 2;
        else if ((c >> 4) == 0xe) len = 3;
        else if ((c >> 3) == 0x1e) len = 4;
        bool ok = len > 0 && i + len <= n;
        for (int k = 1; ok && k < len; k++)
          ok = ((unsigned char) s[i+k] >> 6) == 0x2;
        if (ok)
          {
            r.append (s, i, len);
            i += len;
          }
        else
          {
            r += (char) (0xc0 | (c >> 6));
            r += (char) (0x80 | (c & 0x3f));
            i++;
          }
      }
    return r;
  }

  std::string demangle (const char *name)
  {
    int status = 0;
    char *d = abi::__cxa_demangle (name, nullptr, nullptr, &status);
    std::string r = (status == 0 && d) ? d : name;
    free (d);
    return r;
  }

  // ---------------------------------------------------------------- walker

  class json_walker : public octave::tree_walker
  {
  public:

    json_writer w;

    // ---- helpers

    void pos (const octave::filepos& p)
    {
      w.kv_int ("line", p.line ());
      w.kv_int ("col", p.column ());
    }

    void pos (octave::tree& t) { pos (t.beg_pos ()); }

    void endpos (const octave::filepos& p)
    {
      w.kv_int ("end_line", p.line ());
      w.kv_int ("end_col", p.column ());
    }

    void node (octave::tree *t)
    {
      if (t)
        t->accept (*this);
      else
        w.null ();
    }

    void expr_list (octave::tree_argument_list *lst)
    {
      if (! lst)
        {
          w.null ();
          return;
        }
      w.open_arr ();
      for (octave::tree_expression *e : *lst)
        node (e);
      w.close_arr ();
    }

    void stmt_list (octave::tree_statement_list *lst)
    {
      if (lst)
        lst->accept (*this);
      else
        {
          w.open_arr ();
          w.close_arr ();
        }
    }

    static std::string clean_comment (const std::string& s)
    {
      std::string r;
      for (char c : s)
        if (c != '\r')
          r += c;
      while (! r.empty () && r.back () == '\n')
        r.pop_back ();
      return sanitize_utf8 (r);
    }

    // Octave attaches every comment to the *next* token.  We move
    // end_of_line comments back to the statement whose line they end
    // (see visit_statement_list).  which: 0 = all, 1 = only eol,
    // 2 = all but eol.
    void comments (const octave::comment_list& lst, const char *k,
                   int which = 0)
    {
      bool any = false;
      for (const auto& c : lst)
        if (! c.empty () && (which == 0 || (which == 1) == c.is_end_of_line ()))
          any = true;
      if (! any)
        return;
      w.key (k);
      w.open_arr ();
      for (const auto& c : lst)
        {
          if (c.empty () || ! (which == 0 || (which == 1) == c.is_end_of_line ()))
            continue;
          w.open_obj ();
          w.kv ("text", clean_comment (c.text ()));
          const char *kind = c.is_block () ? "block"
                             : c.is_full_line () ? "full_line"
                             : c.is_end_of_line () ? "end_of_line"
                             : c.is_copyright () ? "copyright" : "unknown";
          w.kv ("kind", kind);
          w.close_obj ();
        }
      w.close_arr ();
    }

    void param_list (octave::tree_parameter_list *pl)
    {
      if (! pl)
        {
          w.open_arr ();
          w.close_arr ();
          return;
        }
      pl->accept (*this);
    }

    void unknown (const char *cls, octave::tree *t = nullptr)
    {
      w.open_obj ();
      w.kv ("type", "unknown");
      w.kv ("class", cls);
      if (t)
        pos (*t);
      w.close_obj ();
    }

    // ---- functions

    void function (octave_user_function& fcn, const std::string& role)
    {
      w.open_obj ();
      w.kv ("type", "function");
      w.kv ("name", fcn.name ());
      w.kv ("role", role);
      w.kv_bool ("nested", fcn.is_nested_function ());
      pos (fcn.beg_pos ());
      w.key ("params");
      param_list (fcn.parameter_list ());
      w.kv_bool ("varargin", fcn.parameter_list ()
                 && fcn.parameter_list ()->takes_varargs ());
      w.key ("returns");
      param_list (fcn.return_list ());
      w.kv_bool ("varargout", fcn.return_list ()
                 && fcn.return_list ()->takes_varargs ());
      w.key ("body");
      stmt_list (fcn.body ());
      w.close_obj ();
    }

    void visit_octave_user_function (octave_user_function& fcn)
    {
      function (fcn, "main");
    }

    void visit_octave_user_script (octave_user_script& scr)
    {
      w.open_obj ();
      w.kv ("type", "script");
      w.kv ("name", scr.name ());
      w.key ("body");
      stmt_list (scr.body ());
      w.close_obj ();
    }

    void visit_function_def (octave::tree_function_def& fdef)
    {
      octave_value fval = fdef.function ();
      octave_function *f = fval.function_value (true);
      octave_user_function *uf = f ? f->user_function_value (true) : nullptr;
      if (uf)
        function (*uf, "command_line");
      else
        unknown ("tree_function_def", &fdef);
    }

    // ---- lists

    void visit_statement_list (octave::tree_statement_list& lst)
    {
      w.open_arr ();
      for (auto it = lst.begin (); it != lst.end (); it++)
        {
          auto nx = std::next (it);
          m_first_in_list = (it == lst.begin ());
          m_eol = (nx != lst.end () && *nx)
                  ? (*nx)->leading_comments () : octave::comment_list ();
          node (*it);
        }
      w.close_arr ();
    }

    bool m_first_in_list = true;
    octave::comment_list m_eol;

    void visit_statement (octave::tree_statement& s)
    {
      octave::comment_list eol = m_eol;
      bool first = m_first_in_list;
      m_eol = octave::comment_list ();
      m_first_in_list = true;

      w.open_obj ();
      w.kv ("type", "statement");
      w.kv_int ("line", s.line ());
      w.kv_int ("col", s.column ());
      if (s.is_expression ())
        w.kv_bool ("print_result", s.expression ()->print_result ());
      if (s.is_expression () || s.is_command ())
        {
          octave::tree *t = s.is_expression ()
                            ? static_cast<octave::tree *> (s.expression ())
                            : static_cast<octave::tree *> (s.command ());
          endpos (t->end_pos ());
          comments (s.leading_comments (), "comments", first ? 0 : 2);
          comments (eol, "eol_comments", 1);
          w.key ("node");
          node (t);
        }
      else
        {
          w.key ("node");
          w.null ();
        }
      w.close_obj ();
    }

    void visit_argument_list (octave::tree_argument_list& lst)
    {
      expr_list (&lst);
    }

    void visit_parameter_list (octave::tree_parameter_list& pl)
    {
      w.open_arr ();
      for (octave::tree_decl_elt *elt : pl)
        {
          w.open_obj ();
          octave::tree_identifier *id = elt->ident ();
          w.kv ("type", id && id->is_black_hole () ? "black_hole"
                                                   : "identifier");
          w.kv ("name", elt->name ());
          if (id)
            pos (*id);
          if (elt->expression ())
            {
              w.key ("default");
              node (elt->expression ());
            }
          w.close_obj ();
        }
      w.close_arr ();
    }

    // ---- expressions

    void visit_identifier (octave::tree_identifier& id)
    {
      w.open_obj ();
      std::string nm = id.name ();
      if (id.is_black_hole ())
        w.kv ("type", "black_hole");
      else if (nm == "end")
        w.kv ("type", "end");
      else
        w.kv ("type", "identifier");
      w.kv ("name", nm);
      pos (id);
      w.close_obj ();
    }

    void visit_constant (octave::tree_constant& c)
    {
      octave_value v = c.value ();
      w.open_obj ();
      if (v.is_magic_colon ())
        {
          w.kv ("type", "magic_colon");
          pos (c);
          w.close_obj ();
          return;
        }
      w.kv ("type", "constant");
      if (v.is_string ())
        {
          w.kv ("kind", "string");
          w.kv ("quote", v.is_dq_string () ? "\"" : "'");
          charMatrix cm = v.char_matrix_value ();
          if (cm.rows () <= 1)
            w.kv ("value", sanitize_utf8 (v.string_value ()));
          else
            {
              w.key ("value");
              w.open_arr ();
              string_vector sv = v.string_vector_value ();
              for (octave_idx_type i = 0; i < sv.numel (); i++)
                w.str (sanitize_utf8 (sv[i]));
              w.close_arr ();
            }
        }
      else if (v.islogical () && v.numel () == 1)
        {
          w.kv ("kind", "logical");
          w.kv_bool ("value", v.bool_value ());
        }
      else if (v.iscomplex () && v.numel () == 1)
        {
          w.kv ("kind", "complex");
          Complex z = v.complex_value ();
          real_num ("re", z.real ());
          real_num ("im", z.imag ());
        }
      else if (v.isnumeric () && v.numel () == 1)
        {
          w.kv ("kind", "number");
          w.kv ("class", v.class_name ());
          real_num ("value", v.double_value ());
        }
      // [] and {} are always constants (finish_matrix / finish_cell).
      else if (v.isnumeric () && v.isempty () && c.original_text () == "{}")
        w.kv ("kind", "empty_matrix");
      else if (v.iscell () && v.isempty () && c.original_text () == "{}")
        w.kv ("kind", "empty_cell");
      else
        {
          // A folded matrix/cell/range: only possible without libnofold.
          // Keep it visible rather than pretending it is a leaf.
          w.kv ("kind", "folded");
          w.kv ("class", v.class_name ());
          w.kv ("octave_type", v.type_name ());
          w.kv ("folded_text", sanitize_utf8 (c.original_text ()));
        }
      octave::token tok = c.const_token ();
      if (tok.ttype () == octave::token::numeric_token && v.isnumeric () && v.numel () == 1
          && ! tok.text_rep ().empty ())
        w.kv ("text", sanitize_utf8 (tok.text_rep ()));
      pos (c);
      w.close_obj ();
    }

    void real_num (const char *k, double d)
    {
      w.key (k);
      if (std::isfinite (d))
        w.num (d);
      else
        {
          w.null ();
          std::string flag = std::string (k) + "_nonfinite";
          w.kv (flag.c_str (), std::isnan (d) ? "NaN"
                               : (d > 0 ? "Inf" : "-Inf"));
        }
    }

    void visit_binary_expression (octave::tree_binary_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "binary");
      w.kv ("op", e.op_str ());
      if (e.is_braindead ())
        w.kv_bool ("braindead_shortcircuit", true);
      pos (e);
      w.key ("lhs");
      node (e.lhs ());
      w.key ("rhs");
      node (e.rhs ());
      w.close_obj ();
    }

    void visit_boolean_expression (octave::tree_boolean_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "boolean");
      w.kv ("op", e.op_str ());
      pos (e);
      w.key ("lhs");
      node (e.lhs ());
      w.key ("rhs");
      node (e.rhs ());
      w.close_obj ();
    }

    // Octave fuses e.g. a'*b into one node; lhs/rhs below are the
    // operands as written (a' and b), compound_op names the fused op.
    void visit_compound_binary_expression
    (octave::tree_compound_binary_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "compound_binary");
      w.kv ("op", e.op_str ());
      w.kv ("compound_op", octave_value::binary_op_fcn_name (e.cop_type ()));
      pos (e);
      w.key ("lhs");
      node (e.lhs ());
      w.key ("rhs");
      node (e.rhs ());
      w.close_obj ();
    }

    void visit_prefix_expression (octave::tree_prefix_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "prefix");
      w.kv ("op", e.op_str ());
      pos (e);
      w.key ("operand");
      node (e.operand ());
      w.close_obj ();
    }

    void visit_postfix_expression (octave::tree_postfix_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "postfix");
      w.kv ("op", e.op_str ());
      pos (e);
      w.key ("operand");
      node (e.operand ());
      w.close_obj ();
    }

    void visit_simple_assignment (octave::tree_simple_assignment& e)
    {
      w.open_obj ();
      w.kv ("type", "assign");
      w.kv ("op", e.op_str ());
      pos (e);
      w.key ("lhs");
      node (e.left_hand_side ());
      w.key ("rhs");
      node (e.right_hand_side ());
      w.close_obj ();
    }

    void visit_multi_assignment (octave::tree_multi_assignment& e)
    {
      w.open_obj ();
      w.kv ("type", "multi_assign");
      w.kv ("op", e.op_str ());
      pos (e);
      w.key ("lhs");
      expr_list (e.left_hand_side ());
      w.key ("rhs");
      node (e.right_hand_side ());
      w.close_obj ();
    }

    void visit_index_expression (octave::tree_index_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "index");
      if (e.is_word_list_cmd ())
        w.kv_bool ("command_syntax", true);
      pos (e);
      w.key ("expr");
      node (e.expression ());
      w.key ("chain");
      w.open_arr ();

      std::string tags = e.type_tags ();
      std::list<octave::tree_argument_list *> args = e.arg_lists ();
      std::list<string_vector> names = e.arg_names ();
      std::list<octave::tree_expression *> dyn = e.dyn_fields ();
      std::list<octave::token> dots = e.dot_tokens ();

      auto p_args = args.begin ();
      auto p_names = names.begin ();
      auto p_dyn = dyn.begin ();
      auto p_dots = dots.begin ();

      for (char t : tags)
        {
          octave::tree_argument_list *al
            = p_args != args.end () ? *p_args : nullptr;
          string_vector nm
            = p_names != names.end () ? *p_names : string_vector ();
          octave::tree_expression *df
            = p_dyn != dyn.end () ? *p_dyn : nullptr;

          w.open_obj ();
          switch (t)
            {
            case '(':
            case '{':
              w.kv ("type", t == '(' ? "paren" : "brace");
              if (al)
                pos (al->beg_pos ());
              w.key ("args");
              if (al)
                expr_list (al);
              else
                {
                  w.open_arr ();
                  w.close_arr ();
                }
              break;

            case '.':
              {
                if (p_dots != dots.end ())
                  pos (p_dots->beg_pos ());
                if (df)
                  {
                    w.kv ("type", "dynfield");
                    w.key ("expr");
                    node (df);
                  }
                else
                  {
                    w.kv ("type", "field");
                    w.kv ("name", nm.numel () > 0 ? nm(0) : std::string ());
                  }
                if (p_dots != dots.end ())
                  p_dots++;
              }
              break;

            default:
              w.kv ("type", "unknown");
              w.kv ("class", std::string ("index_tag_") + t);
            }
          w.close_obj ();

          if (p_args != args.end ()) p_args++;
          if (p_names != names.end ()) p_names++;
          if (p_dyn != dyn.end ()) p_dyn++;
        }

      w.close_arr ();
      w.close_obj ();
    }

    void array_list (octave::tree_array_list& a, const char *type)
    {
      w.open_obj ();
      w.kv ("type", type);
      pos (a);
      w.key ("rows");
      w.open_arr ();
      for (octave::tree_argument_list *row : a)
        expr_list (row);
      w.close_arr ();
      w.close_obj ();
    }

    void visit_matrix (octave::tree_matrix& m) { array_list (m, "matrix"); }
    void visit_cell (octave::tree_cell& c) { array_list (c, "cell"); }

    void visit_colon_expression (octave::tree_colon_expression& e)
    {
      w.open_obj ();
      w.kv ("type", "colon");
      pos (e);
      w.key ("base");
      node (e.base ());
      w.key ("increment");
      node (e.increment ());
      w.key ("limit");
      node (e.limit ());
      w.close_obj ();
    }

    void visit_fcn_handle (octave::tree_fcn_handle& h)
    {
      w.open_obj ();
      w.kv ("type", "fcn_handle");
      w.kv ("name", h.name ());
      pos (h);
      w.close_obj ();
    }

    void visit_anon_fcn_handle (octave::tree_anon_fcn_handle& h)
    {
      w.open_obj ();
      w.kv ("type", "anon_fcn_handle");
      pos (h);
      w.key ("params");
      param_list (h.parameter_list ());
      w.kv_bool ("varargin", h.parameter_list ()
                 && h.parameter_list ()->takes_varargs ());
      w.key ("body");
      node (h.expression ());
      w.close_obj ();
    }

    // ---- commands

    void visit_no_op_command (octave::tree_no_op_command& c)
    {
      w.open_obj ();
      w.kv ("type", "no_op");
      w.kv ("command", c.original_command ());
      w.kv_bool ("eof", c.is_end_of_file ());
      pos (c);
      w.close_obj ();
    }

    void jump (octave::tree& t, const char *type)
    {
      w.open_obj ();
      w.kv ("type", type);
      pos (t);
      w.close_obj ();
    }

    void visit_break_command (octave::tree_break_command& c)
    { jump (c, "break"); }
    void visit_continue_command (octave::tree_continue_command& c)
    { jump (c, "continue"); }
    void visit_return_command (octave::tree_return_command& c)
    { jump (c, "return"); }

    void visit_decl_command (octave::tree_decl_command& c)
    {
      w.open_obj ();
      w.kv ("type", "decl");
      w.kv ("kind", c.name ());
      pos (c);
      w.key ("vars");
      w.open_arr ();
      octave::tree_decl_init_list *lst = c.initializer_list ();
      if (lst)
        for (octave::tree_decl_elt *elt : *lst)
          node_decl_elt (elt);
      w.close_arr ();
      w.close_obj ();
    }

    void node_decl_elt (octave::tree_decl_elt *elt)
    {
      w.open_obj ();
      w.kv ("type", "decl_elt");
      w.kv ("name", elt->name ());
      if (elt->ident ())
        pos (*elt->ident ());
      w.key ("init");
      node (elt->expression ());
      w.close_obj ();
    }

    void visit_decl_elt (octave::tree_decl_elt& elt) { node_decl_elt (&elt); }

    void visit_decl_init_list (octave::tree_decl_init_list& lst)
    {
      w.open_arr ();
      for (octave::tree_decl_elt *elt : lst)
        node_decl_elt (elt);
      w.close_arr ();
    }

    void visit_if_command (octave::tree_if_command& c)
    {
      w.open_obj ();
      w.kv ("type", "if");
      pos (c);
      w.key ("clauses");
      if (c.cmd_list ())
        c.cmd_list ()->accept (*this);
      else
        {
          w.open_arr ();
          w.close_arr ();
        }
      w.close_obj ();
    }

    void visit_if_command_list (octave::tree_if_command_list& lst)
    {
      w.open_arr ();
      for (octave::tree_if_clause *cl : lst)
        node (cl);
      w.close_arr ();
    }

    void visit_if_clause (octave::tree_if_clause& cl)
    {
      w.open_obj ();
      w.kv ("type", cl.is_else_clause () ? "else" : "if_clause");
      pos (cl);
      w.key ("cond");
      node (cl.condition ());
      w.key ("body");
      stmt_list (cl.commands ());
      w.close_obj ();
    }

    void visit_switch_command (octave::tree_switch_command& c)
    {
      w.open_obj ();
      w.kv ("type", "switch");
      pos (c);
      w.key ("value");
      node (c.switch_value ());
      w.key ("cases");
      if (c.case_list ())
        c.case_list ()->accept (*this);
      else
        {
          w.open_arr ();
          w.close_arr ();
        }
      w.close_obj ();
    }

    void visit_switch_case_list (octave::tree_switch_case_list& lst)
    {
      w.open_arr ();
      for (octave::tree_switch_case *sc : lst)
        node (sc);
      w.close_arr ();
    }

    void visit_switch_case (octave::tree_switch_case& sc)
    {
      w.open_obj ();
      w.kv ("type", sc.is_default_case () ? "otherwise" : "case");
      pos (sc);
      w.key ("label");
      node (sc.case_label ());
      w.key ("body");
      stmt_list (sc.commands ());
      w.close_obj ();
    }

    void visit_simple_for_command (octave::tree_simple_for_command& c)
    {
      w.open_obj ();
      w.kv ("type", "for");
      if (c.in_parallel ())
        w.kv_bool ("parfor", true);
      pos (c);
      w.key ("var");
      node (c.left_hand_side ());
      w.key ("expr");
      node (c.control_expr ());
      if (c.maxproc_expr ())
        {
          w.key ("maxproc");
          node (c.maxproc_expr ());
        }
      w.key ("body");
      stmt_list (c.body ());
      w.close_obj ();
    }

    void visit_complex_for_command (octave::tree_complex_for_command& c)
    {
      w.open_obj ();
      w.kv ("type", "complex_for");
      pos (c);
      w.key ("vars");
      expr_list (c.left_hand_side ());
      w.key ("expr");
      node (c.control_expr ());
      w.key ("body");
      stmt_list (c.body ());
      w.close_obj ();
    }

    void visit_while_command (octave::tree_while_command& c)
    {
      w.open_obj ();
      w.kv ("type", "while");
      pos (c);
      w.key ("cond");
      node (c.condition ());
      w.key ("body");
      stmt_list (c.body ());
      w.close_obj ();
    }

    void visit_do_until_command (octave::tree_do_until_command& c)
    {
      w.open_obj ();
      w.kv ("type", "do_until");
      pos (c);
      w.key ("body");
      stmt_list (c.body ());
      w.key ("cond");
      node (c.condition ());
      w.close_obj ();
    }

    void visit_try_catch_command (octave::tree_try_catch_command& c)
    {
      w.open_obj ();
      w.kv ("type", "try");
      pos (c);
      w.key ("body");
      stmt_list (c.body ());
      w.key ("ident");
      node (c.identifier ());
      w.key ("catch");
      if (c.cleanup ())
        stmt_list (c.cleanup ());
      else
        w.null ();
      w.close_obj ();
    }

    void visit_unwind_protect_command
    (octave::tree_unwind_protect_command& c)
    {
      w.open_obj ();
      w.kv ("type", "unwind_protect");
      pos (c);
      w.key ("body");
      stmt_list (c.body ());
      w.key ("cleanup");
      stmt_list (c.cleanup ());
      w.close_obj ();
    }

    // ---- things that should not occur in AmP files: flag them visibly

#define UNKNOWN_VISIT(CLS)                                  \
    void visit_ ## CLS (octave::tree_ ## CLS& t)            \
    { unknown ("tree_" #CLS, &t); }
#define UNKNOWN_VISIT_NOPOS(CLS)                            \
    void visit_ ## CLS (octave::tree_ ## CLS&)              \
    { unknown ("tree_" #CLS); }

    UNKNOWN_VISIT (spmd_command)
    UNKNOWN_VISIT (arguments_block)
    UNKNOWN_VISIT_NOPOS (args_block_attribute_list)
    UNKNOWN_VISIT_NOPOS (args_block_validation_list)
    UNKNOWN_VISIT_NOPOS (arg_validation)
    UNKNOWN_VISIT_NOPOS (arg_size_spec)
    UNKNOWN_VISIT_NOPOS (arg_validation_fcns)
    UNKNOWN_VISIT (superclass_ref)
    UNKNOWN_VISIT (metaclass_query)
    UNKNOWN_VISIT_NOPOS (classdef_attribute)
    UNKNOWN_VISIT_NOPOS (classdef_attribute_list)
    UNKNOWN_VISIT_NOPOS (classdef_superclass)
    UNKNOWN_VISIT_NOPOS (classdef_superclass_list)
    UNKNOWN_VISIT_NOPOS (classdef_property)
    UNKNOWN_VISIT_NOPOS (classdef_property_list)
    UNKNOWN_VISIT_NOPOS (classdef_properties_block)
    UNKNOWN_VISIT_NOPOS (classdef_method_list)
    UNKNOWN_VISIT_NOPOS (classdef_methods_block)
    UNKNOWN_VISIT_NOPOS (classdef_event)
    UNKNOWN_VISIT_NOPOS (classdef_event_list)
    UNKNOWN_VISIT_NOPOS (classdef_events_block)
    UNKNOWN_VISIT_NOPOS (classdef_enum)
    UNKNOWN_VISIT_NOPOS (classdef_enum_list)
    UNKNOWN_VISIT_NOPOS (classdef_enum_block)
    UNKNOWN_VISIT_NOPOS (classdef_body)
    UNKNOWN_VISIT_NOPOS (classdef)
  };
}

DEFMETHOD_DLD (ast_json, interp, args, ,
               R"(-*- texinfo -*-
@deftypefn  {} {@var{json} =} ast_json (@var{file})
@deftypefnx {} {@var{json} =} ast_json (@var{file}, @var{allow_folding})
Parse the Octave/MATLAB file @var{file} (without executing it) and return
its abstract syntax tree as a JSON string.
@end deftypefn)")
{
  if (args.length () < 1 || args.length () > 2)
    print_usage ();

  // Without libnofold.so preloaded Octave folds constant matrices, cells
  // and ranges into opaque values.  Refuse unless explicitly allowed.
  bool allow_folding = args.length () > 1 && args(1).bool_value ();
  if (! allow_folding && ! dlsym (RTLD_DEFAULT, "ast_json_nofold_active"))
    error ("ast_json: libnofold.so is not preloaded; run octave with "
           "LD_PRELOAD=<dir>/libnofold.so (see run_dump.sh), or pass "
           "ast_json (FILE, true) to accept folded constants");

  std::string full_file = args(0).xstring_value ("ast_json: FILE must be a string");
  full_file = octave::sys::env::make_absolute (full_file);

  std::string dir_name, base = full_file;
  std::size_t sep = full_file.find_last_of (octave::sys::file_ops::dir_sep_chars ());
  if (sep != std::string::npos)
    {
      dir_name = full_file.substr (0, sep);
      base = full_file.substr (sep + 1);
    }
  std::string fcn_name = base;
  std::size_t dot = fcn_name.rfind ('.');
  if (dot != std::string::npos)
    fcn_name = fcn_name.substr (0, dot);

  octave_value ov_fcn
    = octave::parse_fcn_file (interp, full_file, fcn_name, dir_name,
                              "", "", true, false, false, false);

  if (! ov_fcn.is_defined ())
    error ("ast_json: could not parse %s", full_file.c_str ());

  octave_function *fcn = ov_fcn.function_value (true);
  if (! fcn)
    error ("ast_json: %s did not yield a function or script", full_file.c_str ());

  json_walker jw;
  json_writer& w = jw.w;

  w.open_obj ();
  w.kv ("file", full_file);

  if (fcn->is_user_script ())
    {
      octave_user_script *scr = dynamic_cast<octave_user_script *> (fcn);
      w.kv ("kind", "script");
      w.key ("script");
      jw.visit_octave_user_script (*scr);
      w.key ("functions");
      w.open_arr ();
      w.close_arr ();
    }
  else if (fcn->is_user_function ())
    {
      octave_user_function *uf = fcn->user_function_value (true);
      w.kv ("kind", "function");
      w.key ("functions");
      w.open_arr ();
      jw.function (*uf, "main");

      std::map<std::string, octave_value> subs = uf->subfunctions ();
      std::list<std::string> order = uf->subfunction_names ();
      std::set<std::string> done;
      auto emit_sub = [&] (const std::string& nm)
        {
          auto it = subs.find (nm);
          if (it == subs.end () || done.count (nm))
            return;
          done.insert (nm);
          octave_function *sf = it->second.function_value (true);
          octave_user_function *suf = sf ? sf->user_function_value (true) : nullptr;
          if (suf)
            jw.function (*suf, suf->is_nested_function () ? "nested" : "subfunction");
          else
            {
              w.open_obj ();
              w.kv ("type", "unknown");
              w.kv ("class", "subfunction:" + nm);
              w.close_obj ();
            }
        };
      for (const auto& nm : order)
        emit_sub (nm);
      for (const auto& kv : subs)
        emit_sub (kv.first);
      w.close_arr ();
    }
  else
    {
      w.kv ("kind", "unknown");
      w.kv ("class", demangle (typeid (*fcn).name ()));
    }

  w.close_obj ();

  return ovl (w.out);
}
