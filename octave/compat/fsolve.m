function varargout = fsolve(f, x0, options, varargin)
  % MATLAB fsolve semantics: extra arguments are passed on to f
  if ischar(f); f = str2func(f); end
  if nargin < 3 || isempty(options); options = struct(); end
  g = @(x) f(x, varargin{:});
  [varargout{1:max(nargout, 1)}] = core_fsolve(g, x0, options);
end
