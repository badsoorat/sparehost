#!/usr/bin/python3
"""Sync clipboard's end inside an Ubuntu machine.

It runs in the person's own session (started when they sign in) and speaks the same words as Sparehost Companion in a
virtual Mac: messages on the machine's direct line to the host, each a 4-byte length and a binary property list.
Sparehost says when sync is on (its "Sync clipboard" switch, off unless the person turned it on). While it is on, text
and pictures copied here go to the host, and what is copied there comes here. Nothing is written to a file or a log.

It reads the clipboard as an X11 program: the desktop passes copies between its Wayland and X11 programs by itself, and
a Wayland program is only told about copies while its own window is in front.
"""
import os

os.environ["GDK_BACKEND"] = "x11"

import plistlib
import socket
import struct
import threading
import time

import gi

gi.require_version("Gtk", "3.0")
gi.require_version("Gdk", "3.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import Gdk, GdkPixbuf, GLib, Gtk   # noqa: E402

BUILD = 1
PORT = 21328
HOST = 2                      # the host's address on the direct line
LIMIT = 64 * 1024 * 1024      # the most one copy may weigh
TEXT = ("public.utf8-plain-text", "public.url")
PICTURES = ("public.png", "public.tiff", "public.jpeg")


class Sync:
    def __init__(self):
        self.clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
        self.line = None
        self.sending = threading.Lock()
        self.on = False
        self.last = None        # the copy that last crossed, either way: it isn't sent back
        self.clipboard.connect("owner-change", self.copied)
        GLib.timeout_add_seconds(1, self.ping)
        threading.Thread(target=self.listen, daemon=True).start()

    # The line

    def send(self, message):
        line = self.line
        if line is None:
            return False
        body = plistlib.dumps(message, fmt=plistlib.FMT_BINARY)
        try:
            with self.sending:
                line.sendall(struct.pack(">I", len(body)) + body)
            return True
        except OSError:
            return False

    def read(self, line, count):
        parts = []
        while count > 0:
            part = line.recv(min(count, 1 << 20))
            if not part:
                raise OSError("the line closed")
            parts.append(part)
            count -= len(part)
        return b"".join(parts)

    def listen(self):
        while True:
            line = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
            try:
                line.connect((HOST, PORT))
                self.line = line
                self.send({"t": "hello", "build": BUILD})
                while True:
                    (count,) = struct.unpack(">I", self.read(line, 4))
                    if count > LIMIT * 2:
                        raise OSError("too long")
                    message = plistlib.loads(self.read(line, count))
                    if isinstance(message, dict):
                        GLib.idle_add(self.heard, message)
            except (OSError, ValueError, plistlib.InvalidFileException, struct.error):
                pass
            finally:
                self.line = None
                line.close()
                GLib.idle_add(self.heard, {"t": "state", "on": False})
            time.sleep(2)

    def ping(self):
        self.send({"t": "ping"})
        return True

    # From the host

    def heard(self, message):
        kind = message.get("t")
        if kind == "state":
            now = bool(message.get("on"))
            if now and not self.on:
                # What was copied here before sync was on stays here.
                self.last = ("skip-next", None)
                self.clipboard.request_text(self.remember)
            self.on = now
        elif kind == "clip" and self.on:
            items = message.get("items")
            if isinstance(items, list) and items and isinstance(items[0], dict):
                self.put(items[0])
        return False

    def remember(self, clipboard, text):
        if self.last == ("skip-next", None):
            self.last = ("text", text) if text else None

    def put(self, item):
        for name in TEXT:
            data = item.get(name)
            if isinstance(data, bytes) and len(data) <= LIMIT:
                text = data.decode("utf-8", "replace")
                self.last = ("text", text)
                self.clipboard.set_text(text, -1)
                self.clipboard.store()
                return
        for name in PICTURES:
            data = item.get(name)
            if isinstance(data, bytes) and len(data) <= LIMIT:
                try:
                    loader = GdkPixbuf.PixbufLoader()
                    loader.write(data)
                    loader.close()
                    picture = loader.get_pixbuf()
                except GLib.Error:
                    return
                if picture is not None:
                    self.last = ("picture", (picture.get_width(), picture.get_height(), picture.get_pixels()))
                    self.clipboard.set_image(picture)
                    self.clipboard.store()
                return

    # From here

    def copied(self, clipboard, event):
        if not self.on:
            return
        if clipboard.wait_is_text_available():
            clipboard.request_text(self.send_text)
        elif clipboard.wait_is_image_available():
            clipboard.request_image(self.send_picture)

    def send_text(self, clipboard, text):
        if not self.on or not text or self.last == ("text", text):
            return
        data = text.encode("utf-8")
        if len(data) > LIMIT:
            return
        self.last = ("text", text)
        self.send({"t": "clip", "items": [{TEXT[0]: data}]})

    def send_picture(self, clipboard, picture):
        if not self.on or picture is None:
            return
        mark = ("picture", (picture.get_width(), picture.get_height(), picture.get_pixels()))
        if self.last == mark:
            return
        done, data = picture.save_to_bufferv("png", [], [])
        if not done or len(data) > LIMIT:
            return
        self.last = mark
        self.send({"t": "clip", "items": [{PICTURES[0]: bytes(data)}]})


def main():
    Gtk.init([])
    sync = Sync()   # kept for as long as the session lasts
    Gtk.main()
    del sync


if __name__ == "__main__":
    main()
