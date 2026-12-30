#!/bin/sh
# drive_upload.sh: runs on the camera and uploads its motion clips, plus one
# photo when motion starts, straight to Google Drive through the YiCam Apps
# Script. No bridge involved. Works on yi-hack-v5, yi-hack-Allwinner and
# yi-hack-Allwinner-v2.
#
# Files on the SD card, in $P = /tmp/sd/yi-hack-v5 (v5) or /tmp/sd/yi-hack (Allwinner):
#   startup.sh                 starts this script at boot (yi-hack runs it)
#   script/drive_upload.sh     this script
#   etc/drive_upload.conf      SCRIPT_URL, TOKEN, CAM_NAME, LOCAL_TZ, MOTION_HEX (secrets)
#   etc/drive_upload.last      last clip uploaded, e.g. 2026Y12M01D17H/16M00S
#   etc/ssl/cacert.pem         CA bundle (the cameras' own lack Google's roots)
#   bin/curl                   both Allwinner hacks: static curl (they have none)
# Log: /tmp/drive_upload.log (RAM, last 200 lines)
#
# The card is the queue: clips are uploaded oldest first, and the "last" mark only
# moves after Drive confirms a clip, so after a restart or an outage the script
# continues where it stopped.
#
# The hacks differ:
#   yi-hack-v5:        hour folders in local time, clips MMmSSs.mp4
#   yi-hack-Allwinner: hour folders in UTC, clips MMmSSsLL.mp4 (LL = length)
#   yi-hack-Allwinner-v2: clips as Allwinner, but the hack itself runs from the
#                      card (/tmp/sd/yi-hack) instead of /home/yi-hack

REC=/tmp/sd/record
IPC_QUEUE=2  # spare copy of the camera's internal messages, see motion_watch
IPC_READERS=1  # see motion_msgs
LOG=/tmp/drive_upload.log
PASS_EVERY=20        # seconds between looks at the record folder
MAX_TRIES=5          # a clip that fails this many passes in a row is skipped
# Motion photos: at most SNAP_MAX per minute of video. The first comes at motion
# start, then one every SNAP_EVERY seconds while the camera keeps recording.
SNAP_MAX=4
SNAP_EVERY=15
SNAP_RES=high        # conf may set low: camera 2 needs ~15 s for high, ~1 s for low
# RING_SECS > 0 (conf, camera 1): keep a small photo every second for that many
# seconds, so the first photo can come from just before the motion was reported.
# The cameras report motion a few seconds late; a quick pass is often over by then.
RING_SECS=0
RING=/tmp/drive_upload-ring
# Photos wait here (card: survives a restart) and one worker uploads them one at
# a time. Parallel uploads overload camera 2 (load 13, TLS requests time out).
PHOTO_QUEUE=/tmp/sd/drive_upload_photos
WATCHED=/tmp/live_gateway/watched  # see streaming
GW_PID=/tmp/live_gateway/pid

if [ -d /tmp/sd/yi-hack-v5 ]; then
  P=/tmp/sd/yi-hack-v5
  HACK=$P
  export LD_LIBRARY_PATH=$P/lib:/home/lib
  MODEL=$(cat /home/app/.camver)
  CLIP_GLOB='[0-9][0-9]M[0-9][0-9]S.mp4'
  CLIP_UTC=0
else
  P=/tmp/sd/yi-hack
  if [ -f /home/yi-hack/model_suffix ]; then
    HACK=/home/yi-hack
    export LD_LIBRARY_PATH=$HACK/lib
  else  # Allwinner-v2
    HACK=$P
    IPC_QUEUE=5  # 2 is read by its ONVIF service (ipc2file)
    IPC_READERS=4
    . $HACK/script/env.sh  # its PATH and LD_LIBRARY_PATH (TZ is set again below)
  fi
  MODEL=$(cat $HACK/model_suffix)
  CLIP_GLOB='[0-9][0-9]M[0-9][0-9]S[0-9][0-9].mp4'
  CLIP_UTC=1
fi
CONF=$P/etc/drive_upload.conf
LAST=$P/etc/drive_upload.last

[ -f "$CONF" ] || exit 1
. "$CONF"
[ -n "$SCRIPT_URL" ] && [ -n "$TOKEN" ] && [ -n "$CAM_NAME" ] || exit 1
# Drive names and day folders use local time; yi-hack-Allwinner runs its startup
# script with TZ unset, so set it here (POSIX form, e.g. <-03>3).
export TZ="${LOCAL_TZ:-UTC0}"

CURL="$P/bin/curl --cacert $P/etc/ssl/cacert.pem -sS --connect-timeout 20 --retry 3 --retry-all-errors --retry-delay 5"
JQ=$HACK/bin/jq

log() {
  echo "$(date '+%m-%d %H:%M:%S') [$1] $2" >> $LOG
  if [ "$(tail -n 400 $LOG | sed -n '400p')" ]; then
    tail -n 200 $LOG > $LOG.t && mv $LOG.t $LOG
  fi
}

# Someone is watching live video from the camera itself (live_gateway.sh): photos
# and uploads wait, so the stream gets the CPU. Clips already on the card go up
# afterwards. The mark only counts while its writer runs. Its age is just a last
# resort: a short camera freeze also stops the writer from refreshing it, and
# restarting the recorder and photos right then makes the freeze much worse.
streaming() {
  [ -f $WATCHED ] && read -r gw_pid 2>/dev/null < $GW_PID && kill -0 "$gw_pid" 2>/dev/null &&
    [ $(( $(date +%s) - $(date -r $WATCHED +%s) )) -le 180 ]
}

# live_gateway.sh turns the recorder off while someone watches. It turns it back on
# itself; this is for when it died before it could.
REC_OFF=/tmp/live_gateway.norec
rec_on() {
  [ -d $REC_OFF ] && ! streaming && rmdir $REC_OFF 2>/dev/null || return 0
  ( unset TZ; $P/script/service.sh mp4record start ) > /dev/null 2>&1 < /dev/null
  log main "recorder was left off: turned it back on"
}

# --- Apps Script and Drive -------------------------------------------------
AT=""; AT_EXP=0
TOKEN_FILE=/tmp/drive_upload.token  # shared by the clip loop and photo uploads
token() {  # a Drive access token, reused for 45 minutes
  now=$(date +%s)
  [ -n "$AT" ] && [ "$now" -lt "$AT_EXP" ] && return 0
  if [ -s $TOKEN_FILE ]; then
    read -r AT_EXP AT < $TOKEN_FILE
    [ -n "$AT" ] && [ "$now" -lt "$AT_EXP" ] && return 0
  fi
  r=$($CURL -m 60 -L -d "" "$SCRIPT_URL?token=$TOKEN&action=token")
  AT=$(echo "$r" | $JQ -r '.access_token // empty' 2>/dev/null)
  if [ -z "$AT" ]; then
    log "$1" "no Drive token: $(echo "$r" | tr -d '\n' | cut -c1-100)"
    return 1
  fi
  AT_EXP=$((now + 2700))
  echo "$AT_EXP $AT" > $TOKEN_FILE.t && mv $TOKEN_FILE.t $TOKEN_FILE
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
    AT=""; rm -f $TOKEN_FILE  # maybe an expired token: get a new one next time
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

# --- Local address ---------------------------------------------------------
# Tells the Apps Script this camera's address on its own network, so the control
# page can link to the camera's settings. Sent when it changes (a new network) and
# every NET_EVERY seconds. The link only opens from the camera's network.
NET_EVERY=1800
NET_IP=""; NET_NEXT=0
report_address() {
  ip=$(ifconfig 2>/dev/null | sed -n 's/.*inet addr:\([0-9.]*\).*/\1/p' | grep -v '^127\.' | sed -n 1p)
  [ -n "$ip" ] || return 0
  now=$(date +%s)
  [ "$ip" != "$NET_IP" ] || [ "$now" -ge $NET_NEXT ] || return 0
  port=$(sed -n 's/^HTTPD_PORT=\([0-9]*\).*/\1/p' $HACK/etc/system.conf 2>/dev/null)
  wifi=0; ls $HACK/www/pages/wifi.html* > /dev/null 2>&1 && wifi=1  # .html.gz on the camera
  r=$($CURL -m 60 -L -d "" "$SCRIPT_URL?token=$TOKEN&action=address&cam=$CAM_NAME&ip=$ip&port=${port:-80}&wifi=$wifi")
  if [ "$(echo "$r" | $JQ -r .ok 2>/dev/null)" = true ]; then
    [ "$ip" = "$NET_IP" ] || log main "address reported: $ip"
    NET_NEXT=$((now + NET_EVERY))
  else  # no internet yet, or an Apps Script without this action
    [ "$ip" = "$NET_IP" ] || log main "address not reported: $(echo "$r" | tr -d '\n' | cut -c1-80)"
    NET_NEXT=$((now + 60))
  fi
  NET_IP=$ip
}

# --- Clips -----------------------------------------------------------------
# Clip keys: 2026Y12M01D17H/16M00S (hour folder / minute-second), oldest first.
clips_after() {
  ( cd $REC 2>/dev/null && find . -mindepth 2 -maxdepth 2 -name "$CLIP_GLOB" ) |
    sed 's|^\./||; s|\.mp4$||' | sort | awk -v c="$1" '$0 > c'
}

# Sets day (yyyy-MM-dd) and name (yyyyMMdd-HHmmss-CAM.mp4) in local time.
clip_names() {
  k=$1
  if [ $CLIP_UTC = 1 ]; then
    t=$(date -u -d "${k:0:4}-${k:5:2}-${k:8:2} ${k:11:2}:${k:15:2}:${k:18:2}" +%s)
    day=$(date -d "@$t" +%Y-%m-%d)
    name="$(date -d "@$t" +%Y%m%d-%H%M%S)-$CAM_NAME.mp4"
  else
    day="${k:0:4}-${k:5:2}-${k:8:2}"
    name="${k:0:4}${k:5:2}${k:8:2}-${k:11:2}${k:15:2}${k:18:2}-$CAM_NAME.mp4"
  fi
}

FAIL_KEY=""; FAIL_N=0; FAILED=""
clip_pass() {
  FAILED=""
  clips_after "$(cat $LAST 2>/dev/null)" > /tmp/drive_upload.todo
  # Read from a file, not a pipe: the loop then runs in this shell, so the
  # cached token and folder survive between passes.
  while read -r k; do
    streaming && break
    token clip || break
    clip_names "$k"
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
# yi-hack copies the camera's internal messages to spare queues. Each message goes
# to one reader per queue, so IPC_QUEUE must be one yi-hack doesn't read itself.
# MOTION_HEX is the start of the "motion start" message.
# Prints the internal messages, one per line. Allwinner-v2's ipc_read rests half a
# second after each message, but that camera sends just over two a second: with
# one reader its queue stays full and motion messages get lost. So several share
# the queue there, without -d: the raw dumps of parallel readers would mix, while
# the message names (IPC_MOTION_START) come out as whole lines.
motion_msgs() {
  if [ "$IPC_READERS" -gt 1 ]; then
    n=0
    while [ $n -lt $IPC_READERS ]; do
      $HACK/bin/ipc_read -n $IPC_QUEUE 2>/dev/null &
      n=$((n + 1))
    done
    wait
  else
    $HACK/bin/ipc_read -n $IPC_QUEUE -d 2>&1  # it prints the messages on stderr
  fi
}

motion_watch() {
  [ -n "$MOTION_HEX" ] || return
  burst=0
  motion_msgs | while read -r line; do
    case "$line" in
      "$MOTION_HEX"*|IPC_MOTION_START*|IPC_AI_*) ;;
      *) continue ;;
    esac
    streaming && continue
    now=$(date +%s)
    [ $((now - burst)) -ge 60 ] || continue  # this minute's photos are already handled
    burst=$now
    # 1: from the ring (just before the report) or grabbed now. Uploads run in
    # the background so a slow uplink never delays the next photo.
    if [ "$RING_SECS" -gt 0 ] && pick_ring_frame; then
      t=$PICKED_T; jpg=$PICKED
    else
      t=$(date +%s); jpg=/tmp/drive_upload-$t.jpg
      grab "$jpg"
    fi
    photo_queue "$jpg" "$(date -d "@$t" +%Y%m%d-%H%M%S)-01-$CAM_NAME.jpg"
    # 2..SNAP_MAX: every SNAP_EVERY seconds while the camera is still recording.
    i=2
    while [ $i -le $SNAP_MAX ]; do
      sleep $SNAP_EVERY
      recording && ! streaming || break
      t=$(date +%s); jpg=/tmp/drive_upload-$t.jpg
      grab "$jpg"
      photo_queue "$jpg" "$(date -d "@$t" +%Y%m%d-%H%M%S)-0$i-$CAM_NAME.jpg"
      i=$((i + 1))
    done
  done
}

# No watermark: it slows the grab a lot (camera 2: ~20 s), and the camera's own
# time overlay (TIME_OSD) is in the frame anyway.
grab() { $HACK/bin/imggrabber -m "$MODEL" -r "$SNAP_RES" > "$1" 2>/dev/null; }

recording() {  # the recorder wrote to its current clip in the last 5 s
  f=$REC/tmp.mp4.tmp
  [ -f $f ] && [ $(( $(date +%s) - $(date -r $f +%s) )) -le 5 ]
}

ring_loop() {  # one small photo a second, the last RING_SECS kept (RAM)
  mkdir -p $RING
  while true; do
    if streaming; then
      rm -f $RING/*.jpg  # old frames must not pass for "just before the motion"
      sleep 5
      continue
    fi
    t=$(date +%s)
    $HACK/bin/imggrabber -m "$MODEL" -r low > $RING/$t.tmp 2>/dev/null && mv $RING/$t.tmp $RING/$t.jpg
    ls $RING | grep '\.jpg$' | sort > $RING.list
    n=$(grep -c . $RING.list)
    [ "$n" -gt "$RING_SECS" ] && sed -n "1,$((n - RING_SECS))p" $RING.list | while read -r f; do rm -f "$RING/$f"; done
    sleep 1
  done
}

# Picks the ring photo most unlike the rest (JPEG size far from the median: a
# person in an otherwise still scene changes it). Sets PICKED and PICKED_T.
pick_ring_frame() {
  best=$(cd $RING 2>/dev/null && ls -l *.jpg 2>/dev/null | awk '{print $5, $NF}' | sort -n |
    awk '{s[NR]=$1; n[NR]=$2} END {if (NR < 3) exit; m=s[int((NR+1)/2)]; bd=-1;
         for (i=1; i<=NR; i++) {d=s[i]-m; if (d<0) d=-d; if (d>bd) {bd=d; b=n[i]}} print b}')
  [ -n "$best" ] || return 1
  PICKED_T=${best%.jpg}
  PICKED=/tmp/drive_upload-$PICKED_T.jpg
  cp "$RING/$best" "$PICKED" 2>/dev/null
}

photo_queue() {  # $1 file, $2 Drive name: hand it to photo_worker
  [ -s "$1" ] || { rm -f "$1"; log photo "grab failed (empty photo)"; return; }
  mkdir -p $PHOTO_QUEUE
  # Copy under a hidden name, then rename: the worker never sees half a file.
  mv "$1" "$PHOTO_QUEUE/.$2" && mv "$PHOTO_QUEUE/.$2" "$PHOTO_QUEUE/$2"
}

photo_worker() {  # uploads queued photos, oldest first, one at a time
  while true; do
    wait_s=3
    for f in $PHOTO_QUEUE/*.jpg; do
      [ -f "$f" ] && ! streaming || break
      n=${f##*/}
      [ -s "$f" ] || { rm -f "$f"; log photo "dropped empty $n"; continue; }
      if token photo && folder "${n:0:4}-${n:4:2}-${n:6:2}" && upload "$f" "$n" image/jpeg; then
        report "$FILE_ID" "$n" photo
        log photo "uploaded $n"
        rm -f "$f"
      else
        log photo "upload of $n failed; will retry"
        wait_s=30
        break
      fi
    done
    sleep $wait_s
  done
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
[ "$RING_SECS" -gt 0 ] && ring_loop &
photo_worker &

while true; do
  rec_on
  # Not while someone watches: even listing the clips reads the whole record folder,
  # and go2rtc needs the card too (its code is read from there).
  if ! streaming; then
    report_address  # first: a long upload would delay it on a new network
    clip_pass
    after_pass
  fi
  sleep $PASS_EVERY
done
