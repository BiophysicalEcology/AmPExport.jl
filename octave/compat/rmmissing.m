function A = rmmissing(A)
  % MATLAB rmmissing, missing in Octave: drops NaN entries of a vector, or rows with NaN
  if isvector(A)
    A = A(~isnan(A));
  else
    A = A(~any(isnan(A), 2), :);
  end
end
