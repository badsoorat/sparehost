# Notices

## terminal-mac

Sparehost began as [terminal-mac](https://github.com/govijr/terminal-mac) 0.2.0 (build 6) by Govijr, commit
`7009117f9e910c3dd4b4bd863e8bc331bd3c9d96`, under the MIT licence, kept in [LICENSE](LICENSE). Most of `Sources/`,
`Tests/` and `skills/` started there; Sparehost's own parts are the app window, tabs and toolbar, settings, two
virtual Macs, the clipboard sync and Sparehost Companion, the command's start-up install, and the updates.

`guest-helper/TerminalMacGuest.app` is terminal-mac's own guest helper from its 0.2.0 (6) release, unchanged and
still signed by its author (CDHash `9b3b79e7826a26cc44fa230cccb34e7318a246ae`; `build.sh` refuses any other).
It runs inside the virtual Mac.

## Sparkle

Updates use [Sparkle](https://github.com/sparkle-project/Sparkle) 2.10.1, under its MIT licence (with notices for
the parts it includes). It isn't in this repo: `scripts/fetch-sparkle.sh` downloads it and checks its SHA-256, and
the built app carries its licence in `Contents/Resources/Licenses/Sparkle.txt`.

## OBS Studio

When you set up the camera of a virtual Mac, Sparehost downloads [OBS Studio](https://obsproject.com) 33.0.3 from its
[own releases](https://github.com/obsproject/obs-studio/releases), checks its size, SHA-256 and developer signature,
and installs it, unchanged, inside that virtual Mac for its virtual camera. OBS is under the GPL, version 2 or later.
It isn't in this repo or in the app. Sparehost is not made by, or affiliated with, the OBS Project.

## QEMU

Windows machines run on [QEMU](https://www.qemu.org) 11.1.4, under the GNU General Public License, version 2. It is a separate
program inside the app (`Contents/Helpers/qemu`), built from its own source by `qemu/build-qemu.sh` with two
changes (`qemu/keyboard-queue.patch`: a longer keyboard queue; `qemu/coreaudio-input.patch`: this Mac's microphone), and with the libraries it uses (GLib, pixman and others, under the LGPL and other licences) and the UEFI firmware it comes with (EDK II,
BSD licence). The licences are in the app, in `Contents/Resources/Licenses`. **The exact source** of all of it is in every
Sparehost release as `Sparehost-VERSION-qemu-source.tar`. Sparehost's own code stays under the MIT licence.

## Windows

Sparehost contains nothing of Windows. You download it from Microsoft's own page, under Microsoft's terms and with your own
licence. Sparehost checks the file against the checksums on that page. The three drivers it adds inside
Windows (NetKVM for the network, viogpudo for the screen, vioserial for the line to Sparehost Companion) come from the
[virtio-win](https://github.com/virtio-win/kvm-guest-drivers-windows) project, under its BSD licence, signed by its makers.

## macOS downloads

Sparehost lists macOS versions using [ipsw.me](https://ipsw.me)'s public list (names, sizes and checksums) and
downloads each installer only from Apple's own servers, checking it against that list's checksum.

## Trademarks

Mac and macOS are trademarks of Apple Inc.; Windows is a trademark of the Microsoft group of companies. Sparehost is not
made by, or affiliated with, Apple or Microsoft.
