#!/usr/bin/env python3
"""iBox relay: runs on the home server (here an iPad 5 running Debian, next to Jellyfin).

Two jobs for the iPhone 4, whose A4 decoder only takes H.264 Baseline/Main up to
720p30 and whose iOS 6 HLS client chokes on many modern streams:

1. Live conversion.  GET /live/<id>/index.m3u8?u=<stream url>[&ua=..][&ref=..]
   starts ffmpeg on that stream (best variant of an HLS master) and serves an
   HLS stream of 720p (or less) 25/30 fps H.264 Main 3.1 + AAC, 4 s segments.
   One conversion at a time (one TV); it stops 30 s after the last request.

2. Channel lists.  GET /playlist/<cc>.m3u is a cleaned iptv-org list for a
   country: for every channel all known stream addresses are tested and the
   best one is kept (one the iPhone plays directly at >= 360p, else the best
   online one, which iBox then plays through this relay).  Channels with no
   working stream are left out.  Rebuilt daily (systemd timer) or with
   "ibox-relay.py curate fr".  /playlist/<cc>.json is the report.

No third-party Python modules; needs ffmpeg/ffprobe.
"""
import concurrent.futures
import hashlib
import http.server
import json
import os
import re
import shutil
import signal
import socketserver
import subprocess
import sys
import threading
import time
import urllib.parse
import urllib.request

PORT = int(os.environ.get("IBOX_RELAY_PORT", "8097"))
WORK = "/tmp/ibox-relay"
DATA = os.environ.get("IBOX_RELAY_DATA", "/var/lib/ibox-relay")
IDLE_STOP = 30          # seconds without a request before a conversion stops
START_WAIT = 30         # seconds to wait for the first segments
BROWSER_UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

# ---------------------------------------------------------------- helpers

def fetch(url, ua=None, ref=None, timeout=10, limit=2_000_000):
    headers = {"User-Agent": ua or BROWSER_UA}
    if ref:
        headers["Referer"] = ref
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.geturl(), r.read(limit)


def parse_attrs(line):
    attrs = {}
    for m in re.finditer(r'([A-Z0-9-]+)=("[^"]*"|[^,]*)', line.split(":", 1)[1] if ":" in line else line):
        attrs[m.group(1)] = m.group(2).strip('"')
    return attrs


def variants(text, base):
    """[(attrs, absolute url)] of an HLS master playlist, [] for a media playlist."""
    out, lines = [], text.splitlines()
    for i, l in enumerate(lines):
        if l.startswith("#EXT-X-STREAM-INF"):
            a = parse_attrs(l)
            for nxt in lines[i + 1:]:
                nxt = nxt.strip()
                if nxt and not nxt.startswith("#"):
                    out.append((a, urllib.parse.urljoin(base, nxt)))
                    break
    return out


def height_of(a):
    m = re.match(r"(\d+)x(\d+)", a.get("RESOLUTION", ""))
    return int(m.group(2)) if m else 0


def fps_of(a):
    try:
        return float(a.get("FRAME-RATE", "0"))
    except ValueError:
        return 0.0


def a4_codecs_ok(codecs):
    """None = unknown, True/False when CODECS says."""
    if not codecs:
        return None
    for c in codecs.lower().split(","):
        c = c.strip()
        m = re.match(r"avc[13]\.([0-9a-f]{2})[0-9a-f]{2}([0-9a-f]{2})", c)
        if m:
            profiles = ("42", "4d", "64") if LENIENT else ("42", "4d")
            if m.group(1) not in profiles or int(m.group(2), 16) > (40 if LENIENT else 31):
                return False
        elif c.startswith("mp4a.40") or c.startswith("mp4a.6") or c == "mp3":
            continue
        else:
            return False
    return True


def ffprobe(url, ua=None, ref=None, timeout=20):
    cmd = ["ffprobe", "-v", "error", "-rw_timeout", "10000000", "-user_agent", ua or BROWSER_UA]
    if ref:
        cmd += ["-headers", f"Referer: {ref}\r\n"]
    cmd += ["-show_entries", "stream=codec_type,codec_name,profile,level,width,height,avg_frame_rate,r_frame_rate",
            "-of", "json", url]
    try:
        out = subprocess.run(cmd, capture_output=True, timeout=timeout).stdout
        return json.loads(out or b"{}").get("streams", [])
    except Exception:
        return []


def video_info(streams):
    for s in streams:
        if s.get("codec_type") == "video":
            fr = s.get("avg_frame_rate") or s.get("r_frame_rate") or "0/1"
            try:
                n, d = fr.split("/")
                fps = float(n) / float(d) if float(d) else 0.0
            except Exception:
                fps = 0.0
            return {"codec": s.get("codec_name"), "profile": (s.get("profile") or "").lower(), "level": s.get("level") or 0,
                    "height": s.get("height") or 0, "fps": fps}
    return None


# The A4 is specified for H.264 Baseline/Main up to level 3.1, but in practice it also
# decodes many High-profile 720p streams. IBOX_A4_LENIENT=1 (the default) lists those as
# "direct" too; iBox hides any that then fail on the phone.
LENIENT = os.environ.get("IBOX_A4_LENIENT", "1") == "1"


def direct_ok(v):
    if not v or v["codec"] != "h264" or not (0 < v["height"] <= 720) or v["fps"] > 31:
        return False
    if "baseline" in v["profile"] or v["profile"] == "main":
        return 0 < v["level"] <= 31 or (LENIENT and v["level"] <= 40)
    return LENIENT and v["profile"] == "high" and 0 < v["level"] <= 40

# ---------------------------------------------------------------- live conversion

class Job:
    def __init__(self, jid, url, ua, ref):
        self.id, self.url, self.ua, self.ref = jid, url, ua, ref
        self.dir = os.path.join(WORK, jid)
        self.proc = None
        self.last = time.time()
        self.started = time.time()
        self.error = ""

    def source(self):
        """(video url, separate audio url or None): best variant up to 1080p of an HLS
        master (ffmpeg would take the first one), with its audio rendition if separate."""
        try:
            final, body = fetch(self.url, self.ua, self.ref)
            text = body.decode("utf-8", "replace")
            vs = variants(text, final)
            if not vs:
                return final, None
            vs = [v for v in vs if height_of(v[0]) <= 1080] or vs
            vs.sort(key=lambda v: (height_of(v[0]), int(v[0].get("BANDWIDTH", "0") or 0)), reverse=True)
            attrs, vurl = vs[0]
            audio, group = None, attrs.get("AUDIO")
            if group:
                for l in text.splitlines():
                    if l.startswith("#EXT-X-MEDIA") and "TYPE=AUDIO" in l:
                        a = parse_attrs(l)
                        if a.get("GROUP-ID") == group and a.get("URI"):
                            if audio is None or a.get("DEFAULT") == "YES":
                                audio = urllib.parse.urljoin(final, a["URI"])
            return vurl, audio
        except Exception:
            return self.url, None

    def start(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.dir, exist_ok=True)
        src, audio_src = self.source()
        v = video_info(ffprobe(src, self.ua, self.ref, timeout=15)) or {}
        fps = 25 if v.get("fps", 25) > 31 and abs(v.get("fps", 25) - 50) < 3 else (30 if v.get("fps", 25) > 31 else 0)
        vf = "scale=-2:'min(720,ih)':flags=fast_bilinear" + (f",fps={fps}" if fps else "")
        gop = int(round((fps or v.get("fps") or 25) * 2))
        cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-nostdin",
               "-user_agent", self.ua or BROWSER_UA]
        if self.ref:
            cmd += ["-headers", f"Referer: {self.ref}\r\n"]
        cmd += ["-reconnect", "1", "-reconnect_streamed", "1", "-reconnect_delay_max", "4",
                "-fflags", "+genpts+discardcorrupt", "-i", src]
        if audio_src:   # audio in its own rendition
            cmd += ["-user_agent", self.ua or BROWSER_UA]
            if self.ref:
                cmd += ["-headers", f"Referer: {self.ref}\r\n"]
            cmd += ["-reconnect", "1", "-reconnect_streamed", "1", "-i", audio_src]
        cmd += ["-map", "0:v:0", "-map", "1:a:0" if audio_src else "0:a:0?", "-vf", vf,
                "-c:v", "libx264", "-preset", "ultrafast", "-tune", "zerolatency", "-profile:v", "main", "-level", "3.1",
                "-pix_fmt", "yuv420p", "-b:v", "2200k", "-maxrate", "2600k", "-bufsize", "5200k",
                "-g", str(gop), "-keyint_min", str(gop), "-sc_threshold", "0",
                "-c:a", "aac", "-b:a", "128k", "-ac", "2", "-ar", "48000",
                "-f", "hls", "-hls_time", "4", "-hls_list_size", "6",
                "-hls_start_number_source", "epoch",   # sequence numbers only grow across restarts
                "-hls_flags", "delete_segments+omit_endlist",
                "-hls_segment_filename", os.path.join(self.dir, "seg%05d.ts"),
                os.path.join(self.dir, "index.m3u8")]
        log = open(os.path.join(self.dir, "ffmpeg.log"), "wb")
        self.proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=log, start_new_session=True)

    def alive(self):
        return self.proc is not None and self.proc.poll() is None

    def stop(self):
        if self.proc and self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGTERM)
                self.proc.wait(5)
            except Exception:
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except Exception:
                    pass
        shutil.rmtree(self.dir, ignore_errors=True)

    def ready(self):
        p = os.path.join(self.dir, "index.m3u8")
        if not os.path.exists(p):
            return False
        with open(p) as f:
            return f.read().count("#EXTINF") >= 2


JOBS = {}
LOCK = threading.Lock()


def job_for(jid, url, ua, ref):
    with LOCK:
        job = JOBS.get(jid)
        if job and job.alive():
            job.last = time.time()
            return job
        for other in list(JOBS.values()):   # one TV: one conversion at a time
            other.stop()
        JOBS.clear()
        job = Job(jid, url, ua, ref)
        job.start()
        JOBS[jid] = job
        return job


def reaper():
    while True:
        time.sleep(5)
        with LOCK:
            for jid, job in list(JOBS.items()):
                if time.time() - job.last > IDLE_STOP or not job.alive():
                    job.stop()
                    del JOBS[jid]

# ---------------------------------------------------------------- channel lists

def parse_m3u(text):
    out, pending = [], None
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("#EXTINF"):
            name = line.rsplit(",", 1)[-1].strip()
            attrs = dict(re.findall(r'([a-zA-Z-]+)="([^"]*)"', line))
            pending = {"name": name, "attrs": attrs, "ua": attrs.get("http-user-agent"), "ref": attrs.get("http-referrer")}
        elif line.startswith("#EXTVLCOPT:") and pending is not None:
            k, _, v = line[11:].partition("=")
            if k.lower() == "http-user-agent":
                pending["ua"] = v
            elif k.lower() in ("http-referrer", "http-referer"):
                pending["ref"] = v
        elif line and not line.startswith("#"):
            c = pending or {"name": line.rsplit("/", 1)[-1], "attrs": {}}
            c["url"] = line
            out.append(c)
            pending = None
    return out


def test_stream(url, ua=None, ref=None):
    """{'mode': 'direct'|'convert'|None, 'height', 'note'}"""
    try:
        final, body = fetch(url, ua, ref, timeout=10)
    except Exception as e:
        return {"mode": None, "height": 0, "note": f"unreachable: {e.__class__.__name__}"}
    text = body[:400000].decode("utf-8", "replace")
    if "#EXTM3U" not in text[:2000]:
        streams = ffprobe(url, ua, ref)     # progressive / raw TS
        v = video_info(streams)
        if not v:
            return {"mode": None, "height": 0, "note": "no video"}
        return {"mode": "direct" if direct_ok(v) and v["height"] >= 360 else "convert", "height": v["height"], "note": f"{v['codec']} {v['height']}p"}
    if "#EXT-X-MAP" in text and not variants(text, final):
        return {"mode": "convert", "height": 0, "note": "fMP4 (iOS 10+)"}
    vs = variants(text, final)
    if not vs:
        vs = [({}, final)]
    best_direct, best_any = None, None
    for a, vurl in vs:
        h, fps, ok = height_of(a), fps_of(a), a4_codecs_ok(a.get("CODECS"))
        if ok and 360 <= h <= 720 and fps <= 31 and (not best_direct or h > height_of(best_direct[0])):
            best_direct = (a, vurl)
        if not best_any or h > height_of(best_any[0]):
            best_any = (a, vurl)
    probe_target = best_direct or best_any
    v = video_info(ffprobe(probe_target[1], ua, ref))
    if not v:
        return {"mode": None, "height": 0, "note": "playlist but no playable segments"}
    note = f"{v['codec']} {v['profile']} {v['height']}p{int(v['fps'])}"
    if direct_ok(v):
        if v["height"] >= 360:
            return {"mode": "direct", "height": v["height"], "note": note}
        # only a low-quality variant suits the A4: convert a better one if there is one
        if best_any is not probe_target and height_of(best_any[0]) >= 480:
            return {"mode": "convert", "height": height_of(best_any[0]), "note": f"{note}, converting the {height_of(best_any[0])}p variant"}
        return {"mode": "direct", "height": v["height"], "note": note + " (no better variant)"}
    return {"mode": "convert", "height": v["height"], "note": note}


def curate(cc):
    os.makedirs(DATA, exist_ok=True)
    _, body = fetch(f"https://iptv-org.github.io/iptv/countries/{cc}.m3u", timeout=30, limit=20_000_000)
    base = parse_m3u(body.decode("utf-8", "replace"))
    try:
        _, sj = fetch("https://iptv-org.github.io/api/streams.json", timeout=60, limit=200_000_000)
        streams = json.loads(sj)
    except Exception:
        streams = []
    alt = {}
    for s in streams:
        if s.get("channel") and s.get("url"):
            alt.setdefault(s["channel"], []).append({"url": s["url"], "ua": s.get("user_agent"), "ref": s.get("referrer")})
    # one entry per channel (tvg-id without @feed), keeping the playlist's order
    channels, index = [], {}
    for c in base:
        cid = c["attrs"].get("tvg-id", "").split("@")[0] or c["name"]
        if cid in index:
            channels[index[cid]]["cands"].append({"url": c["url"], "ua": c.get("ua"), "ref": c.get("ref")})
            continue
        index[cid] = len(channels)
        c["cid"] = cid
        c["cands"] = [{"url": c["url"], "ua": c.get("ua"), "ref": c.get("ref")}]
        channels.append(c)
    for c in channels:
        for a in alt.get(c["cid"], []):
            if a["url"] not in [x["url"] for x in c["cands"]]:
                c["cands"].append(a)
        c["cands"] = c["cands"][:6]

    def evaluate(c):
        results = []
        for cand in c["cands"]:
            r = test_stream(cand["url"], cand.get("ua"), cand.get("ref"))
            r.update(cand)
            results.append(r)
            if r["mode"] == "direct" and r["height"] >= 576:
                break   # good enough, save time
        # direct at >= 360p, else a stream to convert, else direct below 360p (better than nothing)
        good = [r for r in results if r["mode"] == "direct" and r["height"] >= 360]
        conv = [r for r in results if r["mode"] == "convert"]
        low = [r for r in results if r["mode"] == "direct"]
        pick = max(good or conv or low, key=lambda r: r["height"]) if (good or conv or low) else None
        return c, pick, results

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        done = list(ex.map(evaluate, channels))

    lines, report = ["#EXTM3U"], {"country": cc, "built": time.strftime("%Y-%m-%d %H:%M"), "channels": []}
    for c, pick, results in done:
        report["channels"].append({"name": c["name"], "id": c["cid"], "pick": pick and {k: pick[k] for k in ("url", "mode", "height", "note")},
                                   "tested": [{k: r[k] for k in ("url", "mode", "height", "note")} for r in results]})
        if not pick:
            continue
        a = dict(c["attrs"])
        a.pop("http-user-agent", None)
        a.pop("http-referrer", None)
        if pick.get("ua"):
            a["http-user-agent"] = pick["ua"]
        if pick.get("ref"):
            a["http-referrer"] = pick["ref"]
        a["ibox-mode"] = pick["mode"]
        attrs = " ".join(f'{k}="{v}"' for k, v in a.items())
        lines.append(f"#EXTINF:-1 {attrs},{c['name']}")
        lines.append(pick["url"])
    tmp = os.path.join(DATA, f"{cc}.m3u.tmp")
    with open(tmp, "w") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, os.path.join(DATA, f"{cc}.m3u"))
    with open(os.path.join(DATA, f"{cc}.json"), "w") as f:
        json.dump(report, f, indent=1)
    kept = sum(1 for _, p, _ in done if p)
    print(f"{cc}: {kept}/{len(done)} channels kept "
          f"({sum(1 for _, p, _ in done if p and p['mode'] == 'direct')} direct, "
          f"{sum(1 for _, p, _ in done if p and p['mode'] == 'convert')} converted)")

# ---------------------------------------------------------------- HTTP

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass

    def send(self, code, body, ctype="text/plain", extra=None):
        data = body if isinstance(body, bytes) else body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Access-Control-Allow-Origin", "*")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)

    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        parts = [p for p in u.path.split("/") if p]
        try:
            if parts == ["status"]:
                with LOCK:
                    jobs = [{"id": j.id, "url": j.url, "alive": j.alive(), "age": int(time.time() - j.started)} for j in JOBS.values()]
                return self.send(200, json.dumps({"jobs": jobs}), "application/json")
            if len(parts) == 2 and parts[0] == "playlist":
                path = os.path.join(DATA, os.path.basename(parts[1]))
                if not os.path.exists(path):
                    return self.send(404, "no such list (run: ibox-relay.py curate <cc>)")
                with open(path, "rb") as f:
                    ctype = "application/json" if path.endswith(".json") else "audio/x-mpegurl"
                    return self.send(200, f.read(), ctype)
            if len(parts) == 3 and parts[0] == "live":
                jid, name = re.sub(r"[^a-zA-Z0-9]", "", parts[1])[:40], parts[2]
                if name == "index.m3u8":
                    url = (q.get("u") or [""])[0]
                    if not url:
                        with LOCK:
                            job = JOBS.get(jid)
                        if not job:
                            return self.send(404, "unknown stream")
                    else:
                        job = job_for(jid, url, (q.get("ua") or [None])[0], (q.get("ref") or [None])[0])
                    job.last = time.time()
                    deadline = time.time() + START_WAIT
                    while not job.ready() and time.time() < deadline and job.alive():
                        time.sleep(0.3)
                    if not job.ready():
                        tail = ""
                        try:
                            with open(os.path.join(job.dir, "ffmpeg.log"), "rb") as f:
                                tail = f.read()[-400:].decode("utf-8", "replace")
                        except Exception:
                            pass
                        return self.send(502, f"conversion did not start: {tail}")
                    with open(os.path.join(job.dir, "index.m3u8"), "rb") as f:
                        return self.send(200, f.read(), "application/vnd.apple.mpegurl")
                if re.fullmatch(r"seg\d+\.ts", name):
                    with LOCK:
                        job = JOBS.get(jid)
                    if job:
                        job.last = time.time()
                    path = os.path.join(WORK, jid, name)
                    for _ in range(20):           # a segment listed but still being written
                        if os.path.exists(path):
                            break
                        time.sleep(0.25)
                    if not os.path.exists(path):
                        return self.send(404, "gone")
                    with open(path, "rb") as f:
                        return self.send(200, f.read(), "video/mp2t")
            return self.send(404, "not found")
        except (BrokenPipeError, ConnectionResetError):
            pass


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def main():
    if len(sys.argv) >= 3 and sys.argv[1] == "curate":
        # ibox-relay.py curate fr [de ...] [--out DIR]   (works on any machine with ffprobe)
        global DATA
        args = sys.argv[2:]
        if "--out" in args:
            i = args.index("--out")
            DATA = args[i + 1]
            del args[i:i + 2]
        for cc in args:
            curate(cc.lower())
        return
    os.makedirs(WORK, exist_ok=True)
    threading.Thread(target=reaper, daemon=True).start()
    Server(("0.0.0.0", PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
