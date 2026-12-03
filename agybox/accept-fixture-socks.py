#!/usr/bin/env python3
"""Offline acceptance fixture: a fake SOCKS5 endpoint for agybox tests.

Speaks just enough SOCKS5 (no-auth, CONNECT) to stand in for an account's
real proxy. Behavior per CONNECT target:
  - port 80:  serves a canned HTTP response
  - port 443: serves a canned HTTP response (test clients use plain http)
  - port 53:  answers any DNS question with A 1.2.3.4 over TCP DNS
  - else:     logs and closes (fail-closed, like a dead proxy)
Every CONNECT destination is appended to the log file, one per line:
  CONNECT <ip>:<port>

Usage: accept-fixture-socks.py <listen_ip> <listen_port> <logfile> [canned_body]
"""
import socket
import struct
import sys
import threading

LISTEN_IP, LISTEN_PORT, LOG = sys.argv[1], int(sys.argv[2]), sys.argv[3]
CANNED = sys.argv[4] if len(sys.argv) > 4 else "agybox-fixture"
log_lock = threading.Lock()


def note(text):
    with log_lock:
        with open(LOG, "a") as f:
            f.write(text + "\n")


def recv_exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise OSError("short read")
        data += chunk
    return data


def dns_answer(query):
    """Build a valid DNS response: echo the question, answer with a fake
    A (1.2.3.4) or AAAA (fd00::1) matching the question type."""
    qid, flags, qd = struct.unpack(">HHH", query[:6])
    qtype = struct.unpack(">H", query[-4:-2])[0]
    i = 12
    while query[i] != 0:               # walk the QNAME labels
        i += 1 + query[i]
    i += 5                             # NUL + QTYPE(2) + QCLASS(2)
    question = query[12:i]
    if qtype == 28:                    # AAAA
        answer = (b"\xc0\x0c" + struct.pack(">HHIH", 28, 1, 60, 16)
                  + socket.inet_pton(socket.AF_INET6, "fd00::1"))
    else:                              # A (and anything else gets an A record)
        answer = (b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4)
                  + socket.inet_aton("1.2.3.4"))
    # id, flags(qr|rd|ra), QD, AN, NS, AR
    head = struct.pack(">HHHHHH", qid, 0x8180, qd, 1, 0, 0)
    return head + question + answer


def handle(client):
    try:
        client.settimeout(10)
        head = recv_exact(client, 2)          # VER + NMETHODS
        if head[0] != 5:
            return
        recv_exact(client, head[1])          # METHODS
        client.sendall(b"\x05\x00")           # choose no-auth
        req = recv_exact(client, 4)          # ver cmd rsv atyp
        if req[1] != 1:
            return
        atyp = req[3]
        if atyp == 1:
            ip = socket.inet_ntoa(recv_exact(client, 4))
        elif atyp == 3:
            ln = recv_exact(client, 1)[0]
            ip = recv_exact(client, ln).decode("latin-1", "replace")
        else:
            return
        (port,) = struct.unpack(">H", recv_exact(client, 2))
        note(f"CONNECT {ip}:{port}")
        client.sendall(b"\x05\x00\x00\x01" + socket.inet_aton("0.0.0.0")
                       + struct.pack(">H", 0))
        if port == 90:                      # idle-hold probe: stay silent
            import time as _t
            _t.sleep(25)
            try:
                client.sendall(b"IDLE-OK")
            except OSError:
                pass
        elif port == 53:
            data = b""
            while len(data) < 2:
                chunk = client.recv(2 - len(data))
                if not chunk:
                    return
                data += chunk
            (length,) = struct.unpack(">H", data)
            query = b""
            while len(query) < length:
                chunk = client.recv(length - len(query))
                if not chunk:
                    return
                query += chunk
            client.sendall(struct.pack(">H", len(dns_answer(query)))
                           + dns_answer(query))
        elif port in (80, 443):
            client.sendall(f"HTTP/1.0 200 OK\r\nContent-Length: {len(CANNED)}\r\n"
                           "Connection: close\r\n\r\n".encode() + CANNED.encode())
    except OSError:
        pass
    finally:
        try:
            client.close()
        except OSError:
            pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((LISTEN_IP, LISTEN_PORT))
    srv.listen(64)
    note(f"FIXTURE-UP {LISTEN_IP}:{LISTEN_PORT}")
    while True:
        client, _ = srv.accept()
        threading.Thread(target=handle, args=(client,), daemon=True).start()


if __name__ == "__main__":
    main()
