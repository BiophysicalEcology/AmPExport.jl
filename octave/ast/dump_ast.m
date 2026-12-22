function nfail = dump_ast (species, entries_dir, out_dir)
  % DUMP_AST  Write <out_dir>/<Species>.json with the parse trees of
  % predict_, mydata_ and pars_init_<Species>.m.
  %
  %   nfail = dump_ast (species, entries_dir, out_dir)
  %
  % species is a cellstr (or a file with one name per line).  Files are
  % parsed with ast_json (never run).  A file that fails to parse is
  % recorded as {"error": message}; a missing file as {"error": "missing"}.
  % Needs libnofold.so preloaded: use run_dump.sh.

  if (nargin < 2), entries_dir = '/home/raf/dev/AmP_entries/entries'; end
  if (nargin < 3), out_dir = '/home/raf/dev/AmP_entries/ast'; end
  if (ischar (species))
    species = strtrim (strsplit (fileread (species), "\n"));
    species = species(! cellfun ('isempty', species));
  end
  if (! exist (out_dir, 'dir')), mkdir (out_dir); end

  warning ('off', 'all');
  kinds = {'predict', 'mydata', 'pars_init'};
  nfail = 0;
  n = numel (species);
  for i = 1:n
    sp = species{i};
    parts = cell (1, numel (kinds));
    for k = 1:numel (kinds)
      f = fullfile (entries_dir, sp, [kinds{k} '_' sp '.m']);
      if (! exist (f, 'file'))
        js = '{"error":"missing"}';
        nfail++;
      else
        try
          js = ast_json (f);
        catch err
          js = ['{"error":' jsonencode(err.message) '}'];
          nfail++;
          fprintf (stderr, 'FAIL %s %s: %s\n', sp, kinds{k}, err.message);
        end
      end
      parts{k} = [jsonencode(kinds{k}) ':' js];
    end
    out = ['{"species":' jsonencode(sp) ',"files":{' strjoin(parts, ',') '}}'];
    fid = fopen (fullfile (out_dir, [sp '.json']), 'w');
    fwrite (fid, out);
    fclose (fid);
    if (mod (i, 250) == 0)
      fprintf ('%d/%d\n', i, n);
      fflush (stdout);
    end
  end
end
