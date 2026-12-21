function [a, varargout] = syntax_cases(x, ~, varargin)
  % leading comment
  a = [];  b = {};  c = ''; d = ""; e = [1 2; 3, 4]; % eol comment
  f = {1, 'two'; "three", [4 5]};
  g = x(end, :) + x(end-1:end)';
  h = x.'; k = a'*b;
  s.f1.f2(3).f3 = 1e-3; s.(c) = 0.1; s.f1{2} = pi;
  y = 1:2:10; z = 1:n;
  q = 3 + 2i; big = 1e400; tf = true; lg = 0x1F;
  a += 1; a -= 2; a *= 3; a /= 4;
  n = -x; m = ~x; m2 = !x; a++; ++a;
  if x > 1 && y < 2 || z == 3
    w = 1;
  elseif x ~= 2
    w = 2;
  else
    w = 3;
  end
  switch c
    case 'a'
      w = 1;
    case {'b', 'c'}
      w = 2;
    otherwise
      w = 3;
  end
  for i = 1:10
    if i > 5, break; end
    continue
  end
  for [val, key] = s
    w = key;
  end
  while w < 10
    w = w + 1;
  end
  do
    w--;
  until w < 0
  try
    error('x');
  catch err
    disp(err.message);
  end
  try
    error('y');
  catch
  end
  unwind_protect
    w = 1;
  unwind_protect_cleanup
    w = 2;
  end_unwind_protect
  global G1 G2
  persistent P1
  hold on
  format long
  fh = @sin; af = @(t, x) [x(2); -x(1) * t];
  r = af(0, [1 2]);
  longline = 1 + ...
    2 + ...
    3;
  xx = a(:);
  xy = a & b | c;
  str = ["abc", 'def'];
  varargout{1} = s;
  return;
end

function out = helper_sub(in)
  out = in .^ 2 ./ 3 .* 4 - 5 \ 6;
end
