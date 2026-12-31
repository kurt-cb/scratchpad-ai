"""The App Store profile the job signs with: the API's token is signed as Apple asks, an active
profile that holds the job's certificate is used, any other case makes a new one, and every refusal
is said in words.

References: tools/app_store_profile.py
"""
import base64
import contextlib
import datetime as dt
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import app_store_profile as asp  # noqa: E402

BUNDLE = "org.example.app"
MINE = b"\x30\x03\x02\x01\x01"  # stands in for the job's certificate, as DER
OTHER = b"\x30\x03\x02\x01\x02"
NOW = dt.datetime(2026, 1, 2, 3, 4, 5, tzinfo=dt.timezone.utc)


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


class FakeApi:
    """The API's answers for one account, and the requests made of it."""

    def __init__(self, certificates=None, bundles=None, profiles=None, holds=None):
        self.certificates = certificates if certificates is not None else [
            {"id": "C1", "attributes": {"certificateContent": b64(OTHER)}},
            {"id": "C2", "attributes": {"certificateContent": b64(MINE)}},
        ]
        self.bundles = bundles if bundles is not None else [
            {"id": "B0", "attributes": {"identifier": BUNDLE + ".tests"}},
            {"id": "B1", "attributes": {"identifier": BUNDLE}},
        ]
        self.profiles = profiles or []
        self.holds = holds or {}
        self.asked = []

    def __call__(self, method, path, body):
        self.asked.append((method, path, body))
        if method == "POST":
            return {"data": {"id": "P-new", "attributes": {
                "name": body["data"]["attributes"]["name"], "uuid": "UUID-NEW", "profileType": "IOS_APP_STORE",
                "profileState": "ACTIVE", "profileContent": b64(b"new profile")}}}
        if path.startswith("/v1/certificates?"):
            return {"data": self.certificates}
        if path.startswith("/v1/bundleIds?"):
            return {"data": self.bundles}
        if path.startswith("/v1/bundleIds/B1/profiles?"):
            return {"data": self.profiles}
        if path.startswith("/v1/profiles/"):
            return {"data": [{"type": "certificates", "id": c} for c in self.holds[path.split("/")[3]]]}
        raise AssertionError(f"not asked of the API: {method} {path}")

    @property
    def posts(self):
        return [body for method, _, body in self.asked if method == "POST"]


def profile(pid, state="ACTIVE", kind="IOS_APP_STORE", expires="2100-01-01T00:00:00.000+0000", managed=False):
    content = pid.encode() + (b"<key>IsXcodeManaged</key>\n\t<true/>" if managed else b"<key>IsXcodeManaged</key><false/>")
    return {"id": pid, "attributes": {"name": f"profile {pid}", "uuid": f"UUID-{pid}", "profileType": kind,
                                      "profileState": state, "expirationDate": expires,
                                      "profileContent": b64(content)}}


class TokenTest(unittest.TestCase):
    def test_the_token_is_es256_for_the_api_and_verifies_with_the_keys_public_half(self):
        with tempfile.TemporaryDirectory() as d:
            key, public = Path(d, "AuthKey.p8"), Path(d, "public.pem")
            subprocess.run(["openssl", "genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256",
                            "-out", str(key)], check=True, capture_output=True)
            subprocess.run(["openssl", "pkey", "-in", str(key), "-pubout", "-out", str(public)], check=True,
                           capture_output=True)
            jwt = asp.token(key, "KEYID12345", "issuer-0000", now=1_000_000)
            header, payload, signature = jwt.split(".")
            pad = lambda s: base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))  # noqa: E731
            self.assertEqual(json.loads(pad(header)), {"alg": "ES256", "kid": "KEYID12345", "typ": "JWT"})
            claims = json.loads(pad(payload))
            self.assertEqual(claims["aud"], "appstoreconnect-v1")
            self.assertEqual(claims["iss"], "issuer-0000")
            self.assertLessEqual(claims["exp"] - claims["iat"], 20 * 60, "Apple refuses a token good for longer")
            raw = pad(signature)
            self.assertEqual(len(raw), 64)

            def integer(half: bytes) -> bytes:
                half = half.lstrip(b"\0") or b"\0"
                if half[0] & 0x80:
                    half = b"\0" + half
                return b"\x02" + bytes([len(half)]) + half

            body = integer(raw[:32]) + integer(raw[32:])
            Path(d, "signature.der").write_bytes(b"\x30" + bytes([len(body)]) + body)
            verified = subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(public), "-signature",
                                       str(Path(d, "signature.der"))], input=f"{header}.{payload}".encode(),
                                      capture_output=True)
            self.assertEqual(verified.returncode, 0, verified.stdout + verified.stderr)

    def test_a_short_r_or_s_is_padded_to_32_bytes(self):
        der = b"\x30\x08\x02\x02\x00\x81\x02\x02\x01\x02"
        self.assertEqual(asp.raw_signature(der), b"\0" * 31 + b"\x81" + b"\0" * 30 + b"\x01\x02")


class ProfileTest(unittest.TestCase):
    def test_an_active_profile_holding_the_certificate_is_used_and_nothing_is_made(self):
        api = FakeApi(profiles=[profile("P1"), profile("P2")], holds={"P1": ["C1"], "P2": ["C1", "C2"]})
        self.assertEqual(asp.find_or_make(api, BUNDLE, MINE, NOW)["uuid"], "UUID-P2")
        self.assertEqual(api.posts, [])

    def test_with_no_profile_that_fits_a_new_one_is_made_for_the_bundle_and_the_certificate(self):
        api = FakeApi(profiles=[
            profile("P1"),                                     # another certificate only
            profile("P2", state="INVALID"),                    # invalid
            profile("P3", kind="IOS_APP_DEVELOPMENT"),         # not for the App Store
            profile("P4", expires="2026-01-02T12:00:00.000+0000"),  # ends within a day
            profile("P5", managed=True),                       # Xcode's own, which manual signing refuses
            profile("P6", expires="not a date"),               # an end that can't be read
        ], holds={"P1": ["C1"], "P2": ["C2"], "P3": ["C2"], "P4": ["C2"], "P5": ["C2"], "P6": ["C2"]})
        made = asp.find_or_make(api, BUNDLE, MINE, NOW)
        self.assertEqual(made["uuid"], "UUID-NEW")
        [body] = api.posts
        self.assertEqual(body["data"]["attributes"]["profileType"], "IOS_APP_STORE")
        self.assertEqual(body["data"]["attributes"]["name"], "org.example.app App Store 20260102-030405")
        self.assertEqual(body["data"]["relationships"]["bundleId"]["data"], {"type": "bundleIds", "id": "B1"})
        self.assertEqual(body["data"]["relationships"]["certificates"]["data"], [{"type": "certificates", "id": "C2"}])

    def test_the_queries_are_encoded(self):
        api = FakeApi()
        asp.find_or_make(api, BUNDLE, MINE, NOW)
        self.assertIn("filter%5BcertificateType%5D=DISTRIBUTION%2CIOS_DISTRIBUTION", api.asked[0][1])
        self.assertIn("filter%5Bidentifier%5D=org.example.app", api.asked[1][1])

    def test_a_certificate_the_account_doesnt_hold_is_said(self):
        api = FakeApi(certificates=[{"id": "C1", "attributes": {"certificateContent": b64(OTHER)}}])
        with self.assertRaises(asp.Refused) as said:
            asp.find_or_make(api, BUNDLE, MINE, NOW)
        self.assertIn("isn't one of the account's", said.exception.words)
        self.assertIn("IOS_DIST_P12", said.exception.fix)

    def test_a_bundle_id_not_registered_is_said_even_when_a_longer_one_is(self):
        api = FakeApi(bundles=[{"id": "B0", "attributes": {"identifier": BUNDLE + ".tests"}}])
        with self.assertRaises(asp.Refused) as said:
            asp.find_or_make(api, BUNDLE, MINE, NOW)
        self.assertIn("isn't registered", said.exception.words)
        self.assertIn(BUNDLE, said.exception.fix)

    def test_a_refusal_is_said_in_apples_words_with_the_keys_role_when_its_the_key(self):
        body = json.dumps({"errors": [{"status": "403", "title": "Forbidden",
                                       "detail": "The API key in use does not allow this request"}]}).encode()
        said = asp.refusal(403, body)
        self.assertIn("(403): The API key in use does not allow this request.", said.words)
        self.assertIn("Admin role", said.fix)
        self.assertIn("it said nothing more", asp.refusal(500, b"<html>").words)


class TryingTest(unittest.TestCase):
    def test_no_answer_is_asked_again_after_a_growing_pause(self):
        api, waited, failures = FakeApi(profiles=[profile("P2")], holds={"P2": ["C2"]}), [], [2]

        def flaky(method, path, body):
            if failures[0]:
                failures[0] -= 1
                raise asp.Unanswered("it didn't answer within 90 s")
            return api(method, path, body)

        self.assertEqual(asp.find_or_make_trying(flaky, BUNDLE, MINE, wait=waited.append, now=NOW)["uuid"], "UUID-P2")
        self.assertEqual(waited, [10, 20])

    def test_a_profile_made_by_a_try_whose_answer_was_lost_is_found_not_made_again(self):
        api = FakeApi()
        made = []

        def loses_the_answer(method, path, body):
            answer = api(method, path, body)
            if method == "POST" and not made:
                made.append(answer["data"])
                api.profiles.append(answer["data"])
                api.holds[answer["data"]["id"]] = ["C2"]
                raise asp.Unanswered("it didn't answer within 90 s")
            return answer

        found = asp.find_or_make_trying(loses_the_answer, BUNDLE, MINE, wait=lambda s: None, now=NOW)
        self.assertEqual(found["uuid"], "UUID-NEW")
        self.assertEqual(len(api.posts), 1, "the profile is made once")

    def test_a_refusal_is_said_at_once(self):
        api = FakeApi(certificates=[])
        with self.assertRaises(asp.Refused):
            asp.find_or_make_trying(api, BUNDLE, MINE, wait=lambda s: self.fail("asked again"), now=NOW)


class HttpTest(unittest.TestCase):
    def answer(self, raised):
        with mock.patch.object(asp.urllib.request, "urlopen", side_effect=raised):
            return asp.http_api("a-token", timeout=90)("GET", "/v1/certificates", None)

    def http_error(self, code, body=b"{}"):
        return urllib.error.HTTPError(asp.API, code, "said", {}, io.BytesIO(body))

    def test_no_answer_a_busy_or_failing_server_and_a_broken_connection_are_asked_again(self):
        for raised, said in ((TimeoutError("timed out"), "it didn't answer within 90 s"),
                             (self.http_error(503), "it answered 503"),
                             (self.http_error(429), "it answered 429"),
                             (urllib.error.URLError("no route"), "it couldn't be reached (no route)"),
                             (ConnectionResetError("reset"), "the connection broke (reset)")):
            with self.assertRaises(asp.Unanswered) as e:
                self.answer(raised)
            self.assertEqual(str(e.exception), said)

    def test_a_refusal_is_said_in_apples_words(self):
        body = json.dumps({"errors": [{"detail": "The API key in use does not allow this request"}]}).encode()
        with self.assertRaises(asp.Refused) as e:
            self.answer(self.http_error(403, body))
        self.assertIn("does not allow this request", e.exception.words)


class ExpiryTest(unittest.TestCase):
    def test_apples_dates_are_read_with_or_without_a_fraction_and_on_any_python(self):
        self.assertFalse(asp._expired({"expirationDate": "2027-01-01T00:00:00.000+0000"}, NOW))
        self.assertFalse(asp._expired({"expirationDate": "2027-01-01T00:00:00+0000"}, NOW))
        self.assertFalse(asp._expired({"expirationDate": "2027-01-01T00:00:00.000Z"}, NOW))
        self.assertTrue(asp._expired({"expirationDate": "2026-01-02T03:04:05.000+0000"}, NOW))


class InstallTest(unittest.TestCase):
    def test_the_profile_is_written_where_every_xcode_reads_it(self):
        with tempfile.TemporaryDirectory() as d:
            written = asp.install({"uuid": "UUID-1", "profileContent": b64(b"profile")}, Path(d))
            self.assertEqual(len(written), 2)
            for path in written:
                self.assertEqual(path.read_bytes(), b"profile")
                self.assertEqual(path.name, "UUID-1.mobileprovision")

    def test_a_pem_with_no_certificate_is_said(self):
        with self.assertRaises(asp.Refused):
            asp.certificate_der("-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n")
        pem = "junk\n-----BEGIN CERTIFICATE-----\n" + b64(MINE) + "\n-----END CERTIFICATE-----\n"
        self.assertEqual(asp.certificate_der(pem), MINE)


class MainTest(unittest.TestCase):
    def run_main(self, env, api=None, sign=None):
        """main's status, what it printed, and the home it installed into."""
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, env, clear=False):
            for name in ("ASC_KEY_ID", "ASC_ISSUER_ID"):
                if name not in env:
                    os.environ.pop(name, None)
            pem = Path(d, "distribution.pem")
            pem.write_text("-----BEGIN CERTIFICATE-----\n" + b64(MINE) + "\n-----END CERTIFICATE-----\n")
            out, err = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                status = asp.main(["--key", str(Path(d, "k.p8")), "--certificate", str(pem), "--bundle-id", BUNDLE,
                                   "--home", d], sign=sign or (lambda *_: "a-token"),
                                  connect=lambda bearer: api, wait=self.waited.append)
            installed = sorted(str(f.relative_to(d)) for f in Path(d).rglob("*.mobileprovision"))
        return status, out.getvalue(), installed

    KEYS = {"ASC_KEY_ID": "KEYID12345", "ASC_ISSUER_ID": "issuer-0000"}

    def test_the_profile_is_printed_for_the_job_and_installed(self):
        api = FakeApi(profiles=[profile("P2")], holds={"P2": ["C2"]})
        status, out, installed = self.run_main(self.KEYS, api)
        self.assertEqual(status, 0, out)
        self.assertEqual(out.splitlines(), ["PROFILE_NAME=profile P2", "PROFILE_UUID=UUID-P2"])
        self.assertEqual(installed, ["Library/Developer/Xcode/UserData/Provisioning Profiles/UUID-P2.mobileprovision",
                                     "Library/MobileDevice/Provisioning Profiles/UUID-P2.mobileprovision"])

    def test_no_key_id_is_said_as_an_annotation_and_fails(self):
        status, out, installed = self.run_main({}, FakeApi())
        self.assertEqual(status, 1)
        self.assertTrue(out.startswith("::error title=Signing::The job has no App Store Connect key id"))
        self.assertEqual(installed, [])

    def setUp(self):
        self.waited = []

    def test_no_answer_three_times_is_said_with_the_tries_and_the_last_reason(self):
        def never(method, path, body):
            raise asp.Unanswered("it didn't answer within 90 s")

        status, out, installed = self.run_main(self.KEYS, never)
        self.assertEqual(status, 1)
        self.assertIn("::error title=Signing::App Store Connect didn't answer the job, in 3 tries: on the last, "
                      "it didn't answer within 90 s. Run this job again later", out)
        self.assertEqual(self.waited, [10, 20])
        self.assertNotIn("PROFILE_", out)

    def test_any_other_failure_is_said_in_words_with_run_again(self):
        def breaks(method, path, body):
            raise KeyError("profileContent")

        status, out, installed = self.run_main(self.KEYS, breaks)
        self.assertEqual(status, 1)
        self.assertIn("::error title=Signing::The App Store profile couldn't be found or made: KeyError: "
                      "'profileContent'. Run this job again.", out)
        self.assertEqual(self.waited, [], "only no answer is asked again")
        self.assertNotIn("PROFILE_", out)

    def test_a_key_openssl_cant_read_is_said(self):
        def unreadable(*_):
            raise subprocess.CalledProcessError(1, ["openssl"])

        status, out, _ = self.run_main(self.KEYS, FakeApi(), sign=unreadable)
        self.assertEqual(status, 1)
        self.assertIn("couldn't sign a request", out)


if __name__ == "__main__":
    unittest.main()
