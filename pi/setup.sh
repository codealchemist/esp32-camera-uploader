#!/bin/bash
# setup.sh: turns a Raspberry Pi (Raspberry Pi OS Lite) into the YiCam live
# video gateway. Run it on the Pi, from this folder:
#   sudo ./setup.sh
# Safe to run again (it offers to keep the saved settings).
#
# What it installs:
#   /opt/yicam-live/go2rtc                 go2rtc (pinned version, checksum verified)
#   /opt/yicam-live/yicam-live-relay.py    WebRTC signaling through the Apps Script
#   /etc/yicam-live/cameras.json           cameras and their logins (root only)
#   /etc/yicam-live/go2rtc.yaml            streams, generated from cameras.json
#   /etc/yicam-live/relay.conf             Apps Script URL and TOKEN, stream names
# Streams are <camera>_hd and <camera>_sd. With ffmpeg installed, camera audio
# (AAC, which browsers can't take over WebRTC) is converted to Opus.
#   yicam-go2rtc.service, yicam-live-relay.service (user yicam-live, sandboxed)
# Also turns on automatic security updates and Wi-Fi power saving off.
#
# Network: go2rtc's API and RTSP listen on 127.0.0.1 only. The only port it opens is
# 8555 (WebRTC, encrypted) for viewers. Nothing needs forwarding on the router.
set -euo pipefail

GO2RTC_VERSION=v1.10.0
GO2RTC_SHA256_armv6=2602c5e27bb81a9302d66ec3c8ff3f699e00a0dd106502f84404689c1c17b5fa

HERE=$(cd "$(dirname "$0")" && pwd)
OPT=/opt/yicam-live
ETC=/etc/yicam-live
SVC_USER=yicam-live

[ "$(id -u)" = 0 ] || { echo "Run it with sudo: sudo $0"; exit 1; }
[ -s "$HERE/yicam-live-relay.py" ] || { echo "yicam-live-relay.py must be next to setup.sh (missing or empty: copy the folder again)"; exit 1; }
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
# -s: a halt in the middle of an earlier run can leave empty files.
if [ -s $ETC/relay.conf ] && [ -s $ETC/go2rtc.yaml ]; then
  ask KEEP "Settings already saved. Keep them? (y/n)" y
fi
ask AUDIO "Camera sound: install ffmpeg to convert it (about 100 MB)? (y/n)" y
if [ "$KEEP" != y ]; then
  echo
  echo "Apps Script: the URL and TOKEN the CAMERAS use (deployment ID AKfycbx...),"
  echo "not the control page's address."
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
# Also asked when keeping the settings, so a camera can be added or moved later.
echo
[ "$KEEP" = y ] && C3_EMPTY="no change" || C3_EMPTY="leave camera 3 out"
ask_secret CAM3_PW "Camera 3 password, to add or change it (empty: $C3_EMPTY)"
if [ -n "$CAM3_PW" ]; then
  ask CAM3_IP "Camera 3 address" 192.168.0.122
  ask CAM3_USER "Camera 3 login user" "${CAM_USER:-bertux}"
fi

# --- Packages ----------------------------------------------------------------
echo; echo "== Packages and automatic security updates"
apt-get update -q
DEBIAN_FRONTEND=noninteractive apt-get install -y -q curl ca-certificates python3 unattended-upgrades
if [ "$AUDIO" = y ]; then
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends ffmpeg
fi
HAVE_FFMPEG=0; command -v ffmpeg >/dev/null && HAVE_FFMPEG=1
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
sync

# --- Config ------------------------------------------------------------------
install -d -m 750 -o root -g $SVC_USER $ETC
umask 027
# Written by Python so passwords with any characters end up correctly escaped
# (JSON is valid YAML). Secrets go through the environment, never argv.
KEEP="$KEEP" HAVE_FFMPEG="$HAVE_FFMPEG" \
SCRIPT_URL="${SCRIPT_URL:-}" TOKEN="${TOKEN:-}" CAM_USER="${CAM_USER:-}" \
CAM1_IP="${CAM1_IP:-}" CAM1_PW="${CAM1_PW:-}" CAM2_IP="${CAM2_IP:-}" CAM2_PW="${CAM2_PW:-}" \
CAM3_IP="${CAM3_IP:-}" CAM3_PW="${CAM3_PW:-}" CAM3_USER="${CAM3_USER:-}" \
python3 - "$ETC" <<'PYEOF'
import json, os, re, sys
from urllib.parse import quote, unquote, urlsplit
etc = sys.argv[1]
e = os.environ
camf, relayf, g2f = (os.path.join(etc, n) for n in ("cameras.json", "relay.conf", "go2rtc.yaml"))

if e["KEEP"] == "y":
    relay = {}
    for line in open(relayf):
        if "=" in line:
            k, v = line.rstrip("\n").split("=", 1)
            relay[k] = v
    if os.path.exists(camf) and os.path.getsize(camf):
        cams = json.load(open(camf))
    else:  # first version: streams cam1/cam2 in go2rtc.yaml, no cameras.json
        cams = []
        for name, url in sorted(json.load(open(g2f))["streams"].items()):
            url = url[0] if isinstance(url, list) else url
            cid = re.sub(r"_(hd|sd)$", "", name)
            if any(c["id"] == cid for c in cams):
                continue
            u = urlsplit(url)
            cams.append({"id": cid, "ip": u.hostname, "user": unquote(u.username or ""),
                         "pw": unquote(u.password or ""), "hd": cid == "cam1", "sd": True,
                         "audio": cid == "cam1"})
        print("Converted the saved settings (%s)." % ", ".join(c["id"] for c in cams))
else:
    relay = {"SCRIPT_URL": e["SCRIPT_URL"], "TOKEN": e["TOKEN"]}
    # Camera 1 (yi-hack-Allwinner) serves both streams with sound; camera 2
    # (yi-hack-v5, short on memory) only the small one, silent.
    cams = [{"id": "cam1", "ip": e["CAM1_IP"], "user": e["CAM_USER"], "pw": e["CAM1_PW"],
             "hd": True, "sd": True, "audio": True}]
    if e.get("CAM2_PW"):
        cams.append({"id": "cam2", "ip": e["CAM2_IP"], "user": e["CAM_USER"], "pw": e["CAM2_PW"],
                     "hd": False, "sd": True, "audio": False})
if e.get("CAM3_PW"):  # yi-hack-Allwinner-v2 with RTSP_STREAM=both
    cams = [c for c in cams if c["id"] != "cam3"]
    cams.append({"id": "cam3", "ip": e["CAM3_IP"], "user": e["CAM3_USER"], "pw": e["CAM3_PW"],
                 "hd": True, "sd": True, "audio": True})

streams = {}
for c in cams:
    base = "rtsp://%s:%s@%s:554/" % (quote(c["user"], safe=""), quote(c["pw"], safe=""), c["ip"])
    for q, path in (("hd", "ch0_0.h264"), ("sd", "ch0_1.h264")):
        if not c.get(q):
            continue
        name = "%s_%s" % (c["id"], q)
        src = [base + path]
        if c.get("audio") and e["HAVE_FFMPEG"] == "1":
            src.append("ffmpeg:%s#audio=opus" % name)  # the camera's AAC as Opus
        streams[name] = src

cfg = {
    "log": {"level": "info"},
    "api": {"listen": "127.0.0.1:1984"},       # local only: the relay talks to it
    "rtsp": {"listen": "127.0.0.1:8554"},      # local only: ffmpeg reads streams here
    "srtp": {"listen": ""},                    # no HomeKit
    "webrtc": {
        "listen": ":8555",
        "ice_servers": [{"urls": ["stun:stun.l.google.com:19302"]}],
        "candidates": ["stun:8555"],           # also offer the home's public address
    },
    "streams": streams,
}
old = os.umask(0o077)
with open(camf, "w") as f:
    json.dump(cams, f, indent=2)
os.umask(old)
with open(g2f, "w") as f:
    json.dump(cfg, f, indent=2)
with open(relayf, "w") as f:
    f.write("SCRIPT_URL=%s\nTOKEN=%s\nCAMS=%s\n" % (relay["SCRIPT_URL"], relay["TOKEN"], " ".join(streams)))
print("Streams: " + " ".join(streams))
PYEOF
umask 022
unset TOKEN CAM1_PW CAM2_PW CAM3_PW
chown root:root $ETC/cameras.json; chmod 600 $ETC/cameras.json
chown root:$SVC_USER $ETC/go2rtc.yaml $ETC/relay.conf
chmod 640 $ETC/go2rtc.yaml $ETC/relay.conf
sync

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
