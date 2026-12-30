#!/bin/sh
# wifi_known.sh (yi-hack-Allwinner-v2): lets the camera join other Wi-Fi networks
# than the one in its flash, so it can move between places without a new setup.
# startup.sh runs it. The networks are in $P/etc/wifi_known.conf (secret), as
# wpa_supplicant network={...} blocks. The camera writes /tmp/wpa_supplicant.conf
# with its own network only; when that one doesn't connect, this adds the others,
# and wpa_supplicant joins whichever is in range.
# Log: /tmp/sd/wifi_known.log (on the card, to read after a failed visit; no keys)
P=/tmp/sd/yi-hack
KNOWN=$P/etc/wifi_known.conf
CONF=/tmp/wpa_supplicant.conf
LOG=/tmp/sd/wifi_known.log
CLI="/home/base/tools/wpa_cli -i wlan0"
MARK="# wifi_known"

[ -s $KNOWN ] || exit 0
mkdir /tmp/wifi_known.lock 2>/dev/null || exit 0  # already running
. $P/script/env.sh

log() {
  echo "$(date '+%Y-%m-%d %H:%M:%S') up $(cut -d. -f1 /proc/uptime)s: $1" >> $LOG
  if [ "$(sed -n '300p' $LOG)" ]; then tail -n 150 $LOG > $LOG.t && mv $LOG.t $LOG; fi
}

last=""
misses=0
while true; do
  st=$($CLI status 2>/dev/null)
  case "$st" in
    *wpa_state=COMPLETED*)
      misses=0
      now="connected to $(echo "$st" | sed -n 's/^ssid=//p')"
      ;;
    *)
      misses=$((misses + 1))
      now="not connected"
      # The camera rewrites the file now and then: add ours again when it's gone.
      if [ $misses -ge 3 ] && [ -s $CONF ] && ! grep -q "^$MARK" $CONF; then
        { echo; echo "$MARK"; cat $KNOWN; } >> $CONF
        $CLI reconfigure > /dev/null 2>&1
        log "added the known networks"
      fi
      ;;
  esac
  [ "$now" = "$last" ] || log "$now"
  last=$now
  sleep 5
done
