function run_deconvolution()
g_use = 0.84648; % equivalent to tau_decay = 200 ms

load('SFP_mask_bug_fixed.mat', 'SFP_mask');
load('ms_bug_fixed.mat', 'RawTraces');

traces = RawTraces(:, SFP_mask); % traces (T x N_cells matrix of raw calcium traces)
clearvars RawTraces

fs = 30; % frames per second
[T, N] = size(traces); % traces is neuron by frame
%% detrend the traces
tic
baseline_percentile_win = 15; % in seconds
baseline_percentile = 10;

baseline = zeros(size(traces));
parfor neuron_counter = 1:N
    baseline(:, neuron_counter) = ...
        fit_running_prctile(traces(:, neuron_counter), baseline_percentile_win*fs, baseline_percentile);
end

traces_detrended = traces - baseline;
%% Deconvolve all neurons with fixed g_use
denoisedCa = zeros(T, N);   
deconvolvedCa = zeros(T, N);

parfor ii = 1:N
    y = double(traces_detrended(:, ii));
    [c0, s0] = oasisAR1(y, g_use, 0, 0);
    denoisedCa(:, ii) = c0;
    deconvolvedCa(:, ii) = s0;
end
%% saving
save('deconv_bug_fixed.mat', 'denoisedCa', 'deconvolvedCa', 'baseline','-v7.3');
end
