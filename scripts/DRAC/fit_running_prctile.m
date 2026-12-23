function base = fit_running_prctile(y, win, prc)
% running percentile baseline on win/15 steps, linearly interpolated
T = numel(y); step = max(1, round(win/15));
ctr = 1:step:T; v = zeros(size(ctr));
parfor k = 1:numel(ctr)
    idx = max(1, ctr(k)-floor(win/2)) : min(T, ctr(k)+floor(win/2));
    v(k) = prctile(y(idx), prc);
end
base = interp1(ctr, v, (1:T)', 'linear', 'extrap');
end