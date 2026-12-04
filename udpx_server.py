#!/usr/bin/env python3

import argparse
import base64
import hashlib
import json
import logging
import os
import selectors
import signal
import socket
import struct
import time
from typing import Dict, Optional, Tuple

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import x25519
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

HANDSHAKE_SECURE = 0x01
SERVER_HELLO_TYPE = 0x02
HANDSHAKE_FAST = 0x03
DATA_PACKET_TYPE = 0x10
MAX_UDP_PAYLOAD = 65535
SOCK_BUF_SIZE = 2 * 1024 * 1024


def sha256(data: bytes) -> bytes:
    return hashlib.sha256(data).digest()


def load_or_create_server_key(key_file: str, priv_b64: Optional[str] = None) -> Tuple[x25519.X25519PrivateKey, str]:
    if priv_b64:
        raw = base64.b64decode(priv_b64.strip())
        if len(raw) != 32:
            raise ValueError("private key must decode to 32 bytes")
        priv = x25519.X25519PrivateKey.from_private_bytes(raw)
        pub = priv.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        return priv, base64.b64encode(pub).decode("ascii")

    if os.path.exists(key_file):
        with open(key_file, "r", encoding="utf-8") as f:
            data = json.load(f)
        raw = base64.b64decode(data["private_key_b64"])
        priv = x25519.X25519PrivateKey.from_private_bytes(raw)
        pub = priv.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
        return priv, base64.b64encode(pub).decode("ascii")

    priv = x25519.X25519PrivateKey.generate()
    raw_priv = priv.private_bytes(
        serialization.Encoding.Raw,
        serialization.PrivateFormat.Raw,
        serialization.NoEncryption(),
    )
    pub = priv.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
    pub_b64 = base64.b64encode(pub).decode("ascii")

    os.makedirs(os.path.dirname(os.path.abspath(key_file)), exist_ok=True)
    fd = os.open(key_file, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(
            {
                "private_key_b64": base64.b64encode(raw_priv).decode("ascii"),
                "public_key_b64": pub_b64,
            },
            f,
            indent=2,
        )
        f.write("\n")
    return priv, pub_b64


class Session:
    def __init__(
        self,
        client_addr: Tuple[str, int],
        fast_mode: bool,
        c2s_aead: Optional[ChaCha20Poly1305],
        s2c_aead: Optional[ChaCha20Poly1305],
        upstream_sock: Optional[socket.socket],
    ) -> None:
        self.client_addr = client_addr
        self.fast_mode = fast_mode
        self.c2s_aead = c2s_aead
        self.s2c_aead = s2c_aead
        self.upstream_sock = upstream_sock
        self.tx_seq = 0
        self.rx_max_seq = 0
        self.rx_window = 0
        self.last_seen = time.monotonic()

    def check_replay_and_decrypt(self, packet: bytes) -> Optional[bytes]:
        if len(packet) < 28 or packet[0] != DATA_PACKET_TYPE:
            return None
        nonce = packet[1:13]
        seq = struct.unpack(">Q", packet[5:13])[0]
        if seq <= 0:
            return None

        if seq > self.rx_max_seq:
            shift = seq - self.rx_max_seq
            self.rx_window = 1 if shift >= 64 else (1 | ((self.rx_window << shift) & 0xFFFFFFFFFFFFFFFF))
            self.rx_max_seq = seq
        else:
            age = self.rx_max_seq - seq
            if age >= 64 or (self.rx_window & (1 << age)):
                return None
            self.rx_window |= 1 << age

        try:
            return self.c2s_aead.decrypt(nonce, packet[13:], None)
        except InvalidTag:
            return None

    def encrypt_downlink(self, payload: bytes) -> bytes:
        if self.fast_mode:
            return bytes([DATA_PACKET_TYPE]) + payload
        self.tx_seq += 1
        nonce = b"\x00\x00\x00\x00" + struct.pack(">Q", self.tx_seq)
        sealed = self.s2c_aead.encrypt(nonce, payload, None)
        return bytes([DATA_PACKET_TYPE]) + nonce + sealed


def is_decoy_packet(data: bytes) -> bool:
    if len(data) == 20 and data[1] == 0x01 and data[4:8] == b"\x21\x12\xa4\x42":
        return True
    if 18 <= len(data) <= 64 and data[2] == 0x01 and data[5] == 0x01 and b"bing.com" in data[12:]:
        return True
    return False


class UdpxServer:
    def __init__(
        self,
        listen_host: str,
        listen_port: int,
        upstream_host: str,
        upstream_port: int,
        server_priv: x25519.X25519PrivateKey,
        echo_mode: bool = False,
        idle_timeout: float = 180.0,
    ) -> None:
        self.listen_host = listen_host
        self.listen_port = listen_port
        self.upstream_host = upstream_host
        self.upstream_port = upstream_port
        self.server_priv = server_priv
        self.echo_mode = echo_mode
        self.idle_timeout = idle_timeout

        self.sel = selectors.DefaultSelector()
        self.sessions: Dict[Tuple[str, int], Session] = {}
        self.upstream_to_client: Dict[int, Tuple[str, int]] = {}
        self.running = True

        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        for opt in (socket.SO_RCVBUF, socket.SO_SNDBUF):
            try:
                self.sock.setsockopt(socket.SOL_SOCKET, opt, SOCK_BUF_SIZE)
            except OSError:
                pass
        self.sock.bind((self.listen_host, self.listen_port))
        self.sock.setblocking(False)
        self.sel.register(self.sock, selectors.EVENT_READ, data=("listen", None))

    def _close_session(self, client_addr: Tuple[str, int]) -> None:
        sess = self.sessions.pop(client_addr, None)
        if not sess:
            return
        if sess.upstream_sock is not None:
            fd = sess.upstream_sock.fileno()
            self.upstream_to_client.pop(fd, None)
            try:
                self.sel.unregister(sess.upstream_sock)
            except Exception:
                pass
            try:
                sess.upstream_sock.close()
            except Exception:
                pass

    def _handle_client_hello(self, data: bytes, client_addr: Tuple[str, int]) -> None:
        mode = data[0]
        fast_mode = mode == HANDSHAKE_FAST
        client_static_pub = data[1:33]
        client_eph_pub = data[33:65]

        server_eph_priv = x25519.X25519PrivateKey.generate()
        server_eph_pub = server_eph_priv.public_key().public_bytes(
            serialization.Encoding.Raw, serialization.PublicFormat.Raw
        )

        if fast_mode:
            c2s_aead = None
            s2c_aead = None
        else:
            try:
                ee = server_eph_priv.exchange(x25519.X25519PublicKey.from_public_bytes(client_eph_pub))
                ss = self.server_priv.exchange(x25519.X25519PublicKey.from_public_bytes(client_static_pub))
            except Exception as e:
                logging.warning("Invalid client X25519 key from %s: %s", client_addr, e)
                return
            shared = sha256(ee + ss)
            c2s_key = sha256(shared + b"udpa-c2s")
            s2c_key = sha256(shared + b"udpa-s2c")
            c2s_aead = ChaCha20Poly1305(c2s_key)
            s2c_aead = ChaCha20Poly1305(s2c_key)

        self._close_session(client_addr)

        up_sock = None
        if not self.echo_mode:
            up_sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            up_sock.setblocking(False)
            up_sock.connect((self.upstream_host, self.upstream_port))
            self.sel.register(up_sock, selectors.EVENT_READ, data=("upstream", client_addr))
            self.upstream_to_client[up_sock.fileno()] = client_addr

        self.sessions[client_addr] = Session(client_addr, fast_mode, c2s_aead, s2c_aead, up_sock)

        session_id = os.urandom(4)
        pad = b"\x00" * 43
        resp = bytes([SERVER_HELLO_TYPE]) + session_id + server_eph_pub + pad
        self.sock.sendto(resp, client_addr)
        logging.info(
            "Handshake OK %s:%d (mode=%s, active_sessions=%d)",
            client_addr[0],
            client_addr[1],
            "fast" if fast_mode else "secure",
            len(self.sessions),
        )

    def _on_listen_read(self) -> None:
        while True:
            try:
                data, client_addr = self.sock.recvfrom(MAX_UDP_PAYLOAD)
            except BlockingIOError:
                return
            except OSError:
                return

            n = len(data)
            if n == 0:
                continue

            if n == 65 and data[0] in (HANDSHAKE_SECURE, HANDSHAKE_FAST):
                self._handle_client_hello(data, client_addr)
                continue

            if data[0] == DATA_PACKET_TYPE:
                sess = self.sessions.get(client_addr)
                if sess is None:
                    continue
                sess.last_seen = time.monotonic()
                if sess.fast_mode:
                    payload = data[1:]
                    if not payload:
                        continue
                else:
                    payload = sess.check_replay_and_decrypt(data)
                    if payload is None:
                        continue

                if self.echo_mode:
                    self.sock.sendto(sess.encrypt_downlink(payload), client_addr)
                elif sess.upstream_sock is not None:
                    try:
                        sess.upstream_sock.send(payload)
                    except OSError:
                        pass
                continue

            if is_decoy_packet(data):
                logging.debug("Ignored decoy burst packet from %s:%d (%dB)", client_addr[0], client_addr[1], n)

    def _on_upstream_read(self, up_sock: socket.socket, client_addr: Tuple[str, int]) -> None:
        sess = self.sessions.get(client_addr)
        if sess is None:
            return
        while True:
            try:
                payload = up_sock.recv(MAX_UDP_PAYLOAD)
            except BlockingIOError:
                return
            except OSError:
                return
            if not payload:
                continue
            sess.last_seen = time.monotonic()
            wire = sess.encrypt_downlink(payload)
            try:
                self.sock.sendto(wire, client_addr)
            except OSError:
                pass

    def _sweep_idle(self) -> None:
        now = time.monotonic()
        expired = [addr for addr, s in self.sessions.items() if now - s.last_seen > self.idle_timeout]
        for addr in expired:
            logging.info("Expired idle session %s:%d", addr[0], addr[1])
            self._close_session(addr)

    def run(self) -> None:
        last_sweep = time.monotonic()
        while self.running:
            events = self.sel.select(timeout=5.0)
            for key, _ in events:
                kind, ctx = key.data
                if kind == "listen":
                    self._on_listen_read()
                elif kind == "upstream":
                    self._on_upstream_read(key.fileobj, ctx)
            now = time.monotonic()
            if now - last_sweep >= 15.0:
                self._sweep_idle()
                last_sweep = now

    def close(self) -> None:
        self.running = False
        for addr in list(self.sessions.keys()):
            self._close_session(addr)
        try:
            self.sel.unregister(self.sock)
        except Exception:
            pass
        self.sock.close()
        self.sel.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="Standalone UDPX/UDPA protocol server")
    parser.add_argument("--listen", default="0.0.0.0", help="UDP listen IP (default: 0.0.0.0)")
    parser.add_argument("--port", type=int, default=1707, help="UDP listen port (default: 1707)")
    parser.add_argument("--upstream-host", default="127.0.0.1", help="Upstream OpenVPN UDP host (default: 127.0.0.1)")
    parser.add_argument("--upstream-port", type=int, default=1706, help="Upstream OpenVPN UDP port (default: 1706)")
    parser.add_argument("--key-file", default="/root/udpx/udpx_server_key.json", help="Persistent X25519 key JSON")
    parser.add_argument("--private-key-b64", default=None, help="Optional Base64 32-byte X25519 private key")
    parser.add_argument("--echo", action="store_true", help="Echo decrypted packets back to client (test mode)")
    parser.add_argument("--idle-timeout", type=float, default=180.0, help="Session idle timeout in seconds")
    parser.add_argument("--print-pubkey", action="store_true", help="Print public key and exit")
    args = parser.parse_args()

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s [%(levelname)s] %(message)s",
    )

    priv, pub_b64 = load_or_create_server_key(args.key_file, args.private_key_b64)
    if args.print_pubkey:
        print(pub_b64)
        return

    server = UdpxServer(
        listen_host=args.listen,
        listen_port=args.port,
        upstream_host=args.upstream_host,
        upstream_port=args.upstream_port,
        server_priv=priv,
        echo_mode=args.echo,
        idle_timeout=args.idle_timeout,
    )

    def _stop(_sig, _frame):
        server.running = False

    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)

    mode_desc = "ECHO" if args.echo else f"{args.upstream_host}:{args.upstream_port}"
    logging.info("UDPX/UDPA server listening on %s:%d -> %s", args.listen, args.port, mode_desc)
    logging.info("# udpa-port=%d", args.port)
    logging.info("# udpa-server-public-key=%s", pub_b64)

    try:
        server.run()
    finally:
        server.close()


if __name__ == "__main__":
    main()
