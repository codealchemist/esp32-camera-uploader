#!/bin/sh
# drive_upload.sh: runs on the camera (yi-hack-v5) and uploads its motion clips,
# plus one photo when motion starts, straight to Google Drive through the YiCam
# Apps Script. No bridge involved.
#
# Files on the SD card:
#   yi-hack-v5/script/drive_upload.sh   this script (started by yi-hack-v5/startup.sh)
#   yi-hack-v5/etc/drive_upload.conf    SCRIPT_URL, TOKEN, CAM_NAME, MOTION_HEX (secrets)
#   yi-hack-v5/etc/drive_upload.last    last clip uploaded, e.g. 2026Y12M01D17H/16M00S
#   yi-hack-v5/etc/ssl/cacert.pem       CA bundle (the camera's own lacks Google's roots)
# Log: /tmp/drive_upload.log (RAM, last 200 lines)
#
# The card is the queue: clips are uploaded oldest first, and the "last" mark only
# moves after Drive confirms a clip, so after a restart or an outage the script
# continues where it stopped. yi-hack-v5 names hour folders in local time.

P=/tmp/sd/yi-hack-v5
REC=/tmp/sd/record
CONF=$P/etc/drive_upload.conf
LAST=$P/etc/drive_upload.last
LOG=/tmp/drive_upload.log
PASS_EVERY=20        # seconds between looks at the record folder
MAX_TRIES=5          # a clip that fails this many passes in a row is skipped
SNAP_GAP=60          # at most one motion photo per this many seconds

[ -f "$CONF" ] || exit 1
. "$CONF"
[ -n "$SCRIPT_URL" ] && [ -n "$TOKEN" ] && [ -n "$CAM_NAME" ] || exit 1

export LD_LIBRARY_PATH=$P/lib:/home/lib
CURL="$P/bin/curl --cacert $P/etc/ssl/cacert.pem -sS --connect-timeout 20 --retry 3 --retry-all-errors --retry-delay 5"
JQ=$P/bin/jq

log() {
  echo "$(date '+%m-%d %H:%M:%S') [$1] $2" >> $LOG
  if [ "$(tail -n 400 $LOG | sed -n '400p')" ]; then
    tail -n 200 $LOG > $LOG.t && mv $LOG.t $LOG
  fi
}

# --- Apps Script and Drive -------------------------------------------------
AT=""; AT_EXP=0
token() {  # a Drive access token, reused for 45 minutes
  now=$(date +%s)
  [ -n "$AT" ] && [ "$now" -lt "$AT_EXP" ] && return 0
  r=$($CURL -m 60 -L -d "" "$SCRIPT_URL?token=$TOKEN&action=token")
  AT=$(echo "$r" | $JQ -r '.access_token // empty' 2>/dev/null)
  if [ -z "$AT" ]; then
    log "$1" "no Drive token: $(echo "$r" | tr -d '\n' | cut -c1-100)"
    return 1
  fi
  AT_EXP=$((now + 2700))
}

F_DAY=""; F_ID=""
folder() {  # $1 = yyyy-MM-dd; sets F_ID
  [ "$1" = "$F_DAY" ] && [ -n "$F_ID" ] && return 0
  r=$($CURL -m 60 -L -d "" "$SCRIPT_URL?token=$TOKEN&action=folder&day=$1")
  id=$(echo "$r" | $JQ -r '.id // empty' 2>/dev/null)
  [ -n "$id" ] || return 1
  F_DAY=$1; F_ID=$id
}

FILE_ID=""
upload() {  # $1 file, $2 Drive name, $3 type; uploads into F_ID, sets FILE_ID
  FILE_ID=""
  size=$(ls -l "$1" 2>/dev/null | tr -s ' ' | cut -d' ' -f5)
  [ -n "$size" ] && [ "$size" -gt 0 ] || return 2
  loc=$($CURL -m 60 -D - -o /dev/null -H "Authorization: Bearer $AT" \
    -H 'Content-Type: application/json; charset=UTF-8' \
    -H "X-Upload-Content-Type: $3" -H "X-Upload-Content-Length: $size" \
    -d "{\"name\":\"$2\",\"parents\":[\"$F_ID\"]}" \
    "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id" |
    tr -d '\r' | sed -n 's/^[Ll]ocation: //p')
  if [ -z "$loc" ]; then
    AT=""  # maybe an expired token: get a new one next time
    return 1
  fi
  r=$($CURL -m 900 -X PUT -H "Content-Type: $3" -T "$1" "$loc")
  FILE_ID=$(echo "$r" | $JQ -r '.id // empty' 2>/dev/null)
  [ -n "$FILE_ID" ]
}

report() {  # $1 id, $2 name, $3 photo|video: timeline, latest photo, email alerts
  $CURL -m 60 -L -o /dev/null -H 'Content-Type: application/json' \
    -d "[{\"id\":\"$1\",\"name\":\"$2\",\"folder\":\"$F_ID\",\"kind\":\"$3\"}]" \
    "$SCRIPT_URL?token=$TOKEN&action=saved" || log "$3" "report to the Apps Script failed: $2"
}

# --- Clips -----------------------------------------------------------------
# Clip keys: 2026Y12M01D17H/16M00S (hour folder / minute-second), oldest first.
clips_after() {
  ( cd $REC 2>/dev/null && find . -mindepth 2 -maxdepth 2 -name '[0-9][0-9]M[0-9][0-9]S.mp4' ) |
    sed 's|^\./||; s|\.mp4$||' | sort | awk -v c="$1" '$0 > c'
}

FAIL_KEY=""; FAIL_N=0; FAILED=""
clip_pass() {
  FAILED=""
  clips_after "$(cat $LAST 2>/dev/null)" > /tmp/drive_upload.todo
  # Read from a file, not a pipe: the loop then runs in this shell, so the
  # cached token and folder survive between passes.
  while read -r k; do
    token clip || break
    day="${k:0:4}-${k:5:2}-${k:8:2}"
    name="${k:0:4}${k:5:2}${k:8:2}-${k:11:2}${k:15:2}${k:18:2}-$CAM_NAME.mp4"
    if ! folder "$day"; then
      log clip "no Drive folder for $day"
      break
    fi
    t0=$(date +%s)
    upload "$REC/$k.mp4" "$name" video/mp4
    rc=$?
    if [ $rc -eq 0 ]; then
      report "$FILE_ID" "$name" video
      log clip "uploaded $name in $(( $(date +%s) - t0 ))s"
    elif [ $rc -eq 2 ]; then
      log clip "skipped $k: gone or empty"
    else
      FAILED=$k
      break
    fi
    echo "$k" > $LAST.t && mv $LAST.t $LAST && sync
  done < /tmp/drive_upload.todo
  rm -f /tmp/drive_upload.todo
}

after_pass() {  # count failures of the same clip; skip it after MAX_TRIES
  [ -n "$FAILED" ] || { FAIL_KEY=""; FAIL_N=0; return; }
  k=$FAILED
  if [ "$k" = "$FAIL_KEY" ]; then FAIL_N=$((FAIL_N + 1)); else FAIL_KEY=$k; FAIL_N=1; fi
  log clip "upload of $k failed (try $FAIL_N of $MAX_TRIES)"
  if [ $FAIL_N -ge $MAX_TRIES ]; then
    log clip "giving up on $k"
    echo "$k" > $LAST.t && mv $LAST.t $LAST && sync
    FAIL_KEY=""; FAIL_N=0
  fi
}

# --- Motion photo ----------------------------------------------------------
# yi-hack-v5 copies the camera's internal messages to spare queues; queue 2 is
# unused by yi-hack itself. MOTION_HEX is the start of the "motion start" message.
motion_watch() {
  [ -n "$MOTION_HEX" ] || return
  last_snap=0
  # ipc_read prints the messages on stderr.
  $P/bin/ipc_read -n 2 -d 2>&1 | while read -r line; do
    case "$line" in
      "$MOTION_HEX"*) ;;
      *) continue ;;
    esac
    now=$(date +%s)
    [ $((now - last_snap)) -ge $SNAP_GAP ] || continue
    last_snap=$now
    # Grab the photo right away; upload it in the background so the next
    # motion message is read on time even while the camera's uplink is busy.
    stamp=$(date +%Y%m%d-%H%M%S)
    jpg=/tmp/drive_upload-$stamp.jpg
    $P/bin/imggrabber -m "$(cat /home/app/.camver)" -r high -w > $jpg 2>/dev/null
    photo_upload "$jpg" "$stamp-01-$CAM_NAME.jpg" "$(date +%Y-%m-%d)" &
  done
}

photo_upload() {  # $1 file, $2 Drive name, $3 day
  if token photo && folder "$3" && upload "$1" "$2" image/jpeg; then
    report "$FILE_ID" "$2" photo
    log photo "uploaded $2"
  else
    log photo "upload of $2 failed"
  fi
  rm -f "$1"
}

# --- Main --------------------------------------------------------------------
mkdir /tmp/drive_upload.lock 2>/dev/null || exit 0  # already running
log main "started (camera $CAM_NAME)"

# First run: start from the newest clip already on the card, not its whole history.
if [ ! -s $LAST ]; then
  clips_after "" | tail -n 1 > $LAST
  log main "first run: starting after $(cat $LAST)"
fi

( while true; do motion_watch; sleep 10; done ) &

while true; do
  clip_pass
  after_pass
  sleep $PASS_EVERY
done
