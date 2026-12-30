#!/usr/bin/env python3
"""Proxy SOCKS5 local do remote-proxy-tool (egresso pela máquina hospedeira).

Escuta somente em loopback, aceita apenas CONNECT sem autenticação, resolve
nomes DNS nesta máquina e faz o relay TCP. É iniciado pelo tunnel.sh; o
túnel SSH reverso (-R) encaminha a porta remota do servidor até este proxy,
garantindo que o tráfego saia pela internet DESTA máquina (não do servidor).
"""

import argparse
import errno
import signal
import socket
import socketserver
import struct
import sys
import threading

HANDSHAKE_TIMEOUT = 20.0
CONNECT_TIMEOUT = 15.0
BUF_SIZE = 16384


def recv_exact(sock, count):
    chunks = []
    remaining = count
    while remaining > 0:
        data = sock.recv(remaining)
        if not data:
            raise EOFError("conexão encerrada")
        chunks.append(data)
        remaining -= len(data)
    return b"".join(chunks)


def send_reply(sock, rep):
    # VER=5, REP, RSV=0, ATYP=IPv4, BND.ADDR=0.0.0.0, BND.PORT=0
    try:
        sock.sendall(bytes((5, rep, 0, 1, 0, 0, 0, 0, 0, 0)))
    except OSError:
        pass


def map_connect_error(exc):
    if isinstance(exc, socket.timeout):
        return 4
    if isinstance(exc, ConnectionRefusedError):
        return 5
    if isinstance(exc, OSError):
        if exc.errno == errno.ENETUNREACH:
            return 3
        if exc.errno in (errno.EHOSTUNREACH, errno.ETIMEDOUT):
            return 4
    return 1


def connect_target(host, port):
    try:
        infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    except OSError:
        return None, 4
    last_err = 4
    for family, socktype, proto, _canonname, sockaddr in infos:
        if family not in (socket.AF_INET, socket.AF_INET6):
            continue
        candidate = None
        try:
            candidate = socket.socket(family, socktype, proto)
            candidate.settimeout(CONNECT_TIMEOUT)
            candidate.connect(sockaddr)
            candidate.settimeout(None)
            try:
                candidate.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            return candidate, 0
        except OSError as exc:
            last_err = map_connect_error(exc)
            if candidate is not None:
                try:
                    candidate.close()
                except OSError:
                    pass
    return None, last_err


def pump(src, dst):
    try:
        while True:
            data = src.recv(BUF_SIZE)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    try:
        dst.shutdown(socket.SHUT_WR)
    except OSError:
        pass


def relay(client, target):
    back = threading.Thread(target=pump, args=(target, client), daemon=True)
    back.start()
    pump(client, target)
    back.join()


class Socks5Handler(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        target = None
        try:
            try:
                client.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            client.settimeout(HANDSHAKE_TIMEOUT)

            ver, nmethods = recv_exact(client, 2)
            if ver != 5 or nmethods <= 0:
                return
            methods = recv_exact(client, nmethods)
            if 0 not in methods:
                client.sendall(b"\x05\xff")
                return
            client.sendall(b"\x05\x00")

            ver, cmd, _rsv, atyp = recv_exact(client, 4)
            if ver != 5:
                return
            if cmd != 1:
                send_reply(client, 7)
                return
            if atyp == 1:
                host = socket.inet_ntop(socket.AF_INET, recv_exact(client, 4))
            elif atyp == 3:
                length = recv_exact(client, 1)[0]
                if length <= 0:
                    send_reply(client, 1)
                    return
                host = recv_exact(client, length).decode("utf-8", "replace")
            elif atyp == 4:
                host = socket.inet_ntop(socket.AF_INET6, recv_exact(client, 16))
            else:
                send_reply(client, 8)
                return
            port = struct.unpack("!H", recv_exact(client, 2))[0]
            client.settimeout(None)

            target, rep = connect_target(host, port)
            if target is None:
                send_reply(client, rep)
                return
            send_reply(client, 0)
            relay(client, target)
        except (EOFError, OSError, UnicodeError):
            pass
        finally:
            if target is not None:
                try:
                    target.close()
                except OSError:
                    pass
            try:
                client.close()
            except OSError:
                pass


class Socks5Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    request_queue_size = 128


def main():
    parser = argparse.ArgumentParser(description="SOCKS5 local do remote-proxy-tool")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--bind", default="127.0.0.1")
    args = parser.parse_args()
    if args.bind != "127.0.0.1":
        sys.exit("erro: o SOCKS5 local só pode escutar em 127.0.0.1")
    if args.port < 1 or args.port > 65535:
        sys.exit("erro: porta SOCKS5 inválida")
    try:
        server = Socks5Server((args.bind, args.port), Socks5Handler)
    except OSError as exc:
        sys.exit("erro: não foi possível abrir o SOCKS5 em %s:%s: %s" % (args.bind, args.port, exc))

    def handle_signal(_signum, _frame):
        raise KeyboardInterrupt

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)
    sys.stdout.write("SOCKS5 local ouvindo em %s:%d\n" % (args.bind, args.port))
    sys.stdout.flush()
    try:
        server.serve_forever(poll_interval=0.5)
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
