---
name: sparehost
description: Operate a separate virtual machine, macOS, Windows 11, Ubuntu or an Android phone, with screenshots, clicks, typing and shortcuts, without touching the user's own desktop. Use when a task needs a real macOS, Windows or Ubuntu GUI, or an Android phone — testing an app, using a website or desktop app, or any computer-use task the user wants sandboxed.
---

# Sparehost

`sparehost` runs real macOS, Windows 11 (Arm) and Ubuntu guests on Apple silicon. Sparehost takes its screenshots and sends its clicks and keys itself (a helper inside the guest steps in when needed), so everything you do happens in the VM. It never controls the user's own desktop.

## Prefer the MCP tools

If tools named `screenshot`, `click`, `type`, `key` and so on from the `sparehost` MCP server are available, use them:

1. `status`: the VM is running (and on macOS both guest permissions are `true`).
2. `screenshot`: every x/y you pass to other tools is a pixel in this image (top-left origin).
3. Act with `click` (`clicks: 2` double-clicks, `button: "right"`), `move`, `drag`, `scroll` (negative `dy` scrolls down), `type` (literal text) or `key` (`return`, `tab`, `escape`, `cmd+space`, `cmd+c`, `cmd+shift+4`…).
4. Look again: pass `screenshot: true` to an action, or call `screenshot`, before deciding the next step.

Opening an app: `key cmd+space`, `type "Safari"`, `key return`. Prefer keyboard shortcuts over hunting for small targets.

## A Windows machine

`sparehost ls` shows each machine's `os`. The same tools and commands work on `windows`; what differs:

- Keys: `win`, `win+r`, `win+e`, `ctrl+c`, `alt+f4`, `ctrl+alt+delete`. Opening an app: `key win`, `type "Notepad"`, `key return`.
- `type` takes what a US keyboard can type; anything else is refused before a key is pressed. After a long text, check it in a screenshot: with Windows at full load a letter can go missing. `scroll` is up and down only.
- Its screen keeps one size (`sparehost ls`), and screenshots are in its pixels. There is no login screen unless the user sets a password. It never sleeps, and Windows downloads updates but installs them only when someone presses Install in Windows Update.
- Its Sparehost settings are `clipboard`, `sound`, `microphone`, `passwordless`, `awake`, `memory` and `storage`. `microphone on` lets Windows hear the user's own microphone from its next start: ask first. After a raise, Windows adds the room to drive C itself, a moment after its desktop is up; if Sparehost Companion was never there, Sparehost adds it then (see `awake` below: don't click or type there meanwhile). `passwordless` and `awake` change Windows itself while it runs, through Sparehost Companion. A Windows made with 1.2.0 doesn't have it: the first `sparehost set NAME awake on` (or `clipboard on`) adds it (about a minute; it types in Windows' Run box and answers Windows' question with Yes, so don't click or type there meanwhile, and Windows must be at its desktop). `passwordless off` needs a new password, which the user types. `setup`, `view`, `display` and the camera are for virtual Macs.
- `clipboard on` shares the clipboard with Windows both ways: text, formatted text, pictures, files and folders. It is the user's own clipboard on the Mac, so ask before turning it on, and before pasting what they copied.
- It doesn't count toward Apple's two running virtual Macs.

```bash
sparehost create NAME --windows --iso /path/Win11_Arm64.iso   # installs it with no window, then shuts it down
sparehost start NAME                                          # then action NAME … as below
```

The disc is Microsoft's, for Arm64, from their Windows 11 Arm64 download page; the user needs their own licence. Ask before creating one: it takes about 32 GB and about half an hour after the download. With no disc at hand, ask the user to use New Virtual Machine in Sparehost, which opens Microsoft's page.

## An Ubuntu machine

`sparehost ls` shows `ubuntu`. It is Ubuntu Desktop (26.04 or 24.04 LTS) from Canonical. The same tools and commands work; what differs:

- Shortcuts are Ubuntu's: `ctrl+alt+t` opens a terminal, `cmd` is the Super key (Activities: press it, type an app's name, `return`), copy and paste are `ctrl+c` and `ctrl+v` (`ctrl+shift+c` and `ctrl+shift+v` in a terminal).
- It signs in by itself, has no password and stays awake. `sudo` asks for nothing while it is passwordless.
- Its screen keeps one size (`sparehost ls`), and screenshots are in its pixels.
- Its Sparehost settings are `clipboard`, `passwordless`, `awake`, `sound`, `microphone`, `memory` and `storage`. `clipboard`, `passwordless` and `awake` change it while it runs; the others apply at its next start. `passwordless off` needs a password typed, which only the user does.
- `clipboard on` shares copied text and pictures both ways, not files. It is the user's own clipboard on the Mac, so ask before turning it on, and before pasting what they copied.
- `type` takes only what a US keyboard can type (no é, no emoji); it is refused at once, before any key. `key super` (or `cmd`, `win`) is the Super key.
- It doesn't count toward Apple's two running virtual Macs.

```bash
sparehost create NAME --ubuntu [--version 26.04]   # downloads about 3 GB from Canonical and installs with no window (about ten minutes), then shuts it down
sparehost start NAME
```

Ask before creating one: it takes about 12 GB.

## An Android phone

`sparehost ls` shows `android`. It is Google's Android Emulator with Google Play. The same tools work; what differs:

- `click` taps, `drag` swipes, `scroll` drags the page. Keys: `home`, `back`, `recents`, `lock`, `return`, `delete`. Screenshots are in the phone's own pixels.
- `type` goes into the field with the cursor: tap it first. Letters outside a US keyboard, and texts over 1000 letters, go through the phone's clipboard.
- It has no lock screen and its screen stays on. It keeps its apps and sign-ins when it stops.
- Its settings are `clipboard`, `sound`, `microphone`, `camera`, `memory` and `storage`; all but `clipboard` apply at its next start. `microphone on` and `camera on` let the phone use the user's own microphone and camera: ask first.
- `sparehost set NAME storage 24` gives it more storage and keeps its files. It works once per phone and can't be undone after the next start, so ask first. Storage never goes down.
- `clipboard on` shares copied text and links with the phone both ways, not pictures or files. It is the user's own clipboard on the Mac, so ask before turning it on, and before pasting what they copied.
- It doesn't count toward Apple's two running virtual Macs.

```bash
sparehost start NAME                      # then wait until its status says "running" (about 20 seconds)
sparehost status NAME
sparehost adb NAME                        # {"adb": "…/platform-tools/adb", "serial": "emulator-5554", …} for other tools
sparehost adb NAME shell getprop ro.product.model   # or runs adb on that phone
sparehost create NAME --android [--version 14] [--device "Pixel 8"]
```

Use the `adb` it names, and pass its serial: another `adb` of a different version stops the first one's server. `create` downloads about 2 GB the first time, so ask first; it needs Google's terms agreed, which only the user can do, in New Virtual Machine ▸ Android. The user signs in to Google, and types passwords and codes, themselves. Some apps refuse to run in an emulator.

## Without MCP: the CLI

Every command prints JSON and exits nonzero on failure. `NAME` defaults to the first virtual Mac (`sparehost ls` lists them).

```bash
sparehost status NAME                     # stopped → sparehost start NAME
sparehost action NAME status
sparehost action NAME screenshot --output /tmp/guest.png   # then view the PNG
sparehost action NAME click X Y [--double] [--button right]
sparehost action NAME move X Y
sparehost action NAME drag X Y X2 Y2
sparehost action NAME type 'literal text'
sparehost action NAME key cmd+space
sparehost action NAME scroll --dy -300 --x X --y Y
```

Text is sent as Unicode keyboard events, not through the clipboard. No shell-execution action exists.

Screenshots work whatever is on the user's screen: the VM's window can be on another Space, minimised, hidden or behind other windows, its tab need not be in front, and a VM started with no window has them too, the login screen and macOS's setup screens included. Sparehost keeps a current picture of the VM's screen itself. Only just after a start may there be no picture yet: you get a message saying so, never a crash. Wait a few seconds and try again.

## A new virtual Mac, ready with nobody at it

```bash
sparehost setup NAME [--account NAME]     # installs macOS first if NAME is new, then sets it up with no window
```

It answers macOS's setup screens itself (English, the Mac's own region and time zone, no Apple Account, no Siri, Screen Time, FileVault or analytics, updates only downloaded), then opens Sparehost Companion inside and makes the VM passwordless and awake. It prints one line per screen and ends with "NAME is set up: …". A new VM downloads macOS from Apple first (several GB, about 15 minutes to install): ask the user before creating one. If a screen it doesn't know appears, it stops, saves that screen as `setup-stuck.png` in the VM's folder and says what it read; ask the user to finish in the window (`sparehost show NAME`). Run again, it does only what is missing.

## Settings, with no window

Every switch in Sparehost ▸ Settings has a command, so you can read and change them for the user even while Sparehost is in another Space or full screen. Each prints JSON.

```bash
sparehost settings                        # Sparehost's own, and the VM names
sparehost settings NAME                   # one VM's: clipboard, sound, microphone, mute, camera, share-camera, passwordless, unlocked, awake, screen…
sparehost set NAME clipboard on|off       # Sync clipboard
sparehost set NAME sound on|off           # this Mac's speakers; applies at the VM's next start
sparehost set NAME microphone on|off      # this Mac's microphone; applies at the VM's next start
sparehost set NAME mute on|off            # mutes the VM's microphone now, while it runs (the toolbar's mic button)
sparehost set NAME camera on|off          # sets up a camera for the VM, through OBS inside it (off: turns it off)
sparehost set NAME share-camera on|off    # shows this Mac's camera in the VM now, while it runs: ask the user first
sparehost set NAME passwordless on|off    # removes the VM's macOS password (off: a new one)
sparehost set NAME unlocked on|off        # no password after sleep; only for a VM that has a password
sparehost set NAME awake on|off           # no sleep, display stays on, no screen saver
sparehost set NAME screen sharp|standard  # only while the VM is off
sparehost set NAME memory 8               # whole GB, macOS or Windows; applies at the VM's next start, so ask the user before restarting it
sparehost set NAME storage 96             # whole GB, only up, files stay; done at the next start (up to a minute longer), so ask first
sparehost set toolbar-in-full-screen on|off
sparehost set ask-before-closing-tab on|off
sparehost set check-updates on|off
sparehost set install-updates on|off
sparehost updates [--check]               # --check: Sparehost checks now, in its own window
sparehost installers                      # kept installers
sparehost installers delete BUILD --yes   # deletes one for good: ask the user first
```

`camera on` is the same as Set Up Camera in the VM's settings: it downloads OBS once (about 210 MB), then installs it and allows its camera inside the VM, with clicks of Sparehost's own there. Ask the user first, and don't use the VM while it runs. It starts at once in a running VM, else at its next start, and takes about 2 minutes after the download. `camera-state` in `sparehost settings NAME` says which step it is on, what it waits for (the VM's password, its login, a restart), or that it is ready. Apps in the VM then see "OBS Virtual Camera", with a "Camera off" picture until `share-camera` is on. `share-camera` shows the user's real camera: only turn it on when they ask. It is off at every start.

`passwordless`, `unlocked` and `awake` change macOS's own settings inside the running VM. If the VM has a password, the command asks for it on a terminal, for the user to type. You never type a password: when the command says it needs one, ask the user to run that command in Terminal themselves or to use Sparehost ▸ Settings.

On a passwordless VM, macOS may still show an Unlock box (Privacy & Security always does). Leave the password field empty and click Unlock.

## When to stop and ask the user

- The guest is at its login screen, or the helper is not running (tools report "no logged-in session"): ask the user to sign in, for example `sparehost view NAME` then Ctrl+O. Automatic login in the guest avoids this on later boots.
- A macOS permission prompt, password, two-factor code or payment appears in the guest.
- The VM does not exist: `sparehost setup NAME` makes one with nobody at it, but it downloads macOS from Apple (several GB), so ask first.

## Safety

- Do not run `sparehost guest` on the host, and never fall back to host screenshots or host input tools.
- Apps, files and accounts inside the VM are separate from the user's Mac. Do not move secrets into it unless the user asks.
- `stop` requests shutdown, and answers macOS's "Are you sure?" box and the login screen itself; `stop --force` can lose guest work, so use it only when a normal shutdown cannot complete.
