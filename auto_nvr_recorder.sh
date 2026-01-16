#!/bin/bash
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin


BASE_DIR="$HOME/data"
SEGMENT_TIME=300
PID_DIR="$BASE_DIR/pids"
LOG_DIR="$BASE_DIR/logs"
MAP_FILE="$BASE_DIR/nvr_map.txt"
DROPBOX_REMOTE="dropbox:CCTV"

mkdir -p "$BASE_DIR"
mkdir -p "$PID_DIR"
mkdir -p "$LOG_DIR"

touch "$MAP_FILE"
touch "$LOG_DIR/system.log"


# ---------------- LOGGING SYSTEM ----------------
SYSTEM_LOG="$LOG_DIR/system.log"


log() {
    local level="$1"
    local module="$2"
    local message="$3"
    local timestamp
    timestamp=$(/bin/date +"%Y-%m-%d %H:%M:%S,%3N")
    echo "$timestamp | $level | $module | $message" >> "$SYSTEM_LOG"
}

log "INFO" "SYSTEM" "NVR Recorder Script Started"

urlencode() {
  local raw="$1"
  local encoded=""
  local i ch
  for (( i=0; i<${#raw}; i++ )); do
    ch="${raw:i:1}"
    case "$ch" in
      [a-zA-Z0-9.~_-]) encoded+="$ch" ;;
      *) printf -v hex '%%%02X' "'$ch"
         encoded+="$hex" ;;
    esac
  done
  echo "$encoded"
}


check_rtsp() {
  /usr/bin/ffprobe -rtsp_transport tcp -v error \
    -select_streams v:0 \
    -show_entries stream=codec_name \
    -of default=noprint_wrappers=1:nokey=1 "$1" >/dev/null 2>&1
}


get_nvr_folder() {
  local ip="$1"
  local folder

  folder=$(/usr/bin/grep "^$ip|" "$MAP_FILE" | /usr/bin/head -n 1 | /usr/bin/cut -d'|' -f2)

  if [ -n "$folder" ]; then
    echo "$folder"
  else
    local last_num
    last_num=$(/usr/bin/grep -o 'NVR_[0-9]\+' "$MAP_FILE" | /usr/bin/cut -d_ -f2 | /usr/bin/sort -n | /usr/bin/tail -1)
    last_num=${last_num:-0}

    local new_nvr="NVR_$((last_num+1))"
    echo "$ip|$new_nvr" >> "$MAP_FILE"
    /bin/mkdir -p "$BASE_DIR/$new_nvr"
    log "INFO" "SYSTEM" "New NVR folder created: $new_nvr for IP $ip"
    echo "$new_nvr"
  fi
}




upload_to_dropbox() {
  local cam_dir="$1"
  local nvr="$2"
  local cam="$3"
   log "INFO" "DROPBOX" "Dropbox uploader started for $nvr / $cam"

  while true; do

    # Finalize .part → .mp4
    for part in "$cam_dir"/*.mp4.part; do
      [ -e "$part" ] || continue
      if ! /usr/bin/lsof "$part" >/dev/null 2>&1; then
        final="${part%.part}"
        [ -f "$final" ] && continue
        /bin/mv "$part" "$final"
        log "INFO" "DROPBOX" "Finalized file: $final"

      fi
    done

    # Upload .mp4
    for file in "$cam_dir"/*.mp4; do
      [ -e "$file" ] || continue
      log "INFO" "DROPBOX" "Uploading file to Dropbox: $file"


     UPLOAD_OUTPUT=$(/usr/bin/rclone move "$file" "$DROPBOX_REMOTE/$nvr/$cam" \
     --transfers 2 \
     --checkers 2 \
     --retries 3 \
     --low-level-retries 10 \
     --log-level ERROR 2>&1)

     STATUS=$?

       if [ $STATUS -eq 0 ]; then
             log "INFO" "DROPBOX" "Upload SUCCESS: $file"
             /bin/rm -f "$file"
              log "INFO" "DROPBOX" "Local file deleted: $file"
       else
           log "ERROR" "DROPBOX" "Upload FAILED: $file"
           log "ERROR" "DROPBOX" "Reason: $UPLOAD_OUTPUT"
      fi

    done

    /bin/sleep 60
  done
}

# === FEEDS ==
FEEDS=(
  "192.168.1.240|cam1|admin|admin@123|554|/cam/realmonitor?channel=01&subtype=00"
  "192.168.1.2|cam1|admin|123456@t|554|/cam/realmonitor?channel=01&subtype=00"
)

# ==== MAIN LOOP =======
for FEED in "${FEEDS[@]}"; do
  IFS="|" read -r NVR_IP CAM_NAME USER PASS PORT RTSP_PATH <<< "$FEED"

  # sanitize inputs
  NVR_IP=$(echo "$NVR_IP" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  CAM_NAME=$(echo "$CAM_NAME" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | /usr/bin/tr '[:upper:]' '[:lower:]')
  USER=$(echo "$USER" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  PASS=$(echo "$PASS" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  PORT=$(echo "$PORT" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
  RTSP_PATH=$(echo "$RTSP_PATH" | /usr/bin/sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

  ENC_PASS=$(urlencode "$PASS")
  RTSP_URL="rtsp://$USER:$ENC_PASS@$NVR_IP:$PORT$RTSP_PATH"


  NVR_FOLDER=$(get_nvr_folder "$NVR_IP")
  CAM_DIR="$BASE_DIR/$NVR_FOLDER/$CAM_NAME"

if [ ! -d "$CAM_DIR" ]; then
    mkdir -p "$CAM_DIR"
    log "INFO" "SYSTEM" "Camera directory created: $CAM_DIR"
else
    log "INFO" "SYSTEM" "Camera directory already exists: $CAM_DIR"
fi


  PID_FILE="$PID_DIR/${NVR_FOLDER}_${CAM_NAME}.pid"
  UPLOAD_PID_FILE="$PID_DIR/${NVR_FOLDER}_${CAM_NAME}_upload.pid"
 #-- LOG_FILE="$LOG_DIR/${NVR_FOLDER}_${CAM_NAME}.log"
 CAM_LOG="$LOG_DIR/${NVR_FOLDER}_${CAM_NAME}.log"


  # --- FFmpeg PID Guard --
  if [ -f "$PID_FILE" ]; then
    OLD_PID=$(/bin/cat "$PID_FILE")
    if ps -p "$OLD_PID" >/dev/null 2>&1; then
      log "INFO" "FFMPEG" "FFmpeg already running for $NVR_FOLDER / $CAM_NAME"

      continue
    else
      /bin/rm -f "$PID_FILE"
    fi
  fi
   log "INFO" "FFMPEG" "Starting recording for $NVR_FOLDER / $CAM_NAME"




(
  while true; do
   

    /usr/bin/ffmpeg \
      -fflags +genpts \
      -use_wallclock_as_timestamps 1 \
      -rtsp_transport tcp \
      -i "$RTSP_URL" \
      -map 0:v:0 -map 0:a? \
      -c:v libx264 -preset ultrafast -tune zerolatency \
      -c:a aac -b:a 64k \
      -f segment \
      -segment_format mp4 \
      -segment_time 300 \
      -reset_timestamps 1 \
      -strftime 1 \
      "$CAM_DIR/%Y-%m-%d_%H-%M-%S.mp4.part" >> "$CAM_LOG" 2>&1


    log "ERROR" "FFMPEG" "FFmpeg crashed for $NVR_FOLDER / $CAM_NAME, restarting in 5 seconds"
   /bin/sleep 5


  done
) &

echo $! > "$PID_FILE"

# ----- Dropbox uploader PID Guard -
if [ -f "$UPLOAD_PID_FILE" ]; then
  UP_PID=$(/bin/cat "$UPLOAD_PID_FILE")
  if ps -p "$UP_PID" >/dev/null 2>&1; then
    log "INFO" "DROPBOX" "Dropbox uploader already running for $NVR_FOLDER / $CAM_NAME"

  else
    /bin/rm -f "$UPLOAD_PID_FILE"
    upload_to_dropbox "$CAM_DIR" "$NVR_FOLDER" "$CAM_NAME" &
    echo $! > "$UPLOAD_PID_FILE"
  fi
else
  upload_to_dropbox "$CAM_DIR" "$NVR_FOLDER" "$CAM_NAME" &
  echo $! > "$UPLOAD_PID_FILE"
fi

done

log "INFO" "SYSTEM" "All feeds started successfully."


