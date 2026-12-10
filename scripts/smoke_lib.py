"""Backends and socket clients shared by scripts/smoke.sh.

Usage: python3 smoke_lib.py <command> [args...]; see the functions below.
"""
import errno
import json
import os
import re
import socket
import subprocess
import sys
import threading
import time


def read_line(s):
    line = b""
    while not line.endswith(b"\n"):
        ch = s.recv(1)
        if not ch:
            break
        line += ch
    return line


def read_to_eof(s):
    resp = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            return resp
        resp += chunk


def handshake(port, sid, grant, timeout=10):
    """Opens a raw tunnel-port connection; returns (socket, first reply line)."""
    s = socket.create_connection(("127.0.0.1", int(port)), timeout=timeout)
    s.sendall(f"DOOR-V1 {sid} {grant}\n".encode())
    return s, read_line(s)


def door_kill(bin_path, sid):
    out = subprocess.check_output([bin_path, "sessions", "kill", sid], env=dict(os.environ, PATH="/nonexistent"), text=True)
    assert "terminated" in out, f"unexpected kill output: {out}"


def cmd_ports(n):
    """Prints N distinct ports that are free on 127.0.0.1 for both TCP and UDP (and on ::1 for
    TCP, where the host has IPv6 loopback). They are all held until every one is found, so they
    differ from each other. Another process can still take one before smoke.sh binds it, but
    the kernel hands out these ports in a random order, so two runs at once rarely collide."""
    held, ports = [], []
    while len(ports) < int(n):
        t = socket.socket()
        t.bind(("127.0.0.1", 0))
        port = t.getsockname()[1]
        held.append(t)
        try:
            u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            held.append(u)
            u.bind(("127.0.0.1", port))
        except OSError:
            continue
        try:
            t6 = socket.socket(socket.AF_INET6)
            held.append(t6)
            t6.bind(("::1", port))
        except OSError as e:
            if e.errno == errno.EADDRINUSE:
                continue
        ports.append(port)
    print(" ".join(str(p) for p in ports))
    for s in held:
        s.close()


# --- backends -------------------------------------------------------------------------------

def serve_tcp(host, port, handler):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((host, int(port)))
    s.listen(16)
    while True:
        c, _ = s.accept()

        def one(c=c):
            try:
                handler(c)
            except Exception:
                pass
            c.close()

        threading.Thread(target=one, daemon=True).start()


def cmd_echo(host, port, prefix):
    """TCP echo: answers the first read with PREFIX + data, then closes."""
    def handler(c):
        data = c.recv(4096)
        if data:
            c.sendall(prefix.encode() + data)
    serve_tcp(host, port, handler)


def cmd_hold(port):
    """TCP hold: sends READY and keeps the connection until the peer closes it."""
    def handler(c):
        c.sendall(b"READY\n")
        while c.recv(1024):
            pass
    serve_tcp("127.0.0.1", port, handler)


def cmd_udp_echo(port):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(("127.0.0.1", int(port)))
    while True:
        data, peer = s.recvfrom(65535)
        s.sendto(b"UDP-ECHO:" + data, peer)


def cmd_fake_gateway(port, capture):
    """A plain-TCP "gateway" that records whatever a connector sends it."""
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", int(port)))
    s.listen(4)
    with open(capture, "ab") as f:
        while True:
            c, _ = s.accept()
            c.sendall(b"OK fake 10\n")
            c.settimeout(3)
            try:
                f.write(c.recv(4096))
                f.flush()
            except Exception:
                pass
            c.close()


# --- clients ----------------------------------------------------------------------------------

def cmd_can_connect(host, port):
    """Prints yes when a TCP connection to HOST:PORT is accepted, else no."""
    try:
        socket.create_connection((host, int(port)), timeout=5).close()
        print("yes")
    except OSError:
        print("no")


def cmd_send(port, msg):
    """One TCP connection to 127.0.0.1:PORT: prints the reply ("" when refused or reset)."""
    resp = b""
    try:
        s = socket.create_connection(("127.0.0.1", int(port)), timeout=10)
        s.sendall(msg.encode())
        resp = read_to_eof(s)
        s.close()
    except OSError:
        pass
    print(resp.decode())


def cmd_tunnel_echo(port, sid, grant, msg):
    """Handshake on the tunnel port (must be OK), send MSG, print the reply."""
    s, line = handshake(port, sid, grant)
    assert line.strip() == b"OK", f"unexpected handshake: {line!r}"
    s.sendall(msg.encode())
    print(read_to_eof(s).decode())
    s.close()


def cmd_tunnel_refused(port, sid, grant):
    s, line = handshake(port, sid, grant)
    s.close()
    assert line.startswith(b"ERR "), f"grant should have been refused: {line!r}"


def cmd_tunnel_deadline(port, sid, grant, max_secs):
    """A held session must be cut (EOF) within MAX_SECS by its deadline."""
    s, line = handshake(port, sid, grant)
    assert line.strip() == b"OK", line
    assert b"READY" in s.recv(64)
    start = time.time()
    tail = s.recv(64)
    s.close()
    assert tail == b"", f"expected EOF at the session deadline, got {tail!r}"
    assert time.time() - start < float(max_secs), "tunnel outlived max_session_secs"


def cmd_udp_check(port):
    """Two datagrams after an oversized one (which must be dropped): prints the first reply
    ("" when none came back), plus MISSING-SECOND / UNEXPECTED:... when the rest is wrong."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    # macOS refuses UDP datagrams over its 9216-byte default send buffer.
    s.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 65536)
    s.settimeout(5)
    dst = ("127.0.0.1", int(port))
    s.sendto(b"x" * 20000, dst)
    s.sendto(b"via-udp", dst)
    try:
        first = s.recvfrom(65535)[0].decode()
    except OSError:
        print("")
        return
    s.sendto(b"again", dst)
    try:
        second = s.recvfrom(65535)[0]
    except OSError:
        second = b""
    if second != b"UDP-ECHO:again":
        first += " MISSING-SECOND"
    s.settimeout(1)
    try:
        extra = s.recvfrom(65535)[0]
        first += " UNEXPECTED:" + extra[:32].decode(errors="replace")
    except OSError:
        pass
    print(first)


def cmd_udp_send(port, msg):
    """One datagram to 127.0.0.1:PORT: prints the reply ("" when none came back)."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(10)
    s.sendto(msg.encode(), ("127.0.0.1", int(port)))
    try:
        print(s.recvfrom(65535)[0].decode())
    except OSError:
        print("")


def cmd_hold_client(port, out):
    """Opens a held session through 127.0.0.1:PORT; writes READY once it is up, then CUT when
    the gateway cuts it (or ALIVE after 15 s, DATA on unexpected bytes) to OUT."""
    s = socket.create_connection(("127.0.0.1", int(port)), timeout=10)
    got = s.recv(64)
    with open(out, "w") as f:
        f.write(("READY" if b"READY" in got else "NOREADY:%r" % got) + "\n")
    s.settimeout(15)
    try:
        res = "CUT" if s.recv(64) == b"" else "DATA"
    except socket.timeout:
        res = "ALIVE"
    except OSError:
        res = "CUT"
    with open(out, "a") as f:
        f.write(res + "\n")


def cmd_keep_listening(port):
    """`door connect` keeps listening: two sequential and two concurrent connections all echo."""
    def echo(m):
        s = socket.create_connection(("127.0.0.1", int(port)), timeout=10)
        s.sendall(m)
        r = read_to_eof(s)
        s.close()
        return r
    for m in (b"seq-1", b"seq-2"):
        r = echo(m)
        assert r == b"PRIVATE-ECHO:" + m, f"sequential {m!r}: {r!r}"
    out = {}
    ts = [threading.Thread(target=lambda m=m: out.__setitem__(m, echo(m))) for m in (b"par-1", b"par-2")]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    for m in (b"par-1", b"par-2"):
        assert out.get(m) == b"PRIVATE-ECHO:" + m, f"concurrent: {out!r}"


def cmd_kill_one(port, log, bin_path):
    """Two held tunnels through one `door connect`: killing one session cuts only that tunnel,
    and the listener then serves a third connection over a new session."""
    def sids():
        with open(log) as f:
            return re.findall(r"^door: connection -> session (\S+) ", f.read(), re.M)

    def open_one(n):
        s = socket.create_connection(("127.0.0.1", int(port)), timeout=10)
        assert b"READY" in s.recv(64)
        for _ in range(50):
            if len(sids()) >= n:
                break
            time.sleep(0.1)
        return s, sids()[n - 1]

    a, sid_a = open_one(1)
    b, sid_b = open_one(2)
    assert sid_a != sid_b, (sid_a, sid_b)
    door_kill(bin_path, sid_a)
    a.settimeout(5)
    assert a.recv(64) == b"", "killed tunnel survived the kill switch"
    a.close()
    b.settimeout(1)
    try:
        tail = b.recv(64)
        raise AssertionError(f"the other tunnel was cut too: {tail!r}")
    except socket.timeout:
        pass
    b.close()
    c, sid_c = open_one(3)
    assert sid_c not in (sid_a, sid_b)
    c.close()


def cmd_kill_held(port, bin_path, sid):
    """A held connection through `door connect` is cut when its session is killed."""
    s = socket.create_connection(("127.0.0.1", int(port)), timeout=10)
    assert b"READY" in s.recv(64)
    door_kill(bin_path, sid)
    s.settimeout(5)
    assert s.recv(64) == b"", "tunnel survived the kill switch"
    s.close()


def cmd_kill_udp(port, bin_path, log):
    """A UDP session through `door connect` stops answering once killed."""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(5)
    s.sendto(b"before-kill", ("127.0.0.1", int(port)))
    assert s.recvfrom(65535)[0] == b"UDP-ECHO:before-kill"
    sid = re.search(r"udp peer \S+ -> session (\S+)", open(log).read()).group(1)
    door_kill(bin_path, sid)
    time.sleep(0.5)
    s.settimeout(1)
    s.sendto(b"after-kill", ("127.0.0.1", int(port)))
    try:
        got = s.recvfrom(65535)[0]
        raise SystemExit("UDP session survived the kill switch: %r" % got)
    except socket.timeout:
        pass


# --- JSON -------------------------------------------------------------------------------------

def cmd_get(doc, key):
    """One top-level field of a JSON document ("" when absent)."""
    v = json.loads(doc).get(key, "")
    print(json.dumps(v) if isinstance(v, (bool, list, dict)) else v)


def cmd_assert(expr, *args):
    """Evaluates EXPR (may span lines) with d = the JSON document on stdin, A = the extra arguments."""
    raw = sys.stdin.read()
    d = json.loads(raw)
    if not eval("(" + expr + ")", {"d": d, "A": list(args)}):
        sys.exit(f"assertion failed: {expr}\n  A={list(args)}\n  d={raw[:2000]}")


if __name__ == "__main__":
    globals()["cmd_" + sys.argv[1].replace("-", "_")](*sys.argv[2:])
