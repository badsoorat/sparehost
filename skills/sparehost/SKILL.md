---
name: sparehost
description: Operate a separate virtual Mac (macOS VM) with screenshots, clicks, typing and shortcuts, without touching the user's own desktop. Use when a task needs a real macOS GUI — testing a Mac app, using a website or desktop app, or any computer-use task the user wants sandboxed.
---

# Sparehost

`sparehost` runs a real macOS guest on Apple silicon. Sparehost takes its screenshots and sends its clicks and keys itself (a helper inside the guest steps in when needed), so everything you do happens in the VM. It never controls the user's own desktop.

## Prefer the MCP tools

If tools named `screenshot`, `click`, `type`, `key` and so on from the `sparehost` MCP server are available, use them:

1. `status`: the VM is running and both guest permissions are `true`.
2. `screenshot`: every x/y you pass to other tools is a pixel in this image (top-left origin).
3. Act with `click` (`clicks: 2` double-clicks, `button: "right"`), `move`, `drag`, `scroll` (negative `dy` scrolls down), `type` (literal text) or `key` (`return`, `tab`, `escape`, `cmd+space`, `cmd+c`, `cmd+shift+4`…).
4. Look again: pass `screenshot: true` to an action, or call `screenshot`, before deciding the next step.

Opening an app: `key cmd+space`, `type "Safari"`, `key return`. Prefer keyboard shortcuts over hunting for small targets.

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

Screenshots work whatever is in full screen. While the VM's window isn't on screen (another Space, minimised, hidden, another tab), the helper inside the guest takes the picture; if it can't (the guest is at its login screen), you get a message saying so, never a crash. Ask the user to bring the window on screen or log in.

## Settings, with no window

Every switch in Sparehost ▸ Settings has a command, so you can read and change them for the user even while Sparehost is in another Space or full screen. Each prints JSON.

```bash
sparehost settings                        # Sparehost's own, and the VM names
sparehost settings NAME                   # one VM's: clipboard, passwordless, unlocked, awake, resize-with-window, screen…
sparehost set NAME clipboard on|off       # Sync clipboard
sparehost set NAME passwordless on|off    # removes the VM's macOS password (off: a new one)
sparehost set NAME unlocked on|off        # no password after sleep; only for a VM that has a password
sparehost set NAME awake on|off           # no sleep, display stays on, no screen saver
sparehost set NAME resize-with-window on|off
sparehost set NAME screen sharp|standard  # only while the VM is off
sparehost set toolbar-in-full-screen on|off
sparehost set ask-before-closing-tab on|off
sparehost set check-updates on|off
sparehost set install-updates on|off
sparehost updates [--check]               # --check: Sparehost checks now, in its own window
sparehost installers                      # kept macOS installers
sparehost installers delete BUILD --yes   # deletes one for good: ask the user first
```

`passwordless`, `unlocked` and `awake` change macOS's own settings inside the running VM. If the VM has a password, the command asks for it on a terminal, for the user to type. You never type a password: when the command says it needs one, ask the user to run that command in Terminal themselves or to use Sparehost ▸ Settings.

On a passwordless VM, macOS may still show an Unlock box (Privacy & Security always does). Leave the password field empty and click Unlock.

## When to stop and ask the user

- The guest is at its login screen, or the helper is not running (tools report "no logged-in session"): ask the user to sign in, for example `sparehost view NAME` then Ctrl+O. Automatic login in the guest avoids this on later boots.
- A macOS permission prompt, password, two-factor code or payment appears in the guest.
- The VM does not exist: `sparehost up NAME` downloads macOS from Apple (several GB) and needs the user for first-time setup.

## Safety

- Do not run `sparehost guest` on the host, and never fall back to host screenshots or host input tools.
- Apps, files and accounts inside the VM are separate from the user's Mac. Do not move secrets into it unless the user asks.
- `stop` requests shutdown; `stop --force` can lose guest work, so use it only when a normal shutdown cannot complete.
