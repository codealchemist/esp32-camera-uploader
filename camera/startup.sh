#!/bin/sh
# yi-hack runs startup.sh from the SD card at the end of its boot:
#   yi-hack-v5:        /tmp/sd/yi-hack-v5/startup.sh
#   yi-hack-Allwinner: /tmp/sd/yi-hack/startup.sh
# Start the Drive uploader in the background, a little later, once the camera's
# own programs and the network are up.
D=$(dirname "$0")
( sleep 60; "$D/script/drive_upload.sh" ) > /dev/null 2>&1 &
# Live video from the camera itself (Allwinner-v2, off unless LIVE=yes in the conf).
[ -f "$D/script/live_gateway.sh" ] && ( sleep 75; "$D/script/live_gateway.sh" ) > /dev/null 2>&1 &
# Other Wi-Fi networks this camera may join (Allwinner-v2, needs etc/wifi_known.conf).
[ -f "$D/script/wifi_known.sh" ] && "$D/script/wifi_known.sh" > /dev/null 2>&1 &
