// nofold.cc -- LD_PRELOAD shim that stops Octave's parser folding
// constant expressions, so the parse tree stays as written.
//
// Octave 11's parser (oct-parse.yy) replaces
//   * matrices/cells whose elements are all constants   ([1 2; 3 4], {'a','b'})
//   * colon expressions with constant operands           (1:2:10)
// by a single tree_constant holding the evaluated value (base_parser::
// finish_array_list and base_parser::make_colon_expression).  That loses
// the structure we want to analyse.  These definitions interpose on the
// ones in liboctinterp (called through the GOT, so LD_PRELOAD wins) and
// are identical to Octave's minus the folding.
//
// Build:  see build.sh.   Use:  LD_PRELOAD=/path/libnofold.so octave ...

#include <octave/oct.h>
#include <octave/parse.h>
#include <octave/pt-all.h>
#include <octave/token.h>

extern "C" { int ast_json_nofold_active = 1; }

OCTAVE_BEGIN_NAMESPACE(octave)

tree_expression *
base_parser::finish_array_list (token *open_delim, tree_array_list *array_list,
                                token *close_delim)
{
  array_list->mark_in_delims (*open_delim, *close_delim);
  return array_list;
}

tree_expression *
base_parser::make_colon_expression (tree_expression *base, token *colon_tok,
                                    tree_expression *limit)
{
  return make_colon_expression (base, colon_tok, nullptr, nullptr, limit);
}

tree_expression *
base_parser::make_colon_expression (tree_expression *base, token *colon_1_tok,
                                    tree_expression *incr, token *colon_2_tok,
                                    tree_expression *limit)
{
  if (! base || ! limit)
    {
      delete base;
      delete limit;
      delete incr;
      return nullptr;
    }

  token tmp_colon_2_tok = colon_2_tok ? *colon_2_tok : token ();

  return new tree_colon_expression (base, *colon_1_tok, incr,
                                    tmp_colon_2_tok, limit);
}

OCTAVE_END_NAMESPACE(octave)
