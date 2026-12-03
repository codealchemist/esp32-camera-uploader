#!/usr/bin/env python3
"""yicam-live relay: WebRTC signaling between the control page and go2rtc.

The control page (Google login) leaves a WebRTC offer with the Apps Script.
This relay picks it up (action=rtc_poll, with the TOKEN), asks the local go2rtc
for an answer, and posts the answer back (action=rtc_answer). The browser and
go2rtc then connect directly; the video never passes through Google.

Only outgoing connections: nothing on the Pi has to be reachable from outside
except the WebRTC port that go2rtc opens per session (encrypted, DTLS-SRTP).

Config: /etc/yicam-live/relay.conf (KEY=VALUE lines, written by setup.sh):
  SCRIPT_URL  Apps Script deployment URL (the cameras' one)
  TOKEN       Apps Script TOKEN
  CAMS        go2rtc stream names offered to the page, e.g. "cam1 cam2"
  GO2RTC      go2rtc API, default http://127.0.0.1:1984
Standard library only. Logs go to stdout (journald); the token and the
script URL are never logged.
"""
import json
import os
import time
import urllib.error
import urllib.parse
import urllib.request

VERSION = "1.0"
CONF = os.environ.get("RELAY_CONF", "/etc/yicam-live/relay.conf")
POLL_IDLE = 8   # seconds between check-ins when no control page is open
POLL_HOT = 1    # ...while a control page is open (answers come quickly)


def load_conf(path):
    conf = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            conf[k.strip()] = v.strip().strip("'\"")
    return conf


CFG = load_conf(CONF)
SCRIPT_URL = CFG["SCRIPT_URL"]
TOKEN = CFG["TOKEN"]
GO2RTC = CFG.get("GO2RTC", "http://127.0.0.1:1984").rstrip("/")
CAMS = CFG.get("CAMS", "cam1").split()


def log(msg):
    print(msg, flush=True)


def why(err):
    """A short error text that can't contain the URL (and so the token)."""
    if isinstance(err, urllib.error.HTTPError):
        return "HTTP %d" % err.code
    if isinstance(err, urllib.error.URLError):
        return "network: %s" % str(err.reason)[:80]
    return type(err).__name__ + ": " + str(err)[:80]


def post_json(url, body, timeout):
    req = urllib.request.Request(url, data=json.dumps(body).encode(),
                                 headers={"Content-Type": "application/json"}, method="POST")
    # Apps Script answers a POST with a redirect to the result; urllib follows
    # it as a GET, like curl -L.
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return json.loads(r.read().decode())


def script(action, body):
    q = urllib.parse.urlencode({"token": TOKEN, "action": action})
    return post_json(SCRIPT_URL + "?" + q, body, 30)


def go2rtc_answer(cam, offer_sdp):
    url = GO2RTC + "/api/webrtc?src=" + urllib.parse.quote(cam)
    ans = post_json(url, {"type": "offer", "sdp": offer_sdp}, 25)
    sdp = ans.get("sdp") if isinstance(ans, dict) else None
    if not sdp:
        raise ValueError("go2rtc gave no answer")
    return sdp


def handle(offer):
    oid, cam = str(offer.get("id", "")), str(offer.get("cam", ""))
    if cam not in CAMS:
        script("rtc_answer", {"id": oid, "error": "Unknown camera " + cam})
        return
    t = time.time()
    try:
        sdp = go2rtc_answer(cam, str(offer.get("sdp", "")))
    except Exception as e:
        log("%s: no answer from go2rtc (%s)" % (cam, why(e)))
        script("rtc_answer", {"id": oid, "error": "The gateway couldn't open " + cam + "'s stream."})
        return
    script("rtc_answer", {"id": oid, "sdp": sdp})
    log("%s: answered in %.1f s" % (cam, time.time() - t))


def main():
    log("yicam-live relay %s started; cameras: %s" % (VERSION, " ".join(CAMS)))
    fails = 0
    while True:
        delay = POLL_IDLE
        try:
            r = script("rtc_poll", {"cams": CAMS, "v": VERSION})
            if not r.get("ok"):
                log("check-in refused: %s" % str(r.get("error"))[:80])
                delay = 60
            else:
                if fails:
                    log("check-ins working again")
                fails = 0
                for offer in r.get("offers") or []:
                    try:
                        handle(offer)
                    except Exception as e:
                        log("answer not delivered (%s)" % why(e))
                delay = POLL_HOT if r.get("hot") else POLL_IDLE
        except Exception as e:
            fails += 1
            if fails in (1, 10) or fails % 100 == 0:
                log("check-in failed %d time(s) (%s)" % (fails, why(e)))
            delay = min(60, 5 * fails)
        time.sleep(delay)


if __name__ == "__main__":
    main()
