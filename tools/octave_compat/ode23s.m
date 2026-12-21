function varargout = ode23s(f, tspan, y0, options, varargin)
  % MATLAB ode23s semantics: extra arguments are passed on to f and to the Events function
  if ischar(f); f = str2func(f); end
  if nargin < 4 || isempty(options); options = odeset(); end
  if ~isempty(varargin)
    p = varargin;
    g = @(t, y) f(t, y, p{:});
    ev = odeget(options, 'Events');
    if ~isempty(ev)
      if ischar(ev); ev = str2func(ev); end
      options = odeset(options, 'Events', @(t, y) ev(t, y, p{:}));
    end
  else
    g = f;
  end
  [varargout{1:max(nargout, 1)}] = core_ode23s(g, tspan, y0, options);
end
