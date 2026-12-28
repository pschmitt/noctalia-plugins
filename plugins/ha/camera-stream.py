#!/usr/bin/env python3
"""Show a Home Assistant camera in a Noctalia `ui.pixelStream`.

Noctalia connects to a socket this helper listens on and asks for one frame at
a time. The frames come from the camera's video (HLS) when it has one, and from
Home Assistant's picture stream (about one picture a second) until that is
running or when there is none. ffmpeg decodes both; it only ever reads from a
pipe, so neither the token nor a stream URL shows up in the process list.

The helper ends by itself a few seconds after the last view was closed.

Usage: camera-stream.py SERVER_FILE TOKEN_FILE ENTITY_ID SOCKET [--insecure]
Output, one line each: `size W H`, `pictures` or `video` when that source
starts to show, `error TEXT` when no picture could be loaded, `alive` every few
seconds and `closed` at the end.
"""

import array
import fcntl
import mmap
import os
import re
import select
import socket
import struct
import subprocess
import sys
import threading
import time
import urllib.parse

from ha_client import HomeAssistant

FFMPEG = "ffmpeg"
MAX_WIDTH = 960
MAX_FPS = 15
FIRST_VIEW_TIMEOUT = 15
CLOSED_TIMEOUT = 4
RETRY_DELAY = 5
MAX_PART = 32 * 1024 * 1024
BUFFERS = 3


def say(*words):
    print(*words, flush=True)


class Frames:
    """The newest frame. Video takes over from pictures and falls back to them."""

    def __init__(self):
        self.lock = threading.Lock()
        self.wake_read, self.wake_write = os.pipe()
        os.set_blocking(self.wake_read, False)
        os.set_blocking(self.wake_write, False)
        self.frame = None
        self.serial = 0
        self.size = None
        self.source = None
        self.video_at = 0.0

    def put(self, source, width, height, pixels):
        with self.lock:
            now = time.monotonic()
            if source == "video":
                self.video_at = now
            elif self.has_video(now):
                return
            self.frame = (width, height, pixels)
            self.serial += 1
            if (width, height) != self.size:
                self.size = (width, height)
                say("size", width, height)
            if source != self.source:
                self.source = source
                say(source)
        try:
            os.write(self.wake_write, b"x")
        except BlockingIOError:
            pass

    def has_video(self, now=None):
        return self.video_at > 0 and (now or time.monotonic()) - self.video_at < RETRY_DELAY


class Decoder:
    """An ffmpeg that turns what is written to it into RGBA frames."""

    running = set()

    def __init__(self, frames, source, input_options, output_filter=""):
        scale = f"scale='min(iw,{MAX_WIDTH})':-2"
        self.process = subprocess.Popen(
            [FFMPEG, "-hide_banner", "-loglevel", "quiet", "-nostdin", "-threads", "2", *input_options]
            + ["-i", "pipe:0", "-an", "-vf", output_filter + scale]
            + ["-f", "image2pipe", "-c:v", "pam", "-pix_fmt", "rgba", "-fps_mode", "passthrough", "pipe:1"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
        )
        Decoder.running.add(self)
        threading.Thread(target=self.read, args=(frames, source), daemon=True).start()

    def read(self, frames, source):
        # Every frame starts with a small text header, so a camera may change
        # its resolution at any time.
        output = self.process.stdout
        while True:
            fields = {}
            while True:
                line = output.readline()
                if not line:
                    return
                if line == b"ENDHDR\n":
                    break
                name, _, value = line.strip().partition(b" ")
                fields[name] = value
            width, height = int(fields[b"WIDTH"]), int(fields[b"HEIGHT"])
            pixels = output.read(width * height * 4)
            if len(pixels) < width * height * 4:
                return
            frames.put(source, width, height, pixels)

    def write(self, data):
        self.process.stdin.write(data)
        self.process.stdin.flush()

    def close(self):
        Decoder.running.discard(self)
        self.process.kill()
        self.process.wait()


def read_picture(stream):
    """The next picture of a multipart stream."""
    length = None
    while True:
        line = stream.readline(65536)
        if not line:
            raise ConnectionError("the picture stream ended")
        name, _, value = line.partition(b":")
        if name.strip().lower() == b"content-length":
            length = int(value)
        elif not line.strip() and length is not None:
            break
    if length > MAX_PART:
        raise ValueError("picture too large")
    return stream.read(length)


def show_pictures(home, entity, frames):
    path = urllib.parse.quote(entity)
    decoder = Decoder(frames, "pictures", ["-f", "mpjpeg", "-probesize", "32", "-analyzeduration", "0"])

    def show(picture):
        header = f"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: {len(picture)}\r\n\r\n"
        decoder.write(header.encode() + picture + b"\r\n")

    try:
        with home.open(f"/api/camera_proxy_stream/{path}") as stream:
            while not frames.has_video():
                show(read_picture(stream))
    finally:
        decoder.close()


class Unsupported(Exception):
    """The camera has no video."""


class Playlist:
    """The pieces of video on offer, oldest first.

    Home Assistant cuts long segments into parts of about a second, listed as
    soon as they exist. Using those keeps the delay short.
    """

    def __init__(self, text):
        self.header = None
        self.pieces = []  # (position, address, seconds, starts with a full picture)
        sequence, part, seconds, wanted = 0, 0, None, []
        for line in filter(None, map(str.strip, text.splitlines())):
            if line.startswith("#EXT-X-MEDIA-SEQUENCE:"):
                sequence = int(line.split(":")[1])
            elif line.startswith("#EXT-X-MAP:"):
                self.header = self.field(line, "URI")
            elif line.startswith("#EXT-X-PART:"):
                duration = float(re.search(r"DURATION=([\d.]+)", line).group(1))
                wanted.append(((sequence, part), self.field(line, "URI"), duration, "INDEPENDENT=YES" in line))
                part += 1
            elif line.startswith("#EXTINF:"):
                seconds = float(line.split(":")[1].split(",")[0])
            elif not line.startswith("#"):
                self.pieces += wanted or [((sequence, 0), line, seconds or 0, True)]
                sequence, part, wanted = sequence + 1, 0, []
        self.pieces += wanted

    @staticmethod
    def field(line, name):
        return re.search(name + r'="([^"]+)"', line).group(1)

    def after(self, position):
        """What comes after a piece; without one, from the newest full picture."""
        if position is not None:
            return [piece for piece in self.pieces if piece[0] > position]
        starts = [index for index, piece in enumerate(self.pieces) if piece[3]]
        return self.pieces[starts[-1] :] if starts else []


def show_video(home, entity, frames):
    ws = home.websocket()
    try:
        url = ws.call(1, {"type": "camera/stream", "entity_id": entity, "format": "hls"})["url"]
    except RuntimeError as error:
        raise Unsupported from error
    finally:
        ws.sock.close()

    def fetch(target):
        return home.fetch(urllib.parse.urljoin(url, target), authorize=False, limit=MAX_PART)

    variants = [line.strip() for line in fetch(url).decode().splitlines()]
    url = urllib.parse.urljoin(url, next(line for line in variants if line and not line.startswith("#")))
    decoder, header, position = None, None, None
    last_piece = time.monotonic()
    try:
        while time.monotonic() - last_piece < 30:
            playlist = Playlist(fetch(url).decode())
            pieces = playlist.after(position)
            if pieces:
                last_piece = time.monotonic()
                current = fetch(playlist.header) if playlist.header else b""
                if decoder is None or current != header:
                    if decoder:
                        decoder.close()
                    header = current
                    # Pieces arrive at once: show them at normal speed, but
                    # skip quickly through the ones that are already old.
                    backlog = max(0.0, sum(piece[2] for piece in pieces) - 2)
                    pace = ["-readrate", "1", "-readrate_initial_burst", f"{backlog:.2f}"]
                    limit = f"fps='min(source_fps,{MAX_FPS})',"
                    decoder = Decoder(frames, "video", [*pace, "-probesize", "4096", "-f", "mp4"], limit)
                    decoder.write(header)
                for piece in pieces:
                    decoder.write(fetch(piece[1]))
                    position = piece[0]
            time.sleep(0.4)
    finally:
        if decoder:
            decoder.close()


def keep_running(show, home, entity, frames, report):
    delay = 1
    while True:
        started = time.monotonic()
        try:
            show(home, entity, frames)
        except Unsupported:
            return
        except FileNotFoundError:
            if report:
                say("error", "This needs ffmpeg, which is not installed")
        except Exception as error:  # noqa: BLE001 -- a camera may be away for a while
            if os.environ.get("CAMERA_DEBUG"):
                print(show.__name__, repr(error), file=sys.stderr, flush=True)
            if report and frames.serial == 0:
                say("error", "The camera sends no picture right now")
        delay = 1 if time.monotonic() - started > 30 else min(delay * 2, 30)
        while frames.has_video() and not (show is show_video):
            time.sleep(1)
        time.sleep(delay)


class View:
    """One connected Noctalia control."""

    def __init__(self, connection):
        self.connection = connection
        self.buffers = []
        self.next = 0
        self.wants_frame = False
        self.shown = 0

    def send_frame(self, frames):
        with frames.lock:
            if not self.wants_frame or frames.serial == self.shown:
                return
            width, height, pixels = frames.frame
            self.shown = frames.serial
        index = self.next
        self.next = (index + 1) % BUFFERS
        while len(self.buffers) <= index:
            self.buffers.append(None)
        buffer = self.buffers[index]
        if buffer is None or buffer[0] != (width, height):
            if buffer:
                buffer[1].close()
            fd = os.memfd_create("noctalia-ha-camera", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
            try:
                os.ftruncate(fd, len(pixels))
                fcntl.fcntl(fd, fcntl.F_ADD_SEALS, fcntl.F_SEAL_SHRINK)
                buffer = ((width, height), mmap.mmap(fd, len(pixels)))
                self.buffers[index] = buffer
                self.connection.sendmsg(
                    [struct.pack("<4I", 1, index, width, height)],
                    [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))],
                )
            finally:
                os.close(fd)
        buffer[1][:] = pixels
        self.wants_frame = False
        self.connection.send(struct.pack("<2I", 2, index))

    def receive(self):
        """False when the view is gone."""
        message = self.connection.recv(64)
        if len(message) != 8:
            return False
        kind, value = struct.unpack("<2I", message)
        if kind == 1:
            return value == 1
        self.wants_frame = kind == 2
        return True

    def close(self):
        self.connection.close()
        for buffer in self.buffers:
            if buffer:
                buffer[1].close()


def serve(listener, frames):
    views = {}
    idle_since = time.monotonic()
    timeout = FIRST_VIEW_TIMEOUT
    said_alive = 0.0
    while views or time.monotonic() - idle_since < timeout:
        if time.monotonic() - said_alive > 5:
            said_alive = time.monotonic()
            say("alive")
        ready, _, _ = select.select([listener, frames.wake_read, *views], [], [], 1)
        for source in ready:
            if source is listener:
                connection, _ = listener.accept()
                views[connection] = View(connection)
            elif source is frames.wake_read:
                os.read(frames.wake_read, 65536)
            else:
                try:
                    alive = views[source].receive()
                except OSError:
                    alive = False
                if not alive:
                    views.pop(source).close()
        for connection, view in list(views.items()):
            try:
                view.send_frame(frames)
            except OSError:
                views.pop(connection).close()
        if views:
            idle_since = time.monotonic()
            timeout = CLOSED_TIMEOUT


def main(argv):
    if len(argv) < 5:
        print("usage: camera-stream.py SERVER_FILE TOKEN_FILE ENTITY_ID SOCKET [--insecure]", file=sys.stderr)
        return 2
    entity, path = argv[3], argv[4]
    home = HomeAssistant(argv[1], argv[2], "--insecure" in argv[5:])
    frames = Frames()
    os.umask(0o077)
    listener = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    if os.path.exists(path):
        os.unlink(path)
    listener.bind(path)
    listener.listen(4)
    try:
        for show, report in ((show_pictures, True), (show_video, False)):
            threading.Thread(target=keep_running, args=(show, home, entity, frames, report), daemon=True).start()
        serve(listener, frames)
    finally:
        os.unlink(path)
        say("closed")
    return 0


if __name__ == "__main__":
    code = 1
    try:
        code = main(sys.argv)
    except Exception as error:  # noqa: BLE001 -- shown in place of the picture
        say("error", " ".join(str(error).split()) or type(error).__name__)
    sys.stdout.flush()
    for decoder in list(Decoder.running):
        decoder.close()
    os._exit(code)
