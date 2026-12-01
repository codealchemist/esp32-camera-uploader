#!/bin/sh
# yi-hack-v5 runs /tmp/sd/yi-hack-v5/startup.sh at the end of its boot.
# Start the Drive uploader in the background, a little later, once the camera's
# own programs and the network are up.
( sleep 60; /tmp/sd/yi-hack-v5/script/drive_upload.sh ) > /dev/null 2>&1 &
