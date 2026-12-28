# Sparehost

Virtual machines with macOS, Windows 11, Ubuntu, Android or iOS on an Apple silicon Mac: Home shows every one, and each one
running has its own tab.

Sparehost runs real macOS and Ubuntu virtual machines with Apple's own Virtualization framework, and Windows 11 for Arm with
[QEMU](https://www.qemu.org). Each one is a separate computer, with its own apps, files and accounts, so you (or an AI agent) can test, browse and click around without
touching your own desktop.

## What it does

- **As many virtual machines as your disk holds.** Home shows each one as a card with its last screen, its size and
  whether it runs; open one and it runs in a tab. Pick any macOS from 12 Monterey to the newest your Mac runs;
  Sparehost downloads it from Apple and sizes memory and cores for it. Choose its
  storage in Options (64 GB unless you change it) and raise it later in Settings, with everything in it kept (1.4.4); it takes only
  the space it uses, and it can't be lowered. Change the memory in Settings too. Apple lets a Mac run two macOS virtual
  machines at once: start a third and Sparehost asks which one to shut down, then starts it.
- **iPhones and iPads (1.3.0).** Choose iOS in New Virtual Machine: Apple's iOS Simulator from your own Xcode (free from
  the App Store), in a Sparehost tab, for testing apps and websites (no App Store apps). Sparehost walks you through
  getting Xcode and finishing its setup, then downloads iOS 26 or 27 from Apple in one click. The bar over the screen
  switches between iPhone and iPad models; drag the tab out and the window becomes the phone at its real size, as in
  iPhone Mirroring (1.3.4): point at it and a frame appears around it with Home Screen and App Switcher; View has
  Spotlight and three sizes (⌘1, ⌘2, ⌘3, ⌘+, ⌘0, ⌘−). Nothing of
  Apple's ships with Sparehost: Xcode, iOS and the device models come from Apple, on your Mac. The live screen and touch
  use parts of Xcode that Apple doesn't document, as other simulator tools do, so a new Xcode may need a new Sparehost.
- **Android phones and tablets (1.4.0).** Choose Android in New Virtual Machine: Google's own Android Emulator, with Google
  Play, in a Sparehost tab. Read Google's terms and click Agree (once), pick a Pixel and an Android version (11 or later),
  and Sparehost downloads it from Google (about 2 GB), checks it and starts it. Sign in with a Google Account on the phone
  to get apps from the Play Store. It has no lock screen, its screen stays on, and it keeps its apps and sign-ins. Drag
  its tab out and the window becomes the phone, with Back, Home and Recents. `sparehost adb NAME` says how `adb` reaches it,
  for tools of your own. Google makes the emulator for developing and testing apps, and some apps (banking, some streaming)
  refuse to run in one. Nothing of Google's ships with Sparehost. Choose its storage when you make it, 6 GB or more; you
  can raise it once later in Settings, with everything on the phone kept (1.4.3). It can't be lowered: Android can't give
  storage back. The phone shows the added part as a storage of its own: photos, videos and downloads go there. Its
  settings have Microphone and Camera switches (1.5.0), both off until you turn them on; they apply at its next start.
- **Ubuntu (1.5.0).** Choose Ubuntu in New Virtual Machine and click Create. Sparehost downloads Ubuntu Desktop's parts
  from Canonical (the disk, about 1 GB, checked against Canonical's checksum; then the desktop and Firefox, about 2 GB
  more), installs it with no window in about ten minutes, and it starts at its desktop: its own account, no password, no
  setup questions. Ubuntu 26.04 LTS or 24.04 LTS. It has Sync clipboard (text and pictures), sound, the microphone,
  memory and storage you choose and can raise later, and switches for the password and staying awake. Ubuntu machines
  don't count toward Apple's two, and other virtual machines can run inside one on an M3 or later Mac with macOS 15 or later (`/dev/kvm` is there). Not there yet: the
  camera, copied files over the clipboard, and a screen that follows the window's size. Nothing of Canonical's ships
  with Sparehost.
- **Windows 11, too.** Choose Windows 11 in New Virtual Machine, pick your language on Microsoft's own download page (it
  opens inside Sparehost) and click their Download button. Sparehost downloads it, checks it against Microsoft's
  checksum and installs it with no window, about half an hour after the download. Windows needs your own licence. Windows
  machines don't count toward Apple's two. They start straight to the desktop with no password, stay awake, and wait
  for you to install updates; Settings has switches for the clipboard, the password, staying awake and, new in 1.5.0, the
  microphone (off until you turn it on; Windows hears this Mac's microphone while an app in it records). Not there yet:
  the camera, shared folders, and a screen that follows the window's size.
- **Set it up for me:** a new virtual Mac can be ready with nobody at it. Sparehost answers macOS's setup screens
  itself, with no window (English, your Mac's region, no Apple Account), then makes it passwordless and keeps it
  awake. A switch in New Virtual Machine, or `sparehost setup NAME`.
- **A toolbar outside the virtual Mac:** move between its desktops, open Mission Control, sync the clipboard.
- **Tabs that behave like tabs:** drag one out to see both side by side, merge them back, close one to shut it down.
- **Sync clipboard** between your Mac and a virtual Mac or Windows, both ways: text, links, formatted text, images, and copied files and folders. With Ubuntu (1.5.0): text and pictures. With an Android phone (1.4.2): text and links, both ways. Copies go over a direct line that joins Sparehost and that one virtual machine only: no network, no shared files.
- **Switches that change the virtual Mac's own settings:** make it passwordless (no macOS password, logs in by
  itself), keep it unlocked (no password after sleep), keep it awake (no sleep, no screen saver).
- **For AI agents:** the `sparehost` command and an MCP server take screenshots, click, type and press keys inside
  the virtual machine, macOS, Windows or Ubuntu, never on your own desktop, even while its window is off screen or its tab is hidden. Every
  switch in Settings has a command too (`sparehost settings`, `sparehost set`), so an agent can change them for you
  (`skills/sparehost/SKILL.md`).
- **Updates itself:** it checks once a day, downloads quietly and installs when you quit. Settings ▸ General ▸
  Updates turns either off.

## Install

Needs a Mac with Apple silicon (M1 or later), macOS 14 or later, and room for a macOS download (several GB) and a
virtual disk that can grow to 64 GB, or more if you choose. Windows 11 needs about 32 GB free to set up, Android about 16 GB,
Ubuntu about 12 GB.

1. Download `Sparehost-VERSION.dmg` from [Releases](https://github.com/badsoorat/sparehost/releases/latest).
2. Drag Sparehost onto Applications and open it.
3. macOS says it can't check Sparehost the first time, because it isn't notarized by Apple: open System Settings ▸
   Privacy & Security, scroll down and click **Open Anyway**. Once per Mac; updates don't ask again.

The DMG's SHA-256 is next to it in the release (`.sha256`).

## Build it yourself

Needs Swift: Xcode's Command Line Tools are enough (`xcode-select --install`).

```sh
./build.sh                  # dist.noindex/Sparehost.app (.noindex keeps it out of Spotlight); fetches Sparkle, the updater, once and checks its checksum
./package.sh --no-build     # dist.noindex/Sparehost-1.0.0.dmg
bash scripts/test.sh        # the core tests, without Xcode
```

Without the "Sparehost Code Signing" certificate the app is signed ad hoc: it runs, but official updates won't
install over it. `qemu/build-qemu.sh` builds QEMU from its own source the first time (about 5 minutes; it fetches what it
needs and checks each checksum). `release.sh` is how the maintainer makes a release (it stops before publishing anything).

## Credits

Sparehost is made from [terminal-mac](https://github.com/govijr/terminal-mac) 0.2.0 by Govijr (MIT), and still
ships terminal-mac's guest helper unchanged. Updates use [Sparkle](https://sparkle-project.org) (MIT). Windows
machines run on [QEMU](https://www.qemu.org) (GPL 2), a separate program inside the app; each release carries its exact
source. Details in
[NOTICE.md](NOTICE.md).

The Android robot is reproduced or modified from work created and shared by Google and used according to terms described
in the [Creative Commons 3.0 Attribution License](https://creativecommons.org/licenses/by/3.0/).

Mac and macOS are trademarks of Apple Inc.; Windows is a trademark of Microsoft; Android and Google Play are trademarks
of Google LLC; Ubuntu is a registered trademark of Canonical Ltd. Sparehost is not made by, or affiliated with, Apple,
Microsoft, Google or Canonical.

## Licence

MIT: see [LICENSE](LICENSE). QEMU, inside the app, keeps its own licence.
