#!/bin/bash
# setup.sh: turns a Raspberry Pi (Raspberry Pi OS Lite) into the YiCam live
# video gateway. Run it on the Pi, from this folder:
#   sudo ./setup.sh
# Safe to run again (it offers to keep the saved settings).
#
# What it installs:
#   /opt/yicam-live/go2rtc                 go2rtc (pinned version, checksum verified)
#   /opt/yicam-live/yicam-live-relay.py    WebRTC signaling through the Apps Script
#   /etc/yicam-live/go2rtc.yaml            camera streams (with their passwords)
#   /etc/yicam-live/relay.conf             Apps Script URL and TOKEN
#   yicam-go2rtc.service, yicam-live-relay.service (user yicam-live, sandboxed)
# Also turns on automatic security updates and Wi-Fi power saving off.
#
# Network: go2rtc's API listens on 127.0.0.1 only. The only port it opens is
# 8555 (WebRTC, encrypted) for viewers. Nothing needs forwarding on the router.
set -euo pipefail

GO2RTC_VERSION=v1.10.0
GO2RTC_SHA256_armv6=2602c5e27bb81a9302d66ec3c8ff3f699e00a0dd106502f84404689c1c17b5fa

HERE=$(cd "$(dirname "$0")" && pwd)
OPT=/opt/yicam-live
ETC=/etc/yicam-live
SVC_USER=yicam-live

[ "$(id -u)" = 0 ] || { echo "Run it with sudo: sudo $0"; exit 1; }
[ -f "$HERE/yicam-live-relay.py" ] || { echo "yicam-live-relay.py must be next to setup.sh"; exit 1; }
case "$(uname -m)" in
  armv6l) ASSET=go2rtc_linux_armv6; SHA=$GO2RTC_SHA256_armv6 ;;
  *) echo "This script is set up for the Pi Zero W (armv6l); this is $(uname -m)."; exit 1 ;;
esac

ask() {  # ask VAR "Question" default
  local ans
  read -rp "$2${3:+ [$3]}: " ans
  printf -v "$1" '%s' "${ans:-$3}"
}
ask_secret() {  # ask_secret VAR "Question"   (not shown, not in shell history)
  local ans
  read -rsp "$2 (hidden): " ans; echo
  printf -v "$1" '%s' "$ans"
}

# --- Settings ----------------------------------------------------------------
KEEP=n
if [ -f $ETC/relay.conf ] && [ -f $ETC/go2rtc.yaml ]; then
  ask KEEP "Settings already saved. Keep them? (y/n)" y
fi
if [ "$KEEP" != y ]; then
  echo
  echo "Apps Script: the same URL and TOKEN the cameras use."
  ask SCRIPT_URL "Apps Script URL (https://script.google.com/macros/s/…/exec)" ""
  case "$SCRIPT_URL" in https://script.google.com/macros/s/*/exec) ;; *) echo "That doesn't look like an Apps Script /exec URL."; exit 1 ;; esac
  ask_secret TOKEN "Apps Script TOKEN"
  [ -n "$TOKEN" ] || { echo "The TOKEN is required."; exit 1; }
  echo
  echo "Cameras: their RTSP login is the camera's web login."
  ask CAM_USER "Camera login user" bertux
  ask CAM1_IP "Camera 1 address" 192.168.0.163
  ask_secret CAM1_PW "Camera 1 password"
  ask CAM2_IP "Camera 2 address" 192.168.0.164
  ask_secret CAM2_PW "Camera 2 password (empty: leave camera 2 out)"
fi

# --- Packages ----------------------------------------------------------------
echo; echo "== Packages and automatic security updates"
apt-get update -q
DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl ca-certificates python3 unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

# --- go2rtc ------------------------------------------------------------------
echo; echo "== go2rtc $GO2RTC_VERSION"
id $SVC_USER >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin $SVC_USER
install -d -m 755 $OPT
if [ -x $OPT/go2rtc ] && echo "$SHA  $OPT/go2rtc" | sha256sum -c --status; then
  echo "already installed"
else
  TMP=$(mktemp)
  curl -fL --proto '=https' -o "$TMP" "https://github.com/AlexxIT/go2rtc/releases/download/$GO2RTC_VERSION/$ASSET"
  echo "$SHA  $TMP" | sha256sum -c --quiet || { rm -f "$TMP"; echo "Checksum mismatch: not installing."; exit 1; }
  install -m 755 "$TMP" $OPT/go2rtc
  rm -f "$TMP"
fi
install -m 755 "$HERE/yicam-live-relay.py" $OPT/yicam-live-relay.py

# --- Config ------------------------------------------------------------------
install -d -m 750 -o root -g $SVC_USER $ETC
if [ "$KEEP" != y ]; then
  umask 027
  # Written by Python so passwords with any characters end up correctly
  # escaped (JSON is valid YAML). Secrets go through the environment, never argv.
  SCRIPT_URL="$SCRIPT_URL" TOKEN="$TOKEN" CAM_USER="$CAM_USER" \
  CAM1_IP="$CAM1_IP" CAM1_PW="$CAM1_PW" CAM2_IP="$CAM2_IP" CAM2_PW="$CAM2_PW" \
  python3 - "$ETC" <<'EOF'
import json, os, sys
from urllib.parse import quote
etc = sys.argv[1]
e = os.environ
def rtsp(ip, pw, path):
    return "rtsp://%s:%s@%s:554/%s" % (quote(e["CAM_USER"], safe=""), quote(pw, safe=""), ip, path)
streams = {"cam1": rtsp(e["CAM1_IP"], e["CAM1_PW"], "ch0_0.h264")}   # yi-hack-Allwinner: high stream
if e.get("CAM2_PW"):
    streams["cam2"] = rtsp(e["CAM2_IP"], e["CAM2_PW"], "ch0_1.h264")  # yi-hack-v5: low stream
cfg = {
    "log": {"level": "info"},
    "api": {"listen": "127.0.0.1:1984"},       # local only: the relay talks to it
    "rtsp": {"listen": ""},                    # no RTSP server
    "srtp": {"listen": ""},                    # no HomeKit
    "webrtc": {
        "listen": ":8555",
        "ice_servers": [{"urls": ["stun:stun.l.google.com:19302"]}],
        "candidates": ["stun:8555"],           # also offer the home's public address
    },
    "streams": streams,
}
with open(os.path.join(etc, "go2rtc.yaml"), "w") as f:
    json.dump(cfg, f, indent=2)
with open(os.path.join(etc, "relay.conf"), "w") as f:
    f.write("SCRIPT_URL=%s\nTOKEN=%s\nCAMS=%s\n" % (e["SCRIPT_URL"], e["TOKEN"], " ".join(streams)))
EOF
  umask 022
  unset TOKEN CAM1_PW CAM2_PW
fi
chown root:$SVC_USER $ETC/go2rtc.yaml $ETC/relay.conf
chmod 640 $ETC/go2rtc.yaml $ETC/relay.conf

# --- Services ----------------------------------------------------------------
echo; echo "== Services"
HARDEN='NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
CapabilityBoundingSet=
SystemCallArchitectures=native'

cat > /etc/systemd/system/yicam-go2rtc.service <<EOF
[Unit]
Description=YiCam live video (go2rtc)
After=network-online.target
Wants=network-online.target

[Service]
User=$SVC_USER
Group=$SVC_USER
WorkingDirectory=$OPT
ExecStart=$OPT/go2rtc -c $ETC/go2rtc.yaml
Restart=always
RestartSec=5
MemoryMax=200M
$HARDEN

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/yicam-live-relay.service <<EOF
[Unit]
Description=YiCam live video signaling relay (Apps Script <-> go2rtc)
After=network-online.target yicam-go2rtc.service
Wants=network-online.target

[Service]
User=$SVC_USER
Group=$SVC_USER
ExecStart=/usr/bin/python3 $OPT/yicam-live-relay.py
Restart=always
RestartSec=10
MemoryMax=60M
$HARDEN

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable -q yicam-go2rtc.service yicam-live-relay.service
systemctl restart yicam-go2rtc.service yicam-live-relay.service

# Wi-Fi power saving adds latency and drops on the Pi Zero W.
if command -v nmcli >/dev/null; then
  nmcli -t -f NAME,TYPE connection show --active | while IFS=: read -r name type; do
    if [ "$type" = 802-11-wireless ]; then
      nmcli connection modify "$name" 802-11-wireless.powersave 2 && echo "Wi-Fi power saving off for $name"
    fi
  done || true
fi

sleep 4
echo
systemctl --no-pager --lines=0 status yicam-go2rtc.service yicam-live-relay.service | grep -E '●|Active:'
echo
journalctl -u yicam-live-relay.service -n 3 --no-pager -o cat
echo
echo "Done. Follow the relay with: journalctl -u yicam-live-relay -f"
