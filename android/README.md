# The Android app

The Android twin of the iPad's app, for [docs/DESIGN.md](../docs/DESIGN.md)'s contract. **There's no
app to install yet.** What's here is `core/`, the part of it that needs no Android device to test, in
Kotlin:

- **the server's section of Settings, as its profile declares it** (`SettingsSection.kt`): each setting
  a toggle, a choice, or a number kept on its steps and said with the step's decimals and its unit. A
  setting the app can't show is left out;
- **the settings' values** (`ServerSettings.kt`): read when Settings opens, when the app comes back in
  front, and by "Try again"; set one at a time; read again after a change with no answer; with the
  server's note under a setting, and a refusal in the server's words;
- **a request to the paired server** (`PinnedClient.kt`): over https to the pinned key, or not at all.
  It says whether the server may have done what was asked. It follows no redirect.

**Not yet:** the app itself: its pairing screen and its pairings, its pages, Settings' own screen,
and the profile's features.

## Testing

    cd android && ./gradlew :core:test

It needs a JDK, 17 or later, and Python 3: the tests start the example server and pair with it. Every
push runs them on GitHub's Linux runner. `gradle/wrapper` is Gradle's own, made by Gradle 9.8.2, and
the download it makes is checked against its sha256.
