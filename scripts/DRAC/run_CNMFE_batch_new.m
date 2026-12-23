function neuron = run_CNMFE_batch_new(session_dirs, output_dir)
% RUN_CNMFE_BATCH_NEW  Batch-mode version of run_CNMFE.
%
%   neuron = run_CNMFE_batch_new(session_dirs)
%   neuron = run_CNMFE_batch_new(session_dirs, output_dir)
%
%   Runs CNMF-E on several sessions together, so that all sessions share
%   one set of spatial footprints (A) and every neuron has a trace in every
%   session. It follows the same steps and parameters as run_CNMFE.
%
%   Inputs:
%     session_dirs: cell array of session folders. Each folder must hold
%                   the video (video_name, below) and may hold
%                   bad_frames.mat with a variable 'bad_frames' (frame
%                   indices or a logical mask). Bad frames are removed
%                   before CNMF-E, exactly as in run_CNMFE.
%                   All videos must have the same field of view and size
%                   (i.e. already registered to each other).
%     output_dir:   folder for the combined results (default: pwd).
%
%   Outputs, written to each session folder:
%     ms_file_name   ms struct for that session (RawTraces only cover that
%                    session's kept frames; SFPs are shared by all sessions)
%     sfp_file_name  SFP from msExtractSFPs
%   and to output_dir:
%     ms_batch_all_sessions.mat   traces of all sessions concatenated, plus
%                                 the frame boundaries of each session.

if ~exist('session_dirs', 'var') || isempty(session_dirs)
    error('Give a cell array of session folders.');
end
if ischar(session_dirs) || isstring(session_dirs)
    session_dirs = cellstr(session_dirs);
end
if ~exist('output_dir', 'var') || isempty(output_dir)
    output_dir = pwd;
end
if ~exist(output_dir, 'dir')
    mkdir(output_dir);
end

%% files
video_name = 'motion_corrected.avi';      % video inside each session folder
bad_frames_name = 'bad_frames.mat';       % optional, inside each session folder
ms_file_name = 'ms_batch.mat';
sfp_file_name = 'SFP_batch.mat';
save_neuron = false;                      % also save the whole Sources2D object

n_sessions = numel(session_dirs);
video_files = cell(n_sessions, 1);
bad_frames_list = cell(n_sessions, 1);
for s = 1:n_sessions
    video_files{s} = fullfile(session_dirs{s}, video_name);
    if ~exist(video_files{s}, 'file')
        error('Video not found: %s', video_files{s});
    end
    bf_file = fullfile(session_dirs{s}, bad_frames_name);
    if exist(bf_file, 'file')
        tmp = load(bf_file, 'bad_frames');
        bad_frames_list{s} = tmp.bad_frames;
    else
        fprintf('No %s in %s: keeping all frames.\n', bad_frames_name, session_dirs{s});
        bad_frames_list{s} = [];
    end
end

neuron = Sources2D();
neuron.select_multiple_files(video_files);
%% parameters
Fs = 30;             % frame rate
% -------------------------    COMPUTATION    -------------------------  %
pars_envs = struct('memory_size_to_use', 100, ...   % GB, memory space you allow to use in MATLAB
    'memory_size_per_patch', 20, ...   % GB, space for loading data within one patch
    'patch_dims', [10, 10], ...  % patch size
    'batch_frames', 10*60*Fs);  % frames per batch; [] = one batch per session

% -------------------------      SPATIAL      -------------------------  %
include_residual = false; % If true, look for neurons in the residuals of batch 1 (as in run_CNMFE)
find_new_neurons_in_later_batches = true; % look for neurons in the residuals of batches 2..end,
% so neurons that are silent in batch 1 are not missed
gSig = 4;           % pixel, gaussian width of a gaussian kernel for filtering the data. 0 means no filtering %3 %15
gSiz = 15;          % pixel, neuron diameter
ssub = 1;           % spatial downsampling factor
with_dendrites = true;   % with dendrites or not
if with_dendrites
    % determine the search locations by dilating the current neuron shapes
    updateA_search_method = 'dilate';
    updateA_bSiz = 5;
    updateA_dist = neuron.options.dist; %#ok<NASGU>
else
    % determine the search locations by selecting a round area
    updateA_search_method = 'ellipse'; %#ok<UNRCH>
    updateA_dist = 5;
    updateA_bSiz = neuron.options.dist;
end
spatial_constraints = struct('connected', true, 'circular', false);  % you can include following constraints: 'circular'
spatial_algorithm = 'hals_thresh';

% -------------------------      TEMPORAL     -------------------------  %
tsub = 2;           % temporal downsampling factor % changed with respect to Quinn's version
deconv_flag = false; % Perform deconvolution
deconv_options = struct('type', 'ar1', ... % model of the calcium traces. {'ar1', 'ar2'}
    'method', 'constrained', ... % method for running deconvolution {'foopsi', 'constrained', 'thresholded'}
    'smin', -5, ...         % minimum spike size. When the value is negative, the actual threshold is abs(smin)*noise level
    'optimize_pars', true, ...  % optimize AR coefficients
    'optimize_b', true, ...% optimize the baseline);
    'max_tau', 100);    % maximum decay time (unit: frame);

nk = 1;             % detrending the slow fluctuation. usually 1 is fine (no detrending)
% when changed, try some integers smaller than total_frame/(Fs*30)
detrend_method = 'spline';  % compute the local minimum as an estimation of trend.

% -------------------------     BACKGROUND    -------------------------  %
bg_model = 'ring';  % model of the background {'ring', 'svd'(default), 'nmf'}
nb = 1;             % number of background sources for each patch (only be used in SVD and NMF model)
ring_radius = 18;  % when the ring model used, it is the radius of the ring used in the background model.
%otherwise, it's just the width of the overlapping area
num_neighbors = []; % number of neighbors for each neuron

% -------------------------      MERGING      -------------------------  %
show_merge = false;  % if true, manually verify the merging step
merge_thr = 0.65;     % thresholds for merging neurons; [spatial overlap ratio, temporal correlation of calcium traces, spike correlation]
method_dist = 'max';   % method for computing neuron distances {'mean', 'max'}
dmin = 5;       % minimum distances between two neurons. it is used together with merge_thr
merge_thr_spatial = [0.8, 0.4, -inf];  % merge components with highly correlated spatial shapes (corr=0.8) and small temporal correlations (corr=0.1)

% -------------------------  INITIALIZATION   -------------------------  %
K = [];             % maximum number of neurons per patch. when K=[], take as many as possible.
min_corr = 0.8;     % minimum local correlation for a seeding pixel, default 0.8
min_pnr = 8;       % minimum peak-to-noise ratio for a seeding pixel
min_pixel = gSig^2;      % minimum number of nonzero pixels for each neuron
bd = 0;             % number of rows/columns to be ignored in the boundary (mainly for motion corrected data)
save_initialization = false;    % save the initialization procedure as a video.
use_parallel = true;    % use parallel computation for parallel computing
center_psf = true;  % set the value as true when the background fluctuation is large (usually 1p data)
% set the value as false when the background fluctuation is small (2p)

% -------------------------  Residual   -------------------------  %
min_corr_res = 0.8; % Default 0.7
min_pnr_res = 8;
seed_method_res = 'auto';  % method for initializing neurons from the residual

% -------------------------    UPDATE ALL    -------------------------  %
neuron.updateParams('gSig', gSig, ...       % -------- spatial --------
    'gSiz', gSiz, ...
    'ring_radius', ring_radius, ...
    'ssub', ssub, ...
    'search_method', updateA_search_method, ...
    'bSiz', updateA_bSiz, ...
    'dist', updateA_bSiz, ...
    'spatial_constraints', spatial_constraints, ...
    'spatial_algorithm', spatial_algorithm, ...
    'tsub', tsub, ...                       % -------- temporal --------
    'deconv_flag', deconv_flag, 'deconv_options', deconv_options, ...
    'nk', nk, ...
    'detrend_method', detrend_method, ...
    'background_model', bg_model, ...       % -------- background --------
    'nb', nb, ...
    'ring_radius', ring_radius, ...
    'num_neighbors', num_neighbors, ...
    'merge_thr', merge_thr, ...             % -------- merging ---------
    'dmin', dmin, ...
    'method_dist', method_dist, ...
    'min_corr', min_corr, ...               % ----- initialization -----
    'min_pnr', min_pnr, ...
    'min_pixel', min_pixel, ...
    'bd', bd, ...
    'center_psf', center_psf);
neuron.Fs = Fs;

%% STEP 1: distribute every session (bad frames removed) and split into batches
distribute_sessions(neuron, video_files, bad_frames_list, pars_envs, output_dir);

%% STEP 2: initialize neurons batch by batch
% Not using initComponents_batch: it searches the residual of every batch
% (including batch 1, unlike run_CNMFE) and gives later batches the
% background of batch 1 without refitting traces to it. Here, traces of
% batches 2..end come from initTemporal, which fits C with the actual A to
% the background-free data (Y - W*Y), so all batches share one scale.
% (initComponents_parallel_with_initial_A used to give traces on a scale
% unrelated to A; that is fixed now, but initTemporal is still the better
% fit when a ring background W is already known.)
nbatches = numel(neuron.batches);

% batch 1: same as run_CNMFE
neuron_k = neuron.batches{1}.neuron;
neuron_k.options = neuron.options;
fprintf('\n=========== initializing batch 1/%d ===========\n', nbatches);
neuron_k.initComponents_parallel(K, neuron_k.frame_range, save_initialization, use_parallel);
neuron_k.compactSpatial();
neuron_k.update_background_parallel(use_parallel);
if include_residual
    neuron_k.initComponents_residual_parallel([], save_initialization, use_parallel, min_corr_res, min_pnr_res, seed_method_res); %#ok<UNRCH>
end
neuron.batches{1}.neuron = neuron_k;
copy_neurons(neuron, neuron_k);

% batches 2..end: shared A, background of the previous batch as a start
for mbatch = 2:nbatches
    fprintf('\n=========== initializing batch %d/%d ===========\n', mbatch, nbatches);
    prev_k = neuron.batches{mbatch-1}.neuron;
    neuron_k = neuron.batches{mbatch}.neuron;
    neuron_k.options = neuron.options;
    copy_neurons(neuron_k, neuron);
    neuron_k.W = prev_k.W;
    neuron_k.b = prev_k.b;
    neuron_k.f = prev_k.f;
    neuron_k.b0 = prev_k.b0;

    neuron_k.initTemporal(neuron_k.frame_range, use_parallel);   % C with the right scale
    neuron_k.update_background_parallel(use_parallel);           % background of this batch
    if find_new_neurons_in_later_batches
        neuron_k.initComponents_residual_parallel([], save_initialization, use_parallel, min_corr_res, min_pnr_res, seed_method_res);
        copy_neurons(neuron, neuron_k);   % new neurons join the shared A
    end
    neuron.batches{mbatch}.neuron = neuron_k;
end

% batches that do not have all neurons yet: refit their traces and background
for mbatch = 1:nbatches
    neuron_k = neuron.batches{mbatch}.neuron;
    if size(neuron_k.A, 2) ~= size(neuron.A, 2)
        fprintf('\n=========== adding new neurons to batch %d/%d ===========\n', mbatch, nbatches);
        copy_neurons(neuron_k, neuron);
        neuron_k.initTemporal(neuron_k.frame_range, use_parallel);
        neuron_k.update_background_parallel(use_parallel);
    end
end
% the merge/delete functions write to the log files of the first batch
neuron.P.log_folder = neuron.batches{1}.neuron.P.log_folder;
neuron.P.log_file = neuron.batches{1}.neuron.P.log_file;
neuron.P.log_data = neuron.batches{1}.neuron.P.log_data;

%% STEP 3: merge neurons (on traces of all sessions)
concatenate_traces(neuron);
neuron.merge_neurons_dist_corr(show_merge);
neuron.merge_high_corr(show_merge, merge_thr_spatial);
push_to_batches(neuron);

%% STEP 4: update spatial components, then merge
neuron.update_spatial_batch(use_parallel);
push_to_batches(neuron);   % update_spatial_batch skips the last batch
neuron.update_temporal_batch(use_parallel);
concatenate_traces(neuron);
neuron.merge_high_corr(show_merge, merge_thr_spatial);
push_to_batches(neuron);

for m = 1:2
    % update temporal
    neuron.update_temporal_batch(use_parallel);
    concatenate_traces(neuron);

    % delete bad neurons
    neuron.remove_false_positives();

    % merge neurons based on temporal correlation + distances
    neuron.merge_neurons_dist_corr(show_merge);
    push_to_batches(neuron);
end

%% STEP 5: run more iterations
neuron.options.spatial_algorithm = 'nnls';
push_to_batches(neuron);   % send the new options to every batch

neuron.update_background_batch(use_parallel);
neuron.update_spatial_batch(use_parallel);
push_to_batches(neuron);
neuron.update_temporal_batch(use_parallel);
concatenate_traces(neuron);

K = size(neuron.A, 2);
neuron.remove_false_positives();
neuron.merge_neurons_dist_corr(show_merge);
neuron.merge_high_corr(show_merge, merge_thr_spatial);
push_to_batches(neuron);

if K ~= size(neuron.A, 2)
    neuron.update_spatial_batch(use_parallel);
    push_to_batches(neuron);
    neuron.update_temporal_batch(use_parallel);
    concatenate_traces(neuron);
    neuron.remove_false_positives();
    push_to_batches(neuron);
end

%% STEP 6: order neurons, compute correlation / PNR images
concatenate_traces(neuron);
neuron.orderROIs('snr');
push_to_batches(neuron);
neuron.correlation_pnr_batch();

%% STEP 7: save one ms struct per session
SFPs = neuron.reshape(neuron.A, 2);
centroids = neuron.estCenter();
batch_end = cumsum(neuron.P.numFrames(:));
batch_start = batch_end - neuron.P.numFrames(:) + 1;
session_frames = zeros(n_sessions, 2);   % [first, last] column in neuron.C_raw

for s = 1:n_sessions
    ib = find(neuron.file_id == s);
    cols = cell2mat(arrayfun(@(k) batch_start(k):batch_end(k), ib(:)', 'UniformOutput', false));
    session_frames(s, :) = [cols(1), cols(end)];

    % correlation / PNR images: max over the batches of this session
    Cn = neuron.batches{ib(1)}.neuron.Cn;
    PNR = neuron.batches{ib(1)}.neuron.PNR;
    for k = ib(2:end)'
        Cn = max(Cn, neuron.batches{k}.neuron.Cn);
        PNR = max(PNR, neuron.batches{k}.neuron.PNR);
    end
    first_neuron = neuron.batches{ib(1)}.neuron;

    ms = struct();
    ms.Options = neuron.options;
    ms.Centroids = centroids;   % centers of the final neurons
    ms.CorrProj = Cn;
    ms.PeakToNoiseProj = PNR;
    % ms.FiltTraces = neuron.C(:, cols)';
    ms.RawTraces = neuron.C_raw(:, cols)';
    ms.SFPs = SFPs;
    ms.numNeurons = size(SFPs, 3);
    ms.video_file = video_files{s};
    ms.bad_frames = first_neuron.P.bad_frames;     % raw frames removed
    ms.kept_frames = first_neuron.P.kept_frames;   % row i of RawTraces = raw frame kept_frames(i)

    save(fullfile(session_dirs{s}, ms_file_name), '-struct', 'ms', '-v7.3');
    SFP = msExtractSFPs(ms); % Extract spatial footprints for subsequent re-alignement
    save(fullfile(session_dirs{s}, sfp_file_name), 'SFP', '-v7.3');
    fprintf('Saved session %d/%d results into %s\n', s, n_sessions, session_dirs{s});
end

% all sessions together
ms_all = struct();
ms_all.Options = neuron.options;
ms_all.Centroids = centroids;
ms_all.RawTraces = neuron.C_raw';
ms_all.SFPs = SFPs;
ms_all.numNeurons = size(SFPs, 3);
ms_all.session_dirs = session_dirs;
ms_all.session_frames = session_frames;   % rows of RawTraces for each session
save(fullfile(output_dir, 'ms_batch_all_sessions.mat'), '-struct', 'ms_all', '-v7.3');

if save_neuron
    save(fullfile(output_dir, 'neuron_batch.mat'), 'neuron', '-v7.3'); %#ok<UNRCH>
end
end


%% ------------------------------------------------------------------------
function distribute_sessions(neuron, video_files, bad_frames_list, pars_envs, log_folder)
% Like Sources2D.getReady_batch, but passes each session's bad frames to
% getReady and copies the options (with d1/d2 filled in) after getReady.
batch_frames = pars_envs.batch_frames;
neuron.P.log_folder = [log_folder, filesep];

batches_ = cell(0, 1);
file_id_ = zeros(0, 1, 'uint8');
numFrames = zeros(0, 1);
dims = [];

for m = 1:numel(video_files)
    session = neuron.copy();
    session.file = video_files{m};
    session.getReady(pars_envs, [], [], bad_frames_list{m});

    this_dims = [session.options.d1, session.options.d2];
    if isempty(dims)
        dims = this_dims;
        neuron.options = session.options;   % has d1 and d2
    elseif ~isequal(dims, this_dims)
        error(['Session %d is %d x %d pixels but session 1 is %d x %d. ', ...
            'All sessions must have the same field of view.'], m, this_dims, dims);
    end

    T = session.P.numFrames;
    if isempty(batch_frames)
        nbatches = 1;
    else
        nbatches = max(1, round(T / batch_frames));
    end
    edges = round(linspace(1, T, nbatches + 1));
    for n = 1:nbatches
        batch_neuron = session.copy();
        batch_neuron.frame_range = edges(n:(n+1)) - [0, 1*(n ~= nbatches)];
        batches_{end+1, 1} = struct('neuron', batch_neuron, 'shifts', []); %#ok<AGROW>
        file_id_(end+1, 1) = m; %#ok<AGROW>
        numFrames(end+1, 1) = diff(batch_neuron.frame_range) + 1; %#ok<AGROW>
    end
    fprintf('Session %d: %d frames kept, split into %d batch(es)\n', m, T, nbatches);
end

neuron.file = video_files;
neuron.batches = batches_;
neuron.file_id = file_id_;
neuron.P.numFrames = numFrames;
end


%% ------------------------------------------------------------------------
function push_to_batches(neuron)
% Copy the neurons of the whole-data object (after merging, deleting or
% reordering) into every batch, so all batches keep the same neurons in
% the same order. Neurons are matched by their ids.
K = size(neuron.A, 2);
has_C = ~isempty(neuron.C) && size(neuron.C, 2) == sum(neuron.P.numFrames);
has_S = has_C && ~isempty(neuron.S) && isequal(size(neuron.S), size(neuron.C));
t = 0;
for mbatch = 1:numel(neuron.batches)
    neuron_k = neuron.batches{mbatch}.neuron;
    T_k = neuron.P.numFrames(mbatch);
    cols = t + (1:T_k);
    t = t + T_k;

    % where each kept neuron sits in this batch's old order
    [found, loc] = ismember(neuron.ids(:), neuron_k.ids(:));
    if numel(neuron_k.ids) >= K && all(found)
        if isfield(neuron_k.P, 'kernel_pars') && size(neuron_k.P.kernel_pars, 1) == numel(neuron_k.ids)
            neuron_k.P.kernel_pars = neuron_k.P.kernel_pars(loc, :);
        end
    end

    neuron_k.options = neuron.options;
    neuron_k.A = neuron.A;
    neuron_k.ids = neuron.ids;
    neuron_k.tags = neuron.tags;
    if has_C
        neuron_k.C = neuron.C(:, cols);
        neuron_k.C_raw = neuron.C_raw(:, cols);
        if has_S
            neuron_k.S = neuron.S(:, cols);
        end
    end

    neuron.batches{mbatch}.neuron = neuron_k;
end
end


%% ------------------------------------------------------------------------
function concatenate_traces(neuron)
% Join the traces of all batches into neuron.C / neuron.C_raw.
% Without deconvolution, concatenate_temporal_batch leaves neuron.S empty
% (or stale), but the merge functions index neuron.S (obj2struct). Fill it
% with the same spike proxy merge_high_corr uses when S is missing:
% diff(C_raw) thresholded at 2x its noise level. Merge decisions therefore
% stay the same as with an empty S.
neuron.concatenate_temporal_batch();
if ~neuron.options.deconv_flag
    S_ = diff(neuron.C_raw, 1, 2);
    S_(:, end+1) = 0;
    S_(bsxfun(@lt, S_, 2*GetSn(S_))) = 0;
    neuron.S = sparse(S_);
end
end


%% ------------------------------------------------------------------------
function copy_neurons(dst, src)
% Copy the neuron set (footprints and identities) from src to dst.
dst.A = src.A;
dst.ids = src.ids;
dst.tags = src.tags;
dst.P.k_ids = src.P.k_ids;
end
