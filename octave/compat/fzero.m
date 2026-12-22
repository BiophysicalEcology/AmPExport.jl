function [x, fval, info, output] = fzero(f, x0, options, varargin)
  % MATLAB fzero semantics: extra arguments are passed on to f
  if nargin < 3; options = struct(); end
  if ischar(f); f = str2func(f); end
  if isempty(options); options = struct(); end
  g = @(x) f(x, varargin{:});
  [x, fval, info, output] = core_fzero(g, x0, options);
end
