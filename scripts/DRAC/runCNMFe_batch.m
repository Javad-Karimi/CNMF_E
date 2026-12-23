function runCNMFe_batch()
% Wrapper for run_CNMFE_batch_new on DRAC.
% Run from the batch folder made by ParallelCNMFE_batch.sh. That folder
% holds session_dirs.txt (one session folder per line); the combined
% results (ms_batch_all_sessions.mat, logs) are written to the same folder.
    numcores = feature('numcores');

    % Create a "local" cluster object
    local_cluster = parcluster('local');

    % Modify the JobStorageLocation to $SLURM_TMPDIR
    local_cluster.JobStorageLocation = getenv('SLURM_TMPDIR');

    % Start the parallel pool
    parpool(local_cluster, numcores);

    analysis_path = pwd;

    addpath(genpath('/home/abadchi/links/CNMF_E/'));

    cd(analysis_path);

    list_file = fullfile(analysis_path, 'session_dirs.txt');
    if ~exist(list_file, 'file')
        error('No session_dirs.txt in %s', analysis_path);
    end
    session_dirs = strtrim(readlines(list_file));
    session_dirs = cellstr(session_dirs(session_dirs ~= ""));
    fprintf('Running CNMF-E batch on %d sessions:\n', numel(session_dirs));
    fprintf('  %s\n', session_dirs{:});

    run_CNMFE_batch_new(session_dirs, analysis_path);
end
