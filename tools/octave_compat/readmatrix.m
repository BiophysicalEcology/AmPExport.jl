function M = readmatrix(file, varargin)
  % MATLAB readmatrix for numeric text files, missing in Octave: header lines are skipped,
  % and names without an extension are found as text files
  if ~exist(file, 'file')
    for ext = {'.txt', '.csv', '.dat'}
      if exist([file ext{1}], 'file')
        file = [file ext{1}];
        break
      end
    end
  end
  d = importdata(file);
  if isstruct(d)
    M = d.data;
  else
    M = d;
  end
end
