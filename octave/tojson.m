function s = tojson(x)
  % JSON text for x, like jsonencode but with numbers at full precision:
  % Octave's jsonencode writes 4.6e-22 as 0 and 1e20 as -9223372036854775808.
  % Vectors are flat arrays, matrices arrays of rows, as in jsonencode.
  if isstruct(x)
    if numel(x) ~= 1
      s = list(arrayfun(@tojson, x, 'UniformOutput', false));
      return
    end
    keys = fieldnames(x);
    parts = cell(1, numel(keys));
    for i = 1:numel(keys)
      parts{i} = [jsonencode(keys{i}) ':' tojson(x.(keys{i}))];
    end
    s = ['{' strjoin(parts, ',') '}'];
  elseif iscell(x)
    s = list(cellfun(@tojson, x, 'UniformOutput', false));
  elseif ischar(x)
    if rows(x) > 1
      s = list(cellfun(@jsonencode, cellstr(x), 'UniformOutput', false));
    else
      s = jsonencode(x);
    end
  elseif (isnumeric(x) || islogical(x)) && isscalar(x)
    s = number(x);
  elseif isnumeric(x) || islogical(x)
    if isempty(x)
      s = '[]';
    elseif isvector(x)
      s = list(arrayfun(@number, x, 'UniformOutput', false));
    else
      s = list(arrayfun(@(i) tojson(x(i, :)), 1:rows(x), 'UniformOutput', false));
    end
  else
    s = jsonencode(x);
  end
end

function s = list(parts)
  s = ['[' strjoin(reshape(parts, 1, []), ',') ']'];
end

function s = number(x)
  if islogical(x)
    s = jsonencode(x);
  elseif ~isfinite(x)
    s = 'null';
  else
    x = double(x);
    s = sprintf('%.15g', x);
    if str2double(s) ~= x
      s = sprintf('%.17g', x);
    end
  end
end
