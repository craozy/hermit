#!/usr/bin/env python3
"""Entra al sistema recién instalado por la consola serie y lo revisa (tests/vm.sh).

Uso: vm_login.py socket log usuario contraseña timeout distro [clave-del-disco]
"""
import re
import socket
import os
import sys
import time

sock_path, log_path, user, password, timeout, distro = sys.argv[1:7]
luks_pass = sys.argv[7] if len(sys.argv) > 7 else None
root_fs = "btrfs" if distro == "omarchy" else "ext4"
# Omarchy suma los subvolúmenes de btrfs al fstab
fstab_want = r"^/ /boot /home /var/cache/pacman/pkg /var/log$" if distro == "omarchy" else r"^/ /boot$"
deadline = time.monotonic() + int(timeout)
log = open(log_path, "w", errors="replace")
buf = ""

s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sock_path)
s.settimeout(1.0)


def read_some():
    global buf
    try:
        data = s.recv(65536)
    except socket.timeout:
        return True
    if not data:
        return False
    text = data.decode("utf-8", "replace")
    log.write(text)
    log.flush()
    buf += text
    return True


# Secuencias de escape de la terminal (systemd marca cada comando con OSC 3008)
ESC = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b\[[0-9;?]*[A-Za-z]")


def expect(pattern, secs, what):
    global buf
    end = min(time.monotonic() + secs, deadline)
    rx = re.compile(pattern)
    while time.monotonic() < end:
        clean = ESC.sub("", buf)
        m = rx.search(clean)
        if m:
            buf = clean[m.end():]
            return m
        if not read_some():
            break
    fail(f"no apareció: {what}")


def send(line):
    s.sendall((line + "\r").encode())


def ok(msg):
    print(f"\033[36m✓\033[0m {msg}", file=sys.stderr)


def fail(msg):
    print(f"\033[31m✗ {msg}\033[0m", file=sys.stderr)
    print("── últimas líneas de la consola ──", file=sys.stderr)
    print(open(log_path, errors="replace").read()[-2500:], file=sys.stderr)
    sys.exit(1)


if luks_pass is not None:
    # sd-encrypt: "Please enter passphrase for disk root"; encrypt: "Enter passphrase for /dev/vda3"
    expect(r"[Pp]assphrase", 400, "el pedido de la clave del disco")
    time.sleep(1)
    send(luks_pass)
    ok("la imagen de arranque pidió la clave del disco y se la di")
expect(r"hermit-vm login:", 400, "el login del sistema nuevo (hostname hermit-vm)")
name = {"arch": "Arch", "cachyos": "CachyOS", "omarchy": "Omarchy"}.get(distro, distro)
ok(f"Limine arrancó el {name} nuevo: login de hermit-vm por la consola serie")
send(user)
expect(r"[Pp]assword:|Contrase", 30, "el pedido de contraseña")
send(password)
# El prompt cambia según la distro (Omarchy usa "~ ❯"): en vez de buscarlo, se le pide a
# la shell que conteste algo que solo ella puede calcular.
time.sleep(3)
send("echo HERMIT_$((6*7))_LISTO")
expect(r"HERMIT_42_LISTO", 60, f"la shell de {user} (¿contraseña aceptada?)")
ok(f"entré como {user} con la contraseña de hermit.env")

checks = [
    ("hostname", "cat /etc/hostname", r"^hermit-vm$"),
    (f"raíz {root_fs}", "findmnt -no FSTYPE /", rf"^{root_fs}$"),
    ("/boot es la ESP en vfat", "findmnt -no FSTYPE /boot", r"^vfat$"),
    ("fstab completo por UUID", "grep -E '^UUID=' /etc/fstab | awk '{print $2}' | sort | xargs",
     fstab_want),
    ("zona horaria", "readlink /etc/localtime", r"Buenos_Aires$"),
    ("idioma", "cat /etc/locale.conf", r"^LANG=es_AR\.UTF-8$"),
    ("en el grupo wheel", "id -nG", r"\bwheel\b"),
    ("sudo funciona", f"echo {password} | sudo -S -p '' whoami", r"^root$"),
    ("root bloqueado", f"echo {password} | sudo -S -p '' passwd -S root | cut -d' ' -f2", r"^L$"),
    ("NetworkManager habilitado", "systemctl is-enabled NetworkManager", r"^enabled$"),
    ("Limine en el firmware",
     f"echo {password} | sudo -S -p '' efibootmgr | grep -ciE 'limine|arch linux|cachyos|omarchy'", r"^[1-9]$"),
    ("arrancó con la raíz por UUID", "cat /proc/cmdline", r"root=UUID=\S+|rd\.luks\.name=\S+=root|cryptdevice=UUID=\S+:root"),
]
if distro == "cachyos":
    checks += [
        ("kernel de CachyOS", "uname -r", r"cachyos"),
        ("repos de CachyOS", "grep -c '^\\[cachyos' /etc/pacman.conf", r"^[1-9]"),
        ("pacman ve los repos", f"echo {password} | sudo -S -p '' pacman -Sy >/dev/null && pacman -Sl cachyos | head -1 | cut -d' ' -f1", r"^cachyos$"),
    ]
if distro == "omarchy":
    checks += [
        ("kernel de Omarchy", "uname -r", r"omarchy"),
        ("paquete omarchy", "pacman -Q omarchy | cut -d' ' -f1", r"^omarchy$"),
        ("arranque Limine de Omarchy", "pacman -Q omarchy-boot | cut -d' ' -f1", r"^omarchy-boot$"),
        ("raíz en el subvolumen @", "findmnt -no OPTIONS /", r"subvol=/@(,|$)"),
        ("snapper configurado", f"echo {password} | sudo -S -p '' snapper list-configs | grep -c root", r"^[1-9]"),
        ("entrada de limine-entry-tool", f"echo {password} | sudo -S -p '' grep -c machine-id= /boot/limine.conf", r"^[1-9]"),
    ]
if luks_pass is not None:
    checks += [
        ("raíz sobre LUKS", "lsblk -sno TYPE \"$(findmnt -no SOURCE / | sed 's/\\[.*//')\" | grep -c crypt", r"^1$"),
        ("cmdline con la raíz cifrada", "grep -oE 'rd\\.luks\\.name=\\S+|cryptdevice=\\S+' /proc/cmdline", r"=root$|:root$"),
    ]
if os.environ.get("VM_EXPECT_SB") == "1":
    checks += [
        ("Secure Boot exigiendo firmas", "od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c | tr -d ' '", r"^1$"),
        ("sbctl: claves instaladas", f"echo {password} | sudo -S -p '' sbctl status | grep -i installed", r"✓|Installed"),
        ("UKI firmado con las claves propias", f"echo {password} | sudo -S -p '' sbctl verify 2>&1 | grep -c 'hermit-.*is signed\\|omarchy_.*is signed'", r"^[1-9]"),
    ]
failed = 0
for i, (name, cmd, want) in enumerate(checks):
    send(f"echo '<<{i}'; {cmd}; echo '{i}>>'")
    m = expect(rf"(?s)<<{i}\r?\n(.*?)\r?\n{i}>>", 60, name)
    got = m.group(1).replace("\r", "").strip()
    if re.search(want, got, re.M):
        ok(f"{name}: {got.splitlines()[-1] if got else ''}")
    else:
        print(f"\033[31m✗\033[0m {name}: {got!r}", file=sys.stderr)
        failed += 1

send(f"echo {password} | sudo -S -p '' poweroff")
sys.exit(1 if failed else 0)
