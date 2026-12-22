#!/bin/bash
# finish_card.sh: last step of preparing the yi-hack-Allwinner-v2 card (camera 3).
# Run it in Terminal on the Mac with the card inserted. It asks for the passwords
# itself and never prints them.
#   1. copies the upload settings (Apps Script URL and TOKEN) from camera 1 over SSH
#   2. sets the new camera's web/SSH password
#   3. sets the Wi-Fi for the first boot
#   4. only then arms the installer (Factory.pending -> Factory)
set -euo pipefail
umask 077
CARD="${CARD:-/Volumes/YI}"
CAM1="${CAM1:-192.168.0.163}"
CAM_NAME="${CAM_NAME:-yicam3}"
CAM_USER="${CAM_USER:-bertux}"
H="$CARD/yi-hack"
die() { echo "Stopped: $1" >&2; exit 1; }

[ "$(cat "$H/model_suffix" 2>/dev/null)" = h30ga ] || die "no prepared h30ga card at $CARD"
[ -d "$CARD/Factory.pending" ] || die "Factory.pending is missing (already finished?)"
[ ! -e "$CARD/Factory" ] || die "Factory already exists"

ask_secret() {  # ask_secret VAR "prompt": asked twice
  local a b
  IFS= read -rsp "$2: " a; echo
  IFS= read -rsp "  again: " b; echo
  [ "$a" = "$b" ] || die "they don't match"
  [ -n "$a" ] || die "it is empty"
  printf -v "$1" %s "$a"
}

echo "1/3 Upload settings from camera 1 ($CAM1). Its SSH password is asked next."
fetch() { ssh -o PubkeyAuthentication=no -o ConnectTimeout=10 "root@$CAM1" cat /tmp/sd/yi-hack/etc/drive_upload.conf; }
if [ -n "${CONF_FROM:-}" ]; then conf=$(cat "$CONF_FROM"); else conf=$(fetch) || die "could not read camera 1's settings"; fi
for k in SCRIPT_URL TOKEN LOCAL_TZ; do
  grep -Eq "^$k=.+" <<<"$conf" || die "camera 1's settings have no $k"
done

echo; echo "2/3 New camera: web, video and SSH password (web user: $CAM_USER)."
ask_secret CAMPW "Letters, digits . _ - only"
[[ "$CAMPW" =~ ^[A-Za-z0-9._-]{8,63}$ ]] || die "use 8 to 63 letters, digits, . _ or -"

echo; echo "3/3 Wi-Fi for the test (2.4 GHz only, exact upper/lower case)."
IFS= read -rp "Network name [brt24]: " SSID; SSID="${SSID:-brt24}"
ask_secret PSK "Wi-Fi password"
case "$SSID$PSK" in *\\*|*\"*) die "the camera can't take \\ or \" in the Wi-Fi name or password" ;; esac
[ ${#PSK} -ge 8 ] && [ ${#PSK} -le 63 ] || die "a Wi-Fi password has 8 to 63 characters"

# The hack gives motion messages in full; this is IPC_MOTION_START in its source.
{ grep -Ev '^(CAM_NAME|MOTION_HEX)=' <<<"$conf"
  echo "CAM_NAME='$CAM_NAME'"
  echo "MOTION_HEX='01 00 00 00 02 00 00 00 7c 00 7c 00'"; } > "$H/etc/drive_upload.conf"
sys=$(grep -Ev '^(USERNAME|PASSWORD|SSH_PASSWORD)=' "$H/etc/system.conf")
printf '%s\nUSERNAME=%s\nPASSWORD=%s\nSSH_PASSWORD=%s\n' "$sys" "$CAM_USER" "$CAMPW" "$CAMPW" > "$H/etc/system.conf"
printf 'wifi_ssid=%s\nwifi_psk=%s\n' "$SSID" "$PSK" > "$CARD/Factory.pending/configure_wifi.cfg"

sh -n "$H/etc/drive_upload.conf" || die "the settings file is not valid"
# macOS adds ._ files on FAT cards; the camera doesn't need them.
find "$H" "$CARD/Factory.pending" -type f -name '._*' -delete
mv "$CARD/Factory.pending" "$CARD/Factory"
rm -f "$CARD/._Factory" "$CARD/._Factory.pending"
sync
echo; echo "Card ready. Eject it with:  diskutil eject $CARD"
