"""Example Server, driven by a scripted app: the key, pairing, the profile with its pages and icons,
the agent channel showing a page and playing a line, and a talk turn answered aloud.

Run from the repository's root, with no network and nothing to install:

    python3 -m unittest discover -s example -v

Google Cloud's requests are checked against a fake on this machine. With Piper installed and
EXAMPLE_PIPER_VOICE naming a voice, and the vosk package installed and EXAMPLE_VOSK_MODEL naming a
model's folder, the no-account voice and ears are tried too. EXAMPLE_GOOGLE_API_KEY=<key> also makes the real Google Cloud calls.

References: docs/DESIGN.md
"""
from __future__ import annotations

import base64
import http.client
import http.server
import io
import json
import math
import os
import re
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import wave
import zlib
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import client  # noqa: E402
import selfsigned  # noqa: E402
import server  # noqa: E402
import speech  # noqa: E402

HOST = "127.0.0.1"
SCHEMA = HERE.parent / "schema"


def tone(seconds: float, hz: float = 440) -> bytes:
    """16 kHz, 16-bit mono samples of a tone: a stand-in for a person talking."""
    n = int(speech.RATE * seconds)
    return b"".join(struct.pack("<h", int(6000 * math.sin(2 * math.pi * hz * i / speech.RATE))) for i in range(n))


def in_background(fn, *args, **kwargs) -> dict:
    """Run fn in a thread; the dict gets its answer as "result" once it returns."""
    out: dict = {}

    def run():
        out["result"] = fn(*args, **kwargs)

    out["thread"] = threading.Thread(target=run, daemon=True)
    out["thread"].start()
    return out


def poll_until(app: client.App, cmd: str, seconds: float = 10) -> list[dict]:
    """Poll until a command of this kind comes, and do every command given."""
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        commands = app.poll()
        app.obey(commands)
        if any(c["cmd"] == cmd for c in commands):
            return commands
    raise AssertionError(f"no {cmd} command came in {seconds} s")


class ExampleServerTest(unittest.TestCase):
    """One server for the class, and a newly paired app for each test."""

    @classmethod
    def setUpClass(cls):
        cls.state = tempfile.TemporaryDirectory(prefix="example-server-")
        cls.server = server.ExampleServer(HOST, HOST, 0, Path(cls.state.name), wait_s=2).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.stop()
        cls.state.cleanup()

    def setUp(self):
        self.app = client.App(HOST, self.server.port)
        answer = self.app.pair(self.server.new_code())
        self.assertEqual(answer.status, 201, answer.body)

    # -- the key and pairing ---------------------------------------------------------------------------------

    def test_the_key_is_read_with_nothing_sent(self):
        before = self.server.requests
        self.assertEqual(client.read_key(HOST, self.server.port), self.server.pin)
        self.assertEqual(self.server.requests, before)

    def test_a_server_presenting_another_key_is_sent_nothing(self):
        before = self.server.requests
        with self.assertRaises(client.PinMismatch):
            client.request(HOST, self.server.port, "0" * 64, "GET", "/")
        self.assertEqual(self.server.requests, before)

    def test_pairing_gives_a_token_once_and_the_profile(self):
        app = client.App(HOST, self.server.port)
        code = self.server.new_code()
        answer = app.pair(f"{code[:3]} {code[3:]}")
        self.assertEqual(answer.status, 201)
        doc = answer.json()
        self.assertEqual(set(doc), {"ok", "device", "token", "profile"})
        self.assertNotIn("token", doc["device"])
        self.assertEqual(doc["profile"]["name"], "Example Server")
        self.assertEqual(app.pin, self.server.pin)
        again = client.App(HOST, self.server.port).pair(code)
        self.assertEqual(again.status, 410)
        self.assertIn("was used", again.json()["error"])

    def test_wrong_codes_are_counted_and_five_end_the_code(self):
        code = self.server.new_code()
        wrong = f"{(int(code) + 1) % 10 ** 6:06d}"
        for left in (4, 3, 2, 1):
            answer = client.App(HOST, self.server.port).pair(wrong)
            self.assertEqual(answer.status, 403)
            self.assertIn(f"{left} {'try' if left == 1 else 'tries'} left", answer.json()["error"])
        answer = client.App(HOST, self.server.port).pair(wrong)
        self.assertEqual(answer.status, 410)
        self.assertEqual(client.App(HOST, self.server.port).pair(code).status, 410)

    def test_the_token_is_needed_and_a_removed_device_is_told(self):
        me = self.app.get(f"{client.WELL_KNOWN}/me")
        self.assertEqual(me.status, 200)
        self.assertEqual(me.json()["device"]["id"], self.app.device["id"])
        self.assertEqual(self.app.get(f"{client.WELL_KNOWN}/profile").json()["profile"], self.app.profile)
        stranger = client.request(HOST, self.server.port, self.app.pin, "GET", f"{client.WELL_KNOWN}/me")
        self.assertEqual(stranger.status, 401)
        self.assertEqual(stranger.json()["error"], server.UNPAIRED)
        self.assertTrue(self.server.devices.remove(self.app.device["id"]))
        gone = self.app.get(f"{client.WELL_KNOWN}/profile")
        self.assertEqual(gone.status, 401)
        self.assertIn("Pair it again", gone.json()["fix"])

    def test_a_new_certificate_over_the_same_key_keeps_the_pairing(self):
        again = server.ExampleServer(HOST, HOST, 0, Path(self.state.name), wait_s=2).start()
        try:
            self.assertEqual(again.pin, self.app.pin)
            self.app.port = again.port
            self.assertEqual(self.app.get(f"{client.WELL_KNOWN}/me").status, 200)
        finally:
            again.stop()
            self.app.port = self.server.port

    # -- the profile, its pages and icons ------------------------------------------------------------------

    def test_the_navigation_buttons_have_pages_and_icons(self):
        buttons = self.app.profile["buttons"]
        self.assertEqual([b["id"] for b in buttons if b["kind"] == "page"], ["home", "pictures", "about"])
        for b in buttons:
            if b["kind"] == "page":
                page = self.app.get(b["path"])
                self.assertEqual(page.status, 200, b["path"])
                self.assertTrue(page.headers["Content-Type"].startswith("text/html"))
            icon = self.app.get(b["icon"])
            self.assertEqual(icon.headers["Content-Type"], "image/png", b["icon"])
            self.assertEqual(icon.body[:8], b"\x89PNG\r\n\x1a\n")
            width, height = struct.unpack(">II", icon.body[16:24])
            self.assertEqual(width, height, b["icon"])
            self.assertLessEqual(len(icon.body), 64 * 1024)

    def test_pressing_a_navigation_button_tells_the_server(self):
        self.app.hello()
        self.assertEqual(self.server.state_of(self.app.device["id"])["button"], "home")
        self.assertEqual(self.app.press("about").status, 200)
        self.assertEqual(self.server.state_of(self.app.device["id"])["button"], "about")

    # -- the agent channel ---------------------------------------------------------------------------------

    def test_the_agent_shows_a_page(self):
        self.app.hello()
        agent = in_background(self.server.show, self.app.device["id"], "pictures")
        poll_until(self.app, "show")
        agent["thread"].join(10)
        self.assertEqual(agent["result"]["ok"], True, agent["result"])
        self.assertEqual(agent["result"]["data"], {"button": "pictures", "url": "/pictures"})
        self.assertEqual(self.app.shown, "pictures")
        self.assertEqual(self.server.state_of(self.app.device["id"])["button"], "pictures")

    def test_the_agent_says_a_line(self):
        self.app.hello()
        agent = in_background(self.server.say, self.app.device["id"], "The kettle has boiled.")
        poll_until(self.app, "play")
        agent["thread"].join(10)
        self.assertEqual(agent["result"]["data"], {"result": "played"})
        text, sound = self.app.played[-1]
        self.assertEqual(text, "The kettle has boiled.")
        with wave.open(io.BytesIO(sound)) as w:
            self.assertEqual((w.getframerate(), w.getnchannels()), (speech.RATE, 1))
            self.assertGreater(w.getnframes(), 0)

    def test_a_line_is_muted_when_the_speaker_is_off(self):
        self.app.hello()
        self.app.speaker_on = False
        agent = in_background(self.server.say, self.app.device["id"], "Quietly, please.")
        poll_until(self.app, "play")
        agent["thread"].join(10)
        self.assertEqual(agent["result"]["data"]["result"], "muted")

    def test_a_command_the_app_does_not_do_is_never_sent(self):
        self.app.hello()
        result = self.server.command(self.app.device["id"], "capture", {"prompt": "Show me."}, wait_s=1)
        self.assertFalse(result["ok"])
        self.assertIn("doesn't do capture", result["error"])
        self.assertEqual(self.app.poll(), [])

    def test_an_answer_lost_on_the_way_is_given_again(self):
        self.app.hello()
        self.app.poll()
        after, epoch = self.app.seq, self.app.epoch
        agent = in_background(self.server.command, self.app.device["id"], "note", {"text": "Once."}, wait_s=10)
        lost = self.app.poll()
        self.assertEqual([c["cmd"] for c in lost], ["note"])
        self.app.seq, self.app.epoch = after, epoch
        again = self.app.poll()
        self.assertEqual(again, lost)
        self.app.obey(again)
        agent["thread"].join(10)
        self.assertTrue(agent["result"]["ok"])
        self.assertEqual(self.app.poll(), [])

    def test_a_newer_poll_ends_the_one_before(self):
        # A server whose poll waits 20 s, so only the newer poll can end the first one in time.
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            slow = server.ExampleServer(HOST, HOST, 0, Path(state), wait_s=20).start()
            try:
                app = client.App(HOST, slow.port)
                app.pair(slow.new_code())
                channel = app.profile["features"]["channel"]["path"]
                ended: dict = {}

                def first_poll():
                    ended["answer"] = app.get(f"{channel}?after=3&epoch={slow.epoch}").json()
                    ended["at"] = time.monotonic()

                first = threading.Thread(target=first_poll, daemon=True)
                first.start()
                time.sleep(0.5)
                second_started = time.monotonic()
                second = in_background(app.get, channel)
                first.join(5)
                self.assertIn("at", ended, "the first poll didn't end when the newer one came")
                self.assertLess(ended["at"] - second_started, 1.5)
                self.assertEqual(ended["answer"], {"ok": True, "epoch": slow.epoch, "seq": 3, "commands": []})
            finally:
                slow.stop()
            second["thread"].join(5)

    # -- the talk path -----------------------------------------------------------------------------------------

    def test_a_talk_turn_is_heard_and_answered_aloud(self):
        self.app.hello()
        last = self.app.press("assistant", tone(1.5))
        self.assertEqual(last.status, 200)
        self.assertEqual(last.json(), {"ok": True, "heard": None})
        poll_until(self.app, "play")
        self.assertIn("1.5 seconds of sound", self.app.played[-1][0])

    def test_a_talk_part_out_of_order_ends_the_turn(self):
        path = self.app.profile["features"]["talk"]["path"]
        headers = {**self.app._auth(), "Content-Type": "application/octet-stream"}
        answer = client.request(HOST, self.server.port, self.app.pin, "POST",
                                f"{path}?turn=t1&target=assistant&part=1", tone(0.1), headers)
        self.assertEqual(answer.status, 409)
        self.assertIn("Start the turn again", answer.json()["fix"])

    def test_a_talk_turn_to_no_one_is_refused(self):
        answer = self.app.talk("nobody", tone(0.1))
        self.assertEqual(answer.status, 404)
        self.assertIn("assistant", answer.json()["fix"])

    # -- the design's schemas ----------------------------------------------------------------------------------

    def test_the_bodies_follow_the_designs_schemas(self):
        try:
            from jsonschema import Draft202012Validator
            from referencing import Registry, Resource
        except ImportError:
            self.skipTest("jsonschema isn't installed")
        if not SCHEMA.is_dir():
            self.skipTest("the design's schema/ isn't in this checkout")
        schemas = [json.loads(p.read_text()) for p in SCHEMA.glob("*.schema.json")]
        registry = Registry().with_resources((s["$id"], Resource.from_contents(s)) for s in schemas)
        base = "https://viewer.invalid/contract/v1/"

        def check(ref: str, doc: dict) -> None:
            errors = [e.message for e in Draft202012Validator({"$ref": base + ref}, registry=registry).iter_errors(doc)]
            self.assertEqual(errors, [], ref)

        # A server with the profile's usual wait: the class's own waits 2 s, under the schema's least.
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            usual = server.ExampleServer(HOST, HOST, 0, Path(state), wait_s=5).start()
            try:
                app = client.App(HOST, usual.port)
                check("pairing.schema.json#/$defs/pair_answer", app.pair(usual.new_code()).json())
                check("profile.schema.json", app.profile)
                check("pairing.schema.json#/$defs/me_answer", app.get(f"{client.WELL_KNOWN}/me").json())
                check("features.schema.json#/$defs/settings_values", app.get(server.SETTINGS_PATH).json())
                change = {"id": "code-life", "value": "15"}
                check("features.schema.json#/$defs/setting_change", change)
                check("features.schema.json#/$defs/settings_values", app.post_json(server.SETTINGS_PATH, change).json())
                noted = app.post_json(server.SETTINGS_PATH, {"id": "code-tries", "value": 1}).json()
                self.assertIn("notes", noted)
                check("features.schema.json#/$defs/settings_values", noted)
                check("pairing.schema.json#/$defs/refusal",
                      app.post_json(server.SETTINGS_PATH, {"id": "code-life", "value": "7"}).json())
                check("pairing.schema.json#/$defs/refusal", client.App(HOST, usual.port).pair("000000").json())
                app.hello()
                agent = in_background(usual.say, app.device["id"], "Checked against the schema.")
                commands = poll_until(app, "play")
                agent["thread"].join(10)
                check("channel.schema.json#/$defs/poll_answer",
                      {"ok": True, "epoch": app.epoch, "seq": app.seq, "commands": commands})
                check("features.schema.json#/$defs/talk_answer", app.press("assistant", tone(0.2)).json())
            finally:
                usual.stop()


class PairingPageTest(unittest.TestCase):
    """The pairing page: shown to anyone at / on both doors, its QR as the design says, a new code once
    one is used or ends, and the app's own pages kept to the paired app."""

    @classmethod
    def setUpClass(cls):
        cls.state = tempfile.TemporaryDirectory(prefix="example-server-")
        cls.server = server.ExampleServer(HOST, HOST, 0, Path(cls.state.name), wait_s=2, http_port=0).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.stop()
        cls.state.cleanup()

    def tls(self, path: str, headers: dict | None = None) -> client.Answer:
        return client.request(HOST, self.server.port, self.server.pin, "GET", path, headers=headers)

    def plain(self, method: str, path: str) -> tuple[int, str, bytes]:
        conn = http.client.HTTPConnection(HOST, self.server.http_port, timeout=10)
        try:
            conn.request(method, path, body=b"{}" if method == "POST" else None)
            answer = conn.getresponse()
            return answer.status, answer.headers.get("Content-Type", ""), answer.read()
        finally:
            conn.close()

    def code_on(self, page: bytes) -> str:
        found = re.search(r'class="typed code">(\d{3}) (\d{3})<', page.decode())
        self.assertIsNotNone(found, "the page shows the code as text")
        return found.group(1) + found.group(2)

    def test_the_pairing_page_is_shown_without_the_credential_on_both_doors(self):
        over_tls = self.tls("/")
        self.assertEqual(over_tls.status, 200)
        self.assertTrue(over_tls.headers["Content-Type"].startswith("text/html"))
        status, kind, over_plain = self.plain("GET", "/")
        self.assertEqual((status, kind.split(";")[0]), (200, "text/html"))
        for page in (over_tls.body, over_plain):
            text = page.decode()
            self.assertIn(f'class="typed">{self.server.typed_name()}<', text)
            self.assertIn("<svg", text)
            self.assertRegex(text, r"for (\d+ more minutes|1 more minute|less than a minute)")
            self.assertNotRegex(text, r'(src|href)="(https?:)?//', "the page fetches nothing from elsewhere")
        self.assertEqual(self.code_on(over_tls.body), self.code_on(over_plain), "both doors show the same code")

    def test_the_qr_holds_the_name_and_the_code_as_the_design_says(self):
        page = self.tls("/").body.decode()
        code = self.code_on(page.encode())
        text = self.server.qr_text(code)
        self.assertRegex(text, r"^[A-Za-z0-9.-]+(:[0-9]{1,5})? [0-9]{6}$")
        self.assertEqual(text, f"{self.server.typed_name()} {code}")
        self.assertIn(server.qr_svg(server.qr_modules(text)), page)
        on_443 = server.ExampleServer("example.org", HOST, 0)
        on_443.port = 443
        self.assertEqual(on_443.qr_text("482913"), "example.org 482913", "no port when it's 443")
        by_address = server.ExampleServer("2001:db8::10", HOST, 0)
        by_address.port = 8443
        self.assertEqual(by_address.qr_text("482913"), "[2001:db8::10]:8443 482913", "an IPv6 address in brackets")
        by_address.port = 443
        self.assertEqual(by_address.typed_name(), "[2001:db8::10]")

    def test_a_qr_scanner_reads_the_name_and_the_code(self):
        decoder = shutil.which("zbarimg")
        if decoder is None:
            if os.environ.get("VIEWER_CHECK") == "1":
                self.fail("the check has no QR decoder (zbarimg)")
            self.skipTest("no QR decoder here: zbarimg, from zbar-tools, reads the QR")
        text = "example.org:8443 482913"
        with tempfile.TemporaryDirectory() as d:
            picture = Path(d, "qr.png")
            picture.write_bytes(png(server.qr_modules(text)))
            read = subprocess.run([decoder, "--raw", "-q", str(picture)], capture_output=True, text=True, timeout=30)
        self.assertEqual(read.stdout.strip(), text, read.stderr)

    def test_a_used_or_ended_code_gives_a_new_qr(self):
        first = self.code_on(self.tls("/").body)
        generation = self.tls(server.PAIRING_STATE).json()["generation"]
        self.assertEqual(client.App(HOST, self.server.port).pair(first).status, 201)
        state = self.tls(server.PAIRING_STATE).json()
        self.assertEqual(state["left_s"], 0, "the page learns the code was used")
        self.assertNotIn("code", json.dumps(state), "the state never holds the code")
        shown = self.code_on(self.tls("/").body)
        for said in (json.dumps(state), json.dumps(self.tls(server.PAIRING_STATE).json())):
            self.assertNotIn(first, said)
            self.assertNotIn(shown, said)
            self.assertNotRegex(said, r"[0-9]{6}", "no code's digits, under any key")
        second = self.code_on(self.tls("/").body)
        self.assertNotEqual(second, first)
        self.assertGreater(self.tls(server.PAIRING_STATE).json()["generation"], generation)
        self.server.code._until = time.monotonic() - 1
        self.assertEqual(self.tls(server.PAIRING_STATE).json()["left_s"], 0, "the page learns the code ended")
        third = self.code_on(self.tls("/").body)
        self.assertNotIn(third, (first, second))

    def test_the_apps_pages_need_the_credential(self):
        app = client.App(HOST, self.server.port)
        self.assertEqual(app.pair(self.code_on(self.tls("/").body)).status, 201)
        cookie = app.profile["features"]["device_cookie"]
        self.assertEqual(cookie["name"], server.DEVICE_COOKIE)
        for b in app.profile["buttons"]:
            if b["kind"] != "page":
                continue
            self.assertIn(b["path"], cookie["paths"])
            refused = self.tls(b["path"])
            self.assertEqual(refused.status, 401, b["path"])
            self.assertIn(b'href="/"', refused.body, "a refused page shows the way to the pairing page")
            self.assertEqual(self.tls(b["path"], {"Cookie": f"{server.DEVICE_COOKIE}=not-a-token"}).status, 401)
            self.assertEqual(self.tls(b["path"], {"Cookie": f"{server.DEVICE_COOKIE}={app.token}"}).status, 200)
            self.assertEqual(app.get(b["path"]).status, 200)
        self.assertNotIn("/", cookie["paths"], "the pairing page never meets the app's pages")

    def test_the_plain_door_serves_the_pairing_page_alone(self):
        for method, path in (("GET", "/home"), ("GET", "/icons/go-home.png"),
                             ("GET", f"{client.WELL_KNOWN}/profile"), ("POST", f"{client.WELL_KNOWN}/pair")):
            status, _, body = self.plain(method, path)
            self.assertEqual(status, 404, path)
            self.assertIn("over https", json.loads(body)["fix"])

    def test_the_code_is_never_logged(self):
        with self.assertLogs("example", "INFO") as logged:
            code = self.server.new_code()
            self.tls("/")
        self.assertNotIn(code, "\n".join(logged.output))


class UserPairingTest(unittest.TestCase):
    """Pairing as one of the users the config lists: a code per user on the page, the user kept with
    the device's pairing, and its Home showing that user's context whatever its address asks."""

    @classmethod
    def setUpClass(cls):
        cls.state = tempfile.TemporaryDirectory(prefix="example-server-")
        cls.users = server.load_config(server.HERE / "config.json")["users"]
        cls.server = server.ExampleServer(HOST, HOST, 0, Path(cls.state.name), wait_s=2, users=cls.users).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.stop()
        cls.state.cleanup()

    def tls(self, path: str, headers: dict | None = None) -> client.Answer:
        return client.request(HOST, self.server.port, self.server.pin, "GET", path, headers=headers)

    def codes(self) -> dict[str, str]:
        """Each user's code, as the pairing page shows it."""
        page = self.tls("/").body.decode()
        found = re.findall(r'<h2>Pair as ([^<]+)</h2>.*?class="typed code">([0-9]{3}) ([0-9]{3})<', page, re.S)
        return {user: a + b for user, a, b in found}

    def paired_as(self, user: str) -> client.App:
        app = client.App(HOST, self.server.port)
        self.assertEqual(app.pair(self.codes()[user]).status, 201)
        return app

    def home(self, app: client.App, path: str) -> str:
        return self.tls(path, {"Cookie": f"{server.DEVICE_COOKIE}={app.token}"}).body.decode()

    def test_the_users_are_the_configs_and_named_nowhere_in_the_code(self):
        self.assertEqual(self.users, ["user1", "user2"], "the example's config lists user1 and user2")
        for name in self.users:
            self.assertNotIn(name, (server.HERE / "server.py").read_text())
        with tempfile.TemporaryDirectory() as d:
            config = Path(d, "config.json")
            config.write_text(json.dumps({"users": ["visitor"]}))
            self.assertEqual(server.load_config(config)["users"], ["visitor"])
            self.assertEqual(server.load_config(Path(d, "none.json")), {}, "no config, no users")
        with self.assertRaises(ValueError):
            server.ExampleServer(HOST, HOST, 0, users=["not a name"])

    def test_the_page_shows_a_qr_and_a_code_for_each_user(self):
        page = self.tls("/").body.decode()
        codes = self.codes()
        self.assertEqual(sorted(codes), self.users)
        self.assertEqual(len(set(codes.values())), len(codes), "each user has a code of their own")
        for code in codes.values():
            self.assertIn(server.qr_svg(server.qr_modules(self.server.qr_text(code))), page)

    def test_a_device_is_the_user_whose_code_it_paired_with(self):
        app = self.paired_as("user2")
        self.assertEqual(app.device["user"], "user2")
        self.assertEqual(app.button("home")["path"], "/home?user=user2")
        self.assertEqual(app.get(f"{client.WELL_KNOWN}/profile").json()["profile"], app.profile)
        self.assertIn("This is user2's Home.", self.home(app, "/home?user=user2"))
        self.assertIn(app.device["id"], {d["id"] for d in self.server.devices.listed() if d.get("user") == "user2"})

    def test_the_address_cant_change_whose_context_it_is(self):
        app = self.paired_as("user1")
        for path in ("/home?user=user2", "/home", "/home?user=user1&user=user2"):
            page = self.home(app, path)
            self.assertIn("This is user1's Home.", page, path)
            self.assertNotIn("user2's Home", page, path)

    def test_a_used_code_is_renewed_and_the_other_users_stays(self):
        before = self.codes()
        self.paired_as("user1")
        each = self.tls(server.PAIRING_STATE).json()["each_left_s"]
        self.assertEqual(each[self.users.index("user1")], 0, "the page learns user1's code was used")
        self.assertGreater(each[self.users.index("user2")], 0)
        after = self.codes()
        self.assertNotEqual(after["user1"], before["user1"])
        self.assertEqual(after["user2"], before["user2"])
        state = json.dumps(self.tls(server.PAIRING_STATE).json())
        self.assertNotRegex(state, r"[0-9]{6}", "the state never holds a code")

    def test_a_wrong_code_counts_against_every_users_code(self):
        codes = self.codes()
        wrong = next(f"{n:06d}" for n in range(10 ** 6) if f"{n:06d}" not in codes.values())
        answer = client.App(HOST, self.server.port).pair(wrong)
        self.assertEqual(answer.status, 403)
        self.assertIn("tries left", answer.json()["error"])
        self.assertEqual({u: self.server.codes[u]._wrong for u in self.users}, {u: 1 for u in self.users})
        for user in self.users:
            self.server.new_code(user)


class _Upstream(http.server.BaseHTTPRequestHandler):
    """The server an example fronts, in the test: a page with its own script, a redirect to its own
    address, a stream, and an echo; each request it's sent is kept."""

    protocol_version = "HTTP/1.1"
    seen: list = []

    def log_message(self, fmt: str, *args) -> None:
        pass

    def _answer(self, status: int, body: bytes, kind: str, headers: dict | None = None) -> None:
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.seen.append((self.command, self.path, dict(self.headers)))
        if self.path == "/":
            return self._answer(200, b'<!DOCTYPE html><title>Fronted Home</title><script src="/app.js"></script>',
                                "text/html; charset=utf-8", {"Set-Cookie": "theme=dark; Domain=other.example; Path=/"})
        if self.path == "/app.js":
            return self._answer(200, b"document.title = 'run';", "application/javascript")
        if self.path == "/cookies":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", "2")
            self.send_header("Set-Cookie", f"{server.DEVICE_COOKIE}=not-the-device; Path=/")
            self.send_header("Set-Cookie", "theme=dark; Path=/")
            self.end_headers()
            self.wfile.write(b"ok")
            return
        if self.path == "/old":
            host = self.headers["Host"]
            return self._answer(302, b"", "text/plain", {"Location": f"http://{host}/chart?x=1"})
        if self.path == "/events":
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for n in range(3):
                self.wfile.write(f"data: {n}\n\n".encode())
                self.wfile.flush()
            self.close_connection = True
            return
        return self._answer(404, b"no", "text/plain")

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.seen.append((self.command, self.path, dict(self.headers)))
        return self._answer(200, body, "application/octet-stream")


class ProxyTest(unittest.TestCase):
    """Fronting another server: the paired app's requests are passed on, with its credential checked
    first and never passed on; the example's own paths stay its own; an unpaired request reaches
    nothing."""

    @classmethod
    def setUpClass(cls):
        cls.upstream = http.server.ThreadingHTTPServer((HOST, 0), _Upstream)
        threading.Thread(target=cls.upstream.serve_forever, daemon=True).start()
        cls.state = tempfile.TemporaryDirectory(prefix="example-server-")
        cls.proxied = {"to": f"http://{HOST}:{cls.upstream.server_address[1]}", "name": "Fronted",
                       "buttons": [{"id": "home", "label": "Home", "icon": "home", "path": "/"},
                                   {"id": "chart", "label": "Chart", "icon": "chart", "path": "/chart"}]}
        cls.server = server.ExampleServer(HOST, HOST, 0, Path(cls.state.name), wait_s=2, http_port=0,
                                          users=["user1"], proxied=cls.proxied).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.stop()
        cls.upstream.shutdown()
        cls.upstream.server_close()
        cls.state.cleanup()

    def setUp(self):
        _Upstream.seen.clear()

    def tls(self, method: str, path: str, headers: dict | None = None, body: bytes | None = None) -> client.Answer:
        return client.request(HOST, self.server.port, self.server.pin, method, path, body, headers)

    def paired(self) -> client.App:
        page = self.tls("GET", "/pair").body.decode()
        code = "".join(re.search(r'class="typed code">([0-9]{3}) ([0-9]{3})<', page).groups())
        app = client.App(HOST, self.server.port)
        self.assertEqual(app.pair(code).status, 201)
        _Upstream.seen.clear()
        return app

    def cookie(self, app: client.App, more: str = "") -> dict:
        return {"Cookie": f"{more}{server.DEVICE_COOKIE}={app.token}"}

    def test_an_unpaired_request_never_reaches_the_fronted_server(self):
        for method, path, headers in (("GET", "/", None), ("GET", "/app.js", None), ("GET", "/chart", None),
                                      ("POST", "/echo", {"Content-Type": "application/json"}),
                                      ("GET", "/", {"Cookie": f"{server.DEVICE_COOKIE}=not-a-token"}),
                                      ("GET", "/", {"Authorization": "Bearer not-a-token"})):
            answer = self.tls(method, path, headers, b"{}" if method == "POST" else None)
            self.assertEqual(answer.status, 401, path)
            self.assertIn(b'href="/pair"', answer.body, "the way to the pairing page")
        self.assertEqual(_Upstream.seen, [])

    def test_the_examples_own_paths_are_never_passed_on(self):
        app = self.paired()
        pairing = self.tls("GET", "/pair")
        self.assertEqual(pairing.status, 200)
        self.assertIn(b"Pair with Example Server", pairing.body)
        for path in ("/pairing-state", f"{client.WELL_KNOWN}/me", f"{client.WELL_KNOWN}/profile",
                     "/icons/go-home.png", "/viewer/nothing-here"):
            self.tls("GET", path, self.cookie(app) | app._auth())
        conn = http.client.HTTPConnection(HOST, self.server.http_port, timeout=10)
        conn.request("GET", "/")
        plain = conn.getresponse()
        self.assertEqual((plain.status, b"Pair with Example Server" in plain.read()), (200, True),
                         "the plain door shows the pairing page at / too")
        conn.close()
        self.assertEqual(_Upstream.seen, [])

    def test_a_fronted_page_loads_with_its_own_script_and_never_sees_the_credential(self):
        app = self.paired()
        page = self.tls("GET", "/", self.cookie(app, "theme=light; ") | app._auth())
        self.assertEqual(page.status, 200)
        self.assertIn(b"<title>Fronted Home</title>", page.body)
        self.assertEqual(page.headers["Set-Cookie"], "theme=dark; Path=/", "its cookie is kept to this server")
        script = self.tls("GET", "/app.js", self.cookie(app))
        self.assertEqual((script.status, script.headers["Content-Type"]), (200, "application/javascript"))
        self.assertEqual(script.body, b"document.title = 'run';")
        self.assertEqual([p for _, p, _ in _Upstream.seen], ["/", "/app.js"])
        for _, _, headers in _Upstream.seen:
            lower = {k.lower(): v for k, v in headers.items()}
            self.assertNotIn("authorization", lower)
            self.assertNotIn(server.DEVICE_COOKIE, lower.get("cookie", ""))
            self.assertEqual(lower["host"], self.proxied["to"].split("//")[1])
        self.assertEqual({k.lower(): v for k, v in _Upstream.seen[0][2].items()}["cookie"], "theme=light")

    def test_the_profile_is_the_configs_and_its_redirects_and_streams_stay_here(self):
        app = self.paired()
        self.assertEqual(app.profile["name"], "Fronted")
        self.assertEqual([(b["id"], b["path"]) for b in app.profile["buttons"]], [("home", "/"), ("chart", "/chart")])
        self.assertEqual(app.profile["features"]["device_cookie"]["paths"], ["/"])
        self.assertEqual(app.profile["buttons"][0].get("start"), True)
        moved = self.tls("GET", "/old", self.cookie(app))
        self.assertEqual((moved.status, moved.headers["Location"]), (302, "/chart?x=1"))
        stream = self.tls("GET", "/events", self.cookie(app))
        self.assertEqual(stream.body, b"data: 0\n\ndata: 1\n\ndata: 2\n\n")
        echoed = self.tls("POST", "/echo", self.cookie(app) | {"Content-Type": "application/octet-stream"}, b"\x00hi")
        self.assertEqual(echoed.body, b"\x00hi")

    def test_the_fronted_server_cant_set_the_devices_cookie(self):
        app = self.paired()
        answer = self.tls("GET", "/cookies", self.cookie(app))
        self.assertEqual(answer.status, 200)
        self.assertEqual(answer.headers.get_all("Set-Cookie"), ["theme=dark; Path=/"],
                         "the device's cookie is dropped, the others kept")

    def test_only_the_path_and_query_are_passed_on(self):
        app = self.paired()
        absolute = f"http://{HOST}:{self.server.port}/chart?x=1"
        self.tls("GET", absolute, self.cookie(app))
        self.assertEqual([p for _, p, _ in _Upstream.seen], ["/chart?x=1"])

    def test_a_fronted_server_that_doesnt_answer_is_said_in_words(self):
        with tempfile.TemporaryDirectory() as d:
            gone = server.ExampleServer(HOST, HOST, 0, Path(d), wait_s=2,
                                        proxied={**self.proxied, "to": f"http://{HOST}:9"}).start()
            try:
                page = client.request(HOST, gone.port, gone.pin, "GET", "/pair").body.decode()
                code = "".join(re.search(r'class="typed code">([0-9]{3}) ([0-9]{3})<', page).groups())
                app = client.App(HOST, gone.port)
                self.assertEqual(app.pair(code).status, 201)
                answer = client.request(HOST, gone.port, gone.pin, "GET", "/chart", headers=self.cookie(app))
                self.assertEqual(answer.status, 502)
                self.assertIn("didn't answer", answer.json()["error"])
            finally:
                gone.stop()

    def test_a_proxy_config_that_cant_be_used_is_refused(self):
        for bad in ({"to": "ftp://host"}, {"to": "http://host:8000", "buttons": []},
                    {"to": "http://host:8000/app", "buttons": [{"id": "home", "label": "Home", "icon": "home", "path": "/"}]},
                    {"to": "http://host:8000", "buttons": [{"id": "Home", "label": "Home", "icon": "home", "path": "/"}]},
                    {"to": "http://host:8000", "buttons": [{"id": "home", "label": "Home", "icon": "home", "path": "//x"}]}):
            with self.assertRaises(ValueError, msg=str(bad)):
                server.check_proxy(bad)
# A server to front, named in a config and never reached by these tests.
FRONTED = {"to": f"http://{HOST}:9", "name": "Fronted",
           "buttons": [{"id": "home", "label": "Home", "icon": "home", "path": "/"}]}


class ProfileRevisionTest(unittest.TestCase):
    """The profile's revision: it follows the profile and its pages, a matching If-None-Match is
    answered 304, the config and pages are read again without a restart, a bad config is kept out,
    and an app whose channel is up is told at once."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory(prefix="example-server-")
        root = Path(self.dir.name)
        self.pages = root / "pages"
        shutil.copytree(server.HERE / "pages", self.pages)
        self.config = root / "config.json"
        self.config.write_text(json.dumps({"users": []}))
        self.server = server.ExampleServer(HOST, HOST, 0, root / "state", wait_s=2, config=self.config,
                                           pages=self.pages).start()
        self.app = client.App(HOST, self.server.port)
        self.assertEqual(self.app.pair(self.server.new_code()).status, 201)

    def tearDown(self):
        self.server.stop()
        self.dir.cleanup()

    def profile(self, headers: dict | None = None) -> client.Answer:
        return client.request(HOST, self.server.port, self.server.pin, "GET", f"{client.WELL_KNOWN}/profile",
                              headers={**self.app._auth(), **(headers or {})})

    def change(self, page: str) -> None:
        with (self.pages / page).open("a", encoding="utf-8") as f:
            f.write(f"<!-- changed {time.monotonic_ns()} -->\n")

    def page_revisions(self, profile: dict) -> dict[str, str]:
        return {b["id"]: b["revision"] for b in profile["buttons"] if b["kind"] == "page"}

    def test_the_revision_follows_the_profile_and_each_page(self):
        first = self.profile()
        self.assertEqual(first.status, 200)
        revision = first.json()["profile"]["revision"]
        self.assertEqual(first.headers["ETag"], f'"{revision}"')
        self.assertEqual(self.app.profile["revision"], revision, "pairing gives the same profile")
        self.assertEqual(self.profile().json()["profile"]["revision"], revision, "nothing changed, no new revision")
        pages_before = self.page_revisions(first.json()["profile"])
        self.change("about.html")
        self.assertTrue(self.server.reload())
        after = self.profile().json()["profile"]
        self.assertNotEqual(after["revision"], revision)
        pages_after = self.page_revisions(after)
        self.assertNotEqual(pages_after["about"], pages_before["about"])
        self.assertEqual({k: v for k, v in pages_after.items() if k != "about"},
                         {k: v for k, v in pages_before.items() if k != "about"}, "the other pages keep theirs")

    def test_a_matching_if_none_match_is_answered_304(self):
        etag = self.profile().headers["ETag"]
        for asked in (etag, f"W/{etag}", f'"older", {etag}'):
            same = self.profile({"If-None-Match": asked})
            self.assertEqual(same.status, 304, asked)
            self.assertEqual(same.body, b"")
            self.assertEqual(same.headers["ETag"], etag)
        self.assertEqual(self.profile({"If-None-Match": '"older"'}).status, 200)
        self.change("pictures.html")
        self.server.reload()
        newer = self.profile({"If-None-Match": etag})
        self.assertEqual(newer.status, 200, "a changed profile is sent whole")
        self.assertNotEqual(newer.headers["ETag"], etag)

    def test_the_config_and_pages_are_read_again_without_a_restart(self):
        watching = server.ExampleServer(HOST, HOST, 0, Path(self.dir.name) / "state2", wait_s=2,
                                        config=self.config, pages=self.pages, watch_s=0.1).start()
        try:
            self.config.write_text(json.dumps({"users": ["user1", "visitor"]}))
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and watching.users != ["user1", "visitor"]:
                time.sleep(0.1)
            self.assertEqual(watching.users, ["user1", "visitor"])
            page = client.request(HOST, watching.port, watching.pin, "GET", "/").body.decode()
            self.assertIn("Pair as visitor", page)
            before = watching.profile_for({})["revision"]
            self.change("index.html")
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline and watching.profile_for({})["revision"] == before:
                time.sleep(0.1)
            self.assertNotEqual(watching.profile_for({})["revision"], before)
        finally:
            watching.stop()

    def test_a_config_that_cant_be_used_is_refused_and_the_one_before_kept(self):
        self.config.write_text(json.dumps({"users": ["user1"]}))
        self.assertTrue(self.server.reload())
        for bad in ("{ not json", json.dumps({"users": ["not a name"]}), json.dumps({"users": ["user1", "user1"]}),
                    json.dumps({"users": "user1"}), json.dumps(["user1"]),
                    json.dumps({"users": ["user1"], "proxy": {"to": "ftp://host"}})):
            self.config.write_text(bad)
            with self.assertLogs("example", "WARNING") as logged:
                self.assertFalse(self.server.reload(), bad)
            self.assertIn("the one before is kept", logged.output[0])
            self.assertEqual(self.server.users, ["user1"], bad)
            self.assertIsNone(self.server.upstream, bad)

    def test_a_proxy_added_or_taken_out_of_the_config_is_used_without_a_restart(self):
        self.config.write_text(json.dumps({"users": [], "proxy": FRONTED}))
        self.assertTrue(self.server.reload())
        self.assertEqual((self.server.pairing_path, self.server.upstream.url), ("/pair", FRONTED["to"]))
        self.assertEqual(self.profile().json()["profile"]["name"], "Fronted")
        self.config.write_text(json.dumps({"users": []}))
        self.assertTrue(self.server.reload())
        self.assertEqual((self.server.pairing_path, self.server.upstream), ("/", None))
        self.assertEqual(self.profile().json()["profile"]["name"], "Example Server")

    def test_a_proxied_button_at_one_of_the_examples_own_paths_carries_no_revision(self):
        at_home = {**FRONTED, "buttons": [{"id": "home", "label": "Home", "icon": "home", "path": "/home"}]}
        self.config.write_text(json.dumps({"users": [], "proxy": at_home}))
        self.assertTrue(self.server.reload())
        before = self.profile().json()["profile"]
        self.assertNotIn("revision", before["buttons"][0], "the page is the fronted server's, not the example's file")
        self.change("index.html")
        self.assertTrue(self.server.reload())
        self.assertEqual(self.profile().json()["profile"]["revision"], before["revision"],
                         "the example's own Home changing changes nothing it fronts")

    def test_a_config_change_reaches_the_profiles_about_and_its_revision(self):
        before = self.profile().json()["profile"]
        self.config.write_text(json.dumps({"users": ["user1", "visitor"]}))
        self.assertTrue(self.server.reload())
        after = self.profile().json()["profile"]
        self.assertIn({"label": "Users", "value": "user1, visitor"}, after["about"]["items"])
        self.assertNotEqual(after["revision"], before["revision"])

    def test_an_app_whose_channel_is_up_is_told_at_once(self):
        self.app.hello()
        self.app.poll()
        revision = self.app.profile["revision"]
        self.change("about.html")
        threading.Timer(0.3, self.server.reload).start()
        poll_until(self.app, "profile", seconds=15)
        self.assertNotEqual(self.app.profile["revision"], revision, "the app took the new profile")


class SettingsAndAboutTest(unittest.TestCase):
    """The server's sections of the app's Settings and About: the settings it declares, their values
    read and set with the device's token, a value it can't take refused in words, and each setting's
    effect; and its version and users in About."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory(prefix="example-server-")
        self.state = Path(self.dir.name) / "state"
        self.server = server.ExampleServer(HOST, HOST, 0, self.state, wait_s=2, users=["user1", "user2"]).start()
        self.app = client.App(HOST, self.server.port)
        self.assertEqual(self.app.pair(self.server.new_code("user1")).status, 201)

    def tearDown(self):
        self.server.stop()
        self.dir.cleanup()

    def values(self) -> client.Answer:
        return self.app.get(server.SETTINGS_PATH)

    def change(self, doc: object) -> client.Answer:
        return self.app.post_json(server.SETTINGS_PATH, doc)

    def test_the_profile_declares_its_settings_and_about(self):
        settings = self.app.profile["settings"]
        self.assertEqual(settings["values"], server.SETTINGS_PATH)
        self.assertEqual([s["id"] for s in settings["items"]], ["home-context", "code-life", "code-tries"])
        self.assertNotIn("path", settings)
        about = self.app.profile["about"]["items"]
        self.assertIn({"label": "Version", "value": server.VERSION}, about)
        self.assertIn({"label": "Users", "value": "user1, user2"}, about)

    def test_the_values_are_read_and_set_and_kept(self):
        self.assertEqual(self.values().json(), {"ok": True, "values": {"home-context": True, "code-life": "5",
                                                                     "code-tries": 5}})
        answer = self.change({"id": "code-life", "value": "15"})
        self.assertEqual(answer.status, 200)
        self.assertEqual(answer.json()["values"]["code-life"], "15")
        self.assertEqual(self.server.code_life_s, 900)
        before = time.monotonic()
        self.server.new_code("user2")
        self.assertAlmostEqual(self.server.codes["user2"]._until - before, 900, delta=5, msg="a new code lasts 15 minutes")
        self.server.stop()
        again = server.ExampleServer(HOST, HOST, 0, self.state, wait_s=2, users=["user1", "user2"]).start()
        try:
            self.assertEqual(again.settings.values()["code-life"], "15", "the values are kept across a restart")
        finally:
            again.stop()
            self.server = server.ExampleServer(HOST, HOST, 0, self.state, wait_s=2).start()

    def test_a_number_setting_is_set_and_ends_a_code_at_its_count(self):
        answer = self.change({"id": "code-tries", "value": 2})
        self.assertEqual(answer.status, 200)
        self.assertEqual(answer.json()["values"]["code-tries"], 2)
        self.server.new_code("user2")
        stranger = client.App(HOST, self.server.port)
        first = stranger.pair("000000")
        self.assertEqual(first.status, 403)
        self.assertIn("After 2 wrong codes the code ends: 1 try left.", first.json()["error"])
        self.assertEqual(stranger.pair("000000").status, 410, "the second wrong code ends it")

    def test_a_setting_has_a_note_only_while_it_needs_one(self):
        self.assertNotIn("notes", self.values().json())
        noted = {"code-tries": server.ONE_TRY}
        self.assertEqual(self.change({"id": "code-tries", "value": 1}).json()["notes"], noted)
        self.assertEqual(self.values().json()["notes"], noted, "read again, it's still there")
        self.assertEqual(self.change({"id": "code-life", "value": "15"}).json()["notes"], noted)
        self.assertNotIn("notes", self.change({"id": "code-tries", "value": 5}).json())

    def test_home_shows_whose_it_is_only_while_the_setting_is_on(self):
        cookie = {"Cookie": f"{server.DEVICE_COOKIE}={self.app.token}"}
        home = lambda: client.request(HOST, self.server.port, self.server.pin, "GET", "/home", headers=cookie).body
        self.assertIn(b"This is user1's Home.", home())
        self.assertEqual(self.change({"id": "home-context", "value": False}).status, 200)
        self.assertNotIn(b"user1's Home", home())

    def test_turning_whose_home_off_gives_home_another_revision_and_the_app_is_told(self):
        home = lambda profile: next(b for b in profile["buttons"] if b["id"] == "home")
        others = lambda profile: {b["id"]: b.get("revision") for b in profile["buttons"] if b["id"] != "home"}
        self.app.hello()
        self.app.poll()
        before = self.app.profile
        threading.Timer(0.3, self.server.set_setting, ({"id": "home-context", "value": False},)).start()
        poll_until(self.app, "profile", seconds=15)
        after = self.app.profile
        self.assertNotEqual(after["revision"], before["revision"])
        self.assertNotEqual(home(after)["revision"], home(before)["revision"])
        self.assertEqual(others(after), others(before), "only Home shows the setting")
        self.assertEqual(self.change({"id": "home-context", "value": True}).status, 200)
        self.assertEqual(self.app.get(f"{client.WELL_KNOWN}/profile").json()["profile"]["revision"], before["revision"],
                         "turned on again, Home is as it was")

    def test_a_value_the_server_cant_take_is_refused_in_words_and_nothing_changes(self):
        for doc, words in (({"id": "code-life", "value": "7"}, "is one of: 5 minutes, 15 minutes"),
                           ({"id": "code-life", "value": ["15"]}, "is one of: 5 minutes, 15 minutes"),
                           ({"id": "code-life", "value": {"minutes": 15}}, "is one of: 5 minutes, 15 minutes"),
                           ({"id": "code-life", "value": 15}, "is one of: 5 minutes, 15 minutes"),
                           ({"id": "home-context", "value": "yes"}, "is on or off"),
                           ({"id": "home-context", "value": [True]}, "is on or off"),
                           ({"id": "code-tries", "value": 0}, "is a number from 1 to 10, in steps of 1"),
                           ({"id": "code-tries", "value": 11}, "is a number from 1 to 10, in steps of 1"),
                           ({"id": "code-tries", "value": 2.5}, "is a number from 1 to 10, in steps of 1"),
                           ({"id": "code-tries", "value": "3"}, "is a number from 1 to 10, in steps of 1"),
                           ({"id": "code-tries", "value": True}, "is a number from 1 to 10, in steps of 1"),
                           ({"id": "volume", "value": True}, "There's no setting volume"),
                           ({"id": ["code-life"], "value": "15"}, "There's no setting"),
                           ({"id": "code-life"}, "Send one setting")):
            answer = self.change(doc)
            self.assertEqual(answer.status, 400, doc)
            self.assertIn(words, answer.json()["error"], doc)
        self.assertEqual(self.values().json()["values"], {"home-context": True, "code-life": "5",
                                                          "code-tries": 5})

    def test_the_values_need_the_devices_token(self):
        stranger = client.request(HOST, self.server.port, self.server.pin, "GET", server.SETTINGS_PATH)
        self.assertEqual(stranger.status, 401)
        body = json.dumps({"id": "code-life", "value": "30"}).encode()
        posted = client.request(HOST, self.server.port, self.server.pin, "POST", server.SETTINGS_PATH, body,
                                {"Content-Type": "application/json"})
        self.assertEqual(posted.status, 401)
        self.assertEqual(self.values().json()["values"]["code-life"], "5")


def png(modules: list[list[bool]], scale: int = 8, border: int = 4) -> bytes:
    """A QR's modules as a black-and-white PNG, for a scanner to read."""
    side = (len(modules) + 2 * border) * scale
    rows = []
    for y in range(side):
        my = y // scale - border
        row = bytearray([0])
        for x in range(side):
            mx = x // scale - border
            dark = 0 <= my < len(modules) and 0 <= mx < len(modules) and modules[my][mx]
            row.append(0 if dark else 255)
        rows.append(bytes(row))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", side, side, 8, 0, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


def pinned_connection(port: int, pin: str, host: str = HOST) -> http.client.HTTPSConnection:
    """One kept-alive connection, opened only to the pinned key."""
    conn = http.client.HTTPSConnection(host, port, timeout=10, context=client._context())
    conn.connect()
    assert selfsigned.spki_sha256(conn.sock.getpeercert(binary_form=True)) == pin
    return conn


def answer_of(conn: http.client.HTTPSConnection, method: str, path: str, body: bytes | None = None,
              headers: dict | None = None) -> tuple[int, bytes]:
    conn.request(method, path, body=body, headers=headers or {})
    answer = conn.getresponse()
    return answer.status, answer.read()


class FailingVoice:
    name = "a voice that fails"

    def speak(self, text: str) -> tuple[bytes, str]:
        raise RuntimeError("the voice's engine stopped")


class FailingEars:
    name = "ears that fail"

    def hear(self, pcm: bytes, rate: int = speech.RATE) -> str | None:
        raise RuntimeError("the recogniser couldn't be reached")


class ServerFaultsTest(unittest.TestCase):
    """What the server does when things go wrong, and what it keeps on the disk."""

    @classmethod
    def setUpClass(cls):
        cls.state = tempfile.TemporaryDirectory(prefix="example-server-")
        cls.server = server.ExampleServer(HOST, HOST, 0, Path(cls.state.name), wait_s=2).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.stop()
        cls.state.cleanup()

    def setUp(self):
        self.app = client.App(HOST, self.server.port)
        self.assertEqual(self.app.pair(self.server.new_code()).status, 201)
        self.auth = {"Authorization": f"Bearer {self.app.token}"}

    def refusal(self, answer: client.Answer, status: int) -> dict:
        self.assertEqual(answer.status, status, answer.body[:200])
        self.assertEqual(answer.headers["Content-Type"], "application/json")
        doc = answer.json()
        self.assertFalse(doc["ok"])
        self.assertTrue(doc["error"])
        return doc

    def raw(self, method: str, path: str, body: bytes | None = None, headers: dict | None = None) -> client.Answer:
        return client.request(HOST, self.server.port, self.app.pin, method, path, body, headers)

    # Listening on IPv6, and on every address at once.
    def test_it_listens_on_every_address_and_on_ipv6(self):
        try:
            with socket.socket(socket.AF_INET6) as probe:
                probe.bind(("::1", 0))
        except OSError as e:
            self.skipTest(f"this machine has no IPv6 to listen on: {e}")
        for listen, reach in (("::", HOST), ("::", "::1"), ("::1", "::1")):
            with tempfile.TemporaryDirectory(prefix="example-server-") as state:
                there = server.ExampleServer("localhost", listen, 0, Path(state), wait_s=2).start()
                try:
                    app = client.App(reach, there.port)
                    self.assertEqual(app.pair(there.new_code()).status, 201, (listen, reach))
                finally:
                    there.stop()

    # A refused request's body, on a kept-alive connection.
    def test_a_refused_post_never_garbles_the_next_request(self):
        conn = pinned_connection(self.server.port, self.server.pin)
        try:
            talk = "/viewer/talk?turn=t&target=assistant&part=0"
            status, _ = answer_of(conn, "POST", talk, b"A" * 200, {"Authorization": "Bearer nobody"})
            self.assertEqual(status, 401)
            status, body = answer_of(conn, "GET", "/.well-known/viewer/me", headers=self.auth)
            self.assertEqual(status, 200, body[:200])
            self.assertEqual(json.loads(body)["device"]["id"], self.app.device["id"])
            status, _ = answer_of(conn, "POST", "/nowhere", b"B" * 50)
            self.assertEqual(status, 404)
            status, body = answer_of(conn, "GET", "/.well-known/viewer/me", headers=self.auth)
            self.assertEqual(status, 200, body[:200])
        finally:
            conn.close()

    # Errors, every one answered in words.
    def test_a_bad_hello_is_refused_in_words(self):
        answer = self.app.post_events([{"event": "hello", "does": 5}])
        self.assertIn("list of command names", self.refusal(answer, 400)["error"])

    def test_an_unexpected_error_is_answered_in_words_and_logged(self):
        with mock.patch.object(self.server, "take_events", side_effect=RuntimeError("something broke")), \
                self.assertLogs("example", "WARNING") as logged:
            answer = self.app.hello()
        self.assertIn("RuntimeError", self.refusal(answer, 500)["error"])
        self.assertIn("something broke", "\n".join(logged.output))

    def test_ears_that_fail_are_said_in_words(self):
        with mock.patch.object(self.server, "ears", FailingEars()), self.assertLogs("example", "WARNING"):
            answer = self.app.press("assistant", tone(0.2))
        self.assertIn("couldn't be reached", self.refusal(answer, 502)["error"])

    # A failing voice, on the terminal and in a reply.
    def test_a_voice_that_fails_never_ends_the_server(self):
        device = self.app.device["id"]
        with mock.patch.object(self.server, "voice", FailingVoice()), self.assertLogs("example", "INFO") as logged:
            server.run_terminal(self.server, [f"say {device} Hello.", "devices"])
            self.server.answer_aloud(self.app.device, "assistant", "hello", 1.0)
            time.sleep(0.5)
        said = "\n".join(logged.output)
        self.assertIn("say didn't work: the voice's engine stopped", said)
        self.assertIn("couldn't be said: the voice's engine stopped", said)
        self.assertIn(device, said)
        self.assertEqual(self.app.get("/.well-known/viewer/me").status, 200)

    # Removing a paired device.
    def test_the_terminal_removes_a_device_and_its_channel(self):
        device = self.app.device["id"]
        self.app.hello()
        self.assertIn(device, self.server._channels)
        server.run_terminal(self.server, [f"remove {device}"])
        self.assertNotIn(device, self.server._channels)
        self.assertNotIn(device, {d["id"] for d in self.server.devices.listed()})
        self.assertIn("Pair it again", self.refusal(self.app.get("/.well-known/viewer/me"), 401)["fix"])
        with self.assertLogs("example", "INFO") as logged:
            server.run_terminal(self.server, [f"remove {device}"])
        self.assertIn("There's no paired device", "\n".join(logged.output))

    def test_removing_a_device_ends_its_waiting_poll(self):
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            slow = server.ExampleServer(HOST, HOST, 0, Path(state), wait_s=20).start()
            try:
                app = client.App(HOST, slow.port)
                app.pair(slow.new_code())
                waiting = in_background(app.poll)
                time.sleep(0.5)
                removed_at = time.monotonic()
                self.assertTrue(slow.remove(app.device["id"]))
                waiting["thread"].join(5)
                self.assertEqual(waiting.get("result"), [])
                self.assertLess(time.monotonic() - removed_at, 2)
            finally:
                slow.stop()

    # A talk turn's bounds.
    def test_a_turn_is_bounded_in_length_and_in_time(self):
        talk = "/viewer/talk?turn=long&target=assistant"
        headers = {**self.auth, "Content-Type": "application/octet-stream"}
        with mock.patch.object(self.server, "max_turn_bytes", 4000):
            self.assertEqual(self.raw("POST", f"{talk}&part=0", tone(0.09), headers).status, 200)
            doc = self.refusal(self.raw("POST", f"{talk}&part=1", tone(0.09), headers), 413)
            self.assertIn("at most 0 seconds", doc["error"])
        self.assertNotIn((self.app.device["id"], "long"), self.server._turns)
        idle = "/viewer/talk?turn=idle&target=assistant"
        with mock.patch.object(self.server, "turn_idle_s", 0.2):
            self.assertEqual(self.raw("POST", f"{idle}&part=0", tone(0.05), headers).status, 200)
            time.sleep(0.4)
            self.refusal(self.raw("POST", f"{idle}&part=1", tone(0.05), headers), 409)
        self.assertNotIn((self.app.device["id"], "idle"), self.server._turns)

    def test_a_device_holds_only_a_few_turns_open(self):
        headers = {**self.auth, "Content-Type": "application/octet-stream"}
        with mock.patch.object(self.server, "max_open_turns", 2):
            for turn in ("one", "two"):
                self.assertEqual(self.raw("POST", f"/viewer/talk?turn={turn}&target=assistant&part=0",
                                          tone(0.05), headers).status, 200)
            doc = self.refusal(self.raw("POST", "/viewer/talk?turn=three&target=assistant&part=0",
                                        tone(0.05), headers), 429)
            self.assertIn("2 talk turns open already", doc["error"])
            self.assertEqual(self.raw("POST", "/viewer/talk?turn=one&target=assistant&part=1&end=1",
                                      tone(0.05), headers).status, 200)
            self.assertEqual(self.raw("POST", "/viewer/talk?turn=three&target=assistant&part=0",
                                      tone(0.05), headers).status, 200)
        self.server._turns.clear()

    # A body that's declared and never sent.
    def test_a_body_that_never_comes_is_answered_in_words(self):
        token = self.app.token.encode()
        with mock.patch.object(self.server, "body_read_s", 0.5):
            started = time.monotonic()
            got = self.raw_bytes(b"POST /viewer/channel HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer " + token
                                 + b"\r\nContent-Length: 100\r\n\r\n")
            head, _, body = got.partition(b"\r\n\r\n")
            self.assertTrue(head.startswith(b"HTTP/1.1 408"), head[:60])
            self.assertIn("didn't come", json.loads(body)["error"])
            # Refused for its missing token, with its body never sent: still answered.
            got = self.raw_bytes(b"POST /viewer/channel HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\n")
            head, _, body = got.partition(b"\r\n\r\n")
            self.assertTrue(head.startswith(b"HTTP/1.1 401"), head[:60])
            self.assertEqual(json.loads(body)["error"], server.UNPAIRED)
            self.assertLess(time.monotonic() - started, 5)

    # The HTTP layer's own refusals.
    def test_the_http_layers_own_refusals_are_words(self):
        self.assertIn("doesn't take PUT", self.refusal(self.raw("PUT", "/", None, self.auth), 501)["error"])
        # A request line that can't be read is answered as HTTP/0.9 is, with no head: just the words.
        self.assertIn("couldn't be read", json.loads(self.raw_bytes(b"NOT A REQUEST AT ALL\r\n"))["error"])
        # A header line over the server's 65,536 bytes is answered with a head, and the words. It's
        # sent to that length exactly, so nothing is left unread to reset the connection.
        line = b"X-Long: " + b"a" * (65537 - len(b"X-Long: "))
        head, _, body = self.raw_bytes(b"GET / HTTP/1.1\r\n" + line).partition(b"\r\n\r\n")
        self.assertTrue(head.startswith(b"HTTP/1.1 431"), head[:60])
        self.assertIn(b"application/json", head)
        self.assertIn("headers are too long", json.loads(body)["error"])

    def raw_bytes(self, request: bytes) -> bytes:
        with socket.create_connection((HOST, self.server.port), timeout=10) as raw, \
                client._context().wrap_socket(raw) as tls:
            tls.sendall(request)
            got = b""
            while chunk := tls.recv(4096):
                got += chunk
        return got

    # The code's life, the channel's rules, events, refusals, and the files kept private.
    def test_an_old_code_is_refused(self):
        code = self.server.new_code()
        self.server.code._until = time.monotonic() - 1
        self.assertIn("it ended", self.refusal(client.App(HOST, self.server.port).pair(code), 410)["error"])

    def test_a_code_lasts_five_minutes_unless_the_server_is_given_another_life(self):
        before = time.monotonic()
        self.server.new_code()
        self.assertEqual(server.CODE_LIFE_S, 300)
        self.assertAlmostEqual(self.server.code._until - before, 300, delta=5)
        longer = server.Code(3600)
        longer.new()
        self.assertAlmostEqual(longer._until - time.monotonic(), 3600, delta=5)

    def test_the_right_code_with_a_newline_pairs(self):
        self.assertEqual(client.App(HOST, self.server.port).pair(self.server.new_code() + "\n").status, 201)

    def test_a_command_no_poll_takes_is_dropped_and_a_taken_one_is_kept(self):
        self.app.hello()
        device = self.app.device["id"]
        with mock.patch.object(server, "HOLD_S", 0.3):
            result = self.server.command(device, "note", {"text": "Nobody asked."}, wait_s=2)
            self.assertIn("didn't take it", result["error"])
            self.app.poll()
            after, epoch = self.app.seq, self.app.epoch
            agent = in_background(self.server.command, device, "note", {"text": "Taken."}, wait_s=5)
            taken = self.app.poll()
            self.assertEqual([c["args"]["text"] for c in taken], ["Taken."])
            time.sleep(0.6)
            self.app.seq, self.app.epoch = after, epoch
            self.assertEqual(self.app.poll(), taken)
            self.app.obey(taken)
            agent["thread"].join(5)
            self.assertTrue(agent["result"]["ok"])

    def test_a_changed_epoch_gives_every_command(self):
        ch = self.server.channel(self.app.device["id"])
        with ch.cond:
            self.server._queue(ch, "note", {"text": "Twice."})
            seq = ch.seq
        # Asked after this very command, but in an old epoch: only the epoch rule gives it.
        self.app.epoch, self.app.seq = "an-old-epoch", seq
        self.assertEqual([c["args"]["text"] for c in self.app.poll()], ["Twice."])
        # The same `after` in this epoch says the app has it, and nothing comes.
        self.app.epoch, self.app.seq = self.server.epoch, seq
        self.assertEqual(self.app.poll(), [])

    def test_a_poll_gives_at_most_20_commands(self):
        ch = self.server.channel(self.app.device["id"])
        with ch.cond:
            for i in range(25):
                self.server._queue(ch, "note", {"text": str(i)})
        first = self.app.poll()
        self.assertEqual(len(first), 20)
        self.assertEqual(self.app.seq, first[-1]["seq"])
        self.assertEqual([c["args"]["text"] for c in self.app.poll()], [str(i) for i in range(20, 25)])

    def test_connected_lasts_10_seconds_after_a_poll(self):
        device = self.app.device["id"]
        with mock.patch.object(server, "CONNECTED_S", 0.3):
            self.app.poll()
            self.assertTrue(self.server.connected(device))
            time.sleep(0.4)
            self.assertFalse(self.server.connected(device))
            waiting = in_background(self.app.poll)
            time.sleep(0.5)
            self.assertTrue(self.server.connected(device))
            waiting["thread"].join(5)

    def test_pressed_and_bye_reach_the_server(self):
        pressed = []
        with mock.patch.object(self.server, "on_pressed", lambda device, button: pressed.append(button)):
            self.assertEqual(self.app.post_events([{"event": "pressed", "button": "about"}]).status, 204)
        self.assertEqual(pressed, ["about"])
        self.app.hello()
        self.assertIsNotNone(self.server.state_of(self.app.device["id"]))
        self.app.post_events([{"event": "bye"}])
        self.assertIsNone(self.server.state_of(self.app.device["id"]))

    def test_a_line_is_given_only_to_its_own_device(self):
        other = client.App(HOST, self.server.port)
        other.pair(self.server.new_code())
        self.app.hello()
        agent = in_background(self.server.say, self.app.device["id"], "Just for you.")
        commands = poll_until(self.app, "play")
        agent["thread"].join(10)
        audio = next(c for c in commands if c["cmd"] == "play")["args"]["audio"]
        self.assertEqual(self.app.get(audio).status, 200)
        self.refusal(other.get(audio), 404)

    def test_the_refusals_are_in_words(self):
        talk = "/viewer/talk?target=assistant&part=0"
        headers = {**self.auth, "Content-Type": "application/octet-stream"}
        self.assertIn("Name the turn", self.refusal(self.raw("POST", f"{talk}&turn=a%20b", tone(0.01), headers), 400)["error"])
        self.assertIn("even number", self.refusal(self.raw("POST", f"{talk}&turn=odd", b"abc", headers), 400)["error"])
        self.refusal(self.raw("POST", f"{talk}&turn=big", b"\0" * (server.MAX_PART + 2), headers), 413)
        self.refusal(self.app.get("/viewer/channel?after=x"), 400)
        bad_json = self.raw("POST", "/viewer/channel", b"{not json", {**self.auth, "Content-Type": "application/json"})
        self.assertIn("isn't JSON", self.refusal(bad_json, 400)["error"])
        conn = pinned_connection(self.server.port, self.server.pin)
        try:
            conn.putrequest("POST", "/viewer/channel")
            conn.putheader("Authorization", f"Bearer {self.app.token}")
            conn.endheaders()
            answer = conn.getresponse()
            self.assertEqual(answer.status, 411)
            answer.read()
        finally:
            conn.close()
        self.refusal(self.app.get("/icons/nothing.png"), 404)
        self.refusal(self.app.get("/no/such/page"), 404)
        self.assertEqual(self.raw("HEAD", "/viewer/channel", headers=self.auth).status, 405)

    def test_the_key_and_the_devices_are_kept_private(self):
        folder = Path(self.state.name)
        for name in ("key.pem", "devices.json"):
            self.assertEqual(stat.S_IMODE((folder / name).stat().st_mode), 0o600, name)
        self.assertNotIn(self.app.token, (folder / "devices.json").read_text())


class TerminalAndEnginesChoiceTest(unittest.TestCase):
    """The terminal's commands, and the voice and ears chosen from the flags and the environment."""

    def test_the_terminal_commands(self):
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            ours = server.ExampleServer(HOST, HOST, 0, Path(state), wait_s=2).start()
            try:
                app = client.App(HOST, ours.port)
                app.pair(ours.new_code())
                app.hello()
                device = app.device["id"]
                polling = threading.Event()

                def keep_polling():
                    while not polling.is_set():
                        app.obey(app.poll())

                poller = threading.Thread(target=keep_polling, daemon=True)
                poller.start()
                with self.assertLogs("example", "INFO") as logged:
                    server.run_terminal(ours, ["code", "devices", f"show {device} about", f"say {device} Hi there.",
                                               "nonsense", "quit", f"remove {device}"])
                polling.set()
                poller.join(5)
                said = "\n".join(logged.output)
                self.assertIn("A new pairing code is on the pairing page: https://", said)
                self.assertNotIn(ours.code.shown()[0], said, "the code is never logged")
                self.assertIn(f"{device} Example iPad (ipad)", said)
                self.assertIn("'data': {'button': 'about', 'url': '/about'}", said)
                self.assertIn("'result': 'played'", said)
                self.assertIn(server.HELP, said)
                self.assertIn(device, {d["id"] for d in ours.devices.listed()}, "a line after quit was run")
            finally:
                ours.stop()

    def test_the_voice_and_ears_chosen(self):
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("EXAMPLE_GOOGLE_API_KEY", None)
            voice, ears = server._voice_and_ears("chime", "none", "", "")
            self.assertIsInstance(voice, speech.ChimeVoice)
            self.assertIsInstance(ears, speech.DeafEars)
            voice, ears = server._voice_and_ears("auto", "auto", "", "")
            self.assertIsInstance(voice, speech.ChimeVoice)
            self.assertIsInstance(ears, speech.DeafEars)
            for flags, words in ((("cloud", "none"), "need a Google Cloud API key"),
                                 (("chime", "cloud"), "need a Google Cloud API key"),
                                 (("piper", "none"), "--voice piper needs"),
                                 (("chime", "vosk"), "--ears vosk needs")):
                with self.assertRaises(SystemExit) as said:
                    server._voice_and_ears(*flags, "", "")
                self.assertIn(words, str(said.exception))
            os.environ["EXAMPLE_GOOGLE_API_KEY"] = "EXAMPLE-not-a-real-key"
            voice, ears = server._voice_and_ears("cloud", "cloud", "", "")
            self.assertIsInstance(voice, speech.CloudVoice)
            self.assertIsInstance(ears, speech.CloudEars)


class _FakeCloud(http.server.ThreadingHTTPServer):
    """Google Cloud's two speech endpoints, faked on this machine: each request is kept, and answered
    as Google documents, or refused when `refuse` is set."""

    daemon_threads = True

    def __init__(self):
        super().__init__((HOST, 0), _FakeCloudHandler)
        self.seen: list[dict] = []
        self.refuse = False
        threading.Thread(target=self.serve_forever, daemon=True).start()

    def url(self, path: str) -> str:
        return f"http://{HOST}:{self.server_address[1]}{path}"


class _FakeCloudHandler(http.server.BaseHTTPRequestHandler):
    server: _FakeCloud

    def log_message(self, *args) -> None:
        pass

    def do_POST(self) -> None:
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.server.seen.append({"path": self.path, "key": self.headers.get("X-Goog-Api-Key"),
                                 "type": self.headers.get("Content-Type"), "body": body})
        if self.server.refuse:
            status, doc = 403, {"error": {"code": 403, "message": "API key not valid. Please pass a valid API key."}}
        elif self.path == "/v1/text:synthesize":
            status, doc = 200, {"audioContent": base64.b64encode(speech.ChimeVoice().speak("x")[0]).decode()}
        else:
            status, doc = 200, {"results": [{"alternatives": [{"transcript": "please open the door", "confidence": 0.9}]}]}
        out = json.dumps(doc).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)


class GoogleCloudRequestsTest(unittest.TestCase):
    """Google Cloud's voice and ears ask as Google documents, checked against a fake here."""

    KEY = "EXAMPLE-not-a-real-key"

    def setUp(self):
        self.fake = _FakeCloud()

    def tearDown(self):
        self.fake.shutdown()
        self.fake.server_close()

    def test_the_voice_asks_for_16_khz_wav_with_the_key_in_a_header(self):
        voice = speech.CloudVoice(self.KEY, url=self.fake.url("/v1/text:synthesize"))
        sound, kind = voice.speak("The kettle has boiled.")
        self.assertEqual(kind, "audio/wav")
        self.assertEqual(speech.pcm_of_wav(sound)[1], speech.RATE)
        seen = self.fake.seen[-1]
        self.assertEqual((seen["path"], seen["key"], seen["type"]),
                         ("/v1/text:synthesize", self.KEY, "application/json"))
        self.assertEqual(seen["body"], {"input": {"text": "The kettle has boiled."},
                                        "voice": {"languageCode": "en-US"},
                                        "audioConfig": {"audioEncoding": "LINEAR16", "sampleRateHertz": 16000}})

    def test_the_ears_send_16_bit_samples_and_read_the_words(self):
        ears = speech.CloudEars(self.KEY, url=self.fake.url("/v1/speech:recognize"))
        pcm = tone(0.5)
        self.assertEqual(ears.hear(pcm), "please open the door")
        seen = self.fake.seen[-1]
        self.assertEqual((seen["path"], seen["key"]), ("/v1/speech:recognize", self.KEY))
        self.assertEqual(seen["body"]["config"], {"encoding": "LINEAR16", "sampleRateHertz": 16000,
                                                  "languageCode": "en-US"})
        self.assertEqual(base64.b64decode(seen["body"]["audio"]["content"]), pcm)

    def test_the_key_never_goes_in_the_url(self):
        speech.CloudVoice(self.KEY, url=self.fake.url("/v1/text:synthesize")).speak("Hello.")
        self.assertNotIn(self.KEY, self.fake.seen[-1]["path"])

    def test_a_refusal_is_said_in_words(self):
        self.fake.refuse = True
        with self.assertRaises(RuntimeError) as said:
            speech.CloudEars(self.KEY, url=self.fake.url("/v1/speech:recognize")).hear(tone(0.1))
        self.assertIn("(403): API key not valid", str(said.exception))
        self.assertNotIn(self.KEY, str(said.exception))

    def test_the_key_is_in_no_answer_and_no_log(self):
        self.fake.refuse = True
        ears = speech.CloudEars(self.KEY, url=self.fake.url("/v1/speech:recognize"))
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            ours = server.ExampleServer(HOST, HOST, 0, Path(state), ears=ears, wait_s=2).start()
            try:
                app = client.App(HOST, ours.port)
                app.pair(ours.new_code())
                with self.assertLogs("example", "DEBUG") as logged:
                    answer = app.press("assistant", tone(0.2))
                self.assertEqual(answer.status, 502)
                self.assertIn("API key not valid", answer.json()["error"])
                self.assertNotIn(self.KEY, answer.body.decode())
                self.assertNotIn(self.KEY, "\n".join(logged.output))
            finally:
                ours.stop()


def _vosk_model() -> str:
    return os.environ.get("EXAMPLE_VOSK_MODEL", "")


def _piper_voice() -> str:
    return os.environ.get("EXAMPLE_PIPER_VOICE", "")


class NoAccountEnginesTest(unittest.TestCase):
    """Piper and Vosk, which need no account and no network, tried when they're installed."""

    def need_piper(self):
        if not speech.PiperVoice.installed():
            self.skipTest("Piper isn't installed: neither the piper-tts package nor a piper program")
        if not _piper_voice() or not Path(_piper_voice()).is_file():
            self.skipTest("there's no Piper voice: set EXAMPLE_PIPER_VOICE to a voice's .onnx file")

    def need_vosk(self):
        if not speech.VoskEars.installed():
            self.skipTest("the vosk package isn't installed")
        if not _vosk_model() or not Path(_vosk_model()).is_dir():
            self.skipTest("there's no Vosk model: set EXAMPLE_VOSK_MODEL to a model's folder")

    def test_piper_says_a_line(self):
        self.need_piper()
        sound, kind = speech.PiperVoice(_piper_voice()).speak("The kettle has boiled.")
        self.assertEqual(kind, "audio/wav")
        pcm, rate = speech.pcm_of_wav(sound)
        self.assertGreater(len(pcm) / 2 / rate, 0.5)
        with wave.open(io.BytesIO(sound)) as w:
            self.assertEqual(w.getnframes() * 2, len(pcm))

    def test_vosk_hears_piper(self):
        self.need_piper()
        self.need_vosk()
        pcm, rate = speech.pcm_of_wav(speech.PiperVoice(_piper_voice()).speak("Please open the door.")[0])
        heard = speech.VoskEars(_vosk_model()).hear(speech.resample(pcm, rate), speech.RATE) or ""
        self.assertIn("open the door", heard)

    def test_a_talk_turn_heard_by_vosk_is_answered_by_piper(self):
        self.need_piper()
        self.need_vosk()
        with tempfile.TemporaryDirectory(prefix="example-server-") as state:
            ours = server.ExampleServer(HOST, HOST, 0, Path(state), voice=speech.PiperVoice(_piper_voice()),
                                        ears=speech.VoskEars(_vosk_model()), wait_s=2).start()
            try:
                app = client.App(HOST, ours.port)
                app.pair(ours.new_code())
                app.hello()
                pcm, rate = speech.pcm_of_wav(speech.PiperVoice(_piper_voice()).speak("Please open the door.")[0])
                answer = app.press("assistant", speech.resample(pcm, rate))
                self.assertIn("open the door", answer.json()["heard"] or "")
                poll_until(app, "play")
                text, sound = app.played[-1]
                self.assertTrue(text.startswith("You said: "), text)
                self.assertIn("open the door", text)
                self.assertEqual(sound[:4], b"RIFF")
            finally:
                ours.stop()


class GoogleCloudTest(unittest.TestCase):
    """The real Google Cloud calls, made only with a key."""

    def test_google_cloud_hears_what_it_said(self):
        key = os.environ.get("EXAMPLE_GOOGLE_API_KEY", "")
        if not key:
            self.skipTest("no EXAMPLE_GOOGLE_API_KEY: the real Google Cloud calls need a key, and none is set")
        sound, kind = speech.CloudVoice(key).speak("The kettle has boiled.")
        self.assertEqual(kind, "audio/wav")
        pcm, rate = speech.pcm_of_wav(sound)
        heard = speech.CloudEars(key).hear(pcm, rate) or ""
        self.assertIn("kettle", heard.lower())


if __name__ == "__main__":
    unittest.main()
