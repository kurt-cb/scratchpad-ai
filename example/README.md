# Example Server

A small server that the app pairs with and makes its own, written to the design in
[docs/DESIGN.md](../docs/DESIGN.md). It's in Python's standard library, and it's its own test.
Its better voice and ears are optional: Piper and Vosk need no account, and Google Cloud needs a
key.

## What it serves

- **Its key.** It serves over TLS with an RSA key of its own, made at its first start and kept in
  its state folder. Its certificate is made again at every start over the same key, so a paired
  app keeps trusting it. `selfsigned.py` makes both with the standard library alone.
- **Its pairing page,** at `/`, to anyone who asks. It shows the server's name and a 6-digit code,
  as text to type and as a QR of `<name>[:port] <6 digits>` for the app to scan. The QR is drawn
  in the page, with nothing fetched. The page shows a new code once its code is used or ends.
  - With `--http-port`, the page is also served over plain http, for a browser. That door serves
    the page alone; the app always uses https.
  - The code is kept in memory, and shown only on the page: it's never logged or written down.
- **Pairing as a user,** when its config lists users (`config.json`, user1 and user2 by default).
  - The page shows a QR and a code for each user.
  - A device paired with a user's code is that user's. The server keeps the user with the
    device's pairing, and gives it a profile whose Home is `/home?user=<name>`.
  - Home says whose context it shows. The server takes the user from the pairing, never from the
    address, so a device that edits the address still sees its own user's Home.
  - A wrong code counts against every user's code. A config with no users gives one code, which
    pairs any device.
- **Pairing,** at `/.well-known/viewer/pair`, with the code the page shows. The code is good once,
  for 5 minutes, and ends after 5 wrong tries. It keeps each device by its token's hash, never the
  token.
- **Its profile:** three navigation buttons, Home, Pictures and About, each showing one of its
  pages, and a talk button, Assistant.
  - The pages, at `/home`, `/pictures` and `/about`, are the paired app's alone. The profile's
    `device_cookie` gives them the device's token as a cookie, and a page asked for without it is
    refused, with the way to the pairing page.
- **A profile with a revision,** served with it as its ETag, and answered `304` when the app already
  holds it. Each page button carries the revision of its page's content.
  - The server looks at its config and its pages every 2 seconds, and reads them again when one
    changes, with no restart: its users and its proxy both. A config that can't be used is
    refused, said on its terminal, and the one before is kept.
  - A setting that changes what a page shows changes its revision too: turning "Show whose Home
    it is" off or on gives a user's Home another revision.
  - Each app whose profile changed and whose channel is up is sent `profile` at once, after a
    config or page change and after a setting's change.
- **Its sections of the app's Settings and About.**
  - Settings: three settings it declares, "Show whose Home it is" (a toggle), "How long a code
    lasts" (a choice of 5, 15, 30 or 60 minutes) and "Wrong codes that end a code" (a number from 1
    to 10, 5 at first). The app reads and sets their values at
    `/viewer/settings` with the device's token, and a value it can't take is refused in words. The
    values are kept in its state folder. With wrong codes set to 1, its answers hold a note, which
    the app shows under that setting.
  - About: its version, and the users its config lists.
- **The agent channel,** a long poll at `/viewer/channel`. Its agent can show a page on the device
  (`show`) or say a line there (`play`).
- **The talk path,** at `/viewer/talk`. A turn of the person's voice is heard by its ears, and its
  agent answers it aloud on the device that spoke. A turn lasts at most 60 seconds, one left
  unfinished for 30 seconds is dropped, and a device holds at most 4 open at once.

## Running its test

From the repository's root, with nothing to install and no network:

    python3 -m unittest discover -s example -v

The test starts the server and pairs a scripted app with it (`client.py`). The app then:
- presses the buttons and fetches each page and icon;
- lets the agent show a page and say a line;
- sends a talk turn, and plays the answer;
- checks every refusal's words.

Google Cloud's requests are checked against a fake on this machine, so they're tested with no key
and no network.

Some of its tests ask for more, and are skipped, saying why, without it:

| test | runs when | it tries |
|---|---|---|
| `test_the_bodies_follow_the_designs_schemas` | `jsonschema` is installed (`pip install jsonschema`; it and `referencing`, which it brings, are MIT) | every body against the design's schemas in `schema/` |
| `test_piper_says_a_line` | Piper is installed, and `EXAMPLE_PIPER_VOICE` names a voice's `.onnx` file | the no-account voice |
| `test_vosk_hears_piper`, `test_a_talk_turn_heard_by_vosk_is_answered_by_piper` | Piper as above, the `vosk` package, and `EXAMPLE_VOSK_MODEL` naming a model's folder | the no-account ears, and a whole talk turn through the server |
| `test_google_cloud_hears_what_it_said` | `EXAMPLE_GOOGLE_API_KEY` is set | the real Google Cloud calls |

## Running it

    python3 example/server.py --name <its name on your network> --listen :: --port 8443 [--http-port 8080] \
        [--config FILE]

`--listen ::` takes IPv6 and IPv4 alike. On ports 443 and 80, the name typed needs no port.
`--config` names its config, `config.json` beside the server by default. A command that fails on
its terminal is said there, and the server goes on.

Its terminal says where the pairing page is, such as `https://example.org:8443/`. The page shows
the code; the terminal never does. Then it takes commands on its terminal:

| command | does |
|---|---|
| `code` | makes a new pairing code, the first user's when it has users, and the page shows it |
| `devices` | lists the paired devices |
| `show <device> <button> [path]` | shows a page on a device |
| `say <device> <text>` | says a line on a device |
| `remove <device>` | removes a paired device: its token is refused from then on, and its channel ends |
| `quit` | stops |

## Fronting another server

With a `proxy` in its config, the server pairs the app, then passes the paired app's requests to
another web server, so the app shows that server's pages:

    {
      "proxy": {
        "to": "http://127.0.0.1:8000",
        "name": "The fronted server",
        "buttons": [
          {"id": "home", "label": "Home", "icon": "home", "path": "/"},
          {"id": "chart", "label": "Chart", "icon": "chart", "path": "/chart"}
        ]
      }
    }

- Every path that isn't the server's own is passed on. Its own are the pairing page, which moves
  to `/pair`, `/pairing-state`, `/.well-known/viewer/`, `/icons/` and `/viewer/`.
- The device's credential is checked first, and never passed on, nor is the device's cookie. A
  request without it reaches nothing, and gets the way to the pairing page.
- The profile's name and page buttons are the config's. The device's cookie goes to every path.
- `to` is the other server's address with no path of its own. Each request's path and query are
  passed on as they are.
- A redirect to the other server's own address comes back as a path on this one. A cookie it sets
  is kept to this one, except one with the device's cookie's name, which it may never set. An answer is passed on as it's read, so a stream of events flows.
- GET, HEAD and POST are passed on. A WebSocket isn't.
- If the other server doesn't answer, the page says so in words.
- The plain-http door still serves the pairing page alone, at `/` and `/pair`.

## Its voice and its ears

By default the server uses the no-account engines that are installed, and the stand-ins otherwise.
`--voice` and `--ears` choose one.

| engine | what it is | its licence | how to install it | choose it with |
|---|---|---|---|---|
| a chime, and ears that hear nothing | the stand-ins, in `speech.py` | this repository's | nothing | `--voice chime`, `--ears none` |
| [Piper](https://github.com/OHF-Voice/piper1-gpl) | a neural voice on this machine, run as its own program; no account, no network | the `piper-tts` package is GPL-3.0-or-later. It runs as a separate program and isn't part of this code. Each voice has its own licence (below) | `pip install -r example/requirements-piper.txt`, then download a voice's `.onnx` and `.onnx.json` and give the `.onnx` as `--piper-voice` or `EXAMPLE_PIPER_VOICE` | `--voice piper` |
| [Vosk](https://alphacephei.com/vosk/) | speech recognition on this machine; no account, no network | Apache-2.0, and each model has its own, listed on [its models page](https://alphacephei.com/vosk/models). The small English model, `vosk-model-small-en-us-0.15`, is Apache-2.0 | `pip install -r example/requirements-vosk.txt`, then unzip a model and give its folder as `--vosk-model` or `EXAMPLE_VOSK_MODEL` | `--ears vosk` |
| [Google Cloud Text-to-Speech](https://cloud.google.com/text-to-speech) and [Speech-to-Text](https://cloud.google.com/speech-to-text) | Google's services | Google Cloud's terms | an API key from a Google Cloud project with both APIs turned on, in `EXAMPLE_GOOGLE_API_KEY`. The key is sent only in a header | `--voice cloud`, `--ears cloud` |

**The voice it's tested with** is `en_US-ljspeech-medium`, from the
[piper-voices](https://huggingface.co/rhasspy/piper-voices/tree/main/en/en_US/ljspeech/medium)
collection:
- The collection is published under the MIT licence.
- Its model card says this voice was trained from scratch on the
  [LJ Speech](https://keithito.com/LJ-Speech-Dataset/) dataset, whose licence it gives as "public
  domain".
- So it may be used here, and in any use of this example.
- Each voice in the collection has its own model card, and some forbid commercial use: check
  before choosing another.

Piper's program is the `piper-tts` package's (`python -m piper`) when that's installed, or else a
`piper` on `PATH` that takes `--model`. Both read the line on their input and write a WAV.

**Notes:**
- The voice speaks at 22,050 Hz. The talk path takes 16 kHz, so `speech.resample` converts a turn
  when a test speaks one.
- With ears that hear nothing, the server hears that the person spoke, and for how long, and says
  so.
- Vosk's small English model hears this voice's "Please open the door" as "please open the door".

## The icons

The buttons' icons come from GNOME's
[Icon Development Kit](https://gitlab.gnome.org/Teams/Design/icon-development-kit), at its commit
`ec29596a6ed3` on `main`.

- **Which ones:** `go-home`, `image`, `info-outline` and `chat-bubble`.
- **The SVGs** are in `icons/svg/`, unchanged. The pages show them.
- **The PNGs** in `icons/png/` are made from them at 96 pixels, for the profile's buttons:

      rsvg-convert -w 96 -h 96 -o icons/png/<name>.png icons/svg/<name>.svg

**Their licence, as the site states it:**
- The kit's [README](https://gitlab.gnome.org/Teams/Design/icon-development-kit/-/blob/main/README.md):
  *"This project provides symbolic icon assets to be used by application developers. It is
  liberally licensed (CC0) not to excluding any kind of application, including proprietary."*
- Its [COPYING.md](https://gitlab.gnome.org/Teams/Design/icon-development-kit/-/blob/main/COPYING.md)
  is the [CC0 1.0 Universal](https://creativecommons.org/publicdomain/zero/1.0/) public domain
  dedication.
- Each icon file names the same licence in its own metadata.

So they are in the public domain, and are used here as CC0 allows, with thanks to the GNOME Design
Team.

## Its QR encoder

`qrcodegen.py` is Project Nayuki's QR Code generator library, under the MIT licence, copied
unchanged. `qrcodegen.LICENSE` gives its licence and where it came from. It's pure Python, so the
server still needs nothing installed.
