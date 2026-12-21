function export_entry(entry_dir, species, out_file)
  % Evaluate an AmP entry's mydata and pars_init (no predict, no solvers) and write the values as JSON.
  % Each data set carries its own label, units, columns, weights and auxiliary data.
  here = pwd; cd(entry_dir);
  try
    [data, auxData, metaData, txtData, weights] = feval(['mydata_' species]);
    [par, metaPar, txtPar] = feval(['pars_init_' species], metaData);
    out = struct();
    out.species = species;
    out.model = metaPar.model;
    out.parameters = export_parameters(par, txtPar);
    out.data = struct();
    names = fieldnames(data);
    for i = 1:numel(names)
      name = names{i};
      if strcmp(name, 'psd')
        continue
      end
      out.data.(name) = export_data(name, data, auxData, txtData, weights);
    end
    if isfield(data, 'psd')
      out.pseudodata = export_pseudodata(data.psd, txtData, weights);
    end
    out.metaData = metaData;
    fid = fopen(out_file, 'w'); fprintf(fid, '%s', tojson(out)); fclose(fid);
    cd(here);
  catch err
    cd(here);
    fid = fopen([out_file '.err'], 'w'); fprintf(fid, '%s\n', err.message); fclose(fid);
  end
end

function p = export_parameters(par, txtPar)
  p = struct();
  names = fieldnames(par);
  for i = 1:numel(names)
    name = names{i};
    if strcmp(name, 'free')
      continue
    end
    q = struct();
    q.value = par.(name);
    q.units = field_or_empty(txtPar.units, name);
    q.label = field_or_empty(txtPar.label, name);
    q.free = field_or_empty(par.free, name);
    p.(name) = q;
  end
end

function d = export_data(name, data, auxData, txtData, weights)
  v = data.(name);
  units = as_cell(field_or_empty(txtData.units, name));
  labels = as_cell(field_or_empty(txtData.label, name));
  d = struct();
  if isscalar(v)
    d.label = join_labels(labels);
    d.units = join_labels(units);
    d.value = v;
  else
    ncol = columns(v);
    d.label = join_labels(labels(1:min(ncol, numel(labels))));
    % Labels beyond the columns describe the data set, e.g. sex or source
    if numel(labels) > ncol
      d.notes = labels(ncol+1:end);
    end
    % Treatments name the dependent columns, e.g. treat.tL_fm = {1, {'females', 'males'}}
    treatments = {};
    if isfield(auxData, 'treat') && isfield(auxData.treat, name)
      t = auxData.treat.(name);
      if iscell(t) && numel(t) > 1 && isequal(t{1}, 1)
        treatments = as_cell(t{2});
      end
    end
    cols = cell(1, ncol);
    for j = 1:ncol
      c = struct();
      % Dependent columns beyond the labels share the last label and units
      c.label = cell_or_empty(labels, min(j, max(numel(units), 1)));
      c.units = cell_or_empty(units, min(j, numel(units)));
      if j > 1 && j - 1 <= numel(treatments)
        c.treatment = treatments{j - 1};
      end
      c.values = v(:, j);
      % Weights are given per dependent column
      w = field_or_empty(weights, name);
      if j > 1 && columns(w) == ncol - 1
        c.weight = w(:, j - 1);
      end
      cols{j} = c;
    end
    d.columns = cols;
  end
  if isscalar(v)
    d.weight = field_or_empty(weights, name);
  end
  % Auxiliary data for this data set, e.g. temperature, body weight, time interval
  aux = struct();
  anames = fieldnames(auxData);
  for i = 1:numel(anames)
    a = anames{i};
    if ~strcmp(a, 'treat') && isstruct(auxData.(a)) && isfield(auxData.(a), name)
      q = struct();
      q.value = auxData.(a).(name);
      q.units = nested_or_empty(txtData.units, a, name);
      q.label = nested_or_empty(txtData.label, a, name);
      aux.(a) = q;
    end
  end
  if numel(fieldnames(aux)) > 0
    d.auxiliary = aux;
  end
  for f = {'bibkey', 'comment'}
    if isfield(txtData, f{1})
      x = field_or_empty(txtData.(f{1}), name);
      if ~isempty(x)
        d.(f{1}) = x;
      end
    end
  end
end

function p = export_pseudodata(psd, txtData, weights)
  p = struct();
  names = fieldnames(psd);
  for i = 1:numel(names)
    name = names{i};
    q = struct();
    q.value = psd.(name);
    q.units = nested_or_empty(txtData.units, 'psd', name);
    q.label = nested_or_empty(txtData.label, 'psd', name);
    q.weight = nested_or_empty(weights, 'psd', name);
    p.(name) = q;
  end
end

function x = field_or_empty(s, name)
  if isstruct(s) && isfield(s, name)
    x = s.(name);
  else
    x = [];
  end
end

function x = nested_or_empty(s, a, name)
  x = field_or_empty(field_or_empty(s, a), name);
end

function c = as_cell(x)
  if iscell(x)
    c = x;
  elseif isempty(x)
    c = {};
  else
    c = {x};
  end
end

function x = cell_or_empty(c, j)
  if j <= numel(c)
    x = c{j};
  else
    x = '';
  end
end

function s = join_labels(c)
  if isempty(c)
    s = '';
  elseif numel(c) == 1
    s = c{1};
  else
    s = strjoin(c, ' vs ');
  end
end
