#!/bin/bash
# === Logging Functions ===
log() {
  echo "[INFO] $(date '+%Y-%m-%d %H:%M:%S') - $1"
}
error_exit() {
  echo "[ERROR] $(date '+%Y-%m-%d %H:%M:%S') - $1"
  exit 1
}
# === Run Command as Deployment User ===
run_as_deploy_user() {
  sudo -i -u "$1" bash -c "$2"

# === Directory Utilities ===
resolve_extracted_folder() {
  local installPath
  local packageId
  local expectedFolder
  # Get installation path and package ID
  installPath=$(get_octopusvariable "Octopus.Action.Package.InstallationDirectoryPath")
  packageId=$(get_octopusvariable "Octopus.Action.Package.PackageId")
  # Extract only the last segment of the PackageId
  expectedFolder=$(basename "$packageId")
  log "📦 Package ID: $packageId"
  log "Expected extracted folder: $expectedFolder"
  log "Checking in directory: $installPath"
  # List subdirectories inside installation directory
  shopt -s nullglob
  local subdirs=("$installPath"/*/)
  shopt -u nullglob
  if [ ${#subdirs[@]} -eq 0 ]; then
    error_exit "❌ No subdirectories found inside: $installPath"
  fi
  # Prefer folder that matches the expected name
  for dir in "${subdirs[@]}"; do
    dirName=$(basename "$dir")
    if [[ "$dirName" == "$expectedFolder" ]]; then
      folderPath="$dir"
      break
    fi
  done
  # Fallback to first folder if exact match isn't found
  if [ -z "$folderPath" ]; then
    log "⚠️ Folder '$expectedFolder' not found. Using first available subdirectory."
    folderPath="${subdirs[0]}"
  fi
  export folderPath
  log "✅ Using extracted folder path: $folderPath"
  echo "$folderPath"
}
# === Execution Starts Here (backup + copy only; stop/start now live in the Stop/Start Application runbooks) ===
env=$(get_octopusvariable "Octopus.Environment.Name")
userId=$(get_octopusvariable "${env}[0].userId")
# === Deployment Mode Resolution (NEW) ===
# Deployment.Mode drives which parts of the existing pipeline run.
# Expected values: BINARY | CONFIGURATION | BOTH
deploymentMode=$(get_octopusvariable "Deployment.Mode")
# Normalize to uppercase so "binary"/"Binary"/"BINARY" all behave the same
deploymentMode=$(echo "$deploymentMode" | tr '[:lower:]' '[:upper:]' | xargs)
# Accept "CONFIG" as an alias for "CONFIGURATION" — the prompted variable's
# dropdown uses "Config", not the full word.
if [[ "$deploymentMode" == "CONFIG" ]]; then
  deploymentMode="CONFIGURATION"
fi

case "$deploymentMode" in
  BINARY|CONFIGURATION|BOTH)
    log "🧭 Deployment.Mode resolved to: $deploymentMode"
    ;;
  *)
    error_exit "❌ Invalid or missing Deployment.Mode: '$deploymentMode'. Expected Binary, Config, or Both."
    ;;
esac

resolve_extracted_folder
log "🔐 Assigning ownership of extracted folder to $userId"
chown -R "$userId:$userId" "$folderPath"
# Grant traversal (execute) and read to all parent folders up to $folderPath
IFS='/' read -ra PARTS <<< "$folderPath"
current="/"
for part in "${PARTS[@]}"; do
  current="$current$part"
  if [ -d "$current" ]; then
    chmod o+rx "$current"
  fi
  current="$current/"
done
# Apply user-level permissions on actual content
find "$folderPath" -type d -exec chmod u+rx {} \;
find "$folderPath" -type f -exec chmod u+r {} \;
# Log structure (optional)
log "📂 Listing permissions of extracted folder:"
run_as_deploy_user "$userId" "find '$folderPath' -ls"
# Normalize folderPath to have trailing / # Ensure folderPath ends with / (though not used for source_path)
folderPath=$(echo "$folderPath" | sed 's#/*$#/#') # Use sed to add trailing / if missing
# === Backup: BINARY (runs when mode is BINARY or BOTH) ===
if [[ "$deploymentMode" == "BINARY" || "$deploymentMode" == "BOTH" ]]; then
  : # no-op: keeps this block valid bash when its collection has no entries
  #{each backup in Prod[0].backup.binary} # Octopus Deploy syntax to iterate over each 'backup' variable in Prod[0].backup array
  source_path="#{backup.sourcePath}" # Assign the full source path from the Octopus variable
  desg_path="#{backup.desgPath}" # Assign the desgPath (full destination) from the Octopus variable
  # Normalize dest_path to have trailing / # Ensure dest_path ends with /
  dest_path=$(echo "$desg_path" | sed 's#/*$#/#') # Use sed to add trailing / if missing
  # Remove trailing / from dest_path for checks # Comment for removing trailing / for directory existence check
  dest_base="${dest_path%/}" # Bash parameter expansion to remove trailing /
  timestamp=$(date +'%Y-%m-%d-%H%M%S') # Generate timestamp for backup file
  projectName=$(get_octopusvariable "Octopus.Project.Name") # Retrieve project name from Octopus variable
  backup_file="${dest_path}${projectName}-binary-${timestamp}.tar.gz" # Construct the backup file path directly in dest_path
  # Check if destination directory exists, create if not (as root, then chown)
  if [ ! -d "$dest_base" ]; then
    mkdir -p "$dest_base" # Create the destination directory as root
    chown -R "$userId:$userId" "$dest_base" # Assign ownership to userId
    echo "Created destination directory: $dest_base" # Output creation message
  else
    chown -R "$userId:$userId" "$dest_base" # Ensure ownership if already exists
    echo "Ensured ownership of destination directory: $dest_base" # Output message
  fi
  # Date sub-folder: <desgPath>/<YYYY-MM-DD>/<archive>  (same date as the timestamp in the archive name)
  backup_date="${timestamp:0:10}" # Date part of the timestamp, e.g. 2026-10-28
  backup_dir="${dest_base}/${backup_date}" # Date folder under the configured backup destination
  if [ ! -d "$backup_dir" ]; then # First backup of the day for this destination
    mkdir -p "$backup_dir" # Create the date folder
    chown "$userId:$userId" "$backup_dir" # Assign ownership to userId
    echo "Created backup date folder for $backup_date: $backup_dir" # Output creation message
  else # A backup for this destination was already taken today
    chown "$userId:$userId" "$backup_dir" # Ensure ownership
    echo "Backup date folder for $backup_date already exists, reusing: $backup_dir" # Output message
  fi
  backup_file="${backup_dir}/$(basename "$backup_file")" # Same archive name, now inside the date folder
  # Remove trailing / from source_path for base checks # Comment for source path normalization
  source_base="${source_path%/}" # Remove trailing / from source_path
  if [[ $source_path == *'/*' ]]; then # Check if source_path ends with '/*' for content backup
    source_dir="${source_path%/*}" # Extract the directory part before '/*'
    if [ ! -d "$source_dir" ]; then # If the source directory does not exist
      echo "Warning: Source directory does not exist: $source_dir" # Output a warning
    else # Else if source directory exists
      sudo -u "$userId" tar -czf "$backup_file" -C "$source_dir" . # Compress the contents directly to backup_file in dest_path as userId
      echo "Backed up contents of $source_dir to $backup_file" # Output success message
    fi # End of inner if for source directory check
  else # Else branch for non-'/*' sources (specific files or directories)
    source_filename=$(basename "$source_base") # Get the filename from the source path (even if not exists yet)
    source_dirname=$(dirname "$source_base") # Get the directory name of the source
    ext="${source_filename##*.}" # Extract the file extension
    prefix=$(echo "$source_filename" | sed "s/-[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.${ext}$//") # Compute prefix by removing version pattern
    if [ -e "$source_base" ]; then # If the source exists
      if [ -d "$source_base" ]; then # If source is a directory
        sudo -u "$userId" tar -czf "$backup_file" -C "$(dirname "$source_base")" "$(basename "$source_base")" # Compress the directory directly to backup_file in dest_path as userId
        echo "Backed up directory $source_base to $backup_file" # Output success message
      elif [ -f "$source_base" ]; then # Else if source is a file
        sudo -u "$userId" tar -czf "$backup_file" -C "$(dirname "$source_base")" "$(basename "$source_base")" # Compress the file directly to backup_file in dest_path as userId, using -C to avoid absolute path warning
        echo "Backed up file $source_base to $backup_file" # Output success message
      else # Else if neither file nor directory
        echo "Warning: $source_base is neither a file nor a directory" # Output warning
      fi # End of file/directory check if
    else # Else if provided source does not exist
      if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If the provided filename is non-versioned
        prefix="${source_filename%.*}" # Set prefix to filename without extension
        # Look for matching versioned files in source directory
        versioned_files=("$source_dirname"/${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}")
        num_files=${#versioned_files[@]}
        if [ $num_files -eq 1 ] && [ -f "${versioned_files[0]}" ]; then # If exactly one versioned file found
          source_base="${versioned_files[0]}" # Update source_base to the found versioned file
          source_filename=$(basename "$source_base") # Update filename for consistency
          source_dirname=$(dirname "$source_base") # Update dirname
          echo "Detected versioned source file: $source_base (instead of non-existing $source_path)" # Output detection message
          sudo -u "$userId" tar -czf "$backup_file" -C "$source_dirname" "$source_filename" # Compress the detected file directly to backup_file in dest_path as userId, using -C to avoid absolute path warning
          echo "Backed up file $source_base to $backup_file" # Output success message
        else # If not exactly one versioned file
          echo "Warning: Source does not exist: $source_base, and no single versioned alternative found (found $num_files)" # Output warning
        fi # End of versioned file check
      else # If provided filename is versioned but doesn't exist
        echo "Warning: Source does not exist: $source_base" # Output warning (no alternative search for versioned inputs)
      fi # End of non-versioned check for alternative
    fi # End of source existence if
  fi # End of '/*' check if
  #{/each}
fi

# === Backup: CONFIGURATION (runs when mode is CONFIGURATION or BOTH) ===
if [[ "$deploymentMode" == "CONFIGURATION" || "$deploymentMode" == "BOTH" ]]; then
  : # no-op: keeps this block valid bash when its collection has no entries
  #{each backup in Prod[0].backup.config} # Octopus Deploy syntax to iterate over each 'backup' variable in Prod[0].backup array
  source_path="#{backup.sourcePath}" # Assign the full source path from the Octopus variable
  desg_path="#{backup.desgPath}" # Assign the desgPath (full destination) from the Octopus variable
  # Normalize dest_path to have trailing / # Ensure dest_path ends with /
  dest_path=$(echo "$desg_path" | sed 's#/*$#/#') # Use sed to add trailing / if missing
  # Remove trailing / from dest_path for checks # Comment for removing trailing / for directory existence check
  dest_base="${dest_path%/}" # Bash parameter expansion to remove trailing /
  timestamp=$(date +'%Y-%m-%d-%H%M%S') # Generate timestamp for backup file
  projectName=$(get_octopusvariable "Octopus.Project.Name") # Retrieve project name from Octopus variable
  backup_file="${dest_path}${projectName}-config-${timestamp}.tar.gz" # Construct the backup file path directly in dest_path
  # Check if destination directory exists, create if not (as root, then chown)
  if [ ! -d "$dest_base" ]; then
    mkdir -p "$dest_base" # Create the destination directory as root
    chown -R "$userId:$userId" "$dest_base" # Assign ownership to userId
    echo "Created destination directory: $dest_base" # Output creation message
  else
    chown -R "$userId:$userId" "$dest_base" # Ensure ownership if already exists
    echo "Ensured ownership of destination directory: $dest_base" # Output message
  fi
  # Date sub-folder: <desgPath>/<YYYY-MM-DD>/<archive>  (same date as the timestamp in the archive name)
  backup_date="${timestamp:0:10}" # Date part of the timestamp, e.g. 2026-10-28
  backup_dir="${dest_base}/${backup_date}" # Date folder under the configured backup destination
  if [ ! -d "$backup_dir" ]; then # First backup of the day for this destination
    mkdir -p "$backup_dir" # Create the date folder
    chown "$userId:$userId" "$backup_dir" # Assign ownership to userId
    echo "Created backup date folder for $backup_date: $backup_dir" # Output creation message
  else # A backup for this destination was already taken today
    chown "$userId:$userId" "$backup_dir" # Ensure ownership
    echo "Backup date folder for $backup_date already exists, reusing: $backup_dir" # Output message
  fi
  backup_file="${backup_dir}/$(basename "$backup_file")" # Same archive name, now inside the date folder
  # Remove trailing / from source_path for base checks # Comment for source path normalization
  source_base="${source_path%/}" # Remove trailing / from source_path
  if [[ $source_path == *'/*' ]]; then # Check if source_path ends with '/*' for content backup
    source_dir="${source_path%/*}" # Extract the directory part before '/*'
    if [ ! -d "$source_dir" ]; then # If the source directory does not exist
      echo "Warning: Source directory does not exist: $source_dir" # Output a warning
    else # Else if source directory exists
      sudo -u "$userId" tar -czf "$backup_file" -C "$source_dir" . # Compress the contents directly to backup_file in dest_path as userId
      echo "Backed up contents of $source_dir to $backup_file" # Output success message
    fi # End of inner if for source directory check
  else # Else branch for non-'/*' sources (specific files or directories)
    source_filename=$(basename "$source_base") # Get the filename from the source path (even if not exists yet)
    source_dirname=$(dirname "$source_base") # Get the directory name of the source
    ext="${source_filename##*.}" # Extract the file extension
    prefix=$(echo "$source_filename" | sed "s/-[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.${ext}$//") # Compute prefix by removing version pattern
    if [ -e "$source_base" ]; then # If the source exists
      if [ -d "$source_base" ]; then # If source is a directory
        sudo -u "$userId" tar -czf "$backup_file" -C "$(dirname "$source_base")" "$(basename "$source_base")" # Compress the directory directly to backup_file in dest_path as userId
        echo "Backed up directory $source_base to $backup_file" # Output success message
      elif [ -f "$source_base" ]; then # Else if source is a file
        sudo -u "$userId" tar -czf "$backup_file" -C "$(dirname "$source_base")" "$(basename "$source_base")" # Compress the file directly to backup_file in dest_path as userId, using -C to avoid absolute path warning
        echo "Backed up file $source_base to $backup_file" # Output success message
      else # Else if neither file nor directory
        echo "Warning: $source_base is neither a file nor a directory" # Output warning
      fi # End of file/directory check if
    else # Else if provided source does not exist
      if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If the provided filename is non-versioned
        prefix="${source_filename%.*}" # Set prefix to filename without extension
        # Look for matching versioned files in source directory
        versioned_files=("$source_dirname"/${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}")
        num_files=${#versioned_files[@]}
        if [ $num_files -eq 1 ] && [ -f "${versioned_files[0]}" ]; then # If exactly one versioned file found
          source_base="${versioned_files[0]}" # Update source_base to the found versioned file
          source_filename=$(basename "$source_base") # Update filename for consistency
          source_dirname=$(dirname "$source_base") # Update dirname
          echo "Detected versioned source file: $source_base (instead of non-existing $source_path)" # Output detection message
          sudo -u "$userId" tar -czf "$backup_file" -C "$source_dirname" "$source_filename" # Compress the detected file directly to backup_file in dest_path as userId, using -C to avoid absolute path warning
          echo "Backed up file $source_base to $backup_file" # Output success message
        else # If not exactly one versioned file
          echo "Warning: Source does not exist: $source_base, and no single versioned alternative found (found $num_files)" # Output warning
        fi # End of versioned file check
      else # If provided filename is versioned but doesn't exist
        echo "Warning: Source does not exist: $source_base" # Output warning (no alternative search for versioned inputs)
      fi # End of non-versioned check for alternative
    fi # End of source existence if
  fi # End of '/*' check if
  #{/each}
fi

folderPath=$(echo "$folderPath" | sed 's#/*$#/#') # Use sed to add trailing / if missing
 # Octopus Deploy syntax to iterate over each 'copy' variable in Prod[0].copy array
# === Copy: BINARY (runs when mode is BINARY or BOTH) ===
if [[ "$deploymentMode" == "BINARY" || "$deploymentMode" == "BOTH" ]]; then
  : # no-op: keeps this block valid bash when its collection has no entries
  #{each copy in Prod[0].copy.binary}
  source_rel_path="#{copy.sourcePath}" # Assign the relative source path from the Octopus variable
  desg_path="#{copy.desgPath}" # Assign the desgPath (full destination) from the Octopus variable
  # Construct and normalize full source_path: prepend folderPath, strip leading / from source_rel_path # Build full source_path
  source_path="${folderPath}$(echo "$source_rel_path" | sed 's#^/\+##')" # Remove leading / from source_rel_path if any
  # Normalize dest_path to have trailing / # Ensure dest_path ends with /
  dest_path=$(echo "$desg_path" | sed 's#/*$#/#') # Use sed to add trailing / if missing
  # Remove trailing / from dest_path for checks # Comment for removing trailing / for directory existence check
  dest_base="${dest_path%/}" # Bash parameter expansion to remove trailing /
  # Check if destination directory exists, create if not (as root, then chown)
  if [ ! -d "$dest_base" ]; then
    mkdir -p "$dest_base" # Create the destination directory as root
    chown -R "$userId:$userId" "$dest_base" # Assign ownership to userId
    echo "Created destination directory: $dest_base" # Output creation message
  else
    chown -R "$userId:$userId" "$dest_base" # Ensure ownership if already exists
    echo "Ensured ownership of destination directory: $dest_base" # Output message
  fi
  # Remove trailing / from source_path for base checks # Comment for source path normalization
  source_base="${source_path%/}" # Remove trailing / from source_path
  if [[ $source_path == *'/*' ]]; then # Check if source_path ends with '/*' for content copy
    source_dir="${source_path%/*}" # Extract the directory part before '/*'
    if [ ! -d "$source_dir" ]; then # If the source directory does not exist
      echo "Warning: Source directory does not exist: $source_dir" # Output a warning
    else # Else if source directory exists
      sudo -u "$userId" cp -r "$source_dir"/* "$dest_path" # Copy the contents recursively to destination as userId
      echo "Copied contents of $source_dir to $dest_path" # Output success message
    fi # End of inner if for source directory check
  else # Else branch for non-'/*' sources (specific files or directories)
    source_filename=$(basename "$source_base") # Get the filename from the source path (even if not exists yet)
    source_dirname=$(dirname "$source_base") # Get the directory name of the source
    ext="${source_filename##*.}" # Extract the file extension
    prefix=$(echo "$source_filename" | sed "s/-[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.${ext}$//") # Compute prefix by removing version pattern
    if [ -e "$source_base" ]; then # If the source exists
      if [ -d "$source_base" ]; then # If source is a directory
        sudo -u "$userId" cp -r "$source_base" "$dest_path" # Copy the directory recursively as userId
        echo "Copied directory $source_base to $dest_path" # Output success message
      elif [ -f "$source_base" ]; then # Else if source is a file
        if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If no version pattern matched (non-versioned)
          is_versioned="false" # Flag to indicate if source is versioned
          prefix="${source_filename%.*}" # For non-versioned, prefix is filename without extension
          # Remove all versioned files with matching prefix and ext
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If exists
              sudo -u "$userId" rm "$existing_file" # Remove the versioned file as userId
              echo "Removed versioned file (deploying non-versioned): $(basename "$existing_file")" # Output removal message
            fi # End of file check
          done # End of versioned removal loop
          # For non-versioned, cp will overwrite same name if exists
        else # Else if version pattern matched (versioned)
          is_versioned="true" # Flag to indicate source is versioned
          version="${source_filename#${prefix}-}" # Extract version from filename
          version="${version%.${ext}}" # Remove extension
          # Remove non-versioned file if exists
          non_versioned_file="$dest_path${prefix}.${ext}" # Construct non-versioned filename
          if [ -f "$non_versioned_file" ]; then # If non-versioned exists
            sudo -u "$userId" rm "$non_versioned_file" # Remove it as userId
            echo "Removed non-versioned file: ${prefix}.${ext}" # Output removal message
          fi # End of non-versioned check
          # Remove different versioned files
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If the existing file is a file
              existing_filename=$(basename "$existing_file") # Get existing filename
              existing_version="${existing_filename#${prefix}-}" # Extract existing version
              existing_version="${existing_version%.${ext}}" # Remove extension
              if [ "$existing_version" != "$version" ]; then # If versions differ
                sudo -u "$userId" rm "$existing_file" # Remove the existing different version as userId
                echo "Removed existing different version: $existing_filename" # Output removal message
              fi # End of version comparison if
            fi # End of file check if
          done # End of for loop
        fi # End of version pattern check if
        # Copy the source file (overwrites if same exists)
        sudo -u "$userId" cp "$source_base" "$dest_path" # Copy the source file as userId
        echo "Copied file $source_base to $dest_path" # Output success message
      else # Else if neither file nor directory
        echo "Warning: $source_base is neither a file nor a directory" # Output warning
      fi # End of file/directory check if
    else # Else if provided source does not exist
      if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If the provided filename is non-versioned
        prefix="${source_filename%.*}" # Set prefix to filename without extension
        # Look for matching versioned files in source directory
        versioned_files=("$source_dirname"/${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}")
        num_files=${#versioned_files[@]}
        if [ $num_files -eq 1 ] && [ -f "${versioned_files[0]}" ]; then # If exactly one versioned file found
          source_base="${versioned_files[0]}" # Update source_base to the found versioned file
          source_filename=$(basename "$source_base") # Update filename
          version="${source_filename#${prefix}-}" # Extract version
          version="${version%.${ext}}" # Remove extension
          is_versioned="true" # Treat as versioned
          echo "Detected versioned source file: $source_base (instead of non-existing $source_path)" # Output detection message
          # Proceed with cleanup and copy as for versioned
          # Remove non-versioned file if exists in dest
          non_versioned_file="$dest_path${prefix}.${ext}" # Construct non-versioned filename
          if [ -f "$non_versioned_file" ]; then # If non-versioned exists
            sudo -u "$userId" rm "$non_versioned_file" # Remove it as userId
            echo "Removed non-versioned file: ${prefix}.${ext}" # Output removal message
          fi # End of non-versioned check
          # Remove different versioned files in dest
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If the existing file is a file
              existing_filename=$(basename "$existing_file") # Get existing filename
              existing_version="${existing_filename#${prefix}-}" # Extract existing version
              existing_version="${existing_version%.${ext}}" # Remove extension
              if [ "$existing_version" != "$version" ]; then # If versions differ
                sudo -u "$userId" rm "$existing_file" # Remove the existing different version as userId
                echo "Removed existing different version: $existing_filename" # Output removal message
              fi # End of version comparison if
            fi # End of file check if
          done # End of for loop
          # Copy the detected source file
          sudo -u "$userId" cp "$source_base" "$dest_path" # Copy the source file as userId
          echo "Copied file $source_base to $dest_path" # Output success message
        else # If not exactly one versioned file
          echo "Warning: Source does not exist: $source_base, and no single versioned alternative found (found $num_files)" # Output warning
        fi # End of versioned file check
      else # If provided filename is versioned but doesn't exist
        echo "Warning: Source does not exist: $source_base" # Output warning (no alternative search for versioned inputs)
      fi # End of non-versioned check for alternative
    fi # End of source existence if
  fi # End of '/*' check if
  #{/each}
fi

# === Copy: CONFIGURATION (runs when mode is CONFIGURATION or BOTH) ===
if [[ "$deploymentMode" == "CONFIGURATION" || "$deploymentMode" == "BOTH" ]]; then
  : # no-op: keeps this block valid bash when its collection has no entries
  #{each copy in Prod[0].copy.config}
  source_rel_path="#{copy.sourcePath}" # Assign the relative source path from the Octopus variable
  desg_path="#{copy.desgPath}" # Assign the desgPath (full destination) from the Octopus variable
  # Construct and normalize full source_path: prepend folderPath, strip leading / from source_rel_path # Build full source_path
  source_path="${folderPath}$(echo "$source_rel_path" | sed 's#^/\+##')" # Remove leading / from source_rel_path if any
  # Normalize dest_path to have trailing / # Ensure dest_path ends with /
  dest_path=$(echo "$desg_path" | sed 's#/*$#/#') # Use sed to add trailing / if missing
  # Remove trailing / from dest_path for checks # Comment for removing trailing / for directory existence check
  dest_base="${dest_path%/}" # Bash parameter expansion to remove trailing /
  # Check if destination directory exists, create if not (as root, then chown)
  if [ ! -d "$dest_base" ]; then
    mkdir -p "$dest_base" # Create the destination directory as root
    chown -R "$userId:$userId" "$dest_base" # Assign ownership to userId
    echo "Created destination directory: $dest_base" # Output creation message
  else
    chown -R "$userId:$userId" "$dest_base" # Ensure ownership if already exists
    echo "Ensured ownership of destination directory: $dest_base" # Output message
  fi
  # Remove trailing / from source_path for base checks # Comment for source path normalization
  source_base="${source_path%/}" # Remove trailing / from source_path
  if [[ $source_path == *'/*' ]]; then # Check if source_path ends with '/*' for content copy
    source_dir="${source_path%/*}" # Extract the directory part before '/*'
    if [ ! -d "$source_dir" ]; then # If the source directory does not exist
      echo "Warning: Source directory does not exist: $source_dir" # Output a warning
    else # Else if source directory exists
      sudo -u "$userId" cp -r "$source_dir"/* "$dest_path" # Copy the contents recursively to destination as userId
      echo "Copied contents of $source_dir to $dest_path" # Output success message
    fi # End of inner if for source directory check
  else # Else branch for non-'/*' sources (specific files or directories)
    source_filename=$(basename "$source_base") # Get the filename from the source path (even if not exists yet)
    source_dirname=$(dirname "$source_base") # Get the directory name of the source
    ext="${source_filename##*.}" # Extract the file extension
    prefix=$(echo "$source_filename" | sed "s/-[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.${ext}$//") # Compute prefix by removing version pattern
    if [ -e "$source_base" ]; then # If the source exists
      if [ -d "$source_base" ]; then # If source is a directory
        sudo -u "$userId" cp -r "$source_base" "$dest_path" # Copy the directory recursively as userId
        echo "Copied directory $source_base to $dest_path" # Output success message
      elif [ -f "$source_base" ]; then # Else if source is a file
        if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If no version pattern matched (non-versioned)
          is_versioned="false" # Flag to indicate if source is versioned
          prefix="${source_filename%.*}" # For non-versioned, prefix is filename without extension
          # Remove all versioned files with matching prefix and ext
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If exists
              sudo -u "$userId" rm "$existing_file" # Remove the versioned file as userId
              echo "Removed versioned file (deploying non-versioned): $(basename "$existing_file")" # Output removal message
            fi # End of file check
          done # End of versioned removal loop
          # For non-versioned, cp will overwrite same name if exists
        else # Else if version pattern matched (versioned)
          is_versioned="true" # Flag to indicate source is versioned
          version="${source_filename#${prefix}-}" # Extract version from filename
          version="${version%.${ext}}" # Remove extension
          # Remove non-versioned file if exists
          non_versioned_file="$dest_path${prefix}.${ext}" # Construct non-versioned filename
          if [ -f "$non_versioned_file" ]; then # If non-versioned exists
            sudo -u "$userId" rm "$non_versioned_file" # Remove it as userId
            echo "Removed non-versioned file: ${prefix}.${ext}" # Output removal message
          fi # End of non-versioned check
          # Remove different versioned files
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If the existing file is a file
              existing_filename=$(basename "$existing_file") # Get existing filename
              existing_version="${existing_filename#${prefix}-}" # Extract existing version
              existing_version="${existing_version%.${ext}}" # Remove extension
              if [ "$existing_version" != "$version" ]; then # If versions differ
                sudo -u "$userId" rm "$existing_file" # Remove the existing different version as userId
                echo "Removed existing different version: $existing_filename" # Output removal message
              fi # End of version comparison if
            fi # End of file check if
          done # End of for loop
        fi # End of version pattern check if
        # Copy the source file (overwrites if same exists)
        sudo -u "$userId" cp "$source_base" "$dest_path" # Copy the source file as userId
        echo "Copied file $source_base to $dest_path" # Output success message
      else # Else if neither file nor directory
        echo "Warning: $source_base is neither a file nor a directory" # Output warning
      fi # End of file/directory check if
    else # Else if provided source does not exist
      if [ -z "$prefix" ] || [ "$prefix" = "$source_filename" ]; then # If the provided filename is non-versioned
        prefix="${source_filename%.*}" # Set prefix to filename without extension
        # Look for matching versioned files in source directory
        versioned_files=("$source_dirname"/${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}")
        num_files=${#versioned_files[@]}
        if [ $num_files -eq 1 ] && [ -f "${versioned_files[0]}" ]; then # If exactly one versioned file found
          source_base="${versioned_files[0]}" # Update source_base to the found versioned file
          source_filename=$(basename "$source_base") # Update filename
          version="${source_filename#${prefix}-}" # Extract version
          version="${version%.${ext}}" # Remove extension
          is_versioned="true" # Treat as versioned
          echo "Detected versioned source file: $source_base (instead of non-existing $source_path)" # Output detection message
          # Proceed with cleanup and copy as for versioned
          # Remove non-versioned file if exists in dest
          non_versioned_file="$dest_path${prefix}.${ext}" # Construct non-versioned filename
          if [ -f "$non_versioned_file" ]; then # If non-versioned exists
            sudo -u "$userId" rm "$non_versioned_file" # Remove it as userId
            echo "Removed non-versioned file: ${prefix}.${ext}" # Output removal message
          fi # End of non-versioned check
          # Remove different versioned files in dest
          for existing_file in "$dest_path"${prefix}-[0-9]*.[0-9]*.[0-9]*."${ext}"; do # Loop over versioned files in destination
            if [ -f "$existing_file" ]; then # If the existing file is a file
              existing_filename=$(basename "$existing_file") # Get existing filename
              existing_version="${existing_filename#${prefix}-}" # Extract existing version
              existing_version="${existing_version%.${ext}}" # Remove extension
              if [ "$existing_version" != "$version" ]; then # If versions differ
                sudo -u "$userId" rm "$existing_file" # Remove the existing different version as userId
                echo "Removed existing different version: $existing_filename" # Output removal message
              fi # End of version comparison if
            fi # End of file check if
          done # End of for loop
          # Copy the detected source file
          sudo -u "$userId" cp "$source_base" "$dest_path" # Copy the source file as userId
          echo "Copied file $source_base to $dest_path" # Output success message
        else # If not exactly one versioned file
          echo "Warning: Source does not exist: $source_base, and no single versioned alternative found (found $num_files)" # Output warning
        fi # End of versioned file check
      else # If provided filename is versioned but doesn't exist
        echo "Warning: Source does not exist: $source_base" # Output warning (no alternative search for versioned inputs)
      fi # End of non-versioned check for alternative
    fi # End of source existence if
  fi # End of '/*' check if
  #{/each}
fi


log "Backup and copy completed (mode=$deploymentMode). Stop/Start are handled by the runbooks."

