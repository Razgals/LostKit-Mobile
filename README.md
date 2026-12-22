# LostKit Mobile

Android client for [Lost City](https://lostcity.rs) - the greatest RuneScape preservation project in history. Play both servers from one app:

- **[2005](https://2005.lostcity.rs)**
- **[2004](https://2004.lostcity.rs)**

Same account on both. The game runs fullscreen in a WebView, with quality-of-life tools built around it.

**[Download the latest APK](https://github.com/Razgals/LostKit-Mobile/releases/latest)**

---

## Playing 2005 and 2004

- **World Switcher** has a big **2005 / 2004** toggle at the top. Flip it, tap a world, and you're in.
- Each server remembers its own last world. When you look at the other server, a **Resume** button takes you back to where you were there in one tap.
- The game tab shows a small **05** or **04** badge, so you always know which server you're on.
- **Hiscores** start on the server you're playing; flip the toggle to look the same name up on the other one.
- **Settings > Game > Open on** picks the server the app starts on: 2005, 2004 or **Last played** (the default).

---

## Features

- Fullscreen game with zoom control
- World switcher with player counts, locations and live ping for every world
- Hiscores lookup with level progress for every skill
- AFK timer with sound and vibration alert
- Screenshot to gallery
- Tool tabs, each one can be shown or hidden in Settings:
  - Clue Coordinates
  - Clue Help
  - World Map
  - Item Database
  - Bestiary
  - Markets
  - Quest Guides
  - Skills Calculator
- Swipe from the left edge to open the menu

---

## Install

1. Download `app-release.apk` from the [latest release](https://github.com/Razgals/LostKit-Mobile/releases/latest) on your phone.
2. Open it. If Android asks, allow installing apps from your browser or file manager.
3. Launch **LostKit Mobile**.

Updating: install the new APK over the old one. If Android says **"App not installed"**, uninstall the old version first, then install again.

---

## Build from source

### Requirements

- [Flutter SDK](https://docs.flutter.dev/get-started/install) - version 3.0 or higher
- Android Studio or VS Code (for the Android toolchain)
- An Android device or emulator running Android 6.0+
- Java 17 (comes with Android Studio)

Once Flutter is installed, run `flutter doctor` and make sure there are no errors under the Android section.

### Build

Clone the repo:
```
git clone https://github.com/Razgals/LostKit-Mobile.git
cd LostKit-Mobile
```

Get dependencies:
```
flutter pub get
```

Plug in your Android device (enable USB debugging in Developer Options), then build and install:
```
flutter build apk --debug
flutter install
```

The APK will also be saved to `build/app/outputs/flutter-apk/app-debug.apk` if you want to transfer it manually. For a release build use `flutter build apk --release`.

---

## Notes

- The `VIBRATE` permission is already declared in `AndroidManifest.xml` - no extra steps needed for vibration to work
- AFK timer is always disabled on startup regardless of what you had it set to last session
- Sound file lives at `assets/sounds/afk_alert.mp3` - swap it out if you want a different alert sound, just keep the same filename
- **Battery saver mode** on Android can silence audio and block vibration. If sound or vibration isn't working, check that battery saver is off.
- Server-specific code (world addresses, hiscores, world lists) lives in `lib/core/era.dart` and the world switcher. The guide and tool tabs are shared between both servers.
