#!/usr/bin/env python3
"""Checks iBox's AirPlay receiver (port 7000) the way an iOS sender talks to it:
GET /info (with and without the txtAirPlay qualifier, and the Bluetooth-LE form),
GET /server-info, and the legacy pairing (32-byte pair-setup, two-step pair-verify)
in RTSP/1.0 AND HTTP/1.1 framing. The receiver's signature is checked with the
`cryptography` package, our client signature must be accepted, a forged one rejected.
Then the limits: mirroring SETUP refused, oversized bodies refused unread, NaN and
malformed FCUP answers harmless, polls counted instead of logged, and a /reverse event
channel kept when more sockets than the cap are opened.

  python -I tools/airplay_pair_test.py 192.168.1.128 [--port 7000] [--api 8080]

Exit status 0 when every check passed.
"""
import argparse
import hashlib
import json
import plistlib
import socket
import sys
import time
import urllib.request
import uuid

from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.exceptions import InvalidSignature

SESSION = str(uuid.uuid4())
RAW = serialization.Encoding.Raw, serialization.PublicFormat.Raw
failures = 0


def check(what, ok, detail=""):
    global failures
    print(f"  {'ok  ' if ok else 'FAIL'} {what}{('  ' + detail) if detail else ''}")
    if not ok:
        failures += 1
    return ok


class Conn:
    def __init__(self, host, port, proto):
        self.sock = socket.create_connection((host, port), timeout=10)
        self.f = self.sock.makefile("rb")
        self.proto = proto
        self.cseq = 0

    def request(self, method, path, body=b"", ctype=None, cseq=True, extra=None):
        lines = [f"{method} {path} {self.proto}"]
        if cseq and self.proto.startswith("RTSP"):
            self.cseq += 1
            lines.append(f"CSeq: {self.cseq}")
        lines += ["User-Agent: AirPlay/870.14.1", "X-Apple-Device-ID: 0x0a1b2c3d4e5f",
                  f"X-Apple-Session-ID: {SESSION}",
                  f"Content-Length: {len(body)}"]
        if ctype:
            lines.append(f"Content-Type: {ctype}")
        lines += [f"{k}: {v}" for k, v in (extra or {}).items()]
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode() + body)
        return self.response()

    def response(self):
        status = self.f.readline().decode("latin1").rstrip("\r\n")
        if not status:
            return None, {}, b""
        headers = {}
        while True:
            line = self.f.readline().decode("latin1").rstrip("\r\n")
            if not line:
                break
            k, _, v = line.partition(":")
            headers[k.strip().lower()] = v.strip()
        n = int(headers.get("content-length", "0") or 0)
        body = self.f.read(n) if n else b""
        return status, headers, body

    def closed_by_peer(self):
        try:
            self.sock.settimeout(3)
            return self.sock.recv(1) == b""
        except ConnectionResetError:
            return True
        except socket.timeout:
            return False

    def close(self):
        self.sock.close()


def parse_txt(data):
    out, i = {}, 0
    while i < len(data):
        n = data[i]
        k, _, v = data[i + 1:i + 1 + n].decode().partition("=")
        out[k] = v
        i += 1 + n
    return out


def test_info(host, port):
    print("GET /info (RTSP/1.0)")
    c = Conn(host, port, "RTSP/1.0")
    q = plistlib.dumps({"qualifier": ["txtAirPlay"]}, fmt=plistlib.FMT_BINARY)
    st, h, body = c.request("GET", "/info", q, "application/x-apple-binary-plist")
    check("qualifier request answered 200 in RTSP/1.0", st == "RTSP/1.0 200 OK", st)
    check("CSeq echoed", h.get("cseq") == "1", h.get("cseq", "missing"))
    check("Server: AirTunes/220.68", h.get("server") == "AirTunes/220.68", h.get("server", ""))
    info = plistlib.loads(body)
    check("qualifier reply holds only txtAirPlay", list(info) == ["txtAirPlay"], str(list(info)))
    txt = parse_txt(info.get("txtAirPlay", b""))
    print("     txtAirPlay:", txt)

    st, h, body = c.request("GET", "/info")
    check("full /info on the same (persistent) socket", st == "RTSP/1.0 200 OK" and h.get("cseq") == "2", st)
    full = plistlib.loads(body)
    for key in ("deviceID", "macAddress", "pk", "features", "name", "pi", "vv", "statusFlags", "model",
                "sourceVersion", "displays", "audioFormats", "audioLatencies", "initialVolume"):
        check(f"/info has {key}", key in full)
    check("pk is 32 bytes and matches TXT pk", isinstance(full.get("pk"), bytes) and full["pk"].hex() == txt.get("pk"))
    check("features match TXT", f"0x{full.get('features', 0) & 0xFFFFFFFF:X},0x{full.get('features', 0) >> 32:X}" == txt.get("features"),
          f"{full.get('features', 0):#x} vs {txt.get('features')}")
    check("deviceID matches TXT deviceid", full.get("deviceID") == txt.get("deviceid"))
    print("     /info:", {k: (v.hex() if isinstance(v, bytes) else v) for k, v in full.items()
                          if k not in ("audioFormats", "audioLatencies", "displays")})
    c.close()

    print("GET /info, Bluetooth-LE form (no CSeq, qualifier in the URL)")
    c = Conn(host, port, "RTSP/1.0")
    st, h, body = c.request("GET", "/info?txtAirPlay&txtRAOP", cseq=False)
    ble = plistlib.loads(body) if body else {}
    check("answered without CSeq", st == "RTSP/1.0 200 OK" and "cseq" not in h, st)
    check("has txtAirPlay, txtRAOP and the basic keys, no displays",
          {"txtAirPlay", "txtRAOP", "pk", "deviceID"} <= set(ble) and "displays" not in ble, str(sorted(ble)))
    if "txtRAOP" in ble:
        print("     txtRAOP:", parse_txt(ble["txtRAOP"]))
    c.close()
    return full


def test_server_info(host, port):
    print("GET /server-info (HTTP/1.1)")
    c = Conn(host, port, "HTTP/1.1")
    st, h, body = c.request("GET", "/server-info")
    check("200 in HTTP/1.1", st == "HTTP/1.1 200 OK", st)
    check("XML plist content type", h.get("content-type") == "text/x-apple-plist+xml", h.get("content-type", ""))
    si = plistlib.loads(body)
    print("     /server-info:", si)
    check("has features/deviceid/srcvers", {"features", "deviceid", "srcvers", "macAddress", "model"} <= set(si))
    c.close()


def aes_ctr(shared):
    key = hashlib.sha512(b"Pair-Verify-AES-Key" + shared).digest()[:16]
    iv = hashlib.sha512(b"Pair-Verify-AES-IV" + shared).digest()[:16]
    return Cipher(algorithms.AES(key), modes.CTR(iv)).encryptor()


def test_pairing(host, port, proto, server_pk, forge=False):
    label = f"pairing in {proto}" + (" with a forged client signature" if forge else "")
    print(label)
    c = Conn(host, port, proto)
    ok_status = f"{proto} 200 OK"
    ed = Ed25519PrivateKey.generate()
    ed_pub = ed.public_key().public_bytes(*RAW)
    xk = X25519PrivateKey.generate()
    x_pub = xk.public_key().public_bytes(*RAW)
    step1 = b"\x01\x00\x00\x00" + x_pub + ed_pub

    st, h, body = c.request("POST", "/pair-verify", step1, "application/octet-stream")
    check("pair-verify before pair-setup: empty 200", st == ok_status and body == b"", f"{st} {len(body)} bytes")

    st, h, body = c.request("POST", "/pair-setup", ed_pub, "application/octet-stream")
    check("pair-setup: 32-byte reply", st == ok_status and len(body) == 32, f"{st} {len(body)} bytes")
    check("pair-setup key == /info pk", body == server_pk)

    st, h, body = c.request("POST", "/pair-verify", step1, "application/octet-stream")
    if not check("pair-verify step 1: 96-byte reply", st == ok_status and len(body) == 96, f"{st} {len(body)} bytes"):
        c.close()
        return
    server_x = body[:32]
    shared = xk.exchange(X25519PublicKey.from_public_bytes(server_x))
    ctr = aes_ctr(shared)
    server_sig = ctr.update(body[32:])
    try:
        Ed25519PublicKey.from_public_bytes(server_pk).verify(server_sig, server_x + x_pub)
        check("receiver's signature over serverX||clientX is valid", True)
    except InvalidSignature:
        check("receiver's signature over serverX||clientX is valid", False)

    my_sig = bytearray(ed.sign(x_pub + server_x))
    if forge:
        my_sig[10] ^= 0x40
    step2 = b"\x00\x00\x00\x00" + ctr.update(bytes(my_sig))  # same key stream, continued
    st, h, body = c.request("POST", "/pair-verify", step2, "application/octet-stream")
    if forge:
        check("forged signature rejected (not 200)", st is not None and st != ok_status, str(st))
        check("connection closed after the rejection", c.closed_by_peer())
    else:
        check("pair-verify step 2 accepted: empty 200", st == ok_status and body == b"", f"{st} {len(body)} bytes")
        st, h, body = c.request("GET", "/info")
        check("socket still usable after pairing", st == ok_status, str(st))
    c.close()


def test_misc(host, port):
    print("other endpoints")
    c = Conn(host, port, "RTSP/1.0")
    st, h, _ = c.request("OPTIONS", "*")
    check("RTSP OPTIONS lists methods", st == "RTSP/1.0 200 OK" and "SETUP" in h.get("public", ""), h.get("public", ""))
    # FairPlay v3 handshake, as AirPlay 1015.x sends it: phase 1 (mode in byte 14), then phase 2.
    st, h, body = c.request("POST", "/fp-setup", b"\x46\x50\x4c\x59\x03\x01\x01\x00\x00\x00\x00\x04\x02\x00\x02\xbb",
                            "application/octet-stream")
    check("fp-setup phase 1 -> 142-byte FPLY reply", st == "RTSP/1.0 200 OK" and len(body) == 142 and body[:4] == b"FPLY", f"{st} {len(body)}")
    req2 = b"FPLY\x03\x01\x03\x00\x00\x00\x00\x98" + bytes(range(132)) + bytes(range(200, 220))
    st, h, body = c.request("POST", "/fp-setup", req2, "application/octet-stream")
    check("fp-setup phase 2 -> 32 bytes ending with the request's last 20",
          st == "RTSP/1.0 200 OK" and len(body) == 32 and body[12:] == req2[144:], f"{st} {len(body)}")
    st, h, body = c.request("POST", "/fp-setup", b"FPLY" + bytes(20), "application/octet-stream")
    check("fp-setup with an unknown body -> 400", st == "RTSP/1.0 400 Bad Request", str(st))
    st, h, body = c.request("GET_PARAMETER", "rtsp://ibox/1", b"volume\r\n", "text/parameters")
    check("GET_PARAMETER volume", st == "RTSP/1.0 200 OK" and body.startswith(b"volume:"), f"{st} {body!r}")
    c.close()
    c = Conn(host, port, "HTTP/1.1")
    st, h, _ = c.request("POST", "/fp-setup2", b"FPLY\x02" + bytes(11), "application/octet-stream")
    check("fp-setup2 -> 421", st == "HTTP/1.1 421 Misdirected Request", str(st))
    st, h, _ = c.request("POST", "/feedback")
    check("POST /feedback -> 200", st == "HTTP/1.1 200 OK", str(st))
    st, h, _ = c.request("GET", "/no-such-thing")
    check("unknown request -> logged empty 200", st == "HTTP/1.1 200 OK" and h.get("content-length") == "0", str(st))
    c.close()


def api_json(host, api_port, path="/api/debug/airplay"):
    with urllib.request.urlopen(f"http://{host}:{api_port}{path}", timeout=10) as r:
        return json.load(r)


def test_hardening(host, port, api_port):
    """What a misbehaving LAN client (or an unlucky phone) must not break."""
    print("refusals and limits")
    c = Conn(host, port, "RTSP/1.0")
    q = plistlib.dumps({"isScreenMirroringSession": True}, fmt=plistlib.FMT_BINARY)
    st, h, _ = c.request("SETUP", "rtsp://ibox/1", q, "application/x-apple-binary-plist")
    check("mirroring SETUP refused (501, so iOS fails fast)", st == "RTSP/1.0 501 Not Implemented", str(st))
    # The session SETUP iOS 27 (AirPlay 1015.x) opens every session with: no streams,
    # combinedGetInfoWithControlSetup -> the receiver description, a timing port, eventPort 0.
    tsock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    tsock.bind(("", 0))
    tsock.settimeout(5)
    q = plistlib.dumps({"et": 32, "timingProtocol": "NTP", "timingPort": tsock.getsockname()[1],
                        "combinedGetInfoWithControlSetup": True, "eiv": bytes(16), "ekey": b"FPLY" + bytes(68),
                        "sessionUUID": "11111111-2222-3333-4444-555555555555", "sourceVersion": "1015.5.1"},
                       fmt=plistlib.FMT_BINARY)
    st, h, body = c.request("SETUP", "rtsp://ibox/2", q, "application/x-apple-binary-plist")
    r = plistlib.loads(body) if body else {}
    check("session SETUP -> 200 with receiver info, timingPort and eventPort 0",
          st == "RTSP/1.0 200 OK" and r.get("timingPort", 0) > 0 and r.get("eventPort") == 0
          and "deviceID" in r and "features" in r and "displays" in r, f"{st} {sorted(r)}")
    try:
        pkt, src = tsock.recvfrom(64)
        check("NTP timing request sent to the phone's timingPort", len(pkt) == 32 and pkt[:2] == b"\x80\xd2", pkt[:4].hex())
    except socket.timeout:
        check("NTP timing request sent to the phone's timingPort", False, "nothing within 5 s")
    tsock.close()
    c.close()

    for method, path, length in (("POST", "/play", 3_000_000), ("PUT", "/photo", 40_000_000)):
        c = Conn(host, port, "HTTP/1.1")
        c.sock.sendall(f"{method} {path} HTTP/1.1\r\nX-Apple-Session-ID: {SESSION}\r\nContent-Length: {length}\r\n\r\n".encode())
        st, h, _ = c.response()
        check(f"{method} {path} with a {length // 1_000_000} MB body -> 413, unread", st == "HTTP/1.1 413 Request Entity Too Large", str(st))
        check("  and the socket closed", c.closed_by_peer())
        c.close()

    if not api_port:
        return
    # NaN in a plist body must not break the JSON trace; a malformed FCUP answer must
    # not leave the FCUP lock taken (the debug page would then hang the TV's main thread).
    c = Conn(host, port, "HTTP/1.1")
    st, _, _ = c.request("POST", "/action", plistlib.dumps({"type": "nanTest", "params": {"x": float("nan")}}, fmt=plistlib.FMT_BINARY),
                         "application/x-apple-binary-plist")
    check("plist with NaN accepted", st == "HTTP/1.1 200 OK", str(st))
    bad = {"type": "unhandledURLResponse", "params": {"FCUP_Response_RequestID": [1, 2], "FCUP_Response_URL": "x"}}
    st, _, _ = c.request("POST", "/action", plistlib.dumps(bad, fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
    check("FCUP answer with an array RequestID -> 200", st == "HTTP/1.1 200 OK", str(st))
    try:
        d = api_json(host, api_port)
        check("trace still readable (NaN, bad FCUP answer)", "log" in d)
    except Exception as e:  # noqa: BLE001
        check("trace still readable (NaN, bad FCUP answer)", False, str(e))
        return

    # Polls are counted, not logged, after the first few.
    before = d.get("polls", {}).get("GET /playback-info", {}).get("count", 0)
    since = d["log"][-1]["seq"] if d["log"] else 0
    for _ in range(8):
        c.request("GET", "/playback-info")
    c.close()
    d = api_json(host, api_port, f"/api/debug/airplay?since={since}")
    after = d.get("polls", {}).get("GET /playback-info", {}).get("count", 0)
    logged = sum(1 for e in d["log"] if e.get("uri") == "/playback-info")
    check("8 playback-info polls counted", after - before == 8, f"{before} -> {after}")
    check("at most 3 of them in the ring", logged <= 3, f"{logged} logged")

    # Eviction never takes the event channel: open /reverse, then more sockets than the cap.
    rev = Conn(host, port, "HTTP/1.1")
    rev.sock.sendall(f"POST /reverse HTTP/1.1\r\nUpgrade: PTTH/1.0\r\nConnection: Upgrade\r\nX-Apple-Purpose: event\r\n"
                     f"Content-Length: 0\r\nX-Apple-Session-ID: {SESSION}\r\n\r\n".encode())
    st, _, _ = rev.response()
    check("POST /reverse -> 101", st is not None and " 101 " in st, str(st))
    others = []
    for _ in range(30):
        o = Conn(host, port, "RTSP/1.0")
        o.request("GET", "/info", plistlib.dumps({"qualifier": ["txtAirPlay"]}, fmt=plistlib.FMT_BINARY), "application/x-apple-binary-plist")
        others.append(o)
    time.sleep(1)  # evicted sockets leave the list once their thread has closed them
    d = api_json(host, api_port)
    reverse_alive = any(x.get("takenOver") and x.get("session") == SESSION for x in d["connections"])
    evicted = sum(1 for e in d["log"] if e.get("event") == "evicted")
    check("event channel survives 30 more sockets", reverse_alive)
    check("live connections capped near 24", len(d["connections"]) <= 26, f"{len(d['connections'])} listed, {evicted} evictions in the ring")
    for o in others:
        o.close()
    rev.close()


def show_trace(host, api_port, since):
    print(f"trace from http://{host}:{api_port}/api/debug/airplay (since #{since})")
    with urllib.request.urlopen(f"http://{host}:{api_port}/api/debug/airplay?since={since}", timeout=10) as r:
        d = json.load(r)
    for e in d["log"]:
        if "event" in e:
            print(f"   #{e['seq']:<4} sock {e['sock']:<3} {e['event']}")
        else:
            body = e.get("bodyPlist") or e.get("bodyText") or (e.get("bodyHex", "")[:24] + "…" if e.get("bodyHex") else "")
            print(f"   #{e['seq']:<4} sock {e['sock']:<3} {e['proto']:<8} {e['method']:<13} {e['uri']:<28} -> {e['status']}"
                  f"  body {e['bodyLength']}  reply {e['replyLength']}  {json.dumps(body)[:60] if body else ''}")
    check("trace has entries for this run", any("method" in e for e in d["log"]))
    check("trace logged both framings", {e.get("proto") for e in d["log"]} >= {"RTSP/1.0", "HTTP/1.1"})
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("host")
    ap.add_argument("--port", type=int, default=7000)
    ap.add_argument("--api", type=int, default=8080, help="iBox web API port (0 = skip the trace)")
    args = ap.parse_args()

    since = 0
    if args.api:
        try:
            with urllib.request.urlopen(f"http://{args.host}:{args.api}/api/debug/airplay", timeout=10) as r:
                log = json.load(r)["log"]
                since = log[-1]["seq"] if log else 0
        except Exception as e:  # noqa: BLE001 - only a diagnostic
            print("cannot read the trace API:", e)
            args.api = 0

    full = test_info(args.host, args.port)
    test_server_info(args.host, args.port)
    pk = full.get("pk", b"")
    test_pairing(args.host, args.port, "RTSP/1.0", pk)
    test_pairing(args.host, args.port, "HTTP/1.1", pk)
    test_pairing(args.host, args.port, "RTSP/1.0", pk, forge=True)
    test_misc(args.host, args.port)
    test_hardening(args.host, args.port, args.api)
    if args.api:
        show_trace(args.host, args.api, since)
    print("ALL PASSED" if not failures else f"{failures} FAILED")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
