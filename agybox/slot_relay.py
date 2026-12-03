#!/usr/bin/env python3
"""In-namespace egress relay for one agybox slot.

Runs INSIDE the slot network namespace as the slot's dedicated egress UID.
Two modes on the same :1080 listener, discriminated by SO_ORIGINAL_DST:

  - SOCKS5 mode (client connected to 127.0.0.1:1080 ON PURPOSE — the
    original destination IS the listener): full SOCKS5 server. Proxied
    applications (agy via https_proxy=socks5://127.0.0.1:1080) keep their
    DOMAIN names end-to-end — the upstream dials socks5h-style with remote
    DNS. This mirrors how a native host-side proxy setup behaves.

  - transparent mode (connection was REDIRECTed here by nft): recover the
    original destination and frame it. Catches every tool that ignores
    proxy env vars — nothing can dial around the uplink.

DNS (53, UDP+TCP) is redirected by nft to :1053 and answered through the
same SOCKS path (TCP DNS to 1.1.1.1), so even transparent-mode clients get
remote resolution.

Uplink wire format (to the host uplink on gateway:3128):
  b"\\x00" + 4B IPv4 + 2B port (BE)      -- address literal
  b"\\x01" + 1B len + name + 2B port (BE) -- domain name

Fail-closed: any error closes the connection.

Usage: slot_relay.py <gateway_ip> <uplink_port> [dns_upstream_ip] [dns_upstream_port]
"""
import socket
import struct
import sys
import threading

SO_ORIGINAL_DST = 80  # linux/netfilter.h
DNS_UPSTREAM_DEFAULT = ("1.1.1.1", 53)

gateway, uplink_port = sys.argv[1], int(sys.argv[2])
dns_upstream = (sys.argv[3], int(sys.argv[4])) if len(sys.argv) > 4 else DNS_UPSTREAM_DEFAULT


def orig_dst(sock):
    """Original destination of a REDIRECTed connection, as (ip, port).
    sockaddr_in's sin_port is stored in NETWORK (big-endian) order."""
    raw = sock.getsockopt(socket.SOL_IP, SO_ORIGINAL_DST, 16)
    (port,) = struct.unpack(">H", raw[2:4])
    return socket.inet_ntoa(raw[4:8]), port


def frame_target(host, port):
    """Uplink frame for an IP literal or a domain name."""
    try:
        return b"\x00" + socket.inet_aton(host) + struct.pack(">H", port)
    except OSError:
        name = host.encode("idna") if isinstance(host, str) else host
        return b"\x01" + bytes([len(name)]) + name + struct.pack(">H", port)


def uplink_connect(host, port, timeout=10):
    """Open the host uplink and frame the target destination.

    The connect timeout must be cleared afterwards: splice() blocks on recv(),
    and a lingering timeout would tear down idle-but-alive streams (model
    thinking can be silent for minutes). Keepalive handles真 dead peers.
    """
    s = socket.create_connection((gateway, uplink_port), timeout=timeout)
    s.settimeout(None)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    if hasattr(socket, "TCP_KEEPIDLE"):
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 60)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 15)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 4)
    s.sendall(frame_target(host, port))
    return s


def recv_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise OSError("short read")
        data += chunk
    return data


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


def serve_socks5(client):
    """SOCKS5 server: forward the (possibly DOMAIN) target to the uplink."""
    try:
        head = recv_exact(client, 2)
        if head[0] != 5:
            return
        recv_exact(client, head[1])
        client.sendall(b"\x05\x00")
        req = recv_exact(client, 4)
        if req[1] != 1:                     # only CONNECT
            client.sendall(b"\x05\x07\x00\x01\x00\x00\x00\x00\x00\x00")
            return
        atyp = req[3]
        if atyp == 1:
            host = socket.inet_ntoa(recv_exact(client, 4))
        elif atyp == 3:
            ln = recv_exact(client, 1)[0]
            host = recv_exact(client, ln).decode("latin-1")
        else:                               # IPv6: this netns is v4-only.
            # reply 4 (host unreachable), NOT 8 (address type unsupported):
            # clients treat 8 as fatal and skip the IPv4 fallback.
            client.sendall(b"\x05\x04\x00\x01\x00\x00\x00\x00\x00\x00")
            return
        (port,) = struct.unpack(">H", recv_exact(client, 2))
        up = uplink_connect(host, port)
        client.sendall(b"\x05\x00\x00\x01" + socket.inet_aton("0.0.0.0")
                       + struct.pack(">H", 0))
    except OSError:
        try:
            client.close()
        except OSError:
            pass
        return
    splice(client, up)


def _keepalive(sock):
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        sock.settimeout(None)
    except OSError:
        pass


def handle_tcp(client):
    """Dispatch by original destination: SOCKS5 if aimed at us, else relay."""
    try:
        dst_ip, dst_port = orig_dst(client)
    except OSError:
        try:
            client.close()
        except OSError:
            pass
        return
    if dst_ip == "127.0.0.1" and dst_port == 1080:
        serve_socks5(client)                # deliberate SOCKS5 client
        return
    try:                                    # transparent nft redirect
        up = uplink_connect(dst_ip, dst_port)
    except OSError:
        try:
            client.close()
        except OSError:
            pass
        return
    splice(client, up)


def dns_nodata(query):
    """Empty (NOERROR, 0 answers) reply for AAAA queries.

    This netns is IPv4-only. Many clients pick the first address family they
    get and never fall back, so advertising AAAA would break them at the
    SOCKS hop. Answering NODATA is the standard way to say "v4 only"."""
    if len(query) < 12:
        return None
    qid, _flags, qd = struct.unpack(">HHH", query[:6])
    i = 12
    try:
        while query[i] != 0:
            i += 1 + query[i]
        qtype = struct.unpack(">H", query[i + 1:i + 3])[0]
        question = query[12:i + 5]
    except (IndexError, struct.error):
        return None
    if qtype != 28:                         # only AAAA
        return None
    return struct.pack(">HHHHHH", qid, 0x8180, qd, 0, 0, 0) + question


def dns_over_uplink(query, timeout=10):
    """TCP DNS through the uplink path: frame (ip,53), then RFC1035 wire."""
    local = dns_nodata(query)
    if local is not None:
        return local
    up = uplink_connect(dns_upstream[0], dns_upstream[1], timeout)
    try:
        up.sendall(struct.pack(">H", len(query)) + query)
        reply = b""
        while len(reply) < 2:
            chunk = up.recv(2 - len(reply))
            if not chunk:
                return None
            reply += chunk
        (length,) = struct.unpack(">H", reply)
        response = b""
        while len(response) < length:
            chunk = up.recv(length - len(response))
            if not chunk:
                return None
            response += chunk
        return response
    finally:
        try:
            up.close()
        except OSError:
            pass


def serve_dns_udp(sock):
    while True:
        try:
            query, addr = sock.recvfrom(4096)
        except OSError:
            continue

        def answer(query=query, addr=addr):
            response = dns_over_uplink(query)
            if response is not None:
                try:
                    sock.sendto(response, addr)
                except OSError:
                    pass

        threading.Thread(target=answer, daemon=True).start()


def listener(host, port, handler):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(128)
    while True:
        try:
            client, _ = srv.accept()
        except OSError:
            continue
        threading.Thread(target=handler, args=(client,), daemon=True).start()


def main():
    # :1053 UDP answers redirected DNS; :1053 TCP is transparent DNS-over-TCP.
    dns_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    dns_sock.bind(("127.0.0.1", 1053))
    threading.Thread(target=serve_dns_udp, args=(dns_sock,), daemon=True).start()

    threading.Thread(target=listener, args=("127.0.0.1", 1053, handle_tcp),
                     daemon=True).start()
    listener("127.0.0.1", 1080, handle_tcp)  # foreground


if __name__ == "__main__":
    main()
