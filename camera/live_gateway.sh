#!/bin/sh
# live_gateway.sh: live video straight from the camera to the control page, for a
# camera that has no Pi gateway on its network. Only for yi-hack-Allwinner-v2,
# which comes with go2rtc. Needs LIVE=yes in etc/drive_upload.conf, and
# RTSP_AUDIO=ulaw in etc/system.conf for sound (browsers take G.711 as it is; the
# camera's AAC would need a converter it has no memory for).
#
# It does what the Pi's relay does (pi/yicam-live-relay.py): checks in with the
# Apps Script (action=rtc_poll), hands a viewer's WebRTC offer to go2rtc and posts
# the answer back (action=rtc_answer). The video then goes directly to the viewer,
# encrypted. go2rtc only runs while a control page is open or someone watches.
#
# It needs an unpacked copy of the hack's go2rtc, made on a computer:
#   upx -d -o go2rtc_live go2rtc     (then put it in yi-hack/bin on the card)
# The original is packed with UPX: it unpacks to 21 MB of memory that the camera
# doesn't have, which froze and restarted it. Unpacked, it takes about 6 MB,
# because its code is read from the card as needed.
#
# In drive_upload.conf:
#   LIVE=yes         turns this on
#   LIVE_AUDIO=no    video only (default yes)
#   LIVE_ID=cam3     camera id on the page (default: CAM_NAME without "yi")
# Log: /tmp/live_gateway.log (RAM)

P=/tmp/sd/yi-hack
GO2RTC=$P/bin/go2rtc_live
[ -f $P/script/env.sh ] && [ -x $GO2RTC ] || exit 1
. $P/script/env.sh
CONF=$P/etc/drive_upload.conf
[ -f $CONF ] && . $CONF
[ "$LIVE" = yes ] && [ -n "$SCRIPT_URL" ] && [ -n "$TOKEN" ] || exit 0
export TZ="${LOCAL_TZ:-UTC0}"
ID=${LIVE_ID:-${CAM_NAME#yi}}
VERSION=cam-1.4
POLL_IDLE=12     # seconds between check-ins; the page calls a gateway offline after 60
POLL_HOT=2       # ...while a control page is open
LINGER=20        # keep recording and uploads off this long after a viewer leaves: they may
                 # be switching between SD and HD, or reconnecting
VIEWER_GONE=30   # stop go2rtc after this long without viewers or open pages
MIN_FREE=2500    # kB; with less memory available, stop the video: recording comes first
API=http://127.0.0.1:1984
YAML=/tmp/live_gateway.yaml
LOG=/tmp/live_gateway.log
W=/tmp/live_gateway  # work files; also the lock
WATCHED=$W/watched   # kept fresh while someone watches: drive_upload.sh then pauses
CURL="$P/bin/curl -sS --connect-timeout 10"
JQ=$P/bin/jq
PID=""

mkdir $W 2>/dev/null || exit 0  # already running
echo $$ > $W/pid  # drive_upload.sh checks that we still run, see streaming there

log() {
  echo "$(date '+%m-%d %H:%M:%S') $1" >> $LOG
  if [ "$(grep -c . $LOG)" -gt 200 ]; then tail -n 100 $LOG > $LOG.t && mv $LOG.t $LOG; fi
}

script() {  # $1 action, $2 file with the JSON body; the URL (token) stays out of argv
  echo "url = \"$SCRIPT_URL?token=$TOKEN&action=$1\"" |
    $CURL --cacert $P/etc/ssl/cacert.pem -m 30 -L -K - -H 'Content-Type: application/json' -d @$2 2>/dev/null
}

urlenc() { printf '%s\n' "$1" | $JQ -Rr @uri; }
conf() { sed -n "s/^$1=//p" $P/etc/system.conf; }

write_yaml() {
  # timeout: the camera's video is opened before the viewer has our answer, and
  # through the Apps Script that takes longer than go2rtc's usual 5 s.
  media="#backchannel=0#timeout=30"
  [ "$LIVE_AUDIO" = no ] && media="$media#media=video"
  u=$(conf USERNAME)
  [ -n "$u" ] && auth="$(urlenc "$u"):$(urlenc "$(conf PASSWORD)")@" || auth=""
  port=$(conf RTSP_PORT)
  ( umask 077; cat > $YAML <<E
streams:
  ${ID}_sd: "rtsp://${auth}127.0.0.1:${port:-554}/ch0_1.h264$media"
  ${ID}_hd: "rtsp://${auth}127.0.0.1:${port:-554}/ch0_0.h264$media"
api:
  listen: "127.0.0.1:1984"
rtsp:
  listen: ""
srtp:
  listen: ""
webrtc:
  listen: ":8555"
  ice_servers:
    - urls: ["stun:stun.l.google.com:19302"]
  candidates:
    - "stun:8555"
E
  )
}

running() { [ -n "$PID" ] && grep -q "^State:.[^Z]" /proc/$PID/status 2>/dev/null; }  # Z: crashed

# go2rtc keeps the camera's video open only while it has viewers. Read from the
# kernel's connection list: asking go2rtc itself means starting curl every time.
RTSP_HEX=$(printf '%04X' "$(conf RTSP_PORT | grep . || echo 554)")
watched() { running && grep -q " 0100007F:$RTSP_HEX 01 " /proc/net/tcp; }

# The hack's mqttv4 grabs a full-size photo at every motion, even with MQTT off.
# That takes ~7 MB: next to a stream the camera swaps and freezes for 5-35 s. With
# MQTT off nobody gets that photo, so mqttv4 is held. Held, not killed: the hack's
# watchdog (wd.sh) would start it again.
hold_mqtt() { [ "$(conf MQTT)" = yes ] || killall -STOP mqttv4 2>/dev/null; }

# Starting a motion clip takes more memory than is left next to a stream: the
# camera then freezes for 10-25 s. So the recorder is off while someone watches.
# If this script dies, drive_upload.sh turns the recorder back on (see rec_on there).
REC_OFF=/tmp/live_gateway.norec  # exists while the recorder is off
rec_off() {
  touch $WATCHED
  hold_mqtt  # again: it may have been restarted
  mkdir $REC_OFF 2>/dev/null && killall mp4record 2>/dev/null
}
rec_on() {  # without our TZ: the recorder names its folders in UTC
  rm -f $WATCHED
  rmdir $REC_OFF 2>/dev/null || return 0
  ( unset TZ; $P/script/service.sh mp4record start ) > /dev/null 2>&1 < /dev/null
  log "recorder back on"
}

low_memory() { [ "$(sed -n 's/^MemAvailable: *\([0-9]*\).*/\1/p' /proc/meminfo)" -lt $MIN_FREE ]; }

start_video() {
  running && return 0
  write_yaml
  GOMEMLIMIT=14MiB GOGC=50 $GO2RTC -c $YAML > $W/go2rtc.log 2>&1 < /dev/null &
  PID=$!
  echo 1000 > /proc/$PID/oom_score_adj  # out of memory: stop this, not the recorder
  i=0
  while ! grep -q "0100007F:07C0 .* 0A " /proc/net/tcp; do  # listening on 1984
    i=$((i + 1))
    if [ $i -gt 20 ] || ! running; then
      log "go2rtc didn't start"
      stop_video
      return 1
    fi
    sleep 1
  done
  LAST_VIEW=$(date +%s)
}

stop_video() {
  running && kill $PID 2>/dev/null
  wait $PID 2>/dev/null
  PID=""
  rm -f $YAML
  rec_on
}

handle() {  # one offer, in $W/offer: {id, cam, sdp}
  id=$($JQ -r '.id // empty' $W/offer)
  t0=$(date +%s)
  rm -f $W/sdp
  cam=$($JQ -r .cam $W/offer)
  case " $STREAMS " in *" $cam "*) ;; *) cam="" ;; esac
  if [ -n "$cam" ] && start_video; then
    rec_off
    $JQ -c '{type: "offer", sdp: .sdp}' $W/offer > $W/to_go2rtc
    $CURL -m 20 -H 'Content-Type: application/json' -d @$W/to_go2rtc \
      "$API/api/webrtc?src=$cam" -o $W/sdp 2>/dev/null
    LAST_VIEW=$(date +%s)
  fi
  if [ -n "$($JQ -r '.sdp // empty' $W/sdp 2>/dev/null)" ]; then
    $JQ -c --arg id "$id" '{id: $id, sdp: .sdp}' $W/sdp > $W/answer
    log "answered a viewer in $(($(date +%s) - t0))s ($cam)"
    ANSWERED=1
    LEFT=$(date +%s)
  else
    echo "{\"id\":\"$id\",\"error\":\"The camera couldn't start its live video.\"}" > $W/answer
    log "no answer from go2rtc"
    # The camera's video server sometimes stops sending. go2rtc can then hold on to
    # its connection, which looks like a viewer: the recorder would stay off and new
    # viewers unanswered. So start over, unless this round has a viewer already.
    [ -n "$ANSWERED" ] || stop_video
  fi
  script rtc_answer $W/answer > /dev/null
}

trap 'stop_video; rm -rf $W; exit 0' INT TERM
log "started ($ID, $VERSION)"
hold_mqtt
# HD only when the camera serves both streams (RTSP_STREAM in etc/system.conf).
STREAMS="${ID}_sd"
[ "$(conf RTSP_STREAM)" = both ] && STREAMS="$STREAMS ${ID}_hd"
echo "{\"gw\":\"$ID\",\"cams\":[\"$(echo "$STREAMS" | sed 's/ /","/g')\"],\"v\":\"$VERSION\"}" > $W/hello
LEFT=0  # when the last viewer left
fails=0
while true; do
  delay=$POLL_IDLE
  script rtc_poll $W/hello > $W/poll
  if [ "$($JQ -r .ok $W/poll 2>/dev/null)" = true ]; then
    [ $fails -ge 3 ] && log "check-ins working again"
    fails=0
    if [ "$($JQ -r .hot $W/poll)" = true ]; then
      delay=$POLL_HOT
      start_video  # get ready: the page may ask for video any moment
      LAST_VIEW=$(date +%s)
    fi
    n=$($JQ '.offers | length' $W/poll)
    ANSWERED=""
    i=0
    while [ $i -lt ${n:-0} ]; do
      $JQ -c ".offers[$i]" $W/poll > $W/offer
      handle
      i=$((i + 1))
    done
  else
    fails=$((fails + 1))
    [ $fails = 3 ] && log "check-ins failing: $(tr -d '\n' < $W/poll | cut -c1-80)"
    [ $fails -ge 3 ] && delay=30
  fi
  if [ -n "$PID" ]; then
    now=$(date +%s)
    if ! running; then
      log "go2rtc stopped by itself"
      stop_video
    elif low_memory; then
      log "low on memory: video off"
      stop_video
    elif watched; then
      # The stream gets the whole camera: no check-ins until the viewer leaves (a
      # second viewer has to wait), and drive_upload.sh pauses its photos and uploads.
      rec_off
      while watched && ! low_memory; do touch $WATCHED; sleep 3; done
      LEFT=$(date +%s)
      LAST_VIEW=$LEFT
      delay=0
    elif [ -d $REC_OFF ] && [ $((now - LEFT)) -lt $LINGER ]; then
      touch $WATCHED
    elif rec_on; [ $((now - LAST_VIEW)) -ge $VIEWER_GONE ]; then
      log "no viewers: video off"
      stop_video
    fi
  fi
  sleep $delay
done
