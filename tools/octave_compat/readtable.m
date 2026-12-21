function T = readtable(file, varargin)
  % MATLAB readtable for numeric CSV files with a header line, missing in Octave.
  % Returns a matrix, with empty, NA and text fields as NaN; see table2array.
  lines = strsplit(fileread(file), {"\r\n", "\n"});
  lines = lines(2:end);
  lines = lines(~cellfun(@isempty, strtrim(lines)));
  T = cell2mat(cellfun(@(l) str2double(strsplit(l, ',')), lines', 'UniformOutput', false));
end
