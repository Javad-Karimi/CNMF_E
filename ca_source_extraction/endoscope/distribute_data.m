function [mat_data, dims, folder_analysis] = distribute_data(nam, patch_dims, ...
    w_overlap, memory_size_per_patch, memory_size_to_use, dir_output, filter_kernel, varargin)
% divide the field of view into multiple small patches and save the data
% into these small patches individually. There are overlaps between these
% patches.
% variable input arguments: 
%  tform: a transformation matrix for registering the data.
%  Rfixed: the reference frame for the registered data.
%  shifts: the shifts for the motion correction (NORMCORRE shifts), one
%          per raw frame. Pass [] to skip motion correction.
%  bad_frames: indices (or a logical mask) of raw frames to remove before
%          the data is saved. The saved data then has T_raw - numel(bad_frames)
%          frames; mat_data.kept_frames maps saved frames to raw frames.
%% default values
if ~exist(nam, 'file')
    error('File does not exist!');
end
file_name = get_fullname(nam);

if ~exist('patch_dims', 'var')
    patch_dims = [];
end
if ~exist('w_overlap', 'var') || isempty(w_overlap)
    w_overlap = 10;
end
if ~exist('memory_size_per_patch', 'var') || isempty(memory_size_per_patch)
    memory_size_per_patch = 10;
end
if ~exist('memory_size_to_use', 'var') || isempty(memory_size_to_use)
    memory_size_to_use = 30;
end
if ~exist('filter_kernel', 'var') || isempty(filter_kernel)
    filter_kernel = []; 
    filter_data = false; 
else
    filter_data = true; 
end

shifts = [];
bad_frames = [];
if numel(varargin) >= 1
    % tform = varargin{1};
    % Rfixed = varargin{2};
    shifts = varargin{1};
end
if numel(varargin) >= 2
    bad_frames = varargin{2};
end
%% get the data dimension and determine the best way of distributing data
dims = get_data_dimension(file_name);
if ~isempty(shifts)
    ssub = 2; % spatial downsampling factor
    dims(1:2) = ceil(dims(1:2)/ssub);
end

% frames to remove
T_raw = dims(3);
if islogical(bad_frames)
    if numel(bad_frames) ~= T_raw
        error('A logical bad_frames mask must have %d elements (one per frame).', T_raw);
    end
    bad_frames = find(bad_frames);
end
bad_frames = unique(double(bad_frames(:)));
if any(bad_frames < 1 | bad_frames > T_raw | bad_frames ~= round(bad_frames))
    error('bad_frames must be integer frame indices between 1 and %d.', T_raw);
end
is_good = true(T_raw, 1);
is_good(bad_frames) = false;
kept_frames = find(is_good);
if isempty(kept_frames)
    error('bad_frames removes every frame of the video.');
end
dims(3) = numel(kept_frames);

d1 = dims(1); d2 = dims(2); T = dims(3);

if ~isempty(bad_frames)
    fprintf('\n%d of %d frames are marked as bad and will be removed.', numel(bad_frames), T_raw);
end
fprintf('\nThe data has %d X %d pixels X %d frames. \nLoading all data (double precision) requires %.3f GB RAM\n\n', d1, d2, T, prod(dims)/(2^27));

max_elements = memory_size_per_patch* (500^3); % x GB data can save x*1000^3/8 dobule numbers.
min_patch_width = 2*w_overlap+3;
max_patch_width = max(round(sqrt(double(round(max_elements/T))))-w_overlap*2, min_patch_width);

if isempty(patch_dims)
    % find the optimial batch size
    patch_dims = [1, 1] * patch_width;
else
    patch_dims(patch_dims< min_patch_width) = min_patch_width;
%     patch_dims(patch_dims>max_patch_width) = max_patch_width; 
    if length(patch_dims)==1
        patch_dims = patch_dims * [1,1];
    else
        patch_dims = patch_dims(1:2);
    end
end

patch_dims = reshape(patch_dims, 1, []); 
nr_patch = round(d1/patch_dims(1)); 
nc_patch = round(d2/patch_dims(2)); 
if nr_patch <= 1
    patch_idx_r = [1, d1];
else
    patch_idx_r = ceil(linspace(1, d1, nr_patch+1));
    patch_idx_r(end) = d1;
    if diff(patch_idx_r(1:2))<min_patch_width
        patch_idx_r = 1:min_patch_width:d1;
        patch_idx_r(end) = d1;
    end
end
nr_patch = length(patch_idx_r) - 1;

if nc_patch <= 1
    patch_idx_c = [1, d2];
else
    patch_idx_c = ceil(linspace(1, d2, nc_patch+1));
    if diff(patch_idx_c(1:2))<min_patch_width
        patch_idx_c = 1:min_patch_width:d2;
        patch_idx_c(end) = d2;
    end
end
nc_patch = length(patch_idx_c) - 1;

fprintf('The FOV is divided into %d X %d patches. \nEach patch has %d X %d pixels. \n',...
    nr_patch, nc_patch, diff(patch_idx_r(1:2)), diff(patch_idx_c(1:2)));
temp = prod(patch_dims+2*w_overlap)*T/(2^27);
fprintf('It requires %.3f GB RAM for loading data related to each patch. \n\n', temp);
if temp > memory_size_per_patch
    fprintf('You assigned a smaller memory for each patch.\n');
    fprintf('We suggest you process data in batch mode.\nEach batch has frames fewer than %d. \n\n', round(T*memory_size_per_patch/temp));
end

%% indices for dividing the FOV into multiple blocks.
block_idx_r = bsxfun(@plus, patch_idx_r, [-1-w_overlap; w_overlap]);
block_idx_c = bsxfun(@plus, patch_idx_c, [-1-w_overlap; w_overlap]);
block_idx_r = block_idx_r(:);
block_idx_c = block_idx_c(:);
block_idx_r(block_idx_r<1) = 1; block_idx_r(block_idx_r>d1) = d1;
block_idx_c(block_idx_c<1) = 1; block_idx_c(block_idx_c>d2) = d2;
block_idx_r = sort(unique(block_idx_r));
block_idx_c = sort(unique(block_idx_c));
nr_block = length(block_idx_r) - 1;
nc_block = length(block_idx_c) - 1;
% num_blocks = nr_block * nc_block;

%% prepare for distributing the data into multiple patches.
[dir_nm, file_nm, ~] = fileparts(file_name);
if ~exist('dir_output', 'var') || ~exist(dir_output, 'dir') 
    dir_output = [dir_nm, filesep]; 
elseif dir_output(end)~=filesep
    dir_output = dir_output(1:(end-1)); 
end
folder_analysis = [dir_output, file_nm, '_source_extraction'];

mat_file = [folder_analysis, filesep,...
    sprintf('data_%d_%d_%d.mat', patch_dims(1), patch_dims(2), w_overlap)];

if ~exist(folder_analysis, 'dir')
    mkdir(folder_analysis);
end

% check whether the mat data has been created
if exist(mat_file, 'file')
    mat_data = matfile(mat_file);
    % files written before bad_frames was supported kept every frame
    if ismember('bad_frames', who(mat_data))
        saved_bad_frames = mat_data.bad_frames;
    else
        saved_bad_frames = [];
    end
    same_bad_frames = isequal(reshape(saved_bad_frames, [], 1), bad_frames);
    if all(patch_dims==mat_data.patch_dims) && (w_overlap==mat_data.w_overlap) ...
            && same_bad_frames
        fprintf('The data has been divided into multiple patches and saved into \n%s\n\n', mat_file);
        return;
    elseif ~same_bad_frames
        fprintf('The saved data used different bad frames; it will be rebuilt.\n');
    end
end

% create a mat file and save data info into it. 
mat_data = matfile(mat_file, 'Writable', true);
save(mat_file, 'file_name', '-v7.3');
mat_data.patch_idx_r = patch_idx_r;
mat_data.patch_idx_c = patch_idx_c;
mat_data.nr_patch = nr_patch; 
mat_data.nc_patch = nc_patch; 
mat_data.block_idx_r = block_idx_r;
mat_data.block_idx_c = block_idx_c;
mat_data.nr_block = nr_block; 
mat_data.nc_block = nc_block; 
mat_data.w_overlap = w_overlap;
mat_data.patch_dims = patch_dims; 
mat_data.dims = dims;
mat_data.T_raw = T_raw;
mat_data.bad_frames = bad_frames;
mat_data.kept_frames = kept_frames;

% pre-allocate matrices for saving the video data 
img = smod_bigread2(file_name,1,1);
if ~isempty(shifts)
    img = imresize(img, ceil(size(img, 1:2)/ssub), 'box');
end
default_value = 0*img(1);
temp = whos('img');
mat_data.dtype = temp.class;
for m=1:nr_block
    r0 = block_idx_r(m);
    r1 = block_idx_r(m+1);
    nr = r1-r0+1;
    for n=1:nc_block
        c0 = block_idx_c(n);
        c1 = block_idx_c(n+1);
        nc = c1-c0+1;
        eval(sprintf('mat_data.Y_%d_%d_%d_%d(%d, %d, %d)=default_value;', r0, r1, c0, c1, nr, nc, T));
    end
end


% positions for determing a batch and the minimum block that includes the
% patch 
patch_pos = cell(nr_patch, nc_patch); 
block_pos = cell(nr_patch, nc_patch); 
for m=1:nr_patch 
    for n=1:nc_patch 
        patch_pos{m, n} = [patch_idx_r(m:(m+1))+[0, -1*(m~=nr_patch)], patch_idx_c(n:(n+1))+[0, -1*(n~=nc_patch)]]; 
        block_pos{m, n} = [max(1, patch_idx_r(m)-w_overlap-1), min(d1, patch_idx_r(m+1)+w_overlap), ...
            max(1, patch_idx_c(n)-w_overlap-1), min(d2, patch_idx_c(n+1)+w_overlap)]; 
    end 
end 
mat_data.patch_pos = patch_pos; 
mat_data.block_pos = block_pos; 

%% load and distribute data 
Tchunk = floor(memory_size_to_use * (500^3) / (d1*d2));
t_start = 0;  % number of raw frames processed so far
t_out = 0;    % number of frames written to the mat file so far
fprintf('\n-------- Loading --------\n');
fprintf('Data is being loaded and distributed into multiple small blocks for easy access.\n\n');

while t_start<T_raw
    num2read = min(Tchunk, T_raw-t_start);
    raw_idx = t_start + (1:num2read);
    keep = is_good(raw_idx);
    if ~any(keep)
        % the whole chunk is bad: skip reading it
        t_start = t_start + num2read;
        continue;
    end
    Y = smod_bigread2(file_name, t_start+1, num2read);
    Y = Y(:, :, keep);   % drop bad frames
    raw_idx = raw_idx(keep);
    num2write = numel(raw_idx);
    Y(isnan(Y)) = 0;
    temp = Y(1);
    % motion correction
    if ~isempty(shifts)
        fprintf('Motion correcting raw frames %d to %d (%d kept)...\n', t_start+1, t_start+num2read, num2write);
        shifts_current = shifts(raw_idx);
        % bound = 0;
        bound = round(d1/2); % half of the image size
        Y = imresize(Y, [d1, d2], 'box');

        options_nr = NoRMCorreSetParms('d1', d1-bound, 'd2', d2-bound, 'bin_width', 50, ...
            'grid_size',[128, 128]*2,'mot_uf',4,'correct_bidir',false, ...
            'overlap_pre',50,'overlap_post',50,'max_shift',120, 'print_msg', false);
        parfor frame_counter = 1:size(Y, 3)   
            % Y(:,:,frame_counter) = cast(imwarp(Y(:,:,frame_counter), tform, "OutputView", Rfixed), 'like', temp);
            Y(:,:,frame_counter) = cast(apply_shifts(squeeze(Y(:,:,frame_counter)), shifts_current(frame_counter), options_nr, ...
                                                        round(bound/2), round(bound/2)), 'like', temp);
        end
    end

    if filter_data
        Y = cast(imfilter(double(Y), filter_kernel, 'replicate'), 'like', temp); 
    end 

    for m=1:nr_block
        r0 = block_idx_r(m);
        r1 = block_idx_r(m+1);
        nr = r1-r0+1; %#ok<*NASGU>
        for n=1:nc_block
            c0 = block_idx_c(n);
            c1 = block_idx_c(n+1);
            nc = c1-c0+1;
            eval(sprintf('mat_data.Y_%d_%d_%d_%d(1:nr, 1:nc, %d:%d)=Y(%d:%d, %d:%d, :); ', ...
                r0, r1, c0, c1, t_out+1, t_out+num2write, r0, r1, c0, c1));
            fprintf('block(%2d,%2d)/(%d, %d) done\n', m, n, nr_block, nc_block);
        end
    end
    t_start = t_start + num2read;
    t_out = t_out + num2write;
    fprintf('loaded %d out of %d frames (%d raw frames read)\n', t_out, T, t_start);
end
fprintf('\nThe data has been saved into \n%s\n', mat_file); 
fprintf('\n-------- Done --------\n'); 


