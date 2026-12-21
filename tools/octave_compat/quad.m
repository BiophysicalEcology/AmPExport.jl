function [q, nfev] = quad(f, a, b, tol, trace, varargin)
  % MATLAB quad semantics: adaptive Simpson, default tolerance 1e-6,
  % extra arguments are passed on to f
  if nargin < 4 || isempty(tol); tol = 1e-6; end
  if ischar(f); f = str2func(f); end
  g = @(x) f(x, varargin{:});
  [q, nfev] = quadv(g, a, b, tol);
end
