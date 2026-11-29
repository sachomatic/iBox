#!/usr/bin/env python3
"""AirPlay video/photo SENDER simulator for testing iBox's receiver (port 7000) without
an iPhone. It talks like modern iOS does to a UxPlay-like receiver (UxPlay #134, #542,
#596, #629): each connection pairs first (pair-verify, pair-setup, pair-verify x2, in
RTSP/1.0 framing), then the HTTP/1.1 casting API is used in clear.

  python -I -u tools/airplay_sim.py HOST info
  python -I -u tools/airplay_sim.py HOST play URL [--start 30] [--script "wait:15,pause,wait:4,play,seek:60,wait:8,stop"]
  python -I -u tools/airplay_sim.py HOST insert URL1 URL2      (VK style: play, then playlistRemove + playlistInsert)
  python -I -u tools/airplay_sim.py HOST photo A.jpg [B.jpg]    (PUT /photo, then cacheOnly + displayCached, then 412)
  python -I -u tools/airplay_sim.py HOST mlhls MASTER_URL [--yt] (YouTube-app style FCUP: the phone's side;
                                                                 --yt: YouTube-shaped playlists + googlevideo look-alike)
  python -I -u tools/airplay_sim.py HOST edge MP4_URL           (protocol corner cases, checked against the TV state)

Script steps (comma separated): wait:N (poll /playback-info for N s), pause, play,
seek:SECONDS, scrubget, stop, photo:FILE, info, cpu:N (iBox's CPU load over N s),
again (the next video: a new /play of the same location with a new uuid).  --port 7000, --no-pair.
Exit status 0 when nothing failed (unexpected HTTP status, no reverse channel...).
"""
import argparse
import hashlib
import plistlib
import re
import socket
import sys
import threading
import time
import urllib.parse
import urllib.request
import uuid

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

UA = "AirPlay/870.14.1"          # iPadOS 18 value (UxPlay #542)
DEVID = "0x0a1b2c3d4e5f"
SID = str(uuid.uuid4()).upper()
RAW = serialization.Encoding.Raw, serialization.PublicFormat.Raw
CLIENT_KEY = Ed25519PrivateKey.generate()  # one identity per run, like a phone
problems = []
t0 = time.time()


def log(msg):
    print(f"[{time.time() - t0:6.1f}] {msg}", flush=True)


def problem(msg):
    problems.append(msg)
    log("PROBLEM: " + msg)


def read_msg(f):
    """One HTTP/RTSP message (request or response): (start line, headers, body)."""
    line = f.readline()
    if not line:
        raise EOFError
    start = line.decode("latin1").rstrip("\r\n")
    hdrs = {}
    while True:
        l = f.readline()
        if not l:
            raise EOFError
        l = l.decode("latin1").rstrip("\r\n")
        if not l:
            break
        k, _, v = l.partition(":")
        hdrs[k.strip().lower()] = v.strip()
    n = int(hdrs.get("content-length", "0") or 0)
    return start, hdrs, (f.read(n) if n else b"")


class Conn:
    def __init__(self, host, port, name, sid=SID, ua=UA):
        self.sock = socket.create_connection((host, port), timeout=30)
        self.f = self.sock.makefile("rb")
        self.lock = threading.Lock()
        self.cseq = 0
        self.name = name
        self.sid, self.ua = sid, ua  # sid None: no X-Apple-Session-ID header (pyatv's AirPlay 1 path)

    def send(self, method, path, body=b"", ctype=None, extra=None, proto="HTTP/1.1", quiet=False):
        h = [f"{method} {path} {proto}"]
        if proto.startswith("RTSP"):
            self.cseq += 1
            h.append(f"CSeq: {self.cseq}")
        h += [f"X-Apple-Device-ID: {DEVID}", f"User-Agent: {self.ua}", "X-Apple-Client-Name: airplay_sim",
              f"Content-Length: {len(body)}"]
        if self.sid:
            h.append(f"X-Apple-Session-ID: {self.sid}")
        if ctype:
            h.append(f"Content-Type: {ctype}")
        h += [f"{k}: {v}" for k, v in (extra or {}).items()]
        with self.lock:
            self.sock.sendall(("\r\n".join(h) + "\r\n\r\n").encode() + body)
            start, hdrs, rbody = read_msg(self.f)
        if not quiet:
            log(f"{self.name}: {method} {path}  ->  {start}" + (f"  ({len(rbody)} bytes)" if rbody else ""))
        return start, hdrs, rbody

    def bplist(self, method, path, obj, **kw):
        return self.send(method, path, plistlib.dumps(obj, fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist", **kw)

    def expect(self, want, method, path, body=b"", ctype=None, **kw):
        start, hdrs, rbody = self.send(method, path, body, ctype, **kw)
        if f" {want} " not in start + " ":
            problem(f"{method} {path}: expected {want}, got {start!r}")
        return start, hdrs, rbody


def pair(c, server_pk):
    """Legacy pairing as iOS does on each socket: verify, setup, verify, verify."""
    ed_pub = CLIENT_KEY.public_key().public_bytes(*RAW)
    xk = X25519PrivateKey.generate()
    x_pub = xk.public_key().public_bytes(*RAW)
    step1 = b"\x01\x00\x00\x00" + x_pub + ed_pub
    o = "application/octet-stream"
    c.send("POST", "/pair-verify", step1, o, proto="RTSP/1.0", quiet=True)
    st, _, body = c.send("POST", "/pair-setup", ed_pub, o, proto="RTSP/1.0", quiet=True)
    if len(body) != 32 or (server_pk and body != server_pk):
        problem(f"pair-setup reply: {st} {len(body)} bytes")
        return False
    st, _, body = c.send("POST", "/pair-verify", step1, o, proto="RTSP/1.0", quiet=True)
    if len(body) != 96:
        problem(f"pair-verify step 1: {st} {len(body)} bytes")
        return False
    server_x = body[:32]
    shared = xk.exchange(X25519PublicKey.from_public_bytes(server_x))
    key = hashlib.sha512(b"Pair-Verify-AES-Key" + shared).digest()[:16]
    iv = hashlib.sha512(b"Pair-Verify-AES-IV" + shared).digest()[:16]
    ctr = Cipher(algorithms.AES(key), modes.CTR(iv)).encryptor()
    sig = ctr.update(body[32:])
    Ed25519PublicKey.from_public_bytes(server_pk).verify(sig, server_x + x_pub)  # raises if forged
    st, _, _ = c.send("POST", "/pair-verify", b"\x00\x00\x00\x00" + ctr.update(CLIENT_KEY.sign(x_pub + server_x)), o,
                      proto="RTSP/1.0", quiet=True)
    if not st.startswith("RTSP/1.0 200"):
        problem(f"pair-verify step 2: {st}")
        return False
    log(f"{c.name}: paired (verify, setup, verify, verify)")
    return True


def receiver_pk(host, port):
    c = Conn(host, port, "info")
    _, _, body = c.send("GET", "/info", proto="RTSP/1.0", quiet=True)
    c.sock.close()
    info = plistlib.loads(body)
    return info.get("pk", b""), info


def connect(host, port, name, pk, do_pair):
    c = Conn(host, port, name)
    if do_pair:
        pair(c, pk)
    return c


class Events:
    """The reverse (PTTH) channel: iBox sends POST /event, we answer 200."""
    def __init__(self, conn, fcup=None, ctl=None):
        self.conn, self.fcup, self.ctl = conn, fcup, ctl
        self.received = []
        threading.Thread(target=self.loop, daemon=True).start()

    def loop(self):
        while True:
            try:
                start, hdrs, body = read_msg(self.conn.f)
            except (EOFError, OSError):
                log("reverse channel closed")
                return
            self.conn.sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
            try:
                msg = plistlib.loads(body) if body else {}
            except Exception:  # noqa: BLE001
                msg = {"undecodable": body[:80]}
            self.received.append(msg)
            p = msg.get("params", {}) if isinstance(msg.get("params"), dict) else {}
            what = msg.get("state") or msg.get("type")
            clock = ""
            if "position" in p:
                clock = f" position={p.get('position'):.1f} duration={p.get('duration'):.1f} rate={p.get('rate')}"
            log(f"<< EVENT {start.split(' ')[1] if ' ' in start else start} sessionID={msg.get('sessionID')} "
                f"{what}{(' reason=' + msg['reason']) if 'reason' in msg else ''}{clock}  uuid={p.get('uuid', msg.get('uuid', ''))}")
            if msg.get("type") == "unhandledURLRequest" and self.fcup:
                self.fcup.answer(msg, self.ctl)

    def states(self):
        return [m.get("state") or m.get("type") for m in self.received]


URI_ATTR = re.compile(r'URI="([^"]+)"')


class FakeMlhls:
    """Plays the iPhone side of FCUP (the YouTube app): answers each unhandledURLRequest
    for an mlhls:// URL with POST /action unhandledURLResponse, from a real HLS source.

    Plain mode: the master's playlist URIs become mlhls://localhost/v<n>.m3u8 and the
    media playlists are sent with absolute segment / map URLs.
    --yt mode: shaped like the YouTube app's playlists (UxPlay #134): URIs
    mlhls://localhost/itag/<n>/mediadata.m3u8, media playlists in #YT-EXT-CONDENSED-URL
    form, and segments fetched from a googlevideo look-alike on this PC
    (.../videoplayback/id/<r>/playlist/index.m3u8/govp/slices%3D0-219,<a>-<b>/gosq/<n>),
    whose answer is bytes 0-219 of the file (its header) followed by the fragment. The
    source's media playlists must use byte ranges into one file (Apple's fMP4 examples do).
    """
    def __init__(self, master_url, yt=False, gv_base=None):
        self.map = {"mlhls://localhost/master.m3u8": master_url}
        self.yt, self.gv_base = yt, gv_base
        self.files = {}  # googlevideo id -> real file URL
        self.answered = []

    def fake_uri(self, absu):
        for k, v in self.map.items():
            if v == absu:
                return k
        n = len(self.map)
        fake = f"mlhls://localhost/itag/{200 + n}/mediadata.m3u8" if self.yt else f"mlhls://localhost/v{n}.m3u8"
        self.map[fake] = absu
        return fake

    def fetch(self, url):
        real = self.map[url]
        text = urllib.request.urlopen(real, timeout=15).read().decode("utf-8", "replace").replace("\r\n", "\n")
        if self.yt and "#EXTINF" in text:
            condensed = self.condense(text, real)
            if condensed:
                return condensed.encode()
        out = []
        for line in text.splitlines():
            if line.startswith("#"):
                def absolute(m):
                    absu = urllib.parse.urljoin(real, m.group(1))
                    return f'URI="{self.fake_uri(absu) if ".m3u8" in m.group(1) else absu}"'
                line = URI_ATTR.sub(absolute, line)
            elif line:
                absu = urllib.parse.urljoin(real, line)
                line = self.fake_uri(absu) if ".m3u8" in line else absu
            out.append(line)
        return ("\n".join(out) + "\n").encode()

    def condense(self, text, real):
        lines = text.splitlines()
        if not any(l.startswith("#EXT-X-BYTERANGE") for l in lines):
            return None
        rid = f"r{len(self.files)}"
        file_url = None
        base = f"{self.gv_base}/videoplayback/id/{rid}/playlist/index.m3u8"
        out = ["#EXTM3U", f'#YT-EXT-CONDENSED-URL:BASE-URI="{base}",PARAMS="govp,gosq",PREFIX="s/"']
        rng, n, last_end = None, 0, 0
        for l in lines:
            if l.startswith("#EXTM3U"):
                continue
            if l.startswith("#EXT-X-MAP"):
                uri = URI_ATTR.search(l).group(1)
                file_url = urllib.parse.urljoin(real, uri)
                m = re.search(r'BYTERANGE="(\d+)@(\d+)"', l)
                ln, off = (int(m.group(1)), int(m.group(2))) if m else (0, 0)
                out.append(f'#EXT-X-MAP:URI="{base}/govp/slices%3D{off}-{off + ln - 1}/gosq/0?is=1"')
            elif l.startswith("#EXT-X-BYTERANGE:"):
                spec = l.split(":", 1)[1]
                ln, _, off = spec.partition("@")
                off = int(off) if off else last_end
                rng = (off, off + int(ln) - 1)
                last_end = rng[1] + 1
            elif l.startswith("#"):
                out.append(l)
            elif l:
                n += 1
                file_url = file_url or urllib.parse.urljoin(real, l)
                out.append(f"s/slices%3D0-219,{rng[0]}-{rng[1]}/{n}")
        self.files[rid] = file_url
        return "\n".join(out) + "\n"

    def answer(self, msg, ctl):
        r = msg["request"]
        url, rid = r["FCUP_Response_URL"], r["FCUP_Response_RequestID"]
        data, code = b"", 404
        try:
            data, code = self.fetch(url), 0  # 0 is what the phone sends on success (#134)
        except Exception as e:  # noqa: BLE001
            log(f"FCUP fetch failed: {e}")
        hdr = r.get("FCUP_Response_Headers", {})
        log(f"FCUP request {rid}: {url}  (X-Playback-Session-Id {hdr.get('X-Playback-Session-Id', '-')[:8]}…, "
            f"{len(data)} bytes back)")
        self.answered.append((rid, url))
        ctl.bplist("POST", "/action", {"type": "unhandledURLResponse", "params": {
            "FCUP_Response_URL": url, "FCUP_Response_RequestID": rid,
            "FCUP_Response_StatusCode": code, "FCUP_Response_Data": data}})


def googlevideo_server(port, fake):
    """The googlevideo look-alike for --yt: serves "slices" (byte ranges, concatenated) of
    the files the condensed playlists point at."""
    import http.server

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):
            m = re.match(r"/videoplayback/id/(r\d+)/playlist/index.m3u8/govp/([^/]+)/gosq/(\d+)", self.path)
            if not m or m.group(1) not in fake.files:
                self.send_error(404)
                return
            spec = urllib.parse.unquote(m.group(2))
            ranges = [tuple(int(x) for x in r.split("-")) for r in spec.split("=", 1)[1].split(",")]
            body = b""
            for a, b in ranges:
                req = urllib.request.Request(fake.files[m.group(1)], headers={"Range": f"bytes={a}-{b}"})
                body += urllib.request.urlopen(req, timeout=20).read()
            gv_log.append((m.group(3), spec, len(body)))
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    srv = http.server.ThreadingHTTPServer(("0.0.0.0", port), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


gv_log = []


def local_ip_toward(host):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.connect((host, 9))
    ip = s.getsockname()[0]
    s.close()
    return ip


def play_plist(location, start, media_type, item_uuid):
    # Key set of the iOS 18 / iOS 27 /play bodies in UxPlay #542.
    return {"mightSupportStorePastisKeyRequests": True, "playbackRestrictions": 0,
            "volume": 1.0, "secureConnectionMs": 0, "Start-Position-Seconds": float(start),
            "Content-Location": location, "uuid": item_uuid, "infoMs": 50,
            "streamType": 1, "connectMs": 5, "mediaType": media_type, "authMs": 0,
            "bonjourMs": 0, "referenceRestrictions": 2, "SenderMACAddress": "0A:1B:2C:3D:4E:5F",
            "model": "iPhone17,3", "postAuthMs": 0, "clientBundleID": "com.example.sim",
            "clientProcName": "airplay_sim", "osBuildVersion": "22H355", "rate": 1.0}


def set_properties(ctl):
    # Bodies as pyatv sends them (airplayv2.py:255-271).
    empty_time = {"flags": 0, "value": 0, "epoch": 0, "timescale": 0}
    for prop, value in (("isInterestedInDateRange", True), ("actionAtItemEnd", 0),
                        ("forwardEndTime", empty_time), ("reverseEndTime", empty_time)):
        st, _, body = ctl.bplist("PUT", f"/setProperty?{prop}", {"value": value}, quiet=True)
        reply = plistlib.loads(body) if body else {}
        ok = st.endswith("200 OK") and reply.get("errorCode") == 0
        log(f"ctl: PUT /setProperty?{prop} -> {st} {reply}")
        if not ok:
            problem(f"setProperty {prop}: {st} {reply}")


def playback_info(ctl, quiet=False):
    st, _, body = ctl.send("GET", "/playback-info", quiet=True)
    p = plistlib.loads(body) if body else {}
    if not quiet:
        lr = [(round(r["start"], 1), round(r["duration"], 1)) for r in p.get("loadedTimeRanges", [])]
        sr = [(round(r["start"], 1), round(r["duration"], 1)) for r in p.get("seekableTimeRanges", [])]
        log(f"   playback-info: ready={p.get('readyToPlay')} position={p.get('position', 0):.1f} "
            f"duration={p.get('duration', 0):.1f} rate={p.get('rate')} keepUp={p.get('playbackLikelyToKeepUp')} "
            f"loaded={lr} seekable={sr}")
    return p


def run_script(ctl, script, state):
    for step in [s.strip() for s in script.split(",") if s.strip()]:
        cmd, _, arg = step.partition(":")
        if cmd == "wait":
            end = time.time() + float(arg or 1)
            while time.time() < end:
                state["last"] = playback_info(ctl)
                time.sleep(1)
        elif cmd == "pause":
            ctl.expect(200, "POST", "/rate?value=0.000000")
        elif cmd == "play":
            ctl.expect(200, "POST", "/rate?value=1.000000")
        elif cmd == "seek":
            ctl.expect(200, "POST", f"/scrub?position={float(arg):.6f}")
        elif cmd == "scrubget":
            _, _, body = ctl.expect(200, "GET", "/scrub")
            log("   GET /scrub: " + body.decode().replace("\n", "  "))
        elif cmd == "stop":
            ctl.expect(200, "POST", "/stop")
        elif cmd == "info":
            playback_info(ctl)
        elif cmd == "again":  # the next video: a new /play (new uuid) of the same location, on the same session
            state["item"] = str(uuid.uuid4()).upper()
            ctl.expect(200, "POST", "/play", plistlib.dumps(play_plist(state["location"], 0, state["mediaType"], state["item"]),
                                                             fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
        elif cmd == "cpu":  # cpu:N  iBox's CPU load over N seconds (remux + TLS; while playing)
            a0 = cpu_sample(state["host"], state["api"])
            end = time.time() + float(arg or 10)
            while time.time() < end:
                state["last"] = playback_info(ctl)
                time.sleep(1)
            a1 = cpu_sample(state["host"], state["api"])
            if a0 and a1:
                load = 100 * (a1[0] - a0[0]) / (a1[1] - a0[1])
                log(f"   iBox CPU over {a1[1] - a0[1]:.0f} s: {load:.0f}% of the A4 (max RSS {a1[2] / 1024:.0f} MB)")
                state.setdefault("cpu", []).append(round(load))
        elif cmd == "photo":
            put_photo(ctl, open(arg, "rb").read(), str(uuid.uuid4()).upper())
        elif cmd == "queue":  # Jellyfin style: playlistInsert of a next item after the one playing
            state["queued"] = str(uuid.uuid4()).upper()
            entry = play_plist(state["location"], 0, state["mediaType"], state["queued"])
            ctl.bplist("POST", "/action", {"type": "playlistInsert",
                                           "params": {"afterItem": {"uuid": state["item"]}, "item": entry}})
            log(f"   queued {state['queued'][:8]} after {state['item'][:8]}")
        elif cmd == "hangup":  # the phone leaves without /stop: it closes the event channel
            state["ev"].sock.close()
            log("   event channel closed by the sender")
        elif cmd == "tv":  # what iBox's player shows now
            import json
            with urllib.request.urlopen(f"http://{state['host']}:{state['api']}/api/state", timeout=10) as r:
                p = json.load(r).get("player") or {}
            log(f"   TV: title={p.get('title')!r} position={p.get('position')}")
            state.setdefault("tv", []).append(p.get("title"))
        else:
            problem(f"unknown script step {step}")


def cpu_sample(host, api):
    import json
    try:
        with urllib.request.urlopen(f"http://{host}:{api}/api/debug/airplay?since=999999999", timeout=10) as r:
            h = json.load(r).get("video", {}).get("hls", {})
        return h["cpuSeconds"], h["wall"], h.get("maxRSSKB", 0)
    except Exception:  # noqa: BLE001 - diagnostics only
        return None


def put_photo(ctl, jpg, key, action=None, want=200):
    extra = {"X-Apple-AssetKey": key, "X-Apple-Transition": "Dissolve"}
    if action:
        extra["X-Apple-AssetAction"] = action
    return ctl.expect(want, "PUT", "/photo", jpg if action != "displayCached" else b"", "image/jpeg", extra=extra)


def api_state(host, api):
    import json
    try:
        with urllib.request.urlopen(f"http://{host}:{api}/api/state", timeout=10) as r:
            return json.load(r)
    except Exception:  # noqa: BLE001 - diagnostics only
        return {}


def airplay_last(host, api):
    import json
    try:
        with urllib.request.urlopen(f"http://{host}:{api}/api/debug/airplay?since=999999999", timeout=10) as r:
            return json.load(r).get("video", {}).get("last", {})
    except Exception:  # noqa: BLE001 - diagnostics only
        return {}


def wait_ready(ctl, seconds=25):
    end = time.time() + seconds
    while time.time() < end:
        p = playback_info(ctl, quiet=True)
        if p.get("readyToPlay"):
            return p
        time.sleep(1)
    return {}


def edge_cases(host, port, pk, do_pair, url, api):
    """Protocol corner cases; `url` is a short H.264 MP4 (>= 30 s)."""
    b = lambda o: plistlib.dumps(o, fmt=plistlib.FMT_BINARY)
    bp = "application/x-apple-binary-plist"
    ctl = connect(host, port, "ctl", pk, do_pair)

    log("1. /play bplist without uuid -> 400")
    body = play_plist(url, 0, "file", "x"); del body["uuid"]
    ctl.expect(400, "POST", "/play", b(body), bp)

    log("2. /play with a FairPlay skd:// URL -> 400 and a TV message")
    ctl.expect(400, "POST", "/play", b(play_plist("skd://some-key", 0, "file", str(uuid.uuid4()))), bp)
    log(f"   TV toast: {api_state(host, api).get('toast')}")

    log("3. /play mlhls://localhost/master.m3u8 without a /reverse channel -> 200, then FCUP fails with a TV message")
    ctl.expect(200, "POST", "/play", b(play_plist("mlhls://localhost/master.m3u8", 0, "streaming", str(uuid.uuid4()))), bp)
    time.sleep(8)
    last = airplay_last(host, api)
    log(f"   last item: how={last.get('how')} failure={last.get('failure')!r}")
    if "event channel" not in (last.get("failure") or ""):
        problem(f"FCUP without /reverse should fail with a clear message, got {last}")

    log("4. two /reverse for one session: the second replaces the first")
    r1 = connect(host, port, "rev1", pk, do_pair); r1.sock.settimeout(None)
    r1.expect(101, "POST", "/reverse", extra={"Upgrade": "PTTH/1.0", "Connection": "Upgrade", "X-Apple-Purpose": "event"})
    ev1 = Events(r1)
    r2 = connect(host, port, "rev2", pk, do_pair); r2.sock.settimeout(None)
    r2.expect(101, "POST", "/reverse", extra={"Upgrade": "PTTH/1.0", "Connection": "Upgrade", "X-Apple-Purpose": "event"})
    ev2 = Events(r2)
    item = str(uuid.uuid4()).upper()
    ctl.expect(200, "POST", "/play", b(play_plist(url, 0, "file", item)), bp)
    p = wait_ready(ctl)
    time.sleep(1.5)
    log(f"   events on the old channel: {ev1.states()}  on the new one: {ev2.states()}")
    if ev1.received or "playing" not in ev2.states():
        problem("events should only reach the newest /reverse channel")

    log("5. text/parameters /play (2012 style, Start-Position fraction 0.5, no uuid)")
    text = ("Content-Location: " + url + "\r\nStart-Position: 0.5\r\n").encode()
    ctl.expect(200, "POST", "/play", text, "text/parameters")
    p = wait_ready(ctl)
    time.sleep(3)
    p = playback_info(ctl)
    if not (p.get("duration") and abs(p["position"] - p["duration"] * 0.5) < 6):
        problem(f"Start-Position 0.5 should start near the middle, got {p.get('position')} of {p.get('duration')}")
    ctl.expect(200, "POST", "/stop")

    log("6. pyatv AirPlay 1 style: no session header, session id in the body, no uuid")
    legacy = Conn(host, port, "pyatv", sid=None, ua="MediaControl/1.0")
    sid2 = str(uuid.uuid4())
    legacy.expect(200, "POST", "/play", b({"Content-Location": url, "Start-Position": 0.0, "X-Apple-Session-ID": sid2}), bp)
    p = wait_ready(legacy)
    if not p.get("readyToPlay"):
        problem("pyatv-style /play never became ready")
    legacy.expect(200, "POST", "/scrub?position=20.0")
    time.sleep(3)
    p = playback_info(legacy)
    if abs(p.get("position", 0) - 20) > 5:
        problem(f"scrub without a session header: position {p.get('position')}")
    legacy.expect(200, "POST", "/stop")
    time.sleep(1)
    s = api_state(host, api).get("player")
    log(f"   TV player after /stop: {s and s.get('title')}")

    log("7. another session's /stop and /rate don't touch this session's video")
    item = str(uuid.uuid4()).upper()
    ctl.expect(200, "POST", "/play", b(play_plist(url, 0, "file", item)), bp)
    wait_ready(ctl)
    other = Conn(host, port, "other", sid=str(uuid.uuid4()).upper())
    other.expect(200, "POST", "/rate?value=0.000000")
    other.expect(200, "POST", "/stop")
    p = playback_info(other)
    if p.get("readyToPlay") is not False or len(p) != 1:
        problem(f"another session's /playback-info should be the minimal not-ready form, got {p}")
    time.sleep(1)
    p = playback_info(ctl)
    if not p.get("readyToPlay") or p.get("rate") != 1.0:
        problem(f"the video should still play, got {p}")

    log("8. playlistRemove of an item that is not the one playing is ignored")
    ctl.bplist("POST", "/action", {"type": "playlistRemove", "params": {"item": {"uuid": str(uuid.uuid4()).upper()}}})
    time.sleep(2)
    p = playback_info(ctl)
    if not p.get("readyToPlay") or p.get("rate") != 1.0:
        problem(f"removing another item paused or stopped the video: {p}")
    ctl.expect(200, "POST", "/stop")
    time.sleep(1)
    log(f"   events on the reverse channel: {ev2.states()}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("host")
    ap.add_argument("mode", choices=["info", "play", "insert", "photo", "mlhls", "edge"])
    ap.add_argument("args", nargs="*")
    ap.add_argument("--port", type=int, default=7000)
    ap.add_argument("--start", type=float, default=0.0)
    ap.add_argument("--script", default="wait:15,pause,wait:4,play,wait:3,seek:60,wait:8,scrubget,stop,wait:2")
    ap.add_argument("--no-pair", action="store_true")
    ap.add_argument("--api", type=int, default=8080, help="iBox web API port, for TV-side checks (edge mode)")
    ap.add_argument("--yt", action="store_true", help="mlhls: YouTube-shaped playlists + googlevideo look-alike on this PC")
    ap.add_argument("--gv-port", type=int, default=8766, help="--yt: port of the googlevideo look-alike")
    a = ap.parse_args()
    do_pair = not a.no_pair

    pk, info = receiver_pk(a.host, a.port)
    log(f"receiver: {info.get('name')} {info.get('model')} features={info.get('features', 0):#x} pk={pk.hex()[:16]}…")
    ctl = connect(a.host, a.port, "ctl", pk, do_pair)
    _, _, b = ctl.send("GET", "/server-info")
    if b:
        log(f"   /server-info: {plistlib.loads(b)}")
    if a.mode == "info":
        return finish(None)

    if a.mode == "edge":
        edge_cases(a.host, a.port, pk, do_pair, a.args[0], a.api)
        return finish(None)

    if a.mode == "photo":
        if not a.args:
            sys.exit("photo needs a JPEG file")
        first = open(a.args[0], "rb").read()
        second = open(a.args[1], "rb").read() if len(a.args) > 1 else first
        ctl.expect(200, "GET", "/slideshow-features")
        k1, k2 = str(uuid.uuid4()).upper(), str(uuid.uuid4()).upper()
        log("show photo 1"); put_photo(ctl, first, k1)
        time.sleep(4)
        log("cache photo 2 (cacheOnly)"); put_photo(ctl, second, k2, "cacheOnly")
        time.sleep(1)
        log("display photo 2 from the cache"); put_photo(ctl, b"", k2, "displayCached")
        time.sleep(4)
        log("displayCached of an unknown key -> 412"); put_photo(ctl, b"", "NOT-CACHED", "displayCached", want=412)
        log("display photo 1 again from the cache"); put_photo(ctl, b"", k1, "displayCached")
        time.sleep(3)
        return finish(None)

    ev_conn = connect(a.host, a.port, "rev", pk, do_pair)
    ev_conn.sock.settimeout(None)  # the event channel stays idle for as long as the video plays
    st, _, _ = ev_conn.send("POST", "/reverse", extra={"Upgrade": "PTTH/1.0", "Connection": "Upgrade",
                                                         "X-Apple-Purpose": "event"})
    if " 101 " not in st + " ":
        problem(f"/reverse: {st}")
    mlhls = None
    if a.mode == "mlhls":
        gv = None
        if a.yt:
            gv = f"http://{local_ip_toward(a.host)}:{a.gv_port}"
        mlhls = FakeMlhls(a.args[0], yt=a.yt, gv_base=gv)
        if a.yt:
            googlevideo_server(a.gv_port, mlhls)
            log(f"googlevideo look-alike on {gv}")
        # The phone may answer FCUP on another socket of the session than the one /play used.
        fc = connect(a.host, a.port, "fcup", pk, do_pair)
    events = Events(ev_conn, mlhls, fc if mlhls else ctl)

    item = str(uuid.uuid4()).upper()
    loc = "mlhls://localhost/master.m3u8" if mlhls else a.args[0]
    ctl.expect(200, "POST", "/play", plistlib.dumps(play_plist(loc, a.start, "streaming" if mlhls else "file", item),
                                                     fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
    set_properties(ctl)
    ctl.expect(200, "POST", "/rate?value=1.000000")
    state = {"host": a.host, "api": a.api, "location": loc, "mediaType": "streaming" if mlhls else "file", "item": item,
             "ev": ev_conn}
    try:
        if a.mode == "insert":
            run_script(ctl, "wait:15", state)
            item2 = str(uuid.uuid4()).upper()
            log("switching video: playlistRemove + playlistInsert")
            ctl.bplist("POST", "/action", {"type": "playlistRemove", "params": {"item": {"uuid": item}}})
            entry = play_plist(a.args[1], 0, "file", item2)
            ctl.bplist("POST", "/action", {"type": "playlistInsert", "params": {"item": entry}})
            run_script(ctl, "wait:15,stop,wait:2", state)
        else:
            run_script(ctl, a.script, state)
    except KeyboardInterrupt:
        ctl.send("POST", "/stop")
    if mlhls:
        log(f"FCUP requests answered: {[r for r, _ in mlhls.answered]} -> {[u for _, u in mlhls.answered]}")
        if not mlhls.answered or mlhls.answered[0][1] != "mlhls://localhost/master.m3u8":
            problem("iBox should first ask for mlhls://localhost/master.m3u8 over FCUP")
        if a.yt:
            log(f"googlevideo look-alike served {len(gv_log)} requests, e.g. {gv_log[:3]}")
    hls_report(a.host, a.api)
    return finish(events)


def hls_report(host, api):
    import json
    try:
        with urllib.request.urlopen(f"http://{host}:{api}/api/debug/airplay?since=999999999", timeout=10) as r:
            hls = json.load(r).get("video", {}).get("hls", {})
    except Exception:  # noqa: BLE001 - diagnostics only
        return
    for st in hls.get("streams", []):
        log(f"iBox remux {st['id']}: {st['segments']} segments, {st['segmentsBuilt']} built, last {st['lastBuildMs']} ms, "
            f"{st['fetchedKB']} KB fetched, variant {st['variant'][:90]}")
        for line in st.get("log", [])[-12:]:
            log(f"    {line}")


def finish(events):
    if events is not None:
        log("events received: " + ", ".join(str(s) for s in events.states()))
        if not events.received:
            problem("no event arrived on the reverse channel")
    print("OK" if not problems else f"{len(problems)} PROBLEM(S): " + "; ".join(problems), flush=True)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
