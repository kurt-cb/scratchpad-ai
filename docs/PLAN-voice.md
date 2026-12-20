# The iPad app's voice: the plan

The next build of the iPad app gives it a voice: the agent channel, the server's lines played on
the device with a speaker switch, and a talk button that sends the person's voice to the server.
The app stays a pipe. The server picks its own voice and ears, and the app carries the sound both
ways, as [DESIGN.md](DESIGN.md) says.

It's planned here, and built only once the owner says so. It's about 10 points, in three parts,
each reviewed on its own once its check is green, then sent to TestFlight.

## What the example server already gives

The example server needs nothing new. It serves the channel, the talk path and a stand-in voice
(a chime), and it answers each talk turn aloud on the device that spoke. So every part is tested
against the example servers the check starts, through the pinned key, as the app's other tests
are.

## 1. The agent channel (3 points)

DESIGN.md, section 3.
- A long poll of the profile's `channel.path`, through the pinned key with the device's token,
  while the app is in front.
- Its events: `hello` (with the commands the app does), `state`, `result` and `bye`.
- A failure is asked again after 1, 2, 4… seconds, up to 30. A `401` stops the channel, with the
  words to pair again. A changed `epoch` takes every command given.
- The commands it does: `play`, `stop_audio`, `profile`, `reload` and `show`. Any other is
  answered "this app doesn't do that", and `hello` lists only these.
- Tests: `hello` and `state` reach the server; a command whose answer was lost is given again; an
  epoch change; a `401`.

## 2. The voice and the speaker switch (3 + 1 points)

DESIGN.md, section 3, "`play`".
- `play` fetches the line's audio through the key, WAV or MPEG by its `Content-Type`, and plays
  the lines in order. `stop_audio` stops what's playing.
- A speaker switch on the bar, when the profile turns `voice` on. While it's off, a line the
  server marks `silenceable` is answered `muted`, unplayed.
- Each line is answered `played`; `muted`, with why, when the volume is at zero or another app
  holds the sound; or `failed`, with why. Never `played` for a line that didn't sound.
- Alarms (the 1 point): a line the server marks `alarm` plays through the silent mode, as the
  platform's playback allows. iPadOS lets no app raise the volume or pass a do-not-disturb mode,
  so a line kept from sounding is answered `muted`, with why.
- Tests use a stand-in player, since the check's runner has no sound: the order, the switch, and
  each answer.

## 3. The talk button (3 points)

DESIGN.md, section 4.
- A `talk` button is held to talk, or tapped to start and tapped again to stop (`hold: false`).
  Only the person's press opens the mic.
- The mic's sound is taken at 16 kHz, mono, signed 16-bit little-endian PCM, converted from the
  hardware's own format.
- It goes to `talk.path` in parts of at most 64 KB, numbered from 0, with the turn, the target, and
  `end=1` on the last. A `409` ends the turn.
- What the server heard is shown briefly over the page, so the person knows whether it heard
  right before the answer speaks. The answer comes back as `play` on the channel.
- The app's Info.plist says why it asks for the mic. A refused mic is said in words, with where
  to allow it.
- Tests: the runner has no mic, so recorded PCM goes through the same path to the example server,
  which answers the turn aloud on the channel. The real mic is tried on an iPad.

## After this build

- The mic button for the server's pages (mute and push to talk), with the page bridge,
  `window.Viewer`, given only to the paired server's frames, and a page's own request for the mic
  granted for the paired server alone. About 3 points, 2 of them the bridge.
- The mic's open mode, about 5 points.
- `voice.background`: the channel and the voice with the screen off, where the platform lets an
  app.
- The channel's other commands: `overlay`, `view`, `note`, `screenshot` and `capture`.
