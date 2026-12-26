"""Example Server: a small server that the app pairs with and makes its own.

It serves, over TLS with a key of its own:
- its pairing page at /, showing its name and a 6-digit code as text and as a QR; with --http-port
  the page is also served over plain http, for browsers. When its config lists users, the page
  shows one code per user, and a device paired with a user's code is that user's, its Home showing
  that user's context;
- a profile with a revision, served with an ETag: the server reads its config and pages again when
  they change, without a restart, and tells each app whose channel is up;
- its sections of the app's Settings and About: three settings it declares, whose values it keeps,
  and its version and users;
- pairing under /.well-known/viewer/, with the code the page shows;
- a profile with three navigation buttons (Home, Pictures, About) and a talk button (Assistant);
- the pages those buttons show, to the paired app alone, and their icons;
- or, with a `proxy` in its config, another server's pages: every path that isn't its own is
  passed to that server for the paired app alone, and its pairing page moves to /pair;
- the agent channel, a long poll, by which an agent shows a page or says a line on the device;
- the talk path, which hears a turn of the person's voice; the agent answers it aloud.

Run it, and type commands for the paired app on its terminal:

    python3 server.py [--name NAME] [--listen ADDRESS] [--port N] [--http-port N] [--config FILE]
                      [--state DIR]
                      [--voice auto|chime|piper|cloud] [--ears auto|none|vosk|cloud]
                      [--piper-voice FILE] [--vosk-model DIR]

By default its voice is Piper when that's installed and a voice is given (--piper-voice, or
EXAMPLE_PIPER_VOICE), and its ears are Vosk when that's installed and a model is given
(--vosk-model, or EXAMPLE_VOSK_MODEL); otherwise the stand-ins.
`--voice cloud` and `--ears cloud` read an API key from EXAMPLE_GOOGLE_API_KEY.

References: docs/DESIGN.md
"""
from __future__ import annotations

import argparse
import contextlib
import copy
import hashlib
import hmac
import html
import http.cookies
import http.server
import json
import logging
import os
import re
import secrets
import socket
import ssl
import sys
import threading
import time
import urllib.parse
from pathlib import Path

import proxy
import qrcodegen
import selfsigned
import speech
from string import Template

HERE = Path(__file__).resolve().parent
WELL_KNOWN = "/.well-known/viewer"
CHANNEL = "/viewer/channel"
TALK = "/viewer/talk"
VOICE = "/viewer/voice/"
CODE_LIFE_S = 300
MAX_WRONG = 5
HOLD_S = 30
CONNECTED_S = 10
HANDSHAKE_S = 10
MAX_JSON = 1 << 20
MAX_PART = 64 * 1024
MAX_COMMANDS = 20
MAX_TURN_BYTES = 60 * 16000 * 2
TURN_IDLE_S = 30
MAX_OPEN_TURNS = 4
BODY_READ_S = 10
MAX_SOUNDS = 200
MAX_RESULTS = 200
PAGES = {"/home": "index.html", "/pictures": "pictures.html", "/about": "about.html"}
PAIRING_PAGE = "/"
PROXIED_PAIRING_PAGE = "/pair"
# A proxied request's body, at most.
MAX_PROXIED_BODY = 64 << 20
PAIRING_STATE = "/pairing-state"
DEVICE_COOKIE = "example_device"
CONTEXT_MARK = "<!-- the device's context -->"
WATCH_S = 2
VERSION = "0.3.0"
SETTINGS_PATH = "/viewer/settings"
CODE_LIVES = ("5", "15", "30", "60")
SETTINGS = [
    {"id": "home-context", "label": "Show whose Home it is", "kind": "toggle",
     "help": "A device paired as a user sees that user's name on Home."},
    {"id": "code-life", "label": "How long a code lasts", "kind": "choice",
     "choices": [{"value": m, "label": f"{m} minutes"} for m in CODE_LIVES]},
    {"id": "code-tries", "label": "Wrong codes that end a code", "kind": "number",
     "min": 1, "max": 10, "step": 1, "unit": "tries",
     "help": "After this many wrong codes, the code shown is ended."},
]
ONE_TRY = "With 1, a single typing mistake ends the code."
USER_NAME = re.compile(r"^[A-Za-z0-9_-]{1,32}$")
ICON_TYPES = {".png": "image/png", ".svg": "image/svg+xml"}
TURN = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
EPOCH_AFTER = re.compile(r"^[0-9]{1,18}$")
UNPAIRED = "This device isn't paired with the server, or its pairing was removed."
UNPAIRED_FIX = "Pair it again: type the server's name and the code it shows."
HELP = ("Commands: code | devices | show <device> <button> [path] | say <device> <text> | "
        "remove <device> | quit")

log = logging.getLogger("example")


class Refusal(Exception):
    """A request refused, in words."""

    def __init__(self, status: int, error: str, fix: str = ""):
        super().__init__(error)
        self.status, self.error, self.fix = status, error, fix

    def body(self) -> dict:
        out = {"ok": False, "error": self.error}
        if self.fix:
            out["fix"] = self.fix
        return out


def make_profile(wait_s: int, proxied: dict | None = None) -> dict:
    """Example Server's profile: three pages, given the device's token as a cookie, a talk button,
    the channel and the voice. Fronting another server, its name and page buttons are the config's,
    and every path is given the cookie."""
    profile = _own_profile(wait_s)
    if proxied:
        profile["name"] = proxied.get("name", profile["name"])
        profile["buttons"] = [{"id": b["id"], "kind": "page", "label": b["label"], "icon": b["icon"],
                               "path": b["path"], **({"start": True} if i == 0 else {})}
                              for i, b in enumerate(proxied["buttons"])]
        profile["features"]["device_cookie"]["paths"] = ["/"]
    return profile


def _own_profile(wait_s: int) -> dict:
    return {
        "viewer": 1,
        "min_app": "0.1.0",
        "name": "Example Server",
        "icon": "/icons/go-home.png",
        "theme": {"bar": "#241F31", "text": "#F6F5F4", "accent": "#62A0EA"},
        "buttons": [
            {"id": "home", "kind": "page", "label": "Home", "icon": "/icons/go-home.png", "path": "/home",
             "start": True},
            {"id": "pictures", "kind": "page", "label": "Pictures", "icon": "/icons/image.png",
             "path": "/pictures"},
            {"id": "about", "kind": "page", "label": "About", "icon": "/icons/info-outline.png",
             "path": "/about"},
            {"id": "assistant", "kind": "talk", "label": "Assistant", "icon": "/icons/chat-bubble.png",
             "target": "assistant"},
        ],
        "features": {
            "device_cookie": {"name": DEVICE_COOKIE, "paths": sorted(PAGES)},
            "channel": {"path": CHANNEL, "wait_s": wait_s},
            "talk": {"path": TALK},
            "voice": {},
        },
        "settings": {"items": copy.deepcopy(SETTINGS), "values": SETTINGS_PATH},
    }


def _utc() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


class Devices:
    """The paired devices, kept in the state folder by their token's hash, never the token."""

    def __init__(self, folder: Path):
        self._file = folder / "devices.json"
        self._lock = threading.Lock()
        self._by_hash: dict[str, dict] = {}
        if self._file.exists():
            self._by_hash = json.loads(self._file.read_text())

    def _save(self) -> None:
        tmp = self._file.with_suffix(".tmp")
        tmp.touch(mode=0o600)
        tmp.write_text(json.dumps(self._by_hash, indent=1))
        tmp.replace(self._file)

    def add(self, name: str, kind: str, user: str | None = None) -> tuple[dict, str]:
        """A newly paired device, and its token. A device paired with a user's code keeps that user."""
        token = secrets.token_urlsafe(32)
        now = _utc()
        device = {"id": secrets.token_hex(8), "name": name, "kind": kind, "paired_at": now, "last_seen": now}
        if user:
            device["user"] = user
        with self._lock:
            self._by_hash[_hash(token)] = device
            self._save()
        return dict(device), token

    def who(self, token: str) -> dict | None:
        with self._lock:
            device = self._by_hash.get(_hash(token))
            if device is None:
                return None
            device["last_seen"] = _utc()
            return dict(device)

    def listed(self) -> list[dict]:
        with self._lock:
            return [dict(d) for d in self._by_hash.values()]

    def remove(self, device_id: str) -> bool:
        with self._lock:
            for h, d in list(self._by_hash.items()):
                if d["id"] == device_id:
                    del self._by_hash[h]
                    self._save()
                    return True
        return False


class Code:
    """The pairing code on the server's screen, its pairing page: good once, for its life (5 minutes
    unless the server is given another), and ended by its wrong tries (5 unless the settings say
    otherwise). It's kept in memory alone."""

    def __init__(self, life_s: float = CODE_LIFE_S, max_wrong: int = MAX_WRONG):
        self.life_s = life_s
        self.max_wrong = max_wrong
        self._lock = threading.Lock()
        self._code: str | None = None
        self._until = 0.0
        self._wrong = 0
        # Counts the codes made, so the page knows when another is out.
        self.generation = 0

    def new(self) -> str:
        with self._lock:
            return self._new()

    def _new(self) -> str:
        self._code = f"{secrets.randbelow(10 ** 6):06d}"
        self._until = time.monotonic() + self.life_s
        self._wrong = 0
        self.generation += 1
        return self._code

    def shown(self) -> tuple[str, float, int]:
        """The code the pairing page shows, its seconds left and its generation: a new one when the last
        was used or ended."""
        with self._lock:
            if self._code is None or time.monotonic() > self._until:
                self._new()
            return self._code, self._until - time.monotonic(), self.generation

    def state(self) -> tuple[int, float]:
        """Which code is out, and its seconds left, 0 once it's used or ended. Never the code."""
        with self._lock:
            left = self._until - time.monotonic() if self._code is not None else 0.0
            return self.generation, max(0.0, left)

    def take(self, digits: str) -> bool:
        """Whether `digits` is this code while it's good; a code taken is used up."""
        with self._lock:
            if self._code is None or time.monotonic() > self._until:
                self._code = None
                return False
            if hmac.compare_digest(digits, self._code):
                self._code = None
                return True
            return False

    def miss(self) -> int | None:
        """A wrong code was typed: the tries this code has left, 0 when it has just ended, or None when
        no code is out."""
        with self._lock:
            if self._code is None or time.monotonic() > self._until:
                self._code = None
                return None
            self._wrong += 1
            left = self.max_wrong - self._wrong
            if left <= 0:
                self._code = None
            return max(0, left)


class Channel:
    """One device's agent channel: its waiting commands, its results and what it last said.

    A queued command is `[command, queued at, taken by a poll]`. It stays until a poll's `after`
    passes it or its result comes. Only a command no poll has taken is dropped after HOLD_S.
    """

    def __init__(self):
        self.cond = threading.Condition()
        self.seq = 0
        self.queue: list[list] = []
        self.awaited: set[str] = set()
        self.results: dict[str, dict] = {}
        self.generation = 0
        self.waiting = False
        self.last_answer = 0.0
        self.does: set[str] | None = None
        self.state: dict | None = None
        self.removed = False


class ExampleServer:
    """The server: start() it, show() a page or say() a line on a paired device, stop() it."""

    def __init__(self, name: str = "localhost", listen: str = "127.0.0.1", port: int = 0,
                 state: Path | None = None, voice=None, ears=None, wait_s: int = 25,
                 code_life_s: float = CODE_LIFE_S, http_port: int | None = None, users: list[str] | None = None,
                 proxied: dict | None = None, config: Path | None = None, pages: Path | None = None,
                 watch_s: float | None = None):
        self.name = name
        self.listen = listen
        self.wanted_port = port
        # The plain-http door for browsers, which serves the pairing page alone; None for none.
        self.wanted_http_port = http_port
        self.http_port = 0
        self.state_dir = Path(state) if state else HERE / ".state"
        self.voice = voice or speech.ChimeVoice()
        self.ears = ears or speech.DeafEars()
        self.wait_s = wait_s
        self.pages_dir = Path(pages) if pages else HERE / "pages"
        # The config it was started with, read again when it changes; None for none.
        self.config_path = Path(config) if config else None
        # How often it looks for a changed config or page, in seconds; None not to look.
        self.watch_s = watch_s
        # A proxy from the config is read again with it; one given here stays as given.
        self._proxy_from_config = proxied is None and self.config_path is not None
        if self._proxy_from_config:
            proxied = load_config(self.config_path).get("proxy")
        # The server this one fronts, from the config's proxy; None when it serves its own pages.
        self.proxied = check_proxy(proxied) if proxied else None
        self.upstream = proxy.Upstream(self.proxied["to"]) if self.proxied else None
        self.epoch = secrets.token_hex(4)
        self.code_life_s = code_life_s
        self.max_wrong = MAX_WRONG
        # The users a device can pair as, from the config; with none, one code pairs any device.
        if self.config_path is not None:
            users = load_config(self.config_path).get("users", [])
        self.users = check_users(list(users or []))
        self.codes: dict[str | None, Code] = {user: Code(code_life_s) for user in (self.users or [None])}
        self.settings: Settings | None = None
        self.profile = self._read_profile()
        self.devices: Devices | None = None
        self.pin = ""
        self.port = 0
        self.requests = 0
        self.max_turn_bytes = MAX_TURN_BYTES
        self.turn_idle_s = TURN_IDLE_S
        self.max_open_turns = MAX_OPEN_TURNS
        self.body_read_s = BODY_READ_S
        self.on_heard = self.answer_aloud
        self.on_pressed = lambda device, button: log.info("%s pressed %s", device["name"], button)
        self._channels: dict[str, Channel] = {}
        self._sounds: dict[tuple[str, int], tuple[bytes, str]] = {}
        self._lines = 0
        self._turns: dict[tuple[str, str], dict] = {}
        self._lock = threading.Lock()
        # Held while the profile is read again, so a reload and a setting's change take turns.
        self._reading = threading.Lock()
        self._stopping = False
        self._httpd: _Server | None = None
        self._plain: _Server | None = None
        self._stop_watching = threading.Event()

    # -- life --------------------------------------------------------------------------------------

    def start(self) -> "ExampleServer":
        key_file, cert_file, self.pin = selfsigned.key_and_certificate(self.state_dir, self.name)
        self.devices = Devices(self.state_dir)
        self.settings = Settings(self.state_dir, {"home-context": True,
                                                  "code-life": _nearest_life(self.code_life_s),
                                                  "code-tries": MAX_WRONG})
        self._apply_settings()
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.minimum_version = ssl.TLSVersion.TLSv1_2
        context.load_cert_chain(cert_file, key_file)
        self._httpd = _Server((self.listen, self.wanted_port), _Handler)
        self._httpd.example = self
        self._httpd.socket = context.wrap_socket(self._httpd.socket, server_side=True,
                                                 do_handshake_on_connect=False)
        self.port = self._httpd.server_address[1]
        threading.Thread(target=self._httpd.serve_forever, name="example-server", daemon=True).start()
        if self.wanted_http_port is not None:
            self._plain = _Server((self.listen, self.wanted_http_port), _PlainHandler)
            self._plain.example = self
            self.http_port = self._plain.server_address[1]
            threading.Thread(target=self._plain.serve_forever, name="example-pairing-page", daemon=True).start()
        if self.watch_s:
            # The stamps are taken here, so a change made just after start() is never missed.
            threading.Thread(target=self._watch, args=(self._stamps(),), name="example-watch", daemon=True).start()
        log.info("Example Server on port %d, its key %s", self.port, self.pin)
        log.info("Its pairing page: %s", ", ".join(self.pairing_urls()))
        return self

    def stop(self) -> None:
        self._stopping = True
        self._stop_watching.set()
        for ch in list(self._channels.values()):
            with ch.cond:
                ch.cond.notify_all()
        for door in (self._httpd, self._plain):
            if door:
                door.shutdown()
                door.server_close()

    def typed_name(self) -> str:
        """What a person types into the app: the server's name, with its port unless it's 443. An IPv6
        address is written in brackets."""
        host = f"[{self.name}]" if ":" in self.name else self.name
        return host if self.port == 443 else f"{host}:{self.port}"

    @property
    def code(self) -> Code:
        """The first code: with no users, the one code."""
        return next(iter(self.codes.values()))

    @property
    def pairing_path(self) -> str:
        """The pairing page's path: / when the server serves its own pages, /pair when it fronts another."""
        return PROXIED_PAIRING_PAGE if self.upstream else PAIRING_PAGE

    def owns(self, path: str) -> bool:
        """Whether a path is this server's own, never passed to the server it fronts."""
        return (path in (self.pairing_path, PAIRING_STATE) or path.startswith(WELL_KNOWN + "/")
                or path.startswith("/icons/") or path.startswith("/viewer/"))

    def pairing_urls(self) -> list[str]:
        """Where a browser finds the pairing page."""
        urls = [f"https://{self.typed_name()}{self.pairing_path}"]
        if self._plain:
            host = f"[{self.name}]" if ":" in self.name else self.name
            urls.append(f"http://{host}/" if self.http_port == 80 else f"http://{host}:{self.http_port}/")
        return urls

    def new_code(self, user: str | None = None) -> str:
        """A new pairing code, for a user when the server has users, shown on the pairing page. The
        code itself is never logged."""
        code = (self.codes[user] if user in self.codes else self.code).new()
        log.info("A new pairing code is on the pairing page: %s", ", ".join(self.pairing_urls()))
        return code

    def redeem(self, typed: object) -> str | None:
        """The user a typed code pairs as, None when the server has no users; or its refusal. A wrong
        code counts against every code that's out."""
        if not isinstance(typed, str) or not re.fullmatch(r"[0-9 -]{6,20}", typed.strip()):
            raise Refusal(400, "Send the code the server shows, as {\"code\": \"482913\"}.")
        digits = re.sub(r"[ -]", "", typed.strip())
        for user, code in self.codes.items():
            if code.take(digits):
                return user
        left = [n for n in (code.miss() for code in self.codes.values()) if n is not None]
        if not left:
            raise Refusal(410, "There's no pairing code on the server just now: it was used, or it ended.",
                          "Open the server's pairing page for a new code, and type that.")
        most = max(left)
        if most == 0:
            raise Refusal(410, f"That isn't the code the server shows. After {self.max_wrong} wrong codes "
                               f"the code ends, and it has.", "Open the server's pairing page for a new code.")
        raise Refusal(403, f"That isn't the code the server shows. After {self.max_wrong} wrong codes the "
                           f"code ends: {most} {'try' if most == 1 else 'tries'} left.",
                      "Type the 6-digit code the server shows beside its name.")

    def profile_for(self, device: dict) -> dict:
        """The profile a device is given, with its revision: when it paired as a user, its Home asks for
        that user's page, unless the server fronts another. The page itself is answered from the
        pairing, never the address."""
        profile = copy.deepcopy(self.profile)
        user = device.get("user")
        if user and not self.upstream:
            for button in profile["buttons"]:
                if button["id"] == "home":
                    button["path"] = f"/home?user={urllib.parse.quote(user)}"
                    if "revision" in button:
                        shows = "on" if self._home_context() else "off"
                        mixed = f"{button['revision']} context {shows}".encode()
                        button["revision"] = hashlib.sha256(mixed).hexdigest()[:12]
        return revised(profile)

    def _home_context(self) -> bool:
        """Whether a user's Home says whose it is: the setting, on until the server has its settings."""
        return bool(self.settings.values()["home-context"]) if self.settings else True

    # -- reading the config and pages again ------------------------------------------------------------

    def _read_profile(self) -> dict:
        """The profile, each page button carrying the revision of its page's content, and its About
        saying the server's version and its users."""
        profile = make_profile(self.wait_s, self.proxied)
        for button in profile["buttons"]:
            if button["kind"] == "page" and button["path"] in PAGES and not self.upstream:
                content = (self.pages_dir / PAGES[button["path"]]).read_bytes()
                button["revision"] = hashlib.sha256(content).hexdigest()[:12]
        profile["about"] = {"items": [
            {"label": "Version", "value": VERSION},
            {"label": "Users", "value": ", ".join(self.users) if self.users else "none: one code pairs any device"},
        ]}
        return profile

    def _stamps(self) -> dict[str, tuple[int, int]]:
        """When each watched file last changed, and its size."""
        files = sorted(self.pages_dir.glob("*.html"))
        if self.config_path is not None:
            files.append(self.config_path)
        stamps = {}
        for f in files:
            with contextlib.suppress(OSError):
                st = f.stat()
                stamps[str(f)] = (st.st_mtime_ns, st.st_size)
        return stamps

    def _watch(self, seen: dict[str, tuple[int, int]]) -> None:
        while not self._stop_watching.wait(self.watch_s):
            now = self._stamps()
            if now != seen:
                seen = now
                self.reload()

    def reload(self) -> bool:
        """Take the config and the pages as they are now. A config that can't be used is refused, in
        words, and the one before is kept. Each app whose profile changed, and whose channel is up,
        is told at once."""
        with self._reading:
            if self.config_path is not None:
                try:
                    config = load_config(self.config_path)
                    users = check_users(config.get("users", []))
                    proxied = check_proxy(config["proxy"]) if config.get("proxy") else None
                except (OSError, ValueError) as e:
                    log.warning("The config at %s can't be used, so the one before is kept: %s",
                                self.config_path, _words(e))
                    return False
            before = self._revisions()
            if self.config_path is not None:
                self._set_users(users)
                if self._proxy_from_config:
                    self.proxied = proxied
                    self.upstream = proxy.Upstream(proxied["to"]) if proxied else None
            told = self._tell_changed(before)
        log.info("The config and pages were read again. %d app%s told of a new profile.", told,
                 "" if told == 1 else "s")
        return True

    def set_setting(self, change: object) -> dict:
        """Set one of the server's settings, as the app's Settings asks; the values, or its refusal.
        Each app whose profile it changes, and whose channel is up, is told at once."""
        with self._reading:
            before = self._revisions()
            values = self.settings.set(change)
            self._apply_settings()
            told = self._tell_changed(before)
        log.info("A setting was changed from the app: %s. %d app%s told of a new profile.", change["id"],
                 told, "" if told == 1 else "s")
        return values

    def _revisions(self) -> dict[str, str]:
        """Each paired device's profile revision, by the device's id."""
        devices = self.devices.listed() if self.devices else []
        return {d["id"]: self.profile_for(d)["revision"] for d in devices}

    def _tell_changed(self, before: dict[str, str]) -> int:
        """Read the profile again, and tell each app whose profile is no longer the one in [before];
        how many were told."""
        self.profile = self._read_profile()
        told = 0
        for d in self.devices.listed() if self.devices else []:
            moved = d["id"] in before and self.profile_for(d)["revision"] != before[d["id"]]
            if moved and self._tell(d["id"], "profile"):
                told += 1
        return told

    def _apply_settings(self) -> None:
        """What the settings change: the life of each code made from now on, and the wrong codes that
        end one."""
        self.code_life_s = int(self.settings.values()["code-life"]) * 60
        self.max_wrong = int(self.settings.values()["code-tries"])
        for code in self.codes.values():
            code.life_s = self.code_life_s
            code.max_wrong = self.max_wrong

    def _set_users(self, users: list[str]) -> None:
        """The users a device can pair as now. A user kept keeps their code."""
        with self._lock:
            self.users = users
            self.codes = {user: self.codes.get(user) or Code(self.code_life_s, self.max_wrong)
                          for user in (users or [None])}

    def _tell(self, device_id: str, cmd: str) -> bool:
        """Give a device a command without waiting, when its channel is up and its app does it."""
        if not self.connected(device_id):
            return False
        ch = self.channel(device_id)
        with ch.cond:
            if ch.does is not None and cmd not in ch.does:
                return False
            self._queue(ch, cmd, {})
        return True

    def page_for(self, path: str, device: dict) -> bytes:
        """One of the app's pages, for a paired device. Home says whose context it shows: the user the
        device paired as."""
        page = (self.pages_dir / PAGES[path]).read_text(encoding="utf-8")
        user = device.get("user")
        if path == "/home" and user and self._home_context():
            context = (f'<p id="context">This is {html.escape(user)}\'s Home. The server knows it from this '
                       f"device's pairing, not from the page's address.</p>")
            page = page.replace(CONTEXT_MARK, context)
        return page.encode()

    def qr_text(self, code: str) -> str:
        """What the pairing page's QR holds, as the design says: `<name>[:port] <6 digits>`."""
        return f"{self.typed_name()} {code}"

    def pairing_page(self) -> bytes:
        """The pairing page: the server's name and its current codes, one per user when it has users,
        each as text and as a QR."""
        shown = [(user, *code.shown()) for user, code in self.codes.items()]
        blocks = "\n".join(PAIRING_BLOCK.substitute(
            heading=f"<h2>Pair as {html.escape(user)}</h2>" if user else "",
            qr=qr_svg(qr_modules(self.qr_text(code))), name=html.escape(self.typed_name()),
            code=f"{code[:3]} {code[3:]}", left=left_words(left)) for user, code, left, _ in shown)
        page = Template((self.pages_dir / "pairing.html").read_text(encoding="utf-8"))
        return page.substitute(pairs=blocks, generation=sum(g for *_, g in shown)).encode()

    def pairing_state(self) -> dict:
        """Which codes are out, and each one's seconds left. Never a code."""
        states = [code.state() for code in self.codes.values()]
        each = [int(left) for _, left in states]
        return {"generation": sum(g for g, _ in states), "left_s": min(each), "each_left_s": each}

    def remove(self, device_id: str) -> bool:
        """Remove a paired device: its token is refused from now on, and its channel goes."""
        if not self.devices.remove(device_id):
            return False
        with self._lock:
            ch = self._channels.pop(device_id, None)
            self._turns = {k: v for k, v in self._turns.items() if k[0] != device_id}
            self._sounds = {k: v for k, v in self._sounds.items() if k[0] != device_id}
        if ch is not None:
            with ch.cond:
                ch.removed = True
                ch.cond.notify_all()
        log.info("removed device %s", device_id)
        return True

    # -- what an agent does --------------------------------------------------------------------------

    def channel(self, device_id: str) -> Channel:
        with self._lock:
            return self._channels.setdefault(device_id, Channel())

    def connected(self, device_id: str) -> bool:
        ch = self.channel(device_id)
        return ch.waiting or time.monotonic() - ch.last_answer < CONNECTED_S

    def state_of(self, device_id: str) -> dict | None:
        return self.channel(device_id).state

    def _queue(self, ch: Channel, cmd: str, args: dict) -> str:
        """Queue a command on a channel whose lock is held; its id."""
        ch.seq += 1
        cid = f"c{ch.seq}"
        ch.queue.append([{"seq": ch.seq, "id": cid, "cmd": cmd, "args": args}, time.monotonic(), False])
        ch.awaited.add(cid)
        ch.cond.notify_all()
        return cid

    def command(self, device_id: str, cmd: str, args: dict, wait_s: float = 15) -> dict:
        """Give a device a command, and wait for its result."""
        if device_id not in {d["id"] for d in self.devices.listed()}:
            return {"event": "result", "id": "", "ok": False,
                    "error": f"There's no paired device {device_id[:32]} on this server."}
        ch = self.channel(device_id)
        with ch.cond:
            if ch.does is not None and cmd not in ch.does:
                return {"event": "result", "id": "", "ok": False,
                        "error": f"This device's app doesn't do {cmd}."}
            cid = self._queue(ch, cmd, args)
            deadline = time.monotonic() + wait_s
            while cid not in ch.results:
                self._drop_old(ch)
                left = deadline - time.monotonic()
                if ch.removed:
                    ch.awaited.discard(cid)
                    return {"event": "result", "id": cid, "ok": False, "error": "The device was removed."}
                if left <= 0 or self._stopping:
                    ch.awaited.discard(cid)
                    return {"event": "result", "id": cid, "ok": False,
                            "error": "The device hasn't answered yet.",
                            "fix": "Its answer may still come, if it's asking for commands."}
                ch.cond.wait(min(left, 1.0))
            ch.awaited.discard(cid)
            return ch.results.pop(cid)

    def show(self, device_id: str, button: str, path: str | None = None, wait_s: float = 15) -> dict:
        args = {"button": button} if path is None else {"button": button, "path": path}
        return self.command(device_id, "show", args, wait_s)

    def say(self, device_id: str, text: str, urgency: str = "note", alarm: bool = False,
            wait_s: float = 30) -> dict:
        """Make the line with the server's voice, and have the device play it."""
        sound, content_type = self.voice.speak(text)
        with self._lock:
            self._lines += 1
            line = self._lines
            self._sounds[(device_id, line)] = (sound, content_type)
            while len(self._sounds) > MAX_SOUNDS:
                del self._sounds[next(iter(self._sounds))]
        ext = "mp3" if content_type == "audio/mpeg" else "wav"
        args = {"audio": f"{VOICE}{line}.{ext}", "text": text, "urgency": urgency, "alarm": alarm,
                "silenceable": not alarm, "line": line}
        return self.command(device_id, "play", args, wait_s)

    def answer_aloud(self, device: dict, target: str, heard: str | None, seconds: float) -> None:
        """The example's agent: it answers each talk turn aloud, on the device that spoke."""
        if heard:
            reply = f"You said: {heard}"
        else:
            reply = (f"I heard {seconds:.1f} seconds of sound, but this server has no speech "
                     f"recogniser set up.")

        def reply_aloud() -> None:
            try:
                self.say(device["id"], reply)
            except Exception as e:  # noqa: BLE001 - the terminal says why, and the server goes on
                log.warning("The reply to %s couldn't be said: %s", device["name"], _words(e))

        threading.Thread(target=reply_aloud, daemon=True).start()

    # -- the channel's side ------------------------------------------------------------------------

    def _drop_old(self, ch: Channel) -> None:
        now = time.monotonic()
        for entry in list(ch.queue):
            command, queued, taken = entry
            if not taken and now - queued > HOLD_S:
                ch.queue.remove(entry)
                if command["id"] in ch.awaited:
                    ch.results[command["id"]] = {"event": "result", "id": command["id"], "ok": False,
                                                 "error": "The device didn't take it: it wasn't asking "
                                                          "for commands."}

    def poll(self, device_id: str, after: int | None, epoch: str | None) -> dict:
        ch = self.channel(device_id)
        with ch.cond:
            ch.generation += 1
            mine = ch.generation
            ch.cond.notify_all()
            ch.waiting = True
            if after is not None and epoch == self.epoch:
                # The app has these: a command stays until a poll's `after` reaches it, so an answer
                # lost on the way is given again.
                ch.queue = [e for e in ch.queue if e[0]["seq"] > after]
            deadline = time.monotonic() + self.wait_s
            fresh: list[dict] = []
            while not self._stopping and not ch.removed and ch.generation == mine:
                self._drop_old(ch)
                fresh = [e[0] for e in ch.queue][:MAX_COMMANDS]
                left = deadline - time.monotonic()
                if fresh or left <= 0:
                    break
                ch.cond.wait(left)
            if ch.generation != mine or ch.removed:
                # A newer poll took over: this answer gives nothing and moves nothing on.
                return {"ok": True, "epoch": self.epoch,
                        "seq": after if after is not None and epoch == self.epoch else 0, "commands": []}
            ch.waiting = False
            for entry in ch.queue:
                if entry[0] in fresh:
                    entry[2] = True
            ch.last_answer = time.monotonic()
            return {"ok": True, "epoch": self.epoch, "seq": fresh[-1]["seq"] if fresh else ch.seq,
                    "commands": fresh}

    def take_events(self, device: dict, events: object) -> None:
        if not isinstance(events, list) or not 1 <= len(events) <= 50:
            raise Refusal(400, "Send 1 to 50 events, as {\"events\": [...]}.")
        for event in events:
            if not isinstance(event, dict) or not isinstance(event.get("event"), str):
                raise Refusal(400, "Each event is an object naming its kind, as {\"event\": \"state\", ...}.")
            does = event.get("does")
            if event["event"] == "hello" and not (isinstance(does, list) and all(isinstance(c, str) for c in does)):
                raise Refusal(400, "Say what the app does as a list of command names, as \"does\": [\"show\"].")
        ch = self.channel(device["id"])
        with ch.cond:
            for event in events:
                kind = event["event"]
                if kind == "hello":
                    ch.does = set(event["does"])
                elif kind == "state":
                    ch.state = event
                elif kind == "result" and isinstance(event.get("id"), str):
                    if event["id"] in ch.awaited:
                        ch.results[event["id"]] = event
                        while len(ch.results) > MAX_RESULTS:
                            del ch.results[next(iter(ch.results))]
                    ch.queue = [e for e in ch.queue if e[0]["id"] != event["id"]]
                elif kind == "pressed":
                    self.on_pressed(device, event.get("button"))
                elif kind == "bye":
                    ch.state = None
            ch.cond.notify_all()

    # -- the talk path -------------------------------------------------------------------------------

    def talk(self, device: dict, query: dict, body: bytes) -> dict:
        turn, target = query.get("turn", ""), query.get("target", "")
        if not TURN.match(turn):
            raise Refusal(400, "Name the turn, as ?turn=<a uuid>.")
        targets = {b["target"] for b in self.profile["buttons"] if b["kind"] == "talk"}
        if target not in targets:
            raise Refusal(404, f"No one here answers to {target[:32]!r}.",
                          f"Talk to one of: {', '.join(sorted(targets))}.")
        try:
            part = int(query.get("part", ""))
        except ValueError:
            raise Refusal(400, "Number the turn's parts from 0, as ?part=0.") from None
        if len(body) % 2:
            raise Refusal(400, "A part is whole 16-bit samples: an even number of bytes.")
        key = (device["id"], turn)
        now = time.monotonic()
        with self._lock:
            self._turns = {k: v for k, v in self._turns.items() if now - v["last"] <= self.turn_idle_s}
            if key not in self._turns:
                open_turns = sum(1 for k in self._turns if k[0] == device["id"])
                if open_turns >= self.max_open_turns:
                    raise Refusal(429, f"This device has {open_turns} talk turns open already, and "
                                       f"{self.max_open_turns} is the most.",
                                  f"End a turn before starting another, or wait {self.turn_idle_s} "
                                  f"seconds for an unfinished one to be dropped.")
            held = self._turns.get(key, {"next": 0, "pcm": bytearray(), "last": now})
            if part != held["next"]:
                self._turns.pop(key, None)
                raise Refusal(409, f"Part {part} came where part {held['next']} was due, so the turn "
                                   f"was ended.", "Start the turn again.")
            if len(held["pcm"]) + len(body) > self.max_turn_bytes:
                self._turns.pop(key, None)
                seconds = self.max_turn_bytes // (2 * speech.RATE)
                raise Refusal(413, f"A turn is at most {seconds} seconds, so this one was ended.",
                              "Say it in shorter turns.")
            held["pcm"] += body
            held["next"] += 1
            held["last"] = now
            self._turns[key] = held
            if query.get("end") != "1":
                return {"ok": True}
            del self._turns[key]
        pcm = bytes(held["pcm"])
        try:
            heard = self.ears.hear(pcm, speech.RATE)
        except Exception as e:  # noqa: BLE001 - an engine's failure is said, never a dropped answer
            log.warning("The ears (%s) failed: %s", self.ears.name, _words(e))
            raise Refusal(502, f"The server's speech recogniser failed: {_words(e)}",
                          "Try the turn again; the server's terminal says more.") from None
        self.on_heard(device, target, heard, len(pcm) / 2 / speech.RATE)
        return {"ok": True, "heard": heard}

    def sound(self, device_id: str, line: int) -> tuple[bytes, str] | None:
        with self._lock:
            return self._sounds.get((device_id, line))


def _words(e: BaseException) -> str:
    """An error, in a line: its own words, or its kind when it has none."""
    said = str(e).strip().splitlines()[0] if str(e).strip() else ""
    return said[:300] or type(e).__name__


class _Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    example: ExampleServer

    def __init__(self, address: tuple[str, int], handler):
        if ":" in address[0]:
            self.address_family = socket.AF_INET6
        super().__init__(address, handler)

    def server_bind(self) -> None:
        if self.address_family == socket.AF_INET6:
            with contextlib.suppress(OSError):
                self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

    def handle_error(self, request, client_address) -> None:
        log.debug("a connection from %s ended badly", client_address[0], exc_info=True)


class _Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "ExampleServer/1"
    server: _Server

    def setup(self) -> None:
        self.request.settimeout(HANDSHAKE_S)
        self.request.do_handshake()
        self.request.settimeout(self.server.example.wait_s + 60)
        super().setup()

    def log_message(self, fmt: str, *args) -> None:
        log.debug("%s %s", self.address_string(), fmt % args)

    # -- answers ---------------------------------------------------------------------------------------

    def _send(self, status: int, body: bytes, content_type: str, headers: dict | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if self.close_connection:
            self.send_header("Connection", "close")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, status: int, doc: dict, headers: dict | None = None) -> None:
        self._send(status, json.dumps(doc).encode(), "application/json", headers)

    def _refuse(self, r: Refusal) -> None:
        headers = {"WWW-Authenticate": 'Bearer realm="Example Server"'} if r.status == 401 else None
        self._json(r.status, r.body(), headers)

    def send_error(self, code: int, message: str | None = None, explain: str | None = None) -> None:
        """The HTTP layer's own refusals (a bad request line, an unknown method), as words in JSON."""
        method = getattr(self, "command", None) or "that"
        words = {400: "The request couldn't be read.", 414: "The request's address is too long.",
                 431: "The request's headers are too long.",
                 501: f"This server doesn't take {method} requests."}.get(code, message or "The request was refused.")
        self.close_connection = True
        self._json(code, {"ok": False, "error": words, "fix": "Send a GET or a POST, as the design says."}
                   if code == 501 else {"ok": False, "error": words})

    def _body(self, most: int) -> bytes:
        try:
            n = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise Refusal(411, "Say the body's length, as Content-Length.") from None
        if n < 0 or n > most:
            raise Refusal(413, f"The body is over {most} bytes.")
        body = self._read_within(n)
        if body is None:
            self.close_connection = True
            wait = self.server.example.body_read_s
            raise Refusal(408, f"The body didn't come: {n} bytes were declared, and they didn't "
                               f"arrive within {wait} seconds.", "Send the body that's declared.")
        self._body_read = True
        return body

    def _read_within(self, n: int) -> bytes | None:
        """n bytes of the body, or None when they don't all come within the body's time."""
        ex = self.server.example
        self.request.settimeout(ex.body_read_s)
        try:
            body = self.rfile.read(n)
        except OSError:
            return None
        finally:
            self.request.settimeout(ex.wait_s + 60)
        return body if len(body) == n else None

    def _json_body(self) -> object:
        try:
            return json.loads(self._body(MAX_JSON) or b"null")
        except ValueError:
            raise Refusal(400, "The body isn't JSON.") from None

    def _page_device(self) -> dict | None:
        """The paired device a page is asked for by: its token as a Bearer, or as the device cookie."""
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.startswith("Bearer ") else ""
        if not token:
            jar = http.cookies.SimpleCookie()
            try:
                jar.load(self.headers.get("Cookie", ""))
            except http.cookies.CookieError:
                return None
            token = jar[DEVICE_COOKIE].value if DEVICE_COOKIE in jar else ""
        return self.server.example.devices.who(token) if token else None

    def _device(self) -> dict:
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.startswith("Bearer ") else ""
        device = self.server.example.devices.who(token) if token else None
        if device is None:
            raise Refusal(401, UNPAIRED, UNPAIRED_FIX)
        return device

    # -- routes ------------------------------------------------------------------------------------------

    def _route(self) -> None:
        ex = self.server.example
        with ex._lock:
            ex.requests += 1
        url = urllib.parse.urlsplit(self.path)
        path = url.path
        query = dict(urllib.parse.parse_qsl(url.query))
        get = self.command in ("GET", "HEAD")
        if get and path == ex.pairing_path:
            return self._send(200, ex.pairing_page(), "text/html; charset=utf-8")
        if get and path == PAIRING_STATE:
            return self._json(200, ex.pairing_state())
        if ex.upstream and not ex.owns(path):
            return self._proxy(ex)
        if get and path in PAGES:
            device = self._page_device()
            if device is None:
                return self._send(401, page_refused(ex.pairing_path), "text/html; charset=utf-8")
            return self._send(200, ex.page_for(path, device), "text/html; charset=utf-8")
        if get and path.startswith("/icons/"):
            return self._icon(path[len("/icons/"):])
        if self.command == "POST" and path == f"{WELL_KNOWN}/pair":
            return self._pair()
        if get and path == f"{WELL_KNOWN}/me":
            return self._json(200, {"ok": True, "device": self._device()})
        if get and path == SETTINGS_PATH:
            self._device()
            return self._json(200, settings_answer(ex.settings.values()))
        if self.command == "POST" and path == SETTINGS_PATH:
            self._device()
            return self._json(200, settings_answer(ex.set_setting(self._json_body())))
        if get and path == f"{WELL_KNOWN}/profile":
            self._device()
            profile = ex.profile_for(self._device())
            etag = f'"{profile["revision"]}"'
            asked = [t.strip().removeprefix("W/") for t in self.headers.get("If-None-Match", "").split(",")]
            if etag in asked or "*" in asked:
                return self._send(304, b"", "application/json", {"ETag": etag})
            return self._json(200, {"ok": True, "profile": profile}, {"ETag": etag})
        if self.command == "GET" and path == CHANNEL:
            device = self._device()
            after = query.get("after")
            if after is not None and not EPOCH_AFTER.match(after):
                raise Refusal(400, "Ask after a command's number, as ?after=41.")
            return self._json(200, ex.poll(device["id"], int(after) if after else None, query.get("epoch")))
        if self.command == "POST" and path == CHANNEL:
            device = self._device()
            doc = self._json_body()
            ex.take_events(device, doc.get("events") if isinstance(doc, dict) else None)
            return self._send(204, b"", "text/plain")
        if self.command == "POST" and path == TALK:
            device = self._device()
            return self._json(200, ex.talk(device, query, self._body(MAX_PART)))
        if get and path.startswith(VOICE):
            device = self._device()
            return self._voice(device, path[len(VOICE):])
        if path == CHANNEL:
            raise Refusal(405, "The channel is asked with GET, and told with POST.")
        raise Refusal(404, f"There's nothing at {path[:200]} on this server.")

    def _proxy(self, ex: "ExampleServer") -> None:
        """Pass the request to the server this one fronts, for a paired device alone. The device's
        credential is checked here, and never passed on."""
        if self._page_device() is None:
            self._finish_unread_body()
            return self._send(401, page_refused(ex.pairing_path), "text/html; charset=utf-8")
        if self.command not in ("GET", "HEAD", "POST"):
            raise Refusal(501, f"This server doesn't pass on {self.command} requests.")
        body = self._body(MAX_PROXIED_BODY) if self.command == "POST" else None
        url = urllib.parse.urlsplit(self.path)
        target = url.path + (f"?{url.query}" if url.query else "")
        try:
            ex.upstream.forward(self, self.command, target, body, DEVICE_COOKIE)
        except proxy.Unreachable as e:
            raise Refusal(502, str(e), "Check that server is running, then load the page again.") from None

    def _icon(self, name: str) -> None:
        suffix = Path(name).suffix
        folder = HERE / "icons" / ("png" if suffix == ".png" else "svg")
        if "/" in name or suffix not in ICON_TYPES or not (folder / name).is_file():
            raise Refusal(404, f"There's no icon {name[:64]} on this server.")
        self._send(200, (folder / name).read_bytes(), ICON_TYPES[suffix])

    def _voice(self, device: dict, name: str) -> None:
        m = re.fullmatch(r"([0-9]{1,9})\.(wav|mp3)", name)
        found = self.server.example.sound(device["id"], int(m.group(1))) if m else None
        if found is None:
            raise Refusal(404, "There's no such line for this device.")
        self._send(200, found[0], found[1])

    def _pair(self) -> None:
        ex = self.server.example
        doc = self._json_body()
        if not isinstance(doc, dict):
            raise Refusal(400, "Send the code the server shows, as {\"code\": \"482913\"}.")
        user = ex.redeem(doc.get("code"))
        name = doc.get("name") if isinstance(doc.get("name"), str) and doc["name"].strip() else "A device"
        kind = doc.get("kind") if isinstance(doc.get("kind"), str) and re.fullmatch(
            r"[a-z][a-z0-9-]{0,15}", doc["kind"]) else "device"
        device, token = ex.devices.add(name.strip()[:64], kind, user)
        log.info("paired %s (%s) as device %s%s", device["name"], device["kind"], device["id"],
                 f", for {user}" if user else "")
        self._json(201, {"ok": True, "device": device, "token": token, "profile": ex.profile_for(device)})

    def _finish_unread_body(self) -> None:
        """A refused request's unread body is read and dropped, so it never reads as the next request.
        One too big to drop, or of no stated length, ends the connection instead."""
        if self._body_read:
            return
        try:
            n = int(self.headers.get("Content-Length", "0") or 0)
        except ValueError:
            n = -1
        if self.headers.get("Transfer-Encoding") or n < 0 or n > MAX_JSON:
            self.close_connection = True
        elif n:
            if self._read_within(n) is None:
                self.close_connection = True
            self._body_read = True

    def _handle(self) -> None:
        self._body_read = False
        try:
            self._route()
        except Refusal as r:
            self._finish_unread_body()
            self._refuse(r)
        except Exception as e:  # noqa: BLE001 - every request gets an answer in words
            log.warning("%s %s failed: %s", self.command, urllib.parse.urlsplit(self.path).path[:200], _words(e))
            self._finish_unread_body()
            self._json(500, {"ok": False, "error": f"The server failed while answering: {type(e).__name__}.",
                             "fix": "Try again; the server's terminal says more."})

    do_GET = do_HEAD = do_POST = _handle


class _PlainHandler(_Handler):
    """The plain-http door, for a browser on the network: the pairing page alone. The app always
    uses the TLS door."""

    def setup(self) -> None:
        self.request.settimeout(HANDSHAKE_S + 60)
        http.server.BaseHTTPRequestHandler.setup(self)

    def _route(self) -> None:
        ex = self.server.example
        path = urllib.parse.urlsplit(self.path).path
        get = self.command in ("GET", "HEAD")
        if get and path in (PAIRING_PAGE, ex.pairing_path):
            return self._send(200, ex.pairing_page(), "text/html; charset=utf-8")
        if get and path == PAIRING_STATE:
            return self._json(200, ex.pairing_state())
        raise Refusal(404, "Only the pairing page is served over plain http, at /.",
                      "The app talks to this server over https.")


PAIRING_BLOCK = Template("""<section>
$heading
$qr
<p>The server's name</p>
<p class="typed">$name</p>
<p>The code</p>
<p class="typed code">$code</p>
<p>It works once, <span class="left">$left</span>.</p>
</section>""")


def revised(profile: dict) -> dict:
    """The profile with its revision: a hash of everything else in it, so any change gives another."""
    body = {k: v for k, v in profile.items() if k != "revision"}
    text = json.dumps(body, sort_keys=True, separators=(",", ":"))
    return {**body, "revision": hashlib.sha256(text.encode()).hexdigest()[:16]}


def check_users(users: list) -> list[str]:
    """The config's users, each a name of letters, digits, - and _; or why not."""
    for user in users:
        if not isinstance(user, str) or not USER_NAME.fullmatch(user):
            raise ValueError(f"A user's name is letters, digits, - and _, up to 32: not {str(user)[:40]!r}.")
    if len(set(users)) != len(users):
        raise ValueError("A user is listed twice.")
    return list(users)


class Settings:
    """The server's declared settings' values, kept in the state folder."""

    def __init__(self, folder: Path, defaults: dict):
        self._file = folder / "settings.json"
        self._lock = threading.Lock()
        self._values = dict(defaults)
        if self._file.exists():
            with contextlib.suppress(ValueError, OSError):
                kept = json.loads(self._file.read_text())
                for setting in SETTINGS:
                    if setting["id"] in kept and _refused(setting, kept[setting["id"]]) is None:
                        self._values[setting["id"]] = kept[setting["id"]]

    def values(self) -> dict:
        with self._lock:
            return dict(self._values)

    def set(self, change: object) -> dict:
        if not isinstance(change, dict) or set(change) != {"id", "value"}:
            raise Refusal(400, 'Send one setting as {"id": "code-life", "value": "15"}.')
        setting = next((s for s in SETTINGS if s["id"] == change["id"]), None)
        if setting is None:
            raise Refusal(400, f"There's no setting {str(change['id'])[:40]} on this server.")
        why = _refused(setting, change["value"])
        if why:
            raise Refusal(400, why)
        with self._lock:
            self._values[setting["id"]] = change["value"]
            tmp = self._file.with_suffix(".tmp")
            tmp.touch(mode=0o600)
            tmp.write_text(json.dumps(self._values, indent=1))
            tmp.replace(self._file)
            return dict(self._values)


def settings_answer(values: dict) -> dict:
    """The settings' values as the app is answered, with a note under a setting that needs one now."""
    answer = {"ok": True, "values": values}
    if values["code-tries"] == 1:
        answer["notes"] = {"code-tries": ONE_TRY}
    return answer


def _refused(setting: dict, value: object) -> str | None:
    """Why a value can't be the setting's, in words; None when it can."""
    if setting["kind"] == "toggle":
        return None if isinstance(value, bool) else f"\"{setting['label']}\" is on or off: true or false."
    if setting["kind"] == "number":
        low, high, step = setting["min"], setting["max"], setting["step"]
        if (isinstance(value, (int, float)) and not isinstance(value, bool) and low <= value <= high
                and abs((value - low) / step - round((value - low) / step)) < 1e-9):
            return None
        return f"\"{setting['label']}\" is a number from {low:g} to {high:g}, in steps of {step:g}."
    if isinstance(value, str) and value in {c["value"] for c in setting["choices"]}:
        return None
    return f"\"{setting['label']}\" is one of: " + ", ".join(c["label"] for c in setting["choices"]) + "."


def _nearest_life(life_s: float) -> str:
    """The code-life choice nearest a code's life in seconds."""
    return min(CODE_LIVES, key=lambda m: abs(int(m) * 60 - life_s))


def load_config(path: Path) -> dict:
    """The example's config: the users a device can pair as. A missing file is an empty config."""
    if not path.exists():
        return {}
    config = json.loads(path.read_text(encoding="utf-8"))
    if not isinstance(config, dict):
        raise ValueError(f"{path}: the config is a JSON object.")
    users = config.get("users", [])
    if not isinstance(users, list) or not all(isinstance(u, str) for u in users):
        raise ValueError(f"{path}: users is a list of names.")
    return config


def page_refused(pairing_path: str) -> bytes:
    """The page a request without the device's credential gets, with the way to the pairing page."""
    return (f'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>For the paired app</title>'
            f"</head><body><p>This page is for the app paired with this server.</p>"
            f'<p>To pair, open <a href="{pairing_path}">the pairing page</a>.</p></body></html>').encode()


def check_proxy(proxied: dict) -> dict:
    """The config's proxy: the server to front, `to`, its page buttons, and a name; or why not."""
    if not isinstance(proxied, dict) or not isinstance(proxied.get("to"), str):
        raise ValueError('The proxy is {"to": "http://host:port", "buttons": [...]}.')
    proxy.Upstream(proxied["to"])
    buttons = proxied.get("buttons")
    if not isinstance(buttons, list) or not 1 <= len(buttons) <= 8:
        raise ValueError("The proxy's buttons are 1 to 8 page buttons.")
    for b in buttons:
        if not (isinstance(b, dict) and re.fullmatch(r"[a-z][a-z0-9-]{0,23}", str(b.get("id", "")))
                and isinstance(b.get("label"), str) and 1 <= len(b["label"]) <= 16
                and isinstance(b.get("icon"), str) and b["icon"]
                and isinstance(b.get("path"), str) and re.fullmatch(r"/(?![/\\])[!-\[\]-~]*", b["path"])):
            raise ValueError(f"A proxy button is an id, a label of up to 16, an icon and a path: not {str(b)[:80]}.")
    if len({b["id"] for b in buttons}) != len(buttons):
        raise ValueError("Two proxy buttons share an id.")
    if "name" in proxied and not (isinstance(proxied["name"], str) and 1 <= len(proxied["name"]) <= 64):
        raise ValueError("The proxy's name is up to 64 letters.")
    return proxied


def qr_modules(text: str) -> list[list[bool]]:
    """A QR of `text`, at error correction level M, as rows of dark (True) and light modules."""
    qr = qrcodegen.QrCode.encode_text(text, qrcodegen.QrCode.Ecc.MEDIUM)
    return [[qr.get_module(x, y) for x in range(qr.get_size())] for y in range(qr.get_size())]


def qr_svg(modules: list[list[bool]], border: int = 4) -> str:
    """A QR drawn as an SVG, with the quiet border a scanner needs."""
    side = len(modules) + 2 * border
    dark = "".join(f"M{x + border},{y + border}h1v1h-1z" for y, row in enumerate(modules)
                   for x, on in enumerate(row) if on)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {side} {side}" shape-rendering="crispEdges" '
            f'role="img" aria-label="The pairing QR code"><rect width="{side}" height="{side}" fill="#fff"/>'
            f'<path d="{dark}" fill="#000"/></svg>')


def left_words(seconds: float) -> str:
    """How long a code has left, in words, as the page says it."""
    minutes = int(seconds // 60)
    if seconds < 60:
        return "for less than a minute"
    return "for 1 more minute" if minutes == 1 else f"for {minutes} more minutes"


def _voice_and_ears(voice: str, ears: str, piper_voice: str, vosk_model: str):
    """The voice and ears asked for; with auto, the no-account engines that are installed, else the stand-ins."""
    key = os.environ.get("EXAMPLE_GOOGLE_API_KEY", "")
    if "cloud" in (voice, ears) and not key:
        sys.exit("--voice cloud and --ears cloud need a Google Cloud API key in EXAMPLE_GOOGLE_API_KEY.")
    if voice == "auto":
        voice = "piper" if speech.PiperVoice.installed() and piper_voice else "chime"
    if ears == "auto":
        ears = "vosk" if speech.VoskEars.installed() and vosk_model else "none"
    if voice == "piper" and not (speech.PiperVoice.installed() and piper_voice):
        sys.exit("--voice piper needs Piper installed, and a voice: --piper-voice FILE.")
    if ears == "vosk" and not (speech.VoskEars.installed() and vosk_model):
        sys.exit("--ears vosk needs the vosk package installed, and a model: --vosk-model DIR.")
    voices = {"chime": speech.ChimeVoice, "piper": lambda: speech.PiperVoice(piper_voice),
              "cloud": lambda: speech.CloudVoice(key)}
    all_ears = {"none": speech.DeafEars, "vosk": lambda: speech.VoskEars(vosk_model),
                "cloud": lambda: speech.CloudEars(key)}
    return voices[voice](), all_ears[ears]()


def run_terminal(server: ExampleServer, lines) -> None:
    """The server's terminal: each line a command. A command that fails is said, and the server goes on."""
    for line in lines:
        words = line.split()
        if not words:
            continue
        try:
            if words[0] == "code":
                server.new_code()
            elif words[0] == "devices":
                for d in server.devices.listed():
                    log.info("%s %s (%s)%s", d["id"], d["name"], d["kind"],
                             ", connected" if server.connected(d["id"]) else "")
            elif words[0] == "show" and len(words) >= 3:
                log.info("%s", server.show(words[1], words[2], words[3] if len(words) > 3 else None))
            elif words[0] == "say" and len(words) >= 3:
                log.info("%s", server.say(words[1], " ".join(words[2:])))
            elif words[0] == "remove" and len(words) == 2:
                if not server.remove(words[1]):
                    log.info("There's no paired device %s.", words[1][:32])
            elif words[0] == "quit":
                return
            else:
                log.info(HELP)
        except Exception as e:  # noqa: BLE001 - the terminal says why, and the server goes on
            log.warning("%s didn't work: %s", words[0], _words(e))


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description="Example Server, for the app to pair with.")
    p.add_argument("--name", default="localhost", help="the name a person types into the app")
    p.add_argument("--listen", default="127.0.0.1", help="the address to listen on (:: for every address)")
    p.add_argument("--port", type=int, default=8443)
    p.add_argument("--http-port", type=int, default=None,
                   help="also serve the pairing page over plain http on this port, for browsers")
    p.add_argument("--config", type=Path, default=HERE / "config.json",
                   help="its config: the users a device can pair as (default: config.json beside it)")
    p.add_argument("--state", type=Path, default=HERE / ".state", help="where its key and devices are kept")
    p.add_argument("--voice", choices=["auto", "chime", "piper", "cloud"], default="auto")
    p.add_argument("--ears", choices=["auto", "none", "vosk", "cloud"], default="auto")
    p.add_argument("--piper-voice", default=os.environ.get("EXAMPLE_PIPER_VOICE", ""),
                   help="a Piper voice's .onnx file (default: EXAMPLE_PIPER_VOICE)")
    p.add_argument("--vosk-model", default=os.environ.get("EXAMPLE_VOSK_MODEL", ""),
                   help="a Vosk model's folder (default: EXAMPLE_VOSK_MODEL)")
    args = p.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format="%(message)s")
    voice, ears = _voice_and_ears(args.voice, args.ears, args.piper_voice, args.vosk_model)
    server = ExampleServer(args.name, args.listen, args.port, args.state, voice, ears,
                           http_port=args.http_port, config=args.config, watch_s=WATCH_S).start()
    if server.upstream:
        log.info("It fronts %s, for the paired app alone.", server.upstream.url)
    if server.users:
        log.info("Its users: %s.", ", ".join(server.users))
    log.info("Its voice: %s. Its ears: %s.", voice.name, ears.name)
    server.new_code()
    log.info(HELP)
    try:
        run_terminal(server, sys.stdin)
    except KeyboardInterrupt:
        pass
    server.stop()
    return 0


if __name__ == "__main__":
    sys.exit(main())
