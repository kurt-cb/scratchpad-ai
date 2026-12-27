# scratchpad-ai

A generic app for tablets and computers that becomes the app of whatever server it pairs with.
This repository holds it for the iPad, in `app/`. Its Android twin is started beside it, in `android/`,
with no app to install yet.
At pairing, the server gives it a profile: its name, its pages, its buttons, and the features it
may use. Any server that speaks the same pairing can make the app its own.

The app can hold several pairings. It asks which one to open when it starts, and a switch button
moves to another paired server at any time.

Status: the design is approved as version 1, in [docs/DESIGN.md](docs/DESIGN.md). The app's first
version is built, for the iPad, as scratchpad-ai: [app/README.md](app/README.md) says what it does,
and what isn't built yet. The example server below speaks the design's contract. The licence is the
Apache License 2.0 ([LICENSE](LICENSE)).

## The example server

[example/](example/README.md) is a small server, in Python with its standard library alone, that
the app pairs with: pairing with a code and a pinned key, navigation buttons, the agent channel, a
talk button, and a voice and ears: Piper and Vosk with no account, or Google Cloud with a key.
It's its own test:

    python3 -m unittest discover -s example -v

Its buttons' icons are from GNOME's
[Icon Development Kit](https://gitlab.gnome.org/Teams/Design/icon-development-kit), which says of
itself: *"It is liberally licensed (CC0) not to excluding any kind of application, including
proprietary."* They're in the public domain under
[CC0 1.0](https://creativecommons.org/publicdomain/zero/1.0/); [example/README.md](example/README.md)
says which icons, and how they're used. Its pairing page's QR is drawn by Project Nayuki's QR Code
generator library, which is MIT-licensed ([example/qrcodegen.LICENSE](example/qrcodegen.LICENSE)).
