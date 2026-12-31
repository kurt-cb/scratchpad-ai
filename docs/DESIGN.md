# The design

**Version 1, approved at the owner's review on 2026-12-13.** The app's first version is built, for
the iPad: [app/README.md](../app/README.md) says what it does, and what isn't built yet.

The schemas in [`schema/`](../schema) are this design's exact text, and their examples use only
made-up servers. This document says what they mean and why.

- [What the app is](#what-the-app-is)
- [The rules every part keeps](#the-rules-every-part-keeps)
- [1. Finding a server and pairing with it](#1-finding-a-server-and-pairing-with-it)
- [2. The profile](#2-the-profile)
- [3. The agent channel](#3-the-agent-channel)
- [4. The talk path](#4-the-talk-path)
- [5. The page bridge](#5-the-page-bridge)
- [6. The features' own requests](#6-the-features-own-requests)
- [7. Versions](#7-versions)
- [8. What a server provides](#8-what-a-server-provides)
- [9. Building, signing and installing](#9-building-signing-and-installing)
- [Decided at review, 2026-12-13](#decided-at-review-2026-12-13)

## What the app is

**One generic app that becomes the app of the server it pairs with.**
- At pairing, the server gives it a **profile**: its name, the buttons on the app's bar, the pages
  they show, and the features the app turns on for it.
- **The server serves every screen.** The app shows the server's own web pages, so the app rarely
  needs an update when the server changes.
- **The app owns what a web page can't have,** or can't have safely:
  - trust in exactly the server it paired with, with no certificate to install on the device;
  - the mic, the speaker and the camera;
  - a grab of the screen;
  - a channel by which the server's agents (an AI assistant, a robot) act on what the person sees.

**Several pairings.**
- The app holds as many pairings as the person makes. It asks which to open when it starts, or
  opens the only one.
- A switch button on the bar moves to another pairing at any time.
- **A pairing is the server's key and its user together.** A server that pairs devices as users
  says which in `pair_answer`'s `device.user`. A new server or a new user adds a pairing, and never
  removes another: one device paired with one server as two users holds two pairings, each in the
  list, and the switch moves between them.
- Each pairing has its own key, token, profile, cookies and web storage. A page of one server never
  sees another's, and one user's pages never see another user's.
- **How the iPad keeps them apart:**
  - Each pairing's pages run in a web data store of their own, made with the identifier the pairing
    is given (WebKit's `WKWebsiteDataStore(forIdentifier:)`). Its cookies and web storage stay
    there, and last from one start to the next.
  - Forgetting a pairing takes its pages down, then removes its store
    (`WKWebsiteDataStore.remove(forIdentifier:)`). WebKit refuses while the store is still in use,
    so the app tries again, at the next start if it must, and says so.
  - The token is kept in the Keychain, never in a page's storage.
  - Before iPadOS 17 there's only one lasting store, shared by every page, so that's the oldest
    system the app supports (below).

**Platforms.**
- The iPad comes first, with the same code able to make a Mac app later.
- **The oldest system is iPadOS 17,** the first with a lasting web data store per identifier
  (Apple's documentation gives iOS and iPadOS 17.0, Mac Catalyst 17.0 and macOS 14.0). A Mac app
  would need macOS 14.
- An app for another platform speaks the same contract, so a server serves them all alike.
- The licence is the Apache License 2.0 (`LICENSE`). The store name, the platforms and their order
  are the owner's choices, still open.

"viewer" stands for the app's name until it's chosen. It appears in the Bonjour service type, the
well-known paths, the page bridge's name and the schemas' `$id`, and changes there in one commit.

## The rules every part keeps

- **The server decides what things mean, and the app does the mechanics.** The server says a line
  is an alarm, and the app plays it as one. The server names a page, and the app shows it.
- **Nothing leaves the paired server.**
  - Every path in every body is a path on that server, from its root. The schemas refuse a scheme,
    a leading `//`, a backslash and a space.
  - Every request the app makes goes through the key it pinned at pairing.
    - The app trusts a server by that key alone, never by a certificate authority or the name on
      the certificate. So the system's own check of the authority and the name is turned off: on
      iOS, App Transport Security's `NSAllowsArbitraryLoads`. A server's name can't be listed ahead
      of time, and its certificate may be self-signed or name another host.
    - With that check off, the app refuses plain http itself: its own requests go over https only,
      a redirect is followed only over https, and a page's loads and navigations pass only over
      https or wss.
  - A page that tries to go elsewhere is stopped, and the app says where it tried to go and why.
  - A sub-resource from another server is blocked without being recorded. The server's own, over
    https or wss, and what stays in the page (`about:`, `blob:`, `data:`) pass. Only a page's
    navigation is stopped and said.
- **The person stays in charge.**
  - No command turns on the mic or takes a photo. A photo is asked for, and the person takes it or
    cancels.
  - No command changes the mic's mode, the speaker switch, a setting or a pairing.
  - No command silences an alarm.
  - Anything shown over a page closes with one tap.
  - Text a server sends is shown as plain text, never as HTML.
- **A refusal is in words:** `{"ok": false, "error", "fix"}` with its HTTP status. The app shows the
  words as they are.

## 1. Finding a server and pairing with it

**Finding it.**
- **Bonjour.** A server advertises `_viewer._tcp` on its network.
  - The instance name is the server's name, and the port is its TLS port.
  - The app pairs a found server by the host name its advertisement names, such as `server.local`,
    never by an address: an IPv6 address may belong to one network link alone, which a URL can't
    carry. An address is used only when it's IPv4 or a global IPv6 one.
  - The TXT record is `v=1`, and `key=` with the first 16 hex digits of its key's hash, as a hint.
    The handshake decides, never the hint.
  - The pairing screen lists the servers it finds, to tap. A paired app looks there again when its
    server's address changes.
- **Typed:** the server's name, or `name:port`. A typed port is used. A name that a Bonjour
  advertisement names, as its instance name or its host, takes that advertisement's host name and
  port. Any other name with no port uses 443.
- **Scanned:** a QR code of `<name>[:port] <6 digits>`, the same as typing them.
- **Bonjour only where the server can advertise.** A server that can't, a small one written with a
  language's standard library alone, is typed as `name:port` or scanned.

**Local network access on the iPad.**
- The first time the app works on the local network, the iPad asks the person to allow it. The app
  does that on the pairing screen, by browsing Bonjour, so the question comes with its reason
  beside it.
- The app declares what it needs in its `Info.plist`:
  - `NSLocalNetworkUsageDescription`, the reason the question shows;
  - `NSBonjourServices`, listing `_viewer._tcp`.
- **If the person refuses, the app can't reach a server on the same network at all,** typed or
  scanned. Apple's technote TN3179 says outgoing TCP to a local network address needs this access.
  The app's own requests are refused: the handshake, pairing, the channel and the talk path. Pages
  in a web view are exempt, but the app can't pair without its own requests.
- **What the app shows then:** "This app isn't allowed to reach devices on your network, so it
  can't reach a server here. Allow it in Settings, under Privacy & Security, Local Network." A
  button opens the app's own settings. A server reached through a router, a VPN or the internet
  isn't on the local network, and still works.

**Pairing, with the server's code** (`schema/pairing.schema.json`):
1. **A TLS handshake only,** with nothing sent.
   - The server's key is the SHA-256 of its certificate's SubjectPublicKeyInfo, in DER.
   - No certificate authority is trusted, so a server's certificate may be self-signed. Its key
     must stay the same when the certificate is renewed.
2. **`POST /.well-known/viewer/pair` through that key,** with the code the server shows:
   `pair_request` (`{code, name, kind, app}`). `app` names the app, its version, its platform and
   the contract versions it speaks.
3. **`201 pair_answer`:** `{ok, device, token, profile}`. The app keeps the key, the token, the
   device's record and the profile. From then on it trusts only that key.

   Any other answer is a `refusal`, shown as it is, and nothing is kept.

The code is the proof that the person can read the server's own screen. The server makes it good
once for a few minutes, and ends it after a few wrong tries: 5 minutes and 5 tries are a good
choice.

**At each start, each return to the foreground, and when the channel says `profile`:**
- `GET /.well-known/viewer/me` gives `me_answer`.
- `GET /.well-known/viewer/profile` gives `profile_answer`, with the profile's `revision` as its
  ETag. The app sends the revision it holds as `If-None-Match`, and a server whose profile hasn't
  changed answers `304`, with no body.
- A `401` on either means the server no longer knows this device. The app says so, with "Pair
  again".
- Pairing again replaces the old pairing only once the new one has proved its key and its code.
  Until then the old one stands.
  - With the same key and the same user, or no user, at the same address or a new one, the
    pairing keeps its web data store. Only that user's pairing is replaced.
  - With the same key and another user, it's another pairing, kept beside the first.
  - With another key at the same address, the old pairings there go whole, their stores with them,
    and the app says the server's key changed.

**The token:**
- It goes as `Authorization: Bearer` on the app's own requests.
- It goes as a cookie only to the pages the profile's `device_cookie` names. No other page sees it.
- It is never put in a URL, logged or shown. The server keeps only its hash.

**Reserved paths.** The contract's own paths are under `/.well-known/viewer/`, the standard place
for a protocol's paths on any server (RFC 8615), so they never clash with a server's own pages.
Every other path comes from the profile.

## 2. The profile

`schema/profile.schema.json`. The examples are `schema/examples/profile.*.json`:
- Example Server: pages, the mic, the voice, photos and the rest;
- Example Workshop: two robots as talk buttons;
- Example Desk: an assistant, with an action button;
- a minimal one.

**The fields:**
- **`viewer`, `min_app`:** the profile's major version, and the oldest app version that can use it.
- **`name`, `icon`, `theme`:**
  - `name` is the server's name in the app's title and its list of pairings.
  - `icon` is one of the app's own icons, or a square PNG on the server. A PNG is drawn in one
    colour on transparency, like a symbolic icon, and the app tints it with the theme's text
    colour.
  - `theme` holds the bar's colours.
- **`buttons`:** 1 to 8, in order. After them the app adds its own: the mic and the speaker when
  those features are on, the switch when there's more than one pairing, and its settings.
  - **`page`** shows `path`.
    - `keep: "alive"`, the default, keeps the page loaded once it has been shown.
    - `keep: "under"` loads it at the start and keeps it running beneath every other page, for a
      page whose talk or timers must never stop.
    - `start` marks the page the app opens on.
  - **`talk`** sends the mic to `target` while it's held, or from one tap to the next with
    `hold: false`. The target is the server's own name for a robot or an agent.
  - **`action`** tells the server it was pressed, with the `pressed` event, after a yes to
    `confirm` when it asks.
- **`revision`:** opaque. The server changes it whenever anything in the profile changes.
  - A page button may carry its own `revision`, which the server changes when that page's content
    changes.
  - When the app takes a profile with a new revision, it rebuilds its bar. It reloads each page whose
    path, settings or own revision changed, and keeps the others as they are.
  - A server that changes the profile while an app's channel is up sends that app `profile` at once.
    Without the channel, the app learns of it at its next start or return to the foreground.
- **`settings`, `about`:** the server's sections of the app's Settings and About (below). Each is
  a page of the server's (`path`), or a few items it declares (`items`), never both.
- **Rules the schema can't say,** checked by the tests too:
  - every `id` is unique;
  - at most one button is `under`, and at most one has `start`;
  - at least one button is a `page`;
  - a `talk` button needs the `talk` feature.

**The features.** Each is off unless it's named.

| feature | what the app does |
|---|---|
| `channel` | asks `path` for commands, and posts its events there (section 3) |
| `device_cookie` | gives the token as the cookie `name` to `paths` only, up to 16 |
| `mic` | shows the mic button with these `modes` (mute, push to talk, open), starting at `start` the first time; its sound goes to the talk path where there is one (section 4), else the pages hear it through the bridge |
| `talk` | sends a talk button's turns to `path` (section 4) |
| `voice` | plays the channel's `play` commands, and shows the speaker switch; with `background`, goes on asking with the screen off where the platform lets it |
| `capture` | takes the channel's `capture` commands, and sends the photo to `upload` (section 6), at most `max_mb` |
| `screenshot` | takes the channel's `screenshot` commands and the pages' `screenshot()`; pictures the page on the screen just before it shows `report_path`; with `button`, has a button of its own for that page (below) |
| `bridge` | gives the page bridge a second name, `alias` |
| `blocked_log` | posts each address it stopped, and why, to `path` |
| `finder` | keeps the server's own addresses from `addresses`, to find it when its address changes |
| `update` | asks `path` for the app release the server carries, on a platform that installs an app from a server |

**The report button.** `screenshot.button` (`label`, `icon`) puts a button for `report_path` on the
app's bar, outside the server's pages, so it works while a page doesn't answer.
- A press pictures what's on the screen above the bar, as the screen has it, without asking the page.
- It then opens `report_path` over the pages, in a web view of its own, with the shown page's address,
  without its fragment, as `from` in the query. The page asks for the picture with
  `screenshot({at: "report"})`, as ever.
- That page is an overlay: `state` and `screenshot` name it as `overlay`. It goes when the person closes
  it or presses a page button, or when it goes to a page outside `report_path`, which isn't loaded: the
  pages are as they were.
- While it's open, another press does nothing.
- **The app says that it has the button:** the User-Agent of everything its web views ask for then has
  `viewer-report/1`, as a word of its own. A server leaves its pages' own such button out for it, and
  keeps it for any other asker. Its answers then say `Vary: User-Agent`.

**What no profile changes,** because it's built into the app:
- the pairing screen and its steps;
- the pinned key, and the lock to the paired server;
- the platform's own prompts for the mic and the camera;
- the native parts: the mic, the sound, alarms, the camera, the screen grab, the background work;
- Settings and About, each in two sections, the app's own and the server's (below);
- the limits on counts and lengths.

**Settings and About.** Each has two sections: the app's own, first, then the paired server's.
- **Settings, the app's section:**
  - every pairing, each its server and its user; a tap switches to it, as the bar's switch does;
  - forgetting one, and pairing with another server;
  - the mic and speaker choices, when those features are on;
  - the addresses stopped.
- **Settings, the server's section,** from the profile's `settings`:
  - `items`: up to 8 settings, each a toggle, a choice, or a number from `min` to `max` in steps of
    `step`, with its `unit`. An app that doesn't know a setting's kind leaves it out. The app reads
    their values from `settings.values` when the section opens, and again when it comes back in front
    with the section open. When they can't be read, it says why, with a "Try again". It sets one at a time as the person changes it (section 6). A refusal is said in its words, and the setting shows its value
    as before. After a change with no answer, the app reads the values again, since the server may
    have made it.
  - `path`: a page of the server's, shown in the section, in the pairing's own web data store.
  - Without `settings`, the section says the server has none.
- **About, the app's section:** its name, version and build, and its licence.
- **About, the server's section,** from the profile: its `name`, then `about`'s `items`, each a
  label and a line, or the page at `about.path`. Without `about`, the name alone.

## 3. The agent channel

`schema/channel.schema.json`. A server's agents act on a device by **commands**. They learn from its
**events** what the person sees and does.

**The transport, version 1: a long poll over HTTPS,** through the pinned key, with the token as
Bearer.
- **`GET <channel.path>?after=<seq>&epoch=<epoch>`** is answered `poll_answer`.
  - It's answered at once with the commands after `seq`, or after `wait_s` with none.
  - The first poll of a run has no `after`. It's given every command the server still holds for
    this device.
  - **A command stays until a poll's `after` passes it, or its result comes.** So a poll's answer
    lost on the way is given again by the next poll, which still asks after the old `seq`.
  - A server holds a command that no poll has taken for at most 30 s. Then it tells its agent the
    device didn't take it.
  - A changed `epoch` means the server started its numbering again, and the app takes every command
    given.
- **`POST <channel.path>`** takes `events_post`, the app's events, oldest first. The server answers
  `204`.
- **One poll at a time per device.** A new one ends the one before, with an empty answer. A device
  is connected while a poll waits, and for 10 s after one is answered.
- **Failures:**
  - A `401` stops the channel, with the pair-again words.
  - No answer, or a `5xx`, is asked again after 1, 2, 4… seconds, up to 30.
  - A proxy in front of the server must hold a request longer than `wait_s`.
- **When the app asks:** while it's in front. With `voice.background`, also with the screen off,
  where the platform lets an app.

**Commands.**
- The app does them in `seq` order, and answers each with exactly one `result`: `ok: true` with its
  `data`, or `ok: false` with why, in words.
- A server sends only the commands the app's `hello` listed in `does`. Any other is answered "this
  app doesn't do that".

| `cmd` | `args` | what the app does | result `data` |
|---|---|---|---|
| `show` | `button`, `path`? | shows that page button's page and, with `path`, takes it there | `{button, url}` |
| `overlay` | `path`, `title`? | a page of the server's over whatever is shown; a new one replaces the one before | |
| `close_overlay` | | closes it | |
| `view` | `kind`: `image`, `pdf` or `text`; `path` or `text`; `page` for a PDF; `title`? | the app's own viewer over whatever is shown; a picture or a PDF is fetched through the key | |
| `close_view` | | closes it | |
| `note` | `text`, `seconds`? | a short note over what's shown; a new one replaces the one before | |
| `screenshot` | `max_px`? | what the app shows now, without its bar | `screenshot_data`: a JPEG, in base64 |
| `capture` | `prompt`, `caption`? | the prompt, with the camera and Cancel; the person's photo goes to `capture.upload` | `capture_data`: the upload's answer, or null and why |
| `play` | `audio`, `text`?, `urgency`, `alarm`, `silenceable`, `line`?, `if_no_sound`? | plays the line (below) | `play_data`: `played`, `muted` or `failed`, with why |
| `stop_audio` | | stops what's playing | |
| `reload` | `button`? | loads that page again, or every page | |
| `profile` | | asks for the profile again, and applies it, as section 2's `revision` says | |

**`screenshot`:**
- The picture is of the server's page alone, never of the app's own screens. With one of those open
  over the page, or the app in the background, it's answered `ok: false`, with why.
- The JPEG is at most 700 KB, so its event is posted in under 1 MiB. The app lowers its quality, then
  its size, to fit.

**`note`:**
- It's answered `ok: true` once it's over the page. With one of the app's own screens open over the
  page, or the app in the background, it isn't shown, and it's answered `ok: false`, with why.

**`view`:**
- It's answered `ok: true` once it's over the page, so a picture is fetched and read first. One that
  can't be is answered `ok: false`, with why, and what was shown before it stays.
- With one of the app's own screens open over the page, or the app in the background, it isn't shown,
  and it's answered `ok: false`, with why.
- It stays until the person closes it with one tap or presses a page button, the server closes it, or
  a new one takes its place. A server's `show` changes the page beneath it, and `state` says it's still
  there.
- The latest `view` or `close_view` wins: one still being fetched before it is never shown, and is
  answered `ok: false`.
- With one open, `screenshot` is answered `ok: false`, since the page isn't what's seen.
- An app that doesn't show a `kind` yet answers it `ok: false`, in words.

**`capture`:**
- Only the person opens the camera and presses its shutter. The app asks for one photo at a time.
- Cancel is an answer: `ok: true`, with `photo` null and `why`. `ok: false` is for what couldn't be
  done: no camera, the person couldn't see the prompt, or a photo the server didn't take.
  When no answer came to the photo, its why says it isn't known whether the server kept it.
- A person takes longer than other commands do. A server that stops waiting keeps a photo that
  comes later all the same, since it arrives at `upload`.

**`play`:**
- The server decides, line by line and device by device, whether a line is an `alarm`, and whether
  the speaker switch may keep it from playing (`silenceable`). The app keeps no alarm rules of its
  own.
- An alarm plays as the platform's alarm sound, through a silent mode where the platform allows.
- A line the switch silences is answered `muted`, unplayed.
- A line the platform kept from sounding is answered `muted` or `failed`, with why: the volume at
  zero, a do-not-disturb mode, another app holding the sound. It's never answered `played`.
- The sound is WAV or MPEG, by its `Content-Type`, and whole: a sound cut short on the way is
  answered `failed`, and no part of it is played.
- A server may make the sound only once it's asked for. The app waits a minute for an ordinary
  line's sound to begin to arrive, and less for an alarm's.
- With `if_no_sound: "tone_and_text"`, if the alarm's sound can't be had or doesn't finish in time,
  the app sounds a tone and says `text` in the device's own voice. That's answered `played`, with
  why, once the words are said, and `failed` if they couldn't be. A sound that comes later is never
  played. A server gives it only with an `alarm` that has a `text`.
- An alarm ends an ordinary line that's playing, or whose sound is still being fetched. That line is
  answered `failed`, with why.

**Events:**

| `event` | when | what it carries |
|---|---|---|
| `hello` | the first post of a run, and after the epoch changes | the app, the device's model, the commands it does (`does`), the screen's size, whether it's in front |
| `state` | when what's shown changes, at most once a second | the page button, its path, the overlay, the viewer, in front or not, the mic's mode, the speaker switch |
| `result` | once for each command | `id`, `ok`, and `data`, or `error` and `fix` |
| `pressed` | an action button was pressed, and confirmed when it asks | `button` |
| `bye` | the app is closing, or forgetting this pairing | |

## 4. The talk path

A talk button's turn goes to the profile's `talk.path`, in parts, while the person talks:

    POST <talk.path>?turn=<uuid>&target=<target>&part=<n>[&end=1]
    Content-Type: application/octet-stream      16 kHz, mono, signed 16-bit little-endian PCM

- Each part is at most 64 KB (2 s), numbered from 0.
- Each is answered `talk_answer`. The last, with `end=1`, is answered with what was heard, or null.
- The reply comes back as `play` on the channel.
- A part out of order is refused with `409`, and the app ends the turn.
- Only the person's press opens the mic.

**The mic button's sound goes the same way,** wherever the profile has `talk` and a talk button.
- Each hold is a turn, to the first talk button's `target`. The pages hear nothing of it.
- The button offers mute and push to talk there, and no open mic. A turn is answered once it ends, and
  an open mic has no end. A profile that asks for open mic there gets the other two.
- With no talk path, or no talk button to name a target, the pages hear the button through the
  bridge's `onmic` instead (section 5).

## 5. The page bridge

The app gives the server's pages one object, **`window.Viewer`**. It's given only to frames of the
paired server, before their own scripts run. With `bridge.alias` in the profile, it's given under
that name too.

| member | what |
|---|---|
| `bridge` | `1`, the bridge's version |
| `does` | what this app gives this server's pages: `"mic"`, `"screenshot"`, `"voice"`, `"uploaded"` |
| `onmic = function (state)` | the mic button, where its sound doesn't go to the talk path: `"mute"`, `"ptt-down"`, `"ptt-up"`, `"open"`, `"open-muted"`; called with the state now once it's set, then at each change |
| `screenshot()` | a Promise of what the app shows now, as a PNG data URL, without its bar; refused when the app isn't in front |
| `screenshot({at: "report"})` | a Promise of the picture of the page on the screen, taken just before `screenshot.report_path` opened or was shown, or at the report button's press, once, or null; never of the report page itself |
| `uploaded(name)` | tells the app that a file it gave the page (a photo just taken) has been sent, so it deletes its own copy; an app that keeps no copy, as on the iPad, leaves it out |
| `playsVoice` | `true` when the app plays the server's lines itself, so the page doesn't play them again |

A page checks `bridge` and `does`, never the app's version.

**`onmic` is for a server with no talk path.** Where the mic button's sound goes to the talk path
(section 4), `does` has no `"mic"`, and `onmic` is never called.

Through `onmic` the button only tells a page its state: a page that listens uses the platform's own
means, with its own prompt. Only the page that's shown hears the button live, and that's the report page
while the report button has it open. A page kept beneath, or under one of the app's own screens, or
behind another app, hears `"ptt-up"` or `"open-muted"`: a page nobody sees never listens. An open mic is
muted until the person has chosen it or tapped it, even when the profile starts there.

## 6. The features' own requests

`schema/features.schema.json`:
- **`capture.upload`:** `POST <upload>?caption=…&name=…&sha256=…`, with the photo, a JPEG, as the
  request's body. The server answers with a JSON object for the photo, which reaches the agent as
  `capture_data.photo`.
- **`blocked_log.path`:** `blocked_post`, one address the app stopped, and why.
  - The same refusal is counted per button, kind and origin. The first is posted at once, then at
    most one post every 10 s carries the count.
  - A post that fails is kept in the app's list of stopped addresses, and isn't tried again in a
    loop.
- **`finder.addresses`:** `addresses_answer`, the server's own addresses as IP literals.
  - The app asks at each start, and keeps them.
  - When the address it paired at stops presenting the key, it tries each of them with a handshake
    only. The first that presents the pinned key is the server.
- **`settings.values`:** `GET` gives `settings_values`, each declared setting's value by its id. A
  `POST` of `setting_change` sets one, and is answered with the values, or refused in words.
  - An answer may hold `notes`: for a setting's id, plain words about it as it stands now, such as
    that a change takes effect after a restart. The app shows them under that setting until an
    answer has none for it, and gives them no meaning of its own.
- **`update.path`:** `update_answer`, the app release the server carries.
  - The app installs it only when its `code` is higher than its own, and only after checking the
    size and the `sha256`.
  - It's only for a platform that installs apps from a server. The iPad installs from Apple only.

## 7. Versions

- Each part has a major number: `profile`, `channel` and `bridge`, all 1 here. The app sends them in
  `pair_request.app.contract` and in `hello`.
- **Within a major version, a server adds only optional fields.** The schemas are strict, for what
  a server sends.
- **The app ignores what it doesn't know:** a field, a feature, a button of an unknown kind (which
  it logs).
- **A new major number is a new contract.** An app that doesn't speak it says in words that the
  server needs a newer app, and keeps the pairing.
- **The app's own version is its own,** apart from any server's releases. A server names the
  oldest it takes in `min_app`.

## 8. What a server provides

- TLS with a key it keeps. The certificate may be self-signed and renewed, but its key stays.
- The Bonjour advertisement, where it can advertise. Otherwise people type its `name:port`, or
  scan its QR code.
- A screen that shows its name and a 6-digit pairing code, good once for a few minutes. The code is
  ended after a few wrong tries.
- `/.well-known/viewer/pair`, `/me` and `/profile`. The token is kept only as its hash, and any
  device can be removed.
- The profile, and the paths of the features it names.
- Every refusal in words.

## 9. Building, signing and installing

- **Every push is built by GitHub's hosted runners.** This repository is public, so the macOS
  runners cost nothing.
  - The schemas' tests run on Linux.
  - The app is built for the iPad unsigned, and its tests run on an iPad simulator, on macOS.
- **No Mac is needed** to change the app. The Xcode project is made from a text file by XcodeGen.
- **Signing, TestFlight and the App Store wait for the owner's Apple developer account.**
  - Signing material lives only in the build service's secrets.
  - An iPad installs a new version from Apple only, never from a server.
- **Apple's review** wants an app that does more than show a website, and a server it can reach
  to try it. The page bridge, the channel and the talk path are the more. A demo server comes before
  the first submission.

## Decided at review, 2026-12-13

The owner approved this design as version 1, with each of these as recommended:

1. **The channel's transport is a long poll** for version 1. It works through any proxy, and every
   server and platform can speak it with what it already has. A WebSocket may come later in a
   minor version, carrying the same messages.
2. **A server's spoken lines come only as `play`.** Each server keeps its own rules for what is an
   alarm, and the app has one way to play.
3. **The contract's paths are under `/.well-known/viewer/`,** never short paths like `/pair` that a
   server may use for its own pages.
4. **A typed name with no port** uses the port Bonjour advertises for it, or else 443.
5. **The Bonjour TXT record carries a key hint,** the first 16 hex digits of the key's hash. It
   names the server, which stays put, never the device.
6. **There's no LAN broadcast in version 1.** An iPad needs a special permission from Apple to send
   one. Bonjour and the kept addresses find a server instead.
7. **"viewer" is the placeholder name** until the owner names the app.
