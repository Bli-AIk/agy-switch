#!/usr/bin/env python3
"""Offline Linux acceptance. Run in a fresh network and PID namespace."""
import base64
import json
import os
from pathlib import Path
import runpy
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

SCRIPT = Path(__file__).resolve().parents[1] / "bin" / "agy-switch"
PYTHON = sys.executable


def invoke():
    """Replace the existing credential and external network operations."""
    sys.argv = [str(SCRIPT)] + sys.argv[2:]
    module = runpy.run_path(str(SCRIPT))["main"].__globals__
    module.update(net_ok=lambda: ("ok", "US"), ensure_fresh_token=lambda *a, **k: None,
                  load_json=lambda p: None if Path(p).parent.name == "profiles"
                  else read_json_if_exists(p),
                  valid_token_file=lambda _: True,
                  live_cred=lambda: (module["LIVE"], None, "nested"),
                  live_token=lambda: {}, write_live=lambda *a: None)
    if os.environ.get("FAIL_BRIDGE"):
        launch = subprocess.Popen

        def fail_once(args, *a, **kw):
            if args[-2:] == ["bridge", "run"]:
                subprocess.Popen = launch
                args = [PYTHON, "-c", "raise SystemExit(37)"]
            return launch(args, *a, **kw)

        subprocess.Popen = fail_once
    try:
        module["main"]()
    except (ValueError, TypeError, OSError) as e:
        module["die"](str(e))


def read_json_if_exists(path):
    try:
        return json.loads(Path(path).read_text())
    except FileNotFoundError:
        return None


class SocksHandler(socketserver.StreamRequestHandler):
    def handle(self):
        assert self.rfile.read(2) == b"\x05\x01"
        assert self.rfile.read(1) == b"\x00"
        self.wfile.write(b"\x05\x00")
        assert self.rfile.read(4) == b"\x05\x01\x00\x03"
        host = self.rfile.read(self.rfile.read(1)[0])
        port = int.from_bytes(self.rfile.read(2), "big")
        self.server.requests.append((host, port))
        self.wfile.write(b"\x05\x00\x00\x01\x7f\x00\x00\x01\x00\x00")


def accept(home, servers):
    bindir = home / "bin"
    bindir.mkdir()
    for name in ("date", "sed", "head", "tr", "pgrep", "ps"):
        (bindir / name).symlink_to(shutil.which(name))
    fake = bindir / "agy"
    fake.write_text(f"""#!{PYTHON}
import os, sys, time
print(os.environ.get("HTTPS_PROXY", ""), flush=True)
if len(sys.argv) > 1:
    time.sleep(60)
""")
    fake.chmod(0o700)
    env = {"HOME": str(home), "PATH": str(bindir), "AGY_SWITCH_NO_REASSERT": "1"}
    store = home / ".local/share/agy-switch"
    profiles = store / "profiles"
    profiles.mkdir(parents=True)
    for name in ("alpha", "beta", "ordinary"):
        (profiles / (name + ".json")).write_text("synthetic opaque marker\n")
    config = store / "proxy.json"

    def run(args, expected=0, contains=None, extra=None):
        result = subprocess.run([str(x) for x in args], capture_output=True, text=True,
                                env=dict(env, **(extra or {})), timeout=15)
        assert result.returncode == expected, (args, result.returncode, result.stderr)
        if contains is not None:
            assert contains in result.stdout + result.stderr, (args, result.stderr)
        return result

    def cli(*args, **kwargs):
        return run([PYTHON, __file__, "--invoke", *args], **kwargs)

    def state():
        return read_json_if_exists(store / "bridge.json")

    def assert_dead(pid):
        try:
            stat = Path(f"/proc/{pid}/stat").read_text()
        except FileNotFoundError:
            return
        assert stat.split(") ", 1)[1].startswith("Z ")

    def connect(server, expected=b"200 Connection established", proxy_url=None):
        url = urllib.parse.urlsplit(proxy_url or run([fake]).stdout.strip())
        st = state()
        assert url.hostname == "127.0.0.1" and url.port == st["port"]
        auth = base64.b64encode(f"{url.username}:{url.password}".encode())
        with socket.create_connection((url.hostname, url.port), timeout=3) as sock:
            sock.sendall(b"CONNECT example.invalid:443 HTTP/1.1\r\n"
                         b"Proxy-Authorization: Basic " + auth + b"\r\n\r\n")
            assert expected in sock.recv(4096)
        if expected.startswith(b"200"):
            assert server.requests == [(b"example.invalid", 443)]

    def snapshot():
        return ((store / "current").read_bytes(), (store / "proxy.env").read_bytes(),
                (store / "bridge.json").read_bytes())

    proxies = {name: {"protocol": "socks5h", "host": "127.0.0.1",
                      "port": server.server_address[1]}
               for name, server in zip(("one", "two"), servers)}
    proxies["web"] = {"protocol": "http", "host": "127.0.0.1", "port": 32100}
    config.write_text(json.dumps({"version": 2, "proxies": proxies, "active": None}))
    cli("proxy", "bind", "alpha", "one")
    cli("proxy", "bind", "beta", "two")
    cli("proxy", "bindings", contains="alpha -> one")
    cli("proxy", "delete", "one", expected=1, contains="bound to profiles: alpha")
    cli("use", "alpha")
    assert f"AGY_PROXY_TAG=127.0.0.1:{proxies['one']['port']}" in (store / "proxy.env").read_text()
    connect(servers[0])
    original_pid = state()["pid"]
    cli("use", "beta")
    assert f"AGY_PROXY_TAG=127.0.0.1:{proxies['two']['port']}" in (store / "proxy.env").read_text()
    connect(servers[1])
    assert state()["pid"] != original_pid
    assert_dead(original_pid)
    print("PASS bound SOCKS exits: env tags, fake agy, both CONNECT targets, PID replaced")

    cli("proxy", "bind", "missing", "one", expected=1, contains="no profile 'missing'")
    cli("proxy", "bind", "alpha", "missing", expected=1, contains="no proxy 'missing'")
    before = snapshot()
    with subprocess.Popen([str(fake), "hold"], env=env, stdout=subprocess.PIPE,
                          text=True) as agy:
        try:
            assert agy.stdout.readline().startswith("http://")
            cli("use", "alpha", expected=1, contains="agy session(s) still running")
            assert snapshot() == before
            cli("use", "beta", contains="previous account")
        finally:
            agy.terminate()
    cli("use", "alpha", expected=1, contains="bridge failed to start", extra={"FAIL_BRIDGE": "1"})
    assert snapshot()[:2] == before[:2]
    previous_bridge = json.loads(before[2].decode())
    assert_dead(previous_bridge["pid"])
    assert state()["pid"] != previous_bridge["pid"]
    servers[1].requests.clear()
    connect(servers[1])
    data = read_json_if_exists(config)
    data["bindings"]["alpha"] = "missing"
    config.write_text(json.dumps(data))
    cli("use", "alpha", expected=1, contains="profile 'alpha' is bound to missing proxy 'missing'")
    bridge_url = run([fake]).stdout.strip()
    (store / "current").write_text("alpha")
    connect(servers[1], expected=b"502 Bad Gateway", proxy_url=bridge_url)
    assert servers[1].requests == [(b"example.invalid", 443)]
    run([fake], expected=1, contains="profile 'alpha' is bound to missing proxy 'missing'")
    (store / "current").write_text("beta")
    del data["bindings"]["alpha"]
    config.write_text(json.dumps(data))
    print("PASS exit 1: missing profile/proxy, dangling binding, active agy, failed bridge with rollback")

    cli("proxy", "on", "web")
    old_pid = state()["pid"]
    cli("use", "ordinary")
    assert_dead(old_pid)
    assert run([fake]).stdout.strip() == "http://127.0.0.1:32100"
    cli("proxy", "off")
    assert run([fake]).stdout.strip() == ""
    data = read_json_if_exists(config)
    data["active"] = "web"
    for fallback in (True, False):
        data["proxies"]["web"].update(expires_at=int(time.time()) - 5, fallback=fallback)
        config.write_text(json.dumps(data))
        result = run([fake], expected=0 if fallback else 1,
                     contains="falling back" if fallback else "refusing to run agy")
        assert not result.stdout.strip()
    print("PASS unbound global on/off, expiry direct/refusal, SOCKS-to-HTTP bridge exit")

    data.update(version=2, bindings={"beta": "two"})
    config.write_text(json.dumps(data))
    cli("proxy", "bindings")
    migrated = read_json_if_exists(config)
    assert migrated == dict(data, version=3, bindings={})
    print("PASS v2 re-migration clears bindings and preserves global proxy and shim settings")

    # Fail the real shim's bridge startup by replacing its log with a directory.
    log = store / "bridge.log"
    cli("proxy", "on", "two")
    cli("proxy", "bind", "ordinary", "two")
    run([PYTHON, SCRIPT, "bridge", "stop"])
    log.unlink()
    log.mkdir()
    try:
        run([fake], expected=1, contains="Is a directory")
        cli("proxy", "unbind", "ordinary")
        result = run([fake], contains="exporting the SOCKS URL directly")
        assert result.stdout.strip() == f"socks5h://127.0.0.1:{proxies['two']['port']}"
        assert "Is a directory" in result.stderr
    finally:
        log.rmdir()
    print("PASS bridge ensure stderr is visible; bound launch fails and unbound launch gets SOCKS URL")

    result = run([PYTHON, SCRIPT, "--help"])
    assert all("proxy " + cmd in result.stdout for cmd in ("bind ", "unbind ", "bindings"))
    version = read_json_if_exists(SCRIPT.parents[1] / "package.json")["version"]
    assert run([PYTHON, SCRIPT, "--version"]).stdout.strip() == f"agy-switch {version}"
    print(f"PASS help and package version agree ({version})")


def main():
    assert socket.if_nameindex() == [(1, "lo")], "requires a loopback-only network namespace"
    assert os.getpid() == 1, "requires a fresh PID namespace for process cleanup"
    print("Isolation verified: loopback only, private PID namespace, controlled PATH and temporary HOME")
    servers = [socketserver.TCPServer(("127.0.0.1", 0), SocksHandler) for _ in range(2)]
    for server in servers:
        server.requests = []
        threading.Thread(target=server.serve_forever, daemon=True).start()
    with tempfile.TemporaryDirectory(prefix="agy-accept-") as tmp:
        try:
            accept(Path(tmp), servers)
        finally:
            store = Path(tmp) / ".local/share/agy-switch"
            if (store / "bridge.json").exists():
                subprocess.run([PYTHON, str(SCRIPT), "bridge", "stop"],
                               env={"HOME": tmp, "PATH": str(Path(tmp) / "bin")},
                               stdout=subprocess.DEVNULL, check=True)
            for server in servers:
                server.shutdown()
                server.server_close()


if __name__ == "__main__":
    if sys.argv[1:2] == ["--invoke"]:
        invoke()
    else:
        main()
