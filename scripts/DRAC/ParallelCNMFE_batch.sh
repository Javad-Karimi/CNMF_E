#!/bin/bash

module load StdEnv/2026  # required before ffmpeg/9.0.2 can be loaded
module load ffmpeg/9.0.2 # provides ffprobe, used to read the motion_corrected.avi duration

########################################################################################

### Batch version of ParallelCNMFE.sh, for run_CNMFE_batch_new.m.
### Instead of one job per session, it submits ONE job PER ANIMAL that runs CNMF-E on
### all sessions of that animal together (shared spatial footprints across sessions).
###
### For every animal it makes the folder <animal folder>/<batch_folder_name>, containing:
###   session_dirs.txt            the session folders of this animal (one per line)
###   runCNMFe_batch.sl           the submitted SLURM file
###   ms_batch_all_sessions.mat   (written by the job) traces of all sessions together
### and the job writes ms_batch.mat and SFP_batch.mat into every session folder.
###
### Run it from an animal folder, or from a folder that holds several animal folders.
### All sessions of one animal must already be registered to each other (same FOV and size).

### Enter your 3-letter initials below; this is used to name jobs based on Animal ID
### For example, the animal "ZHA001" has initials "ZHA" and IDlength=6 characters
### For example, the animal "A12" has initials "A" and IDlength=3
### For example, the animal "JKA-HPC-09" has initials "JKA" and IDlength=10
### Here the animal ID is also used to group sessions by animal, so it must be right:
### the animal folder is the part of the session path up to and including the animal ID.

initials="JKA"
IDlength=10
target_dir="Miniscope*" # Searching for all directories with this name in root directory to run the script

# where you store your .m MATLAB files
script_path="/lustre10/scratch/abadchi/CA1_project/linear_track/RUN/runCNMFe_batch.m"
# where you store your .sl SLURM files
slurm_path="/lustre10/scratch/abadchi/CA1_project/linear_track/RUN/runCNMFe_batch.sl"

# folder made inside each animal folder for the combined results of that animal
batch_folder_name="CNMFE_batch"

### Enter the full parent directory for analysis to run in the () brackets (default and recommended is pwd)
# Store the current working directory; this is the parent directory searched
# for session directories matching the target_dir pattern below.
pwd=$(pwd)

CPU_amount=6 # number of cpus for each job
max_runtime_hours=168 # upper limit for the time of one job (7 days)

# SETUP SLURM HERE #
project_account="rrg-markpb68" # project allocation to use
email="mjka88@gmail.com" # email to send notifications to
mailtype="FAIL" # type of email notifications you want; END, FAIL, ALL, BEGIN, etc.

# directory where you want the output and errors of slurm files to be saved
output_directory="/lustre10/scratch/abadchi/SLURMS/CNMFe_batch"

# output directory will be created if it doesn't exist
if [ ! -d "$output_directory" ]; then
	mkdir -p $output_directory
fi

###############################  OTHER PARAMS  ##############################################

minimum_size=100M # minimum video file size; default is 1M (1 megabyte)
minimum_number=1 # min number of avi files to trigger analysis; set this to 1 if you've already concatenated your videos
minimum_sessions=2 # min number of good sessions of an animal to submit a batch job

##############################################################################################

# RAM (MB) and runtime (hours) for ONE session of the given length (minutes).
# Same table as ParallelCNMFE.sh. The batch job reads (getReady) every session as a whole,
# so its RAM is that of its longest session, and its runtime is the sum over its sessions.
# This is a rough estimate and may need to be adjusted based on actual usage.
session_resources() {
	local minutes=$1
	if (( minutes <= 21 )); then             # up to 21 minute recordings
		echo "76800 1.5"
	elif (( minutes <= 121 )); then          # up to 121 minute recordings
		echo "360960 5.5"
	elif (( minutes <= 241 )); then          # up to 241 minute recordings
		echo "721920 7.5"
	elif (( minutes <= 361 )); then          # up to 361 minute recordings
		echo "1048576 16"
	else                                     # longer than 6 hours recordings
		echo "1443840 18"
	fi
}

# Duration (whole minutes) of motion_corrected.avi in the given session folder.
# If the file is missing or ffprobe fails, the duration falls through to the largest allocation.
session_minutes() {
	local duration_sec
	duration_sec=$(ffprobe -v error -show_entries format=duration \
		-of default=noprint_wrappers=1:nokey=1 "$1/motion_corrected.avi" 2>/dev/null)
	if [[ "$duration_sec" =~ ^[0-9]+ ]]; then
		echo $(( ${BASH_REMATCH[0]} / 60 ))
	else
		echo "WARNING: could not read duration of motion_corrected.avi in $1; using largest allocation" >&2
		echo 999999
	fi
}

# Find all directories matching the target pattern under the current working directory,
# check each session, and group the good ones by animal.
declare -A animal_sessions   # animal folder -> session folders (newline separated)
declare -A animal_ids        # animal folder -> animal ID
data=$(find $pwd -type d -name "$target_dir" | sort)

for session in $data
do
	cd $session
	numVideos=$(find . -maxdepth 1 -type f -name "*.avi" | wc -l)  # Count .avi files in the current session directory only
	filepart_check=$(find . -maxdepth 1 -type f -name "*filepart*" | wc -l)
	video_sizes_check=$(find . -maxdepth 1 -type f -size +$minimum_size -name "*.avi" | wc -l)

	if (( $filepart_check > 0 )); then
		echo "ERROR: Incomplete uploading in $session"
		continue
	elif (( $numVideos < $minimum_number )); then
		echo "SKIPPED: too few video files to analyze $session"
		continue
	elif (( $numVideos != $video_sizes_check )); then
		echo "ERROR: Some video files may be too small or corrupt in $session"
		continue
	elif [ ! -f "motion_corrected.avi" ]; then
		echo "SKIPPED: no motion_corrected.avi in $session"
		continue
	fi

	# Build the animal ID by keeping the text from the configured initials onward,
	# limited to the expected number of characters.
	ID=$initials${session#*$initials}
	ID=${ID::$IDlength}
	if [[ "$session" != *"$ID"* || ${#ID} -lt $IDlength ]]; then
		echo "ERROR: could not find the animal ID in $session (check initials/IDlength)"
		continue
	fi
	animal_dir="${session%%$ID*}$ID"

	animal_ids[$animal_dir]=$ID
	animal_sessions[$animal_dir]+="$session"$'\n'
done

# One job per animal
for animal_dir in $(printf '%s\n' "${!animal_sessions[@]}" | sort)
do
	ID=${animal_ids[$animal_dir]}
	batch_dir="${animal_dir}/${batch_folder_name}"
	sessions=$(printf '%s' "${animal_sessions[$animal_dir]}" | sed '/^$/d')
	n_sessions=$(printf '%s\n' "$sessions" | wc -l)

	if [ -f "${batch_dir}/runCNMFe_batch.sl" ]; then
	# if [ -f "${batch_dir}/ms_batch_all_sessions.mat" ]; then
		echo "DONE $ID it is already analyzed/analyzing (${batch_dir})"
		continue
	elif (( n_sessions < minimum_sessions )); then
		echo "SKIPPED $ID: only $n_sessions good session(s), need at least $minimum_sessions"
		continue
	fi

	# RAM: longest session; runtime: sum over sessions
	RAM=0
	runtime_hours=0
	total_minutes=0
	for session in $sessions
	do
		minutes=$(session_minutes "$session")
		read ram_s hours_s <<< "$(session_resources $minutes)"
		(( ram_s > RAM )) && RAM=$ram_s
		runtime_hours=$(awk -v a="$runtime_hours" -v b="$hours_s" 'BEGIN { print a + b }')
		(( minutes < 999999 )) && total_minutes=$(( total_minutes + minutes ))
	done
	runtime_min=$(awk -v h="$runtime_hours" -v m="$max_runtime_hours" 'BEGIN { if (h > m) h = m; printf "%d", h * 60 }')
	runtime=$(printf '%d-%02d:%02d:00' $(( runtime_min / 1440 )) $(( runtime_min % 1440 / 60 )) $(( runtime_min % 60 )))
	CPUS=$CPU_amount

	echo "Analyzing $ID: $n_sessions sessions, ${total_minutes} min in total -> RAM=${RAM}MB, runtime=${runtime}"
	printf '    %s\n' $sessions

	mkdir -p "$batch_dir"
	cd "$batch_dir"
	printf '%s\n' "$sessions" > session_dirs.txt

	# Copy the SLURM job template into the batch directory.
	# The copied file is customized below with animal-specific settings.
	cp $slurm_path .

	output_directory1="${output_directory}/${ID}"
	if [ ! -d "$output_directory1/errors" ]; then
		mkdir -p "$output_directory1/errors"
	fi
	stamp=$(date +%Y_%m_%d)   # submission date, to name the output files

	# replace placeholders in SLURM script
	slurm_name="${slurm_path##*/}"
	script_path_only="${script_path%/*}"
	sed -i -e "s|SCRIPTPATH|${script_path_only}|g" $slurm_name
	sed -i -e "s/TASKNAME/$ID/g" $slurm_name
	sed -i -e "s/MYEMAIL/$email/g" $slurm_name
	sed -i -e "s/PROJECTACCOUNT/$project_account/g" $slurm_name
	sed -i -e "s/MAILTYPE/$mailtype/g" $slurm_name
	sed -i -e "s|OUTPUTDIR|${output_directory1}/batch_${stamp}_%j.out|g" $slurm_name
	sed -i -e "s|ERRORDIR|${output_directory1}/errors/batch_${stamp}_%j.err|g" $slurm_name
	sed -i -e "s|RAM|${RAM}|g" $slurm_name
	sed -i -e "s|RUNTIME|${runtime}|g" $slurm_name
	sed -i -e "s|NUMCPUS|${CPUS}|g" $slurm_name
	sbatch $slurm_name
	sleep 1
done
