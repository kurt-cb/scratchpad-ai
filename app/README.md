# The iPad app

scratchpad-ai, the app of [docs/DESIGN.md](../docs/DESIGN.md), in Swift and SwiftUI with WKWebView,
for iPadOS 17 and later. Its Xcode project is made from `project.yml` by XcodeGen, so no Mac is
needed to change it.
- The bundle id is `io.github.kurt-cb.viewer`.
- The contract keeps "viewer" as its own name: in its paths, its Bonjour type, its page bridge and
  its schemas.

## What this first build does

- **Pairs** with a server by its name, or `name:port`, and the 6-digit code its screen shows, typed
  or scanned from its QR code.
  - The server's key is read with a TLS handshake alone, and from then on every request goes only
    to that key: the app's own, through URLSession, and the pages', through WKWebView.
  - The key alone decides, never an authority or the name on the certificate, so App Transport
    Security is off (`NSAllowsArbitraryLoads`), and the app refuses plain http itself: its own
    requests and their redirects go over https only.
  - A name that a Bonjour advertisement names takes the host name and port it advertises; any other
    name with no port takes 443. The pairing screen lists the servers it finds.
  - A found server is paired by its host name, such as `server.local`, never by an address of one
    network link alone. An address with a zone is refused when typed. A server whose advertisement
    names a host the app can't pair by is listed with why.
  - A pairing is the server's key and the user it paired this device as, when the server pairs
    devices as users. Pairing with a new server or as a new user adds a pairing, and never
    removes another.
  - Pairing again as the same user keeps one pairing for it. With the same key, its pages' data
    stays. With another key at the same address, every pairing there goes whole, and the app says
    the key changed.
- **Holds several pairings.**
  - With one, it opens at once; with several, it asks which. Each is listed with its user.
  - A switch button on the bar goes back to the list.
  - Each pairing keeps its token in the Keychain and its pages' cookies and storage in a web data
    store of its own.
  - Forgetting one takes its pages down, then removes its store and its content rules. A store
    WebKit won't remove yet is tried again at the next start, and the app says so.
- **Asks the server at each open, and each return to the foreground,** what it knows of this
  device, then for its profile, sending the revision it holds. A server whose profile hasn't
  changed answers 304, and nothing changes. A newer profile rebuilds the bar, and loads again only
  the pages whose path, keep, start or own revision changed; one with other features makes the
  pages again. A server that no longer knows the device closes the pairing, and the list says
  why, with "Pair again" and "Forget". So does a pairing whose saved profile can't be
  read, or whose token this iPad doesn't hold, as after a backup restored to another iPad.
- **Shows the profile's page buttons as pages,** each kept loaded once it has been shown, and the
  one marked `under` from the start. The server's own icons are fetched through the key and tinted.
  A link to a new window opens in the same page.
- **Settings, in two sections:**
  - the app's: the pairings, each with its user, to switch to one or forget it; the open
    pairing's mic mode and speaker switch, when its profile has the mic or the voice; the
    addresses stopped; and About;
  - the open server's: the settings its profile declares, each a toggle, a choice, or a number with
    a stepper and its unit, kept on its steps and said with the step's decimals, read when Settings
    opens, when the app comes back in front with it open, and by a "Try again" when they couldn't be,
    and set one at a time, a refusal said in the server's words, the values read again after
    a change with no answer, and the server's note under a setting shown for as long as its answers
    have one; or the server's own settings page, in the pairing's own web data store; or a line
    saying it has none.
- **About, in two sections:** the app's name, version, build and licence; then the server's name,
  and the lines its profile declares or its own page.
- **Asks the server's channel for commands,** when its profile has `channel`.
  - The open pairing's channel asks while the app is in front, says hello with what it does, and
    answers each command once, when it's done, and any it doesn't do in words. It keeps asking while
    a command runs, and a result a post didn't take goes with the next.
  - `show` shows a page button's page and, with a path on the server, takes that page there. It
    answers with the button and the path shown.
  - `reload` loads a page button's page again where it is, past any cached copy, or with no button,
    every page loaded. A page not loaded yet loads when it's first shown.
  - `screenshot`, when its profile has `screenshot`, gives the page shown as a JPEG, with its button
    and path. The bar and the app's own sheets are never in it: with Settings or the pairing screen
    open, or the app in the background, it's refused in words. A picture over 700 KB is given in a
    lower quality, then smaller.
  - `note` shows a short text over the bottom of the page, until it's tapped, its seconds are over or
    another takes its place. It's refused in words when the person couldn't see it: with Settings or
    the pairing screen open, or the app in the background.
  - `view` shows a picture of the server's over the page, whole, with its title. It's fetched through
    the key, with the pairing's token, and waited for up to a minute. A tap closes it, and so does a
    press of a page button. `close_view` closes it too, and another picture takes its place.
    - It's refused in words where `note` would be, when what the server gave isn't a picture, and when
      it was closed, or another asked for, before it came.
    - The bar stays in view and works, so the person can talk while the picture is open, and a note
      shows over it. `screenshot` is refused in words while it's open.
    - A PDF and plain text aren't built yet, and are refused in words.
  - `capture`, when its profile has `capture`, shows the server's words over the page, with Open the
    camera and Cancel. Only the person opens the camera and presses its shutter. The photo they keep
    is sent as a JPEG, through the key, to the profile's `upload`, and the result carries that
    answer. One that couldn't be sent is said, and can be sent again. When no answer came, the
    prompt and the result say it isn't known whether the server kept it.
    - It's refused in words while another asking is open, where `note` would be, and on a device
      with no camera or with the camera not allowed.
  - `profile` asks the server again, as at a start, and takes its newer profile. One asking waits
    for the one before, so a newer profile is taken once.
- **Plays the server's lines,** when its profile has `channel` and `voice`: the channel's `play`
  and `stop_audio`.
  - Lines play one at a time, in the order they come. An alarm ends an ordinary line and goes
    before every ordinary line waiting, after the alarms already waiting. An alarm playing isn't
    ended for another. `stop_audio` ends the line playing and those waiting.
  - An ordinary line's sound is waited for up to a minute, since a server may make it only once
    it's asked for, and an alarm's for 20 seconds. With `if_no_sound`, an alarm's whole sound has
    8 seconds to come.
  - If that sound doesn't come whole in time, can't be fetched or can't be played, the app sounds a
    tone and says the alarm's `text` in the iPad's own voice. That's answered `played`, with why,
    once the words are said, and `failed` if they couldn't be. A sound that comes later is never
    played. Without `if_no_sound`, the alarm is answered `failed`.
  - An alarm doesn't wait for an ordinary line's sound to come: that fetch ends at once.
  - A sound whose end iOS never tells is given up on 5 seconds past its own length, or later if it
    still moves on, and the line is answered `failed`. An alarm marked `if_no_sound` then has the
    tone and its words instead, and is answered as above. The app's tone has the same limit, and the
    words are said all the same. The iPad's own voice has 5 seconds to begin, and 5 more than its
    words should take.
  - A line is fetched through the key and played as it is. The server says whether it's an alarm
    and whether the speaker switch may silence it. A line that doesn't sound is answered `muted`
    or `failed`, with why.
  - Lines play in the playback category, which sounds with the iPad's silent mode on. An alarm
    interrupts other apps' sound, and an ordinary line lowers it. A line another sound interrupts,
    such as a call, ends `failed`, and the next line has its turn.
  - Once no line waits and no mic runs, the app gives the iPad's sound back, and other apps' sound
    comes back as it was. A line during a talk turn plays in the mic's category, and once the mic
    has closed, lines take the playback category again.
  - The speaker switch is on the bar and in Settings, kept per pairing, and only the person
    changes it.
  - Closing or forgetting the pairing says `bye`. A server that no longer knows the device closes
    the pairing, with why.
- **Sends a talk button's turn to the server's talk path,** when its profile has `talk`.
  - The mic opens only while the button is held, or from one press to the next when the profile
    says the button isn't held. One press is one turn, and a press the iPad cancels ends it. The
    app asks for the mic the first time.
  - The sound goes as it's said, in numbered parts of 16 kHz mono PCM, the last marked as the end.
    A part the server refuses ends the turn, and the app says why in the server's words.
  - The reply comes back as `play` on the channel.
- **Shows the mic button,** when its profile has `mic`, with the modes it offers: mute, push to talk
  and open mic.
  - Push to talk is held. A tap mutes an open mic, and unmutes it. Muted, a tap opens the modes, and
    the arrow beside the button opens them in the other two. Settings has them too.
  - The mode is kept per pairing, starts at the profile's `start` the first time, and only the person
    changes it. An open mic the person hasn't chosen or tapped is muted.
  - With a talk path and a talk button in the profile, each hold is a turn on the talk path, to the
    first talk button's target. There's no open mic then.
  - Otherwise the button records nothing itself. It tells the server's pages its state, through
    `onmic`, and a page that listens does so by WebKit's own means, after the iPad has asked the
    person. Only the page shown hears it live: a page beneath, or under one of the app's own screens,
    or behind another app, hears that it's not.
  - The channel's `state` event says the mode, the speaker switch, the page shown and its path,
    and whether a picture is over it, after each hello and at most once a second when one changes.
- **Gives the server's pages the page bridge,** `window.Viewer`, and under the profile's
  `bridge.alias` too.
  - It has `bridge`, `does` and `playsVoice`, which a page can't change. `does` lists `voice`, and
    `playsVoice` is true, when the profile has `channel` and `voice`. The speaker switch doesn't
    change them. A member the app doesn't give yet isn't there.
  - `does` lists `mic`, and a page can set `onmic`, when the profile has `mic` and the
    button's sound doesn't go to the talk path. A page that sets it hears the button's state then,
    and at each change, in order.
  - `does` lists `screenshot`, and a page can ask for `screenshot()`, when the profile has
    `screenshot`. It's the page shown, as a PNG. Just before the profile's
    `report_path` opens or is shown, the app pictures the page on the screen, and
    `screenshot({at: "report"})` gives it to the report page, once. It's never the
    report page itself: with that on the screen, or a page not loaded yet, it's the last other
    page shown. It's let go when the page leaves.
  - **The report button,** when the profile has `screenshot.button` and `report_path`, is on the bar. A
    press pictures the window where the pages are (`drawHierarchy`, which asks nothing of the page), and
    opens the report page over them in a web view of its own, with a Close. So both work while the shown
    page doesn't answer. Every web view's User-Agent then ends with `viewer-report/1`.
  - It has no `uploaded()`: WebKit gives a page its photo itself, and the app keeps no copy.
  - Each frame of the server's has it before its own scripts run. A frame of another origin has none,
    nor does a sandboxed one or a page reached by a redirect off the server.
- **Says in words** every refusal a server gives, and every address it stops a page going to.
  - A sub-resource from another server is blocked by a WebKit content rule, which can't report it,
    so it isn't recorded. The server's own, over https or wss, and `about:`, `blob:` and `data:`
    pass.
  - If WebKit can't compile those rules, no page opens, and the app says why.

**Not yet:**
- the channel's `overlay` command, and its `view` for a PDF or plain text;
- open mic on the talk path;
- looking for a paired server by Bonjour again when its address changes;
- removing a forgotten pairing's web data store at once while another pairing's page loads. WebKit
  may keep the store until the next start, which removes it, and the app says so meanwhile.

**Its icon** is the chat bubble from GNOME's Icon Development Kit, which is CC0 (see
[example/README.md](../example/README.md)), drawn white on blue at 1024 pixels.

## Building and testing

Every push is built by `.github/workflows/check.yml` on GitHub's macOS runner:
- the app archived for iPad with no signing;
- its tests on an iPad simulator, pairing with five example servers that `tools/serve-examples.py`
  starts on the runner, and a sixth that pairs devices as users, and loading their pages through
  the pinned key.
  - The check sets `VIEWER_CHECK=1`, so a test that would skip for want of a server or the
    Keychain fails instead, and the check fails if any test skips.
  - The check maps `example-server.test` to the runner, and passes it as `EXAMPLE_NAME`: a server
    reached by a dotted name its certificate doesn't carry is trusted by its key alone.

XcodeGen there is a pinned release, checked against its sha256.

On a Mac, with XcodeGen installed:

    cd app && xcodegen generate && open Viewer.xcodeproj

A push to main, or a tag starting with `v`, also signs the app and sends it to TestFlight, once the
simulator's tests pass (the `testflight` job):
- It reads five secrets: `IOS_DIST_P12` (the distribution certificate and key, as base64),
  `IOS_DIST_P12_PASSWORD`, `ASC_KEY_P8`, `ASC_KEY_ID` and `ASC_ISSUER_ID` (an App Store Connect API
  key).
  - The repository's owner keeps them in its `testflight` environment, which only main and tags
    starting with `v` may use, and nowhere else.
  - So a run on any other branch, or a pull request, gets none of them, even one that changes this
    workflow.
- The certificate goes into a keychain of the job's own, removed at its end. Nothing secret is
  written to the log or kept.
- The archive is signed with Xcode's manual signing: the distribution certificate and an App Store
  profile.
  `tools/app_store_profile.py` gets the profile through the App Store Connect API with the job's
  key:
  - it uses an active profile for the bundle id that holds the certificate;
  - otherwise it makes one, and changes nothing else in the account;
  - when App Store Connect doesn't answer within 90 s, or says it's busy, it asks again, up to 3
    times, after 10 s and then 20 s. Each try starts by listing, so a profile isn't made twice;
  - no development certificate is ever needed.

  The key's role must allow it to make profiles, as Admin does.
- The build number is the run's number and its attempt, as `41.1`, so it rises with every run and
  every re-run.
- The app's record in App Store Connect is the owner's to make, once. Without it the upload
  fails, and the check says so in words. It also says in words when a build number is used, an
  agreement waits, the key is refused, the certificate isn't the account's, the bundle id isn't
  registered, or no certificate or profile can be found.
- A branch or a pull request never signs anything. Its check archives the app unsigned, and checks
  the archive is the one TestFlight would get: its bundle id, name, build number, icon and export
  options.

For the tests that pair, start example servers first, and pass them to the tests:

    python3 tools/serve-examples.py 5      # prints port:code:pin,…, the users' server last, twice
    TEST_RUNNER_EXAMPLE_SERVERS=<that line> xcodebuild test -project app/Viewer.xcodeproj \
        -scheme Viewer -destination 'platform=iOS Simulator,name=<an iPad>'
