# Alarms with the screen off: a proposal

**Proposed, not decided.** It's for the owner's review. Once decided, it moves into
[DESIGN.md](DESIGN.md) as a section of its own, with a schema change. Until then nothing here is built,
and version 1's contract doesn't change.

## The problem

- **iPadOS suspends the app a few seconds after the screen goes off,** unless it's playing sound or
  in a call. The agent channel's long poll stops with it. A server's alarm `play` then waits for a
  poll that doesn't come until the person opens the app.
- **The app asks only while it's in front today.** `voice.background` says "where the platform lets
  it", and on the iPad it doesn't. The app declares no background mode.
- **Two ways around it aren't open to us:**
  - **keeping the app awake** with silent sound, or with location it doesn't need. App Review turns
    down an app that uses a background mode for anything but its purpose.
  - **a VoIP push.** iPadOS makes every one ring as an incoming call, so it can't carry an alarm.
- **So an alarm needs a notification,** which the system shows and sounds for the app while the app
  is suspended.

## Two ways to deliver the notification

| | A. Apple's push service (APNs) | B. Local push (Local Push Connectivity, iPadOS 14 and later) |
|---|---|---|
| **How** | The server sends each alarm to Apple, and Apple sends it to the iPad. | An extension of the app, which iPadOS runs while the iPad is on a Wi-Fi network the server names, keeps its own connection to the server, and posts the notification itself. |
| **Needs the internet** | Yes, at the server and at the iPad. | No. It needs only the local network. |
| **Where it works** | Anywhere the iPad is online. | Only on the networks the server names. |
| **What the server keeps** | An APNs key from the owner's Apple account. Apple sees every alarm's words. | Nothing new. The alarm's words never leave the local network. |
| **Trust** | Apple's. | The pinned key and the token, as the channel uses. |
| **Apple's approval** | None beyond the key and the Push Notifications capability on the app's identifier. | The Network Extension entitlement's `app-push-provider`. Whether Apple must grant it on request is checked in the owner's account first. |
| **Size** | The app's notification handling, and the server's sender. | An app extension, its settings, and the server's alert path. Larger. |

**The proposal is B first.**
- A server this app pairs with is often on a local network that has no internet, and an alarm often
  matters most then.
- B keeps the alarm's words on that network, and the server holds no key of Apple's.
- A can come later, as more optional fields in the same major version (DESIGN.md §7), for a person
  away from the server's networks.

## Through silent mode and Focus

- **A critical alert sounds through silent mode and through any Focus,** at a volume it sets. It needs
  Apple's critical-alerts entitlement, which Apple grants on request, for a stated reason. The person
  then allows critical alerts once, in a prompt of their own.
- **Without it, the notification is time-sensitive.** It breaks through a Focus the person lets it,
  but not through silent mode. It needs no request of Apple, but it needs the Time Sensitive
  Notifications capability on the app's identifier, which is a change to the app's signing.
- **The server still decides what's an alarm,** line by line, as `play` says today. The app keeps no
  alarm rules of its own.

## The contract, for B

All of it is optional fields within major version 1 of the profile and the channel (DESIGN.md §7),
so an app or a server that doesn't know them is unchanged.

- **A new feature, `alert`:** `{ "path": "...", "networks": ["...", ...] }`.
  - `path`: the server's alert path, under the same pinned key and token as the channel.
  - `networks`: up to 4 Wi-Fi network names where the extension runs.
- **How the extension gets the pinned key and the token:** it runs apart from the app, so the app
  hands them over when it turns local push on for a pairing whose profile has `alert`.
  - The server's address, the alert path and the pinned key are in the extension's configuration,
    which the app sets and iPadOS gives the extension. None of them is a secret.
  - The token stays in the Keychain, in an item the app and the extension share through a keychain
    access group. That needs the Keychain Sharing capability on both identifiers, a change to the
    signing, with no request of Apple.
  - A pairing made again, or forgotten, changes or removes both, so the extension never asks with an
    old token.
- **The extension's transport is the channel's:** a long poll of `alert.path`, through the pinned key,
  with the token as Bearer.
  - `GET <alert.path>?after=<seq>` is answered with the alerts after `seq`, at once, or none after
    `wait_s`.
  - Each alert: `seq`, `id`, `title`, `text`, and `critical` (true for an alarm). Its sound is the
    app's own alarm sound, at most 30 s, which is as long as a notification's sound may be.
  - The next poll's `after` says the alerts up to it were shown. A server learns that an alert was
    shown, not that it was heard.
- **When the server sends an alert:** only for an alarm, and only while the device's channel isn't
  asking.
  - **A line is either played or notified, never both.** Once the server has sent a line as an alert,
    it takes that line's `play` off the channel's queue. Opening the app then shows the alarm in the
    server's own pages, by its own rules, and doesn't play the line again.
  - A line the channel takes before the extension does is played, and isn't sent as an alert.
- **The app's `hello` says what its notifications can do:** `alerts` is `denied`, `allowed` or
  `critical`. So the server knows whether an alarm will sound with the screen off, and can say so
  where it shows the device.
- **Tapping the notification opens the app** on the server's pairing, and the channel starts asking.
- **Every refusal in words**, as everywhere else: an alert path that refuses the token stops the
  extension, with the pair-again words, as a `401` stops the channel.

## What the owner is asked for

- Whether B, A, or both.
- For B: the `app-push-provider` entitlement in the Apple account, if it must be requested; a second
  identifier, for the extension, in the same signing as the app's; and the Keychain Sharing
  capability on both identifiers.
- For A: an APNs key from the Apple account, kept on the server, and the Push Notifications
  capability on the app's identifier.
- For either: the Time Sensitive Notifications capability on the app's identifier.
- For an alarm through silent mode: a request for the critical-alerts entitlement, with the reason.

## What it doesn't change

- The channel, the talk path and the page bridge are as they are.
- `voice.background` keeps its words, "where the platform lets it". On the iPad, an alert is the way
  an alarm reaches a suspended app.
- A platform that lets an app keep asking with the screen off, such as Android with a foreground
  service, needs none of this. Its app keeps polling the channel.
