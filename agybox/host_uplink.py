#!/usr/bin/env python3
"""Host-side uplink for one agybox slot.

Listens on the slot's gateway IP:port (reachable only from inside the slot
namespace, enforced by the per-slot nft input rules). For each incoming
connection it reads the 6-byte destination frame (IPv4 + port, big endian)
written by slot_relay.py, dials the slot's BOUND SOCKS5 upstream via the
host's normal routing path, issues a SOCKS5 CONNECT for the framed
destination, and splices both directions.

The upstream dial happens in host OUTPUT — on hosts running a transparent
proxy (Clash/Mihomo/sing-box TUN) the connection to the account's SOCKS5
server traverses the user's default egress first; the FINAL exit IP seen
by Google is still the account's own proxy, only the hop to the proxy
provider is tunneled. Fail-closed: dial failure closes the connection.

Usage: host_uplink.py <listen_ip> <listen_port> <upstream_host> <upstream_port> [user] [pass]
"""
import socket
import struct
import sys
import threading
import time

LISTEN_IP, LISTEN_PORT = sys.argv[1], int(sys.argv[2])
UP_HOST, UP_PORT = sys.argv[3], int(sys.argv[4])
UP_USER = sys.argv[5] if len(sys.argv) > 5 else ""
UP_PASS = sys.argv[6] if len(sys.argv) > 6 else ""

_addr_cache = (None, 0.0)  # (resolved_ip, timestamp)
_addr_lock = threading.Lock()


def upstream_addr():
    """Resolve the upstream hostname on the host side (cached 60 s)."""
    global _addr_cache
    with _addr_lock:
        ip, ts = _addr_cache
        if ip and time.time() - ts < 60:
            return ip
        ip = socket.getaddrinfo(UP_HOST, UP_PORT, socket.AF_INET,
                                socket.SOCK_STREAM)[0][4][0]
        _addr_cache = (ip, time.time())
        return ip


def recv_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise OSError("short read")
        data += chunk
    return data


def socks5_connect(dst_host, dst_port, timeout=12):
    """CONNECT dst[:443 etc.] through the bound SOCKS5 upstream.
    dst_host may be an IPv4 literal or a DOMAIN (remote resolution)."""
    s = socket.create_connection((upstream_addr(), UP_PORT), timeout=timeout)
    s.settimeout(timeout)
    try:
        if UP_USER:
            s.sendall(b"\x05\x01\x02")  # offer username/password auth
            choice = recv_exact(s, 2)
            if choice != b"\x05\x02":
                raise OSError("upstream refused username/password auth")
            user, pwd = UP_USER.encode(), UP_PASS.encode()
            s.sendall(bytes([1, len(user)]) + user + bytes([len(pwd)]) + pwd)
            if recv_exact(s, 2) != b"\x01\x00":
                raise OSError("upstream SOCKS5 auth failed")
        else:
            s.sendall(b"\x05\x01\x00")
            choice = recv_exact(s, 2)
            if choice != b"\x05\x00":
                raise OSError("upstream refused no-auth SOCKS5")
        try:                                    # ATYP: 1 = IPv4, 3 = domain
            addr = b"\x01" + socket.inet_aton(dst_host)
        except OSError:
            name = dst_host.encode("idna") if isinstance(dst_host, str) else dst_host
            if len(name) > 255:
                raise OSError("domain too long")
            addr = b"\x03" + bytes([len(name)]) + name
        s.sendall(b"\x05\x01\x00" + addr + struct.pack(">H", dst_port))
        head = recv_exact(s, 4)
        if head[1] != 0:
            raise OSError(f"upstream SOCKS5 CONNECT failed: code {head[1]}")
        atyp = head[3]
        # consume the BOUND ADDRESS exactly: leaving bytes behind would splice
        # proxy reply remnants into the TLS stream and break the handshake
        if atyp == 1:
            recv_exact(s, 4 + 2)
        elif atyp == 4:
            recv_exact(s, 16 + 2)
        elif atyp == 3:
            ln = recv_exact(s, 1)[0]
            recv_exact(s, ln + 2)
        else:
            raise OSError("upstream SOCKS5 reply: unknown address type")
        s.settimeout(None)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        if hasattr(socket, "TCP_KEEPIDLE"):
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 60)
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 15)
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 4)
        return s
    except Exception:
        try:
            s.close()
        except OSError:
            pass
        raise


def splice(a, b):
    def pump(src, dst):
        try:
            while True:
                data = src.recv(65536)
                if not data:
                    break
                dst.sendall(data)
        except OSError:
            pass
        finally:
            for s in (a, b):
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    threads = [threading.Thread(target=pump, args=(a, b), daemon=True),
               threading.Thread(target=pump, args=(b, a), daemon=True)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()


def handle(client):
    try:
        ftype = recv_exact(client, 1)[0]
        if ftype == 0:                       # IPv4 literal
            dst_host = socket.inet_ntoa(recv_exact(client, 4))
        elif ftype == 1:                     # domain name (remote resolve)
            ln = recv_exact(client, 1)[0]
            dst_host = recv_exact(client, ln).decode("latin-1")
        else:
            raise OSError("bad frame type")
        (dst_port,) = struct.unpack(">H", recv_exact(client, 2))
        upstream = socks5_connect(dst_host, dst_port)
    except OSError:
        try:
            client.close()
        except OSError:
            pass
        return
    splice(client, upstream)


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((LISTEN_IP, LISTEN_PORT))
    srv.listen(128)
    print(f"agybox uplink on {LISTEN_IP}:{LISTEN_PORT} -> "
          f"socks5://{UP_HOST}:{UP_PORT}", flush=True)
    while True:
        try:
            client, _ = srv.accept()
        except OSError:
            continue
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
