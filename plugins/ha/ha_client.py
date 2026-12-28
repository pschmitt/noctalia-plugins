"""What the helpers of the Home Assistant plugin share: reading the credentials
and talking to Home Assistant.

It sticks to the standard library. The websocket client implements just enough
of RFC 6455 (client handshake, masked text frames, fragmentation, ping/pong).
The server URL and the token are read from the files the plugin is configured
with, so the token never appears on a command line.
"""

import base64
import gzip
import json
import os
import socket
import ssl
import struct
import urllib.parse
import urllib.request

TIMEOUT = 10


def read_file(path):
    with open(os.path.expanduser(path.strip()), encoding="utf-8") as handle:
        return handle.read().strip()


def connect(server, insecure):
    url = urllib.parse.urlsplit(server.rstrip("/"))
    secure = url.scheme == "https"
    port = url.port or (443 if secure else 80)
    sock = socket.create_connection((url.hostname, port), timeout=TIMEOUT)
    if secure:
        context = ssl.create_default_context()
        if insecure:
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
        sock = context.wrap_socket(sock, server_hostname=url.hostname)

    key = base64.b64encode(os.urandom(16)).decode()
    host = url.hostname if url.port is None else f"{url.hostname}:{url.port}"
    path = url.path.rstrip("/") + "/api/websocket"
    sock.sendall(
        (
            f"GET {path} HTTP/1.1\r\n"
            f"Host: {host}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        ).encode()
    )
    response = b""
    while b"\r\n\r\n" not in response:
        chunk = sock.recv(4096)
        if not chunk:
            raise ConnectionError("connection closed during websocket handshake")
        response += chunk
    head, rest = response.split(b"\r\n\r\n", 1)
    status = head.split(b"\r\n", 1)[0]
    if b" 101 " not in status + b" ":
        raise ConnectionError(f"websocket handshake failed: {status.decode(errors='replace')}")
    return sock, bytearray(rest)


class Connection:
    def __init__(self, sock, buffered):
        self.sock = sock
        self.buffer = buffered

    def _read(self, count):
        while len(self.buffer) < count:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("connection closed by Home Assistant")
            self.buffer += chunk
        data = bytes(self.buffer[:count])
        del self.buffer[:count]
        return data

    def _send_frame(self, opcode, payload):
        header = bytearray([0x80 | opcode])
        length = len(payload)
        if length < 126:
            header.append(0x80 | length)
        elif length < 1 << 16:
            header.append(0x80 | 126)
            header += struct.pack("!H", length)
        else:
            header.append(0x80 | 127)
            header += struct.pack("!Q", length)
        mask = os.urandom(4)
        masked = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
        self.sock.sendall(bytes(header) + mask + masked)

    def send(self, message):
        self._send_frame(0x1, json.dumps(message).encode())

    def call(self, request_id, message):
        """Send one command and return its result."""
        self.send({"id": request_id, **message})
        while True:
            reply = self.recv()
            if reply.get("id") == request_id and reply.get("type") == "result":
                break
        if not reply.get("success"):
            raise RuntimeError((reply.get("error") or {}).get("message") or "request failed")
        return reply.get("result")

    def recv(self):
        message = b""
        while True:
            first, second = self._read(2)
            opcode = first & 0x0F
            length = second & 0x7F
            if length == 126:
                (length,) = struct.unpack("!H", self._read(2))
            elif length == 127:
                (length,) = struct.unpack("!Q", self._read(8))
            mask = self._read(4) if second & 0x80 else None
            payload = self._read(length)
            if mask:
                payload = bytes(byte ^ mask[index % 4] for index, byte in enumerate(payload))
            if opcode == 0x8:
                raise ConnectionError("connection closed by Home Assistant")
            if opcode == 0x9:
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:
                continue
            message += payload
            if first & 0x80:
                return json.loads(message)


class HomeAssistant:
    def __init__(self, server_file, token_file, insecure=False):
        self.server = read_file(server_file).rstrip("/")
        self.token = read_file(token_file)
        self.insecure = insecure
        self.context = ssl.create_default_context()
        if insecure:
            self.context.check_hostname = False
            self.context.verify_mode = ssl.CERT_NONE

    def open(self, path, timeout=TIMEOUT, authorize=True):
        headers = {"Authorization": f"Bearer {self.token}"} if authorize else {}
        request = urllib.request.Request(self.server + path, headers=headers)
        context = self.context if self.server.startswith("https:") else None
        return urllib.request.urlopen(request, timeout=timeout, context=context)

    def fetch(self, path, timeout=TIMEOUT, authorize=True, limit=64 * 1024 * 1024):
        """The whole body. Home Assistant compresses some without being asked."""
        with self.open(path, timeout, authorize) as response:
            body = response.read(limit)
            if response.headers.get("Content-Encoding") == "gzip":
                body = gzip.decompress(body)
            return body

    def websocket(self):
        """An authenticated websocket connection."""
        ws = Connection(*connect(self.server, self.insecure))
        if ws.recv().get("type") != "auth_required":
            raise ConnectionError("unexpected websocket greeting")
        ws.send({"type": "auth", "access_token": self.token})
        auth = ws.recv()
        if auth.get("type") != "auth_ok":
            raise PermissionError(auth.get("message") or "authentication failed")
        return ws
