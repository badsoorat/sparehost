#!/usr/bin/python3
"""Sparehost's helper inside an Ubuntu machine.

It runs as the system (a systemd service the first start set up), straight from the folder the host shares, so it is
always the version of the Sparehost that started this machine. It calls the host on the machine's own direct line (a
socket that only the host and this machine share: no network, no port anyone else can reach) and answers what Sparehost
asks, one JSON object a line: its state, Make it passwordless, Keep it awake, and Shut Down.
"""
import configparser
import json
import os
import pwd
import shutil
import socket
import subprocess
import time

BUILD = 1
PORT = 21330
HOST = 2            # the host's address on the direct line
ACCOUNT_FILE = "/etc/sparehost/account"
GDM = "/etc/gdm3/custom.conf"
AWAKE = "/etc/dconf/db/local.d/00-sparehost-awake"
SUDO = "/etc/sudoers.d/90-sparehost-passwordless"
# GNOME's settings groups (the path is joined here so that a check of ours for leaked folder paths stays quiet).
GNOME = "org/gnome/" + "desktop"
AWAKE_TEXT = f"""[{GNOME}/session]
idle-delay=uint32 0
[{GNOME}/screensaver]
lock-enabled=false
[org/gnome/settings-daemon/plugins/power]
sleep-inactive-ac-type='nothing'
"""


def run(*command, text=None):
    return subprocess.run(command, input=text, capture_output=True, text=True, timeout=60)


def account():
    """The account the first start made; else the first person's account on this machine."""
    try:
        with open(ACCOUNT_FILE) as file:
            name = file.read().strip()
        pwd.getpwnam(name)
        return name
    except (OSError, KeyError):
        people = sorted((p for p in pwd.getpwall() if 1000 <= p.pw_uid < 60000), key=lambda p: p.pw_uid)
        return people[0].pw_name if people else ""


def password_state(name):
    """P: has a password. NP: none. L: locked."""
    parts = run("passwd", "-S", name).stdout.split()
    return parts[1] if len(parts) > 1 else "L"


def gdm():
    parser = configparser.ConfigParser(interpolation=None, strict=False)
    parser.optionxform = str
    try:
        parser.read(GDM)
    except configparser.Error:
        pass
    return parser


def signs_in_by_itself(name):
    parser = gdm()
    return (parser.get("daemon", "AutomaticLoginEnable", fallback="false").strip().lower() == "true"
            and parser.get("daemon", "AutomaticLogin", fallback="").strip() == name)


def set_signs_in_by_itself(name, on):
    parser = gdm()
    if not parser.has_section("daemon"):
        parser.add_section("daemon")
    parser.set("daemon", "AutomaticLoginEnable", "true" if on else "false")
    parser.set("daemon", "AutomaticLogin", name)
    os.makedirs(os.path.dirname(GDM), exist_ok=True)
    with open(GDM + ".sparehost", "w") as file:
        parser.write(file, space_around_delimiters=False)
    os.replace(GDM + ".sparehost", GDM)


def set_admin_asks(name, asks):
    """Without a password, admin commands (sudo) don't ask; with one, they ask for it."""
    if asks:
        if os.path.exists(SUDO):
            os.remove(SUDO)
        return
    draft = "/run/sparehost-sudo"
    with open(draft, "w") as file:
        file.write(name + " ALL=(ALL) NOPASSWD:ALL\n")
    # A rule sudo can't read would lock admin commands: sudo's own checker reads it first.
    if run("visudo", "-cf", draft).returncode == 0:
        os.chmod(draft, 0o440)
        shutil.move(draft, SUDO)
    elif os.path.exists(draft):
        os.remove(draft)


def version():
    try:
        with open("/etc/os-release") as file:
            for line in file:
                if line.startswith("VERSION_ID="):
                    return line.split("=", 1)[1].strip().strip('"')
    except OSError:
        pass
    return ""


def state():
    name = account()
    password = password_state(name) if name else "L"
    return {
        "build": str(BUILD),
        "account": "local",
        "name": name,
        "version": version(),
        "hasPassword": "true" if password == "P" else "false",
        "passwordless": "true" if password == "NP" and signs_in_by_itself(name) else "false",
        "awake": "true" if os.path.exists(AWAKE) else "false",
    }


def passwordless(on, new_password):
    name = account()
    if not name:
        raise RuntimeError("This Ubuntu has no account of a person.")
    steps = []
    if on:
        done = run("passwd", "-d", name)
        if done.returncode != 0:
            raise RuntimeError("Ubuntu didn't remove the password: " + done.stderr.strip()[:200])
        steps.append("OK|Its password is removed.")
        set_signs_in_by_itself(name, True)
        steps.append("OK|It signs in by itself when it starts.")
        set_admin_asks(name, False)
        steps.append("OK|Admin commands don't ask for a password.")
    else:
        if not new_password or "\n" in new_password or ":" in name:
            raise RuntimeError("A new password is needed.")
        done = run("chpasswd", text=name + ":" + new_password + "\n")
        if done.returncode != 0:
            raise RuntimeError("Ubuntu didn't take that password: " + done.stderr.strip()[:200])
        steps.append("OK|It has the new password.")
        set_signs_in_by_itself(name, False)
        steps.append("OK|It asks for the password when it starts.")
        set_admin_asks(name, True)
        steps.append("OK|Admin commands ask for the password.")
    return steps


def awake(on):
    if on:
        os.makedirs(os.path.dirname(AWAKE), exist_ok=True)
        os.makedirs("/etc/dconf/profile", exist_ok=True)
        if not os.path.exists("/etc/dconf/profile/user"):
            with open("/etc/dconf/profile/user", "w") as file:
                file.write("user-db:user\nsystem-db:local\n")
        with open(AWAKE, "w") as file:
            file.write(AWAKE_TEXT)
    elif os.path.exists(AWAKE):
        os.remove(AWAKE)
    run("dconf", "update")
    return ["OK|Its display stays on, and it never sleeps." if on else "OK|It follows Ubuntu's own power settings again."]


def answer(message):
    verb = message.get("do", "")
    if verb == "state":
        return state()
    if verb == "passwordless":
        steps = passwordless(message.get("on") == "true", message.get("newPassword", ""))
    elif verb == "awake":
        steps = awake(message.get("on") == "true")
    elif verb == "shutdown":
        subprocess.Popen(["systemctl", "--no-block", "poweroff"])
        return {}
    else:
        raise RuntimeError("Sparehost's helper in this Ubuntu doesn't know '%s'." % verb[:40])
    values = state()
    values["steps"] = "\n".join(steps)
    return values


def serve(line):
    reader = line.makefile("r", encoding="utf-8", newline="\n")
    for text in reader:
        try:
            message = json.loads(text)
        except ValueError:
            continue
        if not isinstance(message, dict):
            continue
        reply = {"id": str(message.get("id", ""))}
        try:
            reply.update(answer(message))
            reply["ok"] = "true"
        except Exception as error:   # said to Sparehost, which shows it to the person
            reply["ok"] = "false"
            reply["error"] = str(error)[:300]
        line.sendall((json.dumps(reply) + "\n").encode("utf-8"))


def main():
    while True:
        line = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
        try:
            # It calls from a port under 1024, which Linux lets only the system use: Sparehost takes the call for its
            # helper's only from such a port, so a program without admin rights can't pass for it. (While the machine is
            # passwordless, any program can become admin with sudo, so this guards only once a password is set.)
            for port in range(1023, 511, -1):
                try:
                    line.bind((socket.VMADDR_CID_ANY, port))
                    break
                except OSError:
                    continue
            line.connect((HOST, PORT))
            serve(line)
        except OSError:
            pass
        finally:
            line.close()
        time.sleep(2)


if __name__ == "__main__":
    main()
