#!/usr/bin/env bash
# Tests de las partes que no son interactivas. Uso: tests/run.sh
set -uo pipefail
export LC_ALL=C.UTF-8   # para contar caracteres y no bytes
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIX=$ROOT/tests/fixtures
# shellcheck source=../lib/log.sh
source "$ROOT/lib/log.sh"
# shellcheck source=../lib/detect.sh
source "$ROOT/lib/detect.sh"
# shellcheck source=../lib/plan.sh
source "$ROOT/lib/plan.sh"
# shellcheck source=../lib/envfile.sh
source "$ROOT/lib/envfile.sh"
DRY_RUN=0
# shellcheck source=../lib/stage.sh
source "$ROOT/lib/stage.sh"
# shellcheck source=../lib/install.sh
source "$ROOT/lib/install.sh"
# shellcheck source=../lib/logo.sh
source "$ROOT/lib/logo.sh"
# shellcheck source=../lib/progress.sh
source "$ROOT/lib/progress.sh"

pass=0 fail=0
eq() { # eq "nombre" "esperado" "obtenido"
  if [[ $2 == "$3" ]]; then pass=$((pass + 1))
  else fail=$((fail + 1)); printf '✗ %s\n  esperado: %q\n  obtenido: %q\n' "$1" "$2" "$3"; fi
}
ok()  { if "${@:2}" >/dev/null 2>&1; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "✗ $1"; fi; }
nok() { if "${@:2}" >/dev/null 2>&1; then fail=$((fail + 1)); echo "✗ $1"; else pass=$((pass + 1)); fi; }

# ── part_name / fs_for_mount ──
eq "part_name nvme" "/dev/nvme0n1p2" "$(part_name /dev/nvme0n1 2)"
eq "part_name sata" "/dev/sda1" "$(part_name /dev/sda 1)"
eq "part_name mmc" "/dev/mmcblk0p1" "$(part_name /dev/mmcblk0 1)"
eq "fs /boot" "vfat" "$(fs_for_mount /boot)"
eq "fs /home" "ext4" "$(fs_for_mount /home)"

# ── detección con el fixture ──
HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk load_blockdevs
eq "cantidad de dispositivos" "8" "${#BD_NAME[@]}"
eq "discos (sin zram)" "/dev/nvme0n1 /dev/sda" "$(for i in $(list_disks); do printf '%s ' "${BD_NAME[i]}"; done | sed 's/ $//')"
i=$(bd_index /dev/nvme0n1p1); eq "rol ESP" "esp" "$(part_role "$i")"
i=$(bd_index /dev/nvme0n1p2); eq "rol MSR" "msr" "$(part_role "$i")"
i=$(bd_index /dev/nvme0n1p3); eq "rol Windows" "windows" "$(part_role "$i")"
i=$(bd_index /dev/nvme0n1p4); eq "rol Linux" "linux" "$(part_role "$i")"
eq "label con comillas" 'datos "viejos"' "${BD_LABEL[$(bd_index /dev/sda1)]}"
eq "tipo NVMe" "NVMe" "$(disk_kind "$(bd_index /dev/nvme0n1)")"
eq "tipo HDD" "HDD" "$(disk_kind "$(bd_index /dev/sda)")"
ok "detecta Windows" has_windows
eq "particiones de sda" "/dev/sda1" "$(for i in $(list_parts /dev/sda); do echo "${BD_NAME[i]}"; done)"
eq "tamaño humano" "512MiB" "$(human_size 536870912)"

# ── planes ──
eq "plan disco completo" "/dev/nvme0n1p1:/boot:vfat:format /dev/nvme0n1p2:/:ext4:format" "$(plan_full_disk /dev/nvme0n1)"
eq "plan solo Linux" "/dev/nvme0n1p4:/:ext4:format /dev/nvme0n1p1:/boot:vfat:keep" "$(plan_linux_only /dev/nvme0n1p4 /dev/nvme0n1p1)"

MANUAL="/dev/nvme0n1p4:/:ext4:format /dev/nvme0n1p1:/boot:vfat:keep /dev/sda1:/home:ext4:keep"
ok  "manual válido" validate_mounts "$MANUAL"
ok  "disco completo válido" validate_mounts "$(plan_full_disk /dev/sda)"
nok "sin /" validate_mounts "/dev/nvme0n1p1:/boot:vfat:keep"
nok "sin /boot" validate_mounts "/dev/nvme0n1p4:/:ext4:format"
nok "dos /" validate_mounts "/dev/a1:/:ext4:format /dev/b1:/:ext4:format /dev/a2:/boot:vfat:keep"
nok "/boot en ext4" validate_mounts "/dev/a1:/:ext4:format /dev/a2:/boot:ext4:keep"
nok "mismo dispositivo dos veces" validate_mounts "/dev/a1:/:ext4:format /dev/a1:/boot:vfat:keep"
nok "dos /home" validate_mounts "/dev/a1:/:ext4:format /dev/a2:/boot:vfat:keep /dev/a3:/home:ext4:keep /dev/a4:/home:ext4:keep"
ok  "dos swap está bien" validate_mounts "/dev/a1:/:ext4:format /dev/a2:/boot:vfat:keep /dev/a3:swap:swap:format /dev/a4:swap:swap:format"
nok "acción rara" validate_mounts "/dev/a1:/:ext4:borrar /dev/a2:/boot:vfat:keep"
eq "mensaje sin /" "falta asignar /" "$(validate_mounts "/dev/a2:/boot:vfat:keep")"

eq "aviso /home conservado" "1" "$(warn_mounts "$MANUAL" | grep -c UID)"
eq "a formatear (manual)" "/dev/nvme0n1p4" "$(formatted_devices "$MANUAL")"
eq "a formatear (completo)" "/dev/sda" "$(formatted_devices "$(plan_full_disk /dev/sda)" /dev/sda)"

expected="wipefs -a /dev/nvme0n1p4
mkfs.ext4 -F /dev/nvme0n1p4
mount -t ext4 /dev/nvme0n1p4 /mnt
mount --mkdir -t vfat /dev/nvme0n1p1 /mnt/boot
mount --mkdir -t ext4 /dev/sda1 /mnt/home"
eq "comandos manual" "$expected" "$(plan_commands "$MANUAL")"

expected="sgdisk --zap-all /dev/sda
sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -n2:0:0 -t2:8304 -c2:root /dev/sda
udevadm settle
wipefs -a /dev/sda1
mkfs.fat -F 32 -n EFI /dev/sda1
wipefs -a /dev/sda2
mkfs.ext4 -F /dev/sda2
mount -t ext4 /dev/sda2 /mnt
mount --mkdir -t vfat /dev/sda1 /mnt/boot"
eq "comandos disco completo" "$expected" "$(plan_commands "$(plan_full_disk /dev/sda)" /dev/sda)"

eq "swap al final" "swapon /dev/a3" "$(plan_commands "/dev/a3:swap:swap:format /dev/a1:/:ext4:format /dev/a2:/boot:vfat:keep" | tail -1)"

# ── Hito 2: Secure Boot ──
sb() { HERMIT_EFIVARS_DIR=$FIX/$1 detect_secure_boot; echo "$SB_STATE $SB_SETUP"; }
eq "SB activado" "on 0" "$(sb efivars-sb-on)"
eq "SB en Setup Mode" "off 1" "$(sb efivars-setup)"
eq "SB apagado" "off 0" "$(sb efivars-sb-off)"
eq "SB sin variables" "unknown 0" "$(sb no-existe)"

# ── Hito 2: cargador de Windows ──
eq "Windows por efibootmgr (mayúsculas)" "11111111-aaaa-4aaa-8aaa-000000000001" \
  "$(HERMIT_EFIBOOTMGR_FILE=$FIX/efibootmgr-dualboot.txt windows_boot_partuuids)"
eq "sin entradas de Windows" "" "$(HERMIT_EFIBOOTMGR_FILE=$FIX/efibootmgr-none.txt windows_boot_partuuids)"
HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk load_blockdevs
eq "PARTUUID cargado" "11111111-aaaa-4aaa-8aaa-000000000001" "${BD_PARTUUID[$(bd_index /dev/nvme0n1p1)]}"
eq "PTTYPE cargado" "gpt" "${BD_PTTYPE[$(bd_index /dev/nvme0n1p1)]}"
eq "ESP con Windows" "yes" "$(HERMIT_LSBLK_FILE=x HERMIT_EFIBOOTMGR_FILE=$FIX/efibootmgr-dualboot.txt esp_windows_state "$(bd_index /dev/nvme0n1p1)")"
eq "ESP sin datos" "unknown" "$(HERMIT_LSBLK_FILE=x HERMIT_EFIBOOTMGR_FILE=$FIX/efibootmgr-none.txt esp_windows_state "$(bd_index /dev/nvme0n1p1)")"

HERMIT_LSBLK_FILE=$FIX/bitlocker.lsblk load_blockdevs
eq "rol BitLocker" "bitlocker" "$(part_role "$(bd_index /dev/nvme0n1p3)")"
eq "rol LUKS" "luks" "$(part_role "$(bd_index /dev/nvme0n1p6)")"
eq "rol recuperación" "winre" "$(part_role "$(bd_index /dev/nvme0n1p4)")"
ok "hay BitLocker" has_bitlocker
ok "hay LUKS" has_luks
ok "BitLocker cuenta como Windows" has_windows
eq "de dos ESP, solo una tiene Windows" "/dev/nvme0n1p1" \
  "$(for i in $(HERMIT_LSBLK_FILE=x HERMIT_EFIBOOTMGR_FILE=$FIX/efibootmgr-bitlocker.txt windows_esps); do echo "${BD_NAME[i]}"; done)"
HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk load_blockdevs
nok "sin BitLocker" has_bitlocker

# ── Hito 2: entrada de Limine ──
expected='/Windows
    protocol: efi
    path: boot():/EFI/Microsoft/Boot/bootmgfw.efi'
eq "Limine: misma ESP" "$expected" "$(limine_windows_entry AAAA-1 aaaa-1)"
eq "Limine: otra ESP" "    path: guid(bbbb-2):/EFI/Microsoft/Boot/bootmgfw.efi" "$(limine_windows_entry aaaa-1 BBBB-2 | tail -1)"
eq "Limine: /boot nueva" "    path: guid(bbbb-2):/EFI/Microsoft/Boot/bootmgfw.efi" "$(limine_windows_entry "" bbbb-2 | tail -1)"
eq "Limine: sin Windows" "" "$(limine_windows_entry aaaa-1 "")"
eq "mount_device /home" "/dev/sda1" "$(mount_device "$MANUAL" /home)"
eq "mount_device swap (no hay)" "" "$(mount_device "$MANUAL" swap)"

# ── Hito 3: tamaños ──
eq "2G en MB" "2048" "$(size_to_mb 2G)"
eq "512M en MB" "512" "$(size_to_mb 512M)"
eq "3g en MB" "3072" "$(size_to_mb 3g)"

# ── Hito 4: dispositivos del plan ──
eq "plan_devices" "/dev/nvme0n1p4 /dev/nvme0n1p1 /dev/sda1" "$(plan_devices "$MANUAL" | tr '\n' ' ' | sed 's/ $//')"

# ── hermit.env ida y vuelta ──
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
HERMIT_VERSION=0.1.0 DISTRO=cachyos DISK_MODE=manual WIPE_DISK="" MOUNTS=$MANUAL WINDOWS_DETECTED=1
NEW_HOSTNAME=hermit NEW_USER=ana TIMEZONE=America/Argentina/Buenos_Aires KEYMAP=la-latin1 LOCALE=es_AR.UTF-8
PASSWORD_HASH='$6$sal$abc/def.ghi'
SECURE_BOOT=on SB_SIGN=1 WINDOWS_ESP_PARTUUID=11111111-aaaa-4aaa-8aaa-000000000001 BITLOCKER_ACK=0
write_env "$tmp/hermit.env"
eq "permisos 600" "600" "$(stat -c %a "$tmp/hermit.env")"
unset DISTRO MOUNTS PASSWORD_HASH
read_env "$tmp/hermit.env"
eq "env: distro" "cachyos" "$DISTRO"
eq "env: mounts" "$MANUAL" "$MOUNTS"
eq "env: Secure Boot" "on 1" "$SECURE_BOOT $SB_SIGN"
eq "env: hash con \$" '$6$sal$abc/def.ghi' "$PASSWORD_HASH"
printf 'DISTRO=$(touch %q)\n' "$tmp/pwned" >"$tmp/bad.env"
nok "rechaza \$(...)" bash -c "source '$ROOT/lib/log.sh'; source '$ROOT/lib/envfile.sh'; read_env '$tmp/bad.env'"
eq "no ejecutó nada" "no" "$([[ -e $tmp/pwned ]] && echo si || echo no)"
echo 'RM=1' >"$tmp/bad2.env"
nok "rechaza variables desconocidas" bash -c "source '$ROOT/lib/log.sh'; source '$ROOT/lib/envfile.sh'; read_env '$tmp/bad2.env'"

# ── de punta a punta: --config + --dry-run ──
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/hermit" --config "$tmp/hermit.env" --dry-run --out "$tmp/out.env" 2>&1)
code=$?
eq "e2e: sale bien" "0" "$code"
eq "e2e: muestra el mkfs" "1" "$(grep -c 'mkfs.ext4 -F /dev/nvme0n1p4' <<<"$out")"
ok "e2e: escribió el env" test -s "$tmp/out.env"

echo 'MOUNTS=/dev/a1:/boot:vfat:keep' >"$tmp/broken.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/hermit" --config "$tmp/broken.env" --dry-run --out "$tmp/out2.env" 2>&1)
code=$?
eq "e2e: plan inválido falla" "1" "$code"
nok "e2e: plan inválido no escribe" test -e "$tmp/out2.env"

# ── Hito 2: --detect ──
det() { HERMIT_LSBLK_FILE=$FIX/$1 HERMIT_EFIBOOTMGR_FILE=$FIX/$2 HERMIT_EFIVARS_DIR=$FIX/$3 "$ROOT/hermit" --detect 2>&1; }
out=$(det bitlocker.lsblk efibootmgr-bitlocker.txt efivars-sb-on)
eq "detect: sale bien" "0" "$?"
eq "detect: Secure Boot" "1" "$(grep -c 'Secure Boot: activado' <<<"$out")"
eq "detect: BitLocker" "1" "$(grep -c 'nvme0n1p3.*BitLocker' <<<"$out")"
eq "detect: LUKS" "1" "$(grep -c 'nvme0n1p6.*LUKS' <<<"$out")"
eq "detect: ESP de Windows" "1" "$(grep -c 'nvme0n1p1.*cargador de Windows' <<<"$out")"
eq "detect: ESP chica" "1" "$(grep -c 'nvme0n1p1.*chica' <<<"$out")"
out=$(det dualboot.lsblk efibootmgr-dualboot.txt efivars-setup)
eq "detect: Setup Mode" "1" "$(grep -c 'Setup Mode' <<<"$out")"

# dry-run muestra la entrada de Limine para Windows
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/hermit" --config "$tmp/hermit.env" --dry-run --out "$tmp/out3.env" 2>&1)
eq "dry-run: entrada de Limine" "1" "$(grep -c 'path: boot():/EFI/Microsoft/Boot/bootmgfw.efi' <<<"$out")"

# ── Hito 4: --pivot y stage2 en dry-run ──
if [[ $(cat /proc/1/comm 2>/dev/null) == systemd ]]; then
  sed -e 's/^DISTRO=.*/DISTRO=arch/' -e 's/^SECURE_BOOT=.*/SECURE_BOOT=off/' "$tmp/hermit.env" >"$tmp/pv.env"
  out=$(HERMIT_VIRT=none "$ROOT/hermit" --pivot --yes --config "$tmp/pv.env" 2>&1; echo "rc=$?")
  eq "pivot: sin root no corre" "1" "$(grep -c 'rc=1' <<<"$out")"
  # El plan firma con sbctl: el firmware (simulado) tiene que estar en Setup Mode
  out=$(HERMIT_EFIVARS_DIR=$FIX/efivars-setup HERMIT_VIRT=none "$ROOT/hermit" -n --pivot --config "$tmp/pv.env" 2>&1)
  eq "pivot dry-run: avisa que es hardware real" "1" "$(grep -c 'Hardware real' <<<"$out")"
  eq "pivot dry-run: tmpfs en /run/nextroot" "1" "$(grep -c 'mount -t tmpfs .* /run/nextroot' <<<"$out")"
  eq "pivot dry-run: herramientas de disco" "1" "$(grep -c 'pacman -Sy --noconfirm --needed gptfdisk dosfstools e2fsprogs' <<<"$out")"
  eq "pivot dry-run: servicio stage2" "1" "$(grep -c 'ExecStart=/opt/hermit/stage2' <<<"$out")"
  eq "pivot dry-run: gpt-auto apagado" "1" "$(grep -c 'systemd-gpt-auto-generator' <<<"$out")"
  eq "pivot dry-run: soft-reboot al final" "  \$ systemctl soft-reboot" "$(tail -1 <<<"$out")"
  eq "pivot dry-run: la tty1 queda para el avance" "1" "$(grep -c 'ln -sf /dev/null .*/getty@tty1.service' <<<"$out")"
  out=$(HERMIT_VIRT=kvm "$ROOT/hermit" -n --pivot --config "$tmp/pv.env" 2>&1)
  eq "pivot dry-run: reconoce la VM" "1" "$(grep -c 'Máquina virtual detectada (kvm)' <<<"$out")"
fi

out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/hermit.env" 2>&1)
eq "stage2: suelta la raíz vieja antes de formatear" "1" "$(grep -c '\$ umount -l /$' <<<"$out")"
eq "stage2: el umount va antes que el mkfs" "umount" "$(grep -m1 -oE 'umount|mkfs|wipefs' <<<"$out")"
eq "stage2: formatea la raíz nueva" "1" "$(grep -c 'mkfs.ext4 -F /dev/nvme0n1p4' <<<"$out")"
eq "stage2: monta /home del HDD" "1" "$(grep -c 'mount --mkdir -t ext4 /dev/sda1 /mnt/home' <<<"$out")"
printf 'DISTRO=arch\nMOUNTS=/dev/a1:/boot:vfat:keep\n' >"$tmp/s2bad.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/s2bad.env" 2>&1; echo "rc=$?")
eq "stage2: plan inválido no toca nada" "0" "$(grep -c 'mkfs\|umount\|wipefs' <<<"$out")"
eq "stage2: plan inválido falla" "1" "$(grep -c 'rc=1' <<<"$out")"

# ── Hito 5: instalación (stage2 en dry-run) ──
cat >"$tmp/h5.env" <<'H5'
DISTRO=arch
MOUNTS=/dev/nvme0n1p4:/:ext4:format\ /dev/nvme0n1p1:/boot:vfat:keep\ /dev/sda1:/home:ext4:keep
NEW_HOSTNAME=lab
NEW_USER=ana
PASSWORD_HASH='$6$abc$xyz'
TIMEZONE=America/Argentina/Buenos_Aires
KEYMAP=la-latin1
LOCALE=es_AR.UTF-8
WINDOWS_ESP_PARTUUID=11111111-aaaa-4aaa-8aaa-000000000001
H5
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/h5.env" 2>&1)
eq "h5: pacstrap con el perfil" "1" "$(grep -c 'pacstrap -K /mnt base linux linux-firmware networkmanager sudo limine efibootmgr' <<<"$out")"
eq "h5: pacstrap después de montar" "mount" "$(grep -m1 -oE 'pacstrap|mount -t' <<<"$out" | cut -d' ' -f1)"
eq "h5: fstab" "1" "$(grep -c 'genfstab -U /mnt >> /mnt/etc/fstab' <<<"$out")"
eq "h5: hostname" "1" "$(grep -A1 'cat > /mnt/etc/hostname' <<<"$out" | grep -c '^      lab$')"
eq "h5: zona horaria" "1" "$(grep -c 'zoneinfo/America/Argentina/Buenos_Aires /mnt/etc/localtime' <<<"$out")"
eq "h5: locale.gen" "1" "$(grep 'locale.gen' <<<"$out" | grep -c 'es_AR')"
eq "h5: teclado" "1" "$(grep -c 'KEYMAP=la-latin1' <<<"$out")"
eq "h5: usuario en wheel con el hash" "1" "$(grep -cF 'useradd -m -G wheel -s /bin/bash -p \$6\$abc\$xyz ana' <<<"$out")"
eq "h5: root bloqueado" "1" "$(grep -c 'passwd -l root' <<<"$out")"
eq "h5: sudo para wheel" "1" "$(grep -c '%wheel ALL=(ALL:ALL) ALL' <<<"$out")"
eq "h5: post_install del perfil" "1" "$(grep -c 'systemctl enable NetworkManager' <<<"$out")"
eq "h5: limine en la ESP" "1" "$(grep -c 'cp /mnt/usr/share/limine/BOOTX64.EFI /mnt/boot/EFI/limine/BOOTX64.EFI' <<<"$out")"
eq "h5: kernel" "1" "$(grep -c 'path: boot():/vmlinuz-linux' <<<"$out")"
eq "h5: initramfs" "1" "$(grep -c 'module_path: boot():/initramfs-linux.img' <<<"$out")"
eq "h5: Windows en la misma ESP" "1" "$(grep -c 'path: boot():/EFI/Microsoft/Boot/bootmgfw.efi' <<<"$out")"
eq "h5: entrada en el firmware" "1" "$(grep -c 'efibootmgr --create' <<<"$out")"

# limine_conf con un /boot distinto de la ESP de Windows, y con línea extra
(
  source "$ROOT/distros/arch.sh"
  WINDOWS_ESP_PARTUUID=33333333-aaaa STAGE2_CMDLINE_EXTRA="console=ttyS0" SB_SIGN=0
  conf=$(limine_conf u-1 55555555-bbbb)
  eq "limine_conf: cmdline" "    cmdline: root=UUID=u-1 rw console=ttyS0" "$(grep cmdline <<<"$conf")"
  eq "limine_conf: Windows en otra ESP" "    path: guid(33333333-aaaa):/EFI/Microsoft/Boot/bootmgfw.efi" "$(grep bootmgfw <<<"$conf")"
  WINDOWS_ESP_PARTUUID=""
  eq "limine_conf: sin Windows" "0" "$(limine_conf u-1 x | grep -c Windows)"
  echo "$pass $fail" >"$tmp/sub"
)
read -r pass fail <"$tmp/sub"

# Guardas de --pivot: lo que todavía no se puede instalar frena antes de tocar nada
if [[ $(cat /proc/1/comm 2>/dev/null) == systemd && -d /sys/firmware/efi ]]; then
  for c in "DISTRO=fedora|No conozco la distro" "SECURE_BOOT=on|Secure Boot activo" "NEW_USER=|faltan usuario"; do
    kv=${c%%|*} msg=${c#*|} key=${kv%%=*}
    grep -v "^$key=" "$tmp/h5.env" >"$tmp/g.env"
    echo "$kv" >>"$tmp/g.env"
    sb=off; [[ $key == SECURE_BOOT ]] && sb=on
    out=$(HERMIT_EFIVARS_DIR=$FIX/efivars-sb-$sb HERMIT_VIRT=kvm "$ROOT/hermit" -n --pivot --config "$tmp/g.env" 2>&1; echo "rc=$?")
    eq "pivot frena: $kv" "1" "$(grep -c "$msg" <<<"$out")"
    eq "pivot frena sin montar: $kv" "0" "$(grep -c 'mount -t tmpfs' <<<"$out")"
  done
fi

# ── Hito 6: btrfs en la raíz (Omarchy) ──
BT="/dev/a3:/:btrfs:format /dev/a1:/boot:vfat:format"
eq "btrfs: subvolúmenes con @home" "@:/ @home:/home @log:/var/log @pkg:/var/cache/pacman/pkg" "$(btrfs_subvols "$BT" | xargs)"
eq "btrfs: sin @home si /home va aparte" "@:/ @log:/var/log @pkg:/var/cache/pacman/pkg" "$(btrfs_subvols "$BT /dev/b1:/home:ext4:keep" | xargs)"
out=$(plan_commands "$BT")
eq "btrfs: mkfs" "1" "$(grep -cx 'mkfs.btrfs -f /dev/a3' <<<"$out")"
eq "btrfs: crea los subvolúmenes" "1" "$(grep -cx 'btrfs subvolume create /mnt/@ /mnt/@home /mnt/@log /mnt/@pkg' <<<"$out")"
eq "btrfs: / es @" "1" "$(grep -cx 'mount -t btrfs -o subvol=@,compress=zstd:1,noatime /dev/a3 /mnt' <<<"$out")"
eq "btrfs: @home en /home" "1" "$(grep -cx 'mount --mkdir -t btrfs -o subvol=@home,compress=zstd:1,noatime /dev/a3 /mnt/home' <<<"$out")"
eq "btrfs: /boot después de la raíz" "mount --mkdir -t vfat /dev/a1 /mnt/boot" "$(tail -1 <<<"$out")"
ok "btrfs: raíz nueva" root_is_new_btrfs "$BT"
nok "ext4: no es btrfs" root_is_new_btrfs "/dev/a3:/:ext4:format"
eq "ROOT_FS cambia el plan completo" "/dev/sda1:/boot:vfat:format /dev/sda2:/:btrfs:format" "$(ROOT_FS=btrfs plan_full_disk /dev/sda)"
(
  MOUNTS=$BT STAGE2_CMDLINE_EXTRA=""
  eq "cmdline btrfs" "root=UUID=u rootflags=subvol=@ rw" "$(root_cmdline u)"
  MOUNTS="/dev/a3:/:ext4:format"
  eq "cmdline ext4" "root=UUID=u rw" "$(root_cmdline u)"
  echo "$pass $fail" >"$tmp/sub"
)
read -r pass fail <"$tmp/sub"

# ── Hito 6: perfiles en dry-run ──
sed 's/^DISTRO=.*/DISTRO=cachyos/' "$tmp/h5.env" >"$tmp/c.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/c.env" 2>&1)
eq "cachyos: llave" "1" "$(grep -c 'pacman-key --lsign-key F3B607488DB35A47' <<<"$out")"
eq "cachyos: llavero, mirrors y su pacman" "1" "$(grep 'pacman -U --noconfirm' <<<"$out" | grep -c 'cachyos-keyring.*cachyos-v4-mirrorlist.*pacman-')"
eq "cachyos: repo genérico" "1" "$(grep -cx '      \[cachyos\]' <<<"$out")"
eq "cachyos: copia pacman.conf" "1" "$(grep -c 'pacstrap -K -P /mnt base linux-cachyos' <<<"$out")"
eq "cachyos: kernel en limine.conf" "1" "$(grep -c 'path: boot():/vmlinuz-linux-cachyos' <<<"$out")"
eq "cachyos: llavero en el sistema nuevo" "1" "$(grep -c 'pacman-key --populate cachyos' <<<"$out")"
(
  source "$ROOT/distros/cachyos.sh"
  eq "cachyos: repos v3" "[cachyos-v3] [cachyos-core-v3] [cachyos-extra-v3] [cachyos]" "$(cachyos_repos v3 | grep '^\[' | xargs)"
  eq "cachyos: sin v3, solo el genérico" "[cachyos]" "$(cachyos_repos "" | grep '^\[' | xargs)"
  eq "cachyos: el paquete más nuevo" "pacman-7.1.0-6-x86_64.pkg.tar.zst" \
    "$(cachyos_pkg_file '"pacman-7.0.0-1-x86_64.pkg.tar.zst" "pacman-7.1.0-6-x86_64.pkg.tar.zst" "pacman-contrib-1-1-x86_64.pkg.tar.zst"' pacman)"
  echo "$pass $fail" >"$tmp/sub"
)
read -r pass fail <"$tmp/sub"

sed -e 's/^DISTRO=.*/DISTRO=omarchy/' -e 's|/dev/nvme0n1p4:/:ext4:format|/dev/nvme0n1p4:/:btrfs:format|' "$tmp/h5.env" >"$tmp/o.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/o.env" 2>&1)
eq "omarchy: llave verificada" "2" "$(grep -c 'pacman-key --lsign-key' <<<"$out")"
eq "omarchy: repo" "1" "$(grep -c 'Server = https://pkgs.omarchy.org/stable/\$arch' <<<"$out")"
eq "omarchy: limine antes de pacstrap" "cat" "$(grep -m1 -oE 'cat > /mnt/etc/default/limine|pacstrap' <<<"$out" | cut -c1-3)"
eq "omarchy: cmdline btrfs" "1" "$(grep -c 'KERNEL_CMDLINE\[default\]+="root=UUID=.* rootflags=subvol=@ rw quiet splash"' <<<"$out")"
eq "omarchy: omarchy-boot (Limine)" "1" "$(grep -c 'pacstrap -K -P /mnt .* maplemono-nf-cn-basic noto-fonts omarchy omarchy-boot$' <<<"$out")"
eq "omarchy: llavero en el sistema nuevo" "1" "$(grep -c 'arch-chroot /mnt pacman-key --populate omarchy' <<<"$out")"
eq "omarchy: lista de su ISO" "1" "$(grep -c 'omarchy-pkg-defaults' <<<"$out")"
eq "omarchy: mirror congelado de Omarchy" "1" "$(grep -c 'Server = https://stable-mirror.omarchy.org/\$repo/os/\$arch' <<<"$out")"
eq "omarchy: apply-system" "1" "$(grep -c 'omarchy-apply-system --install-user "$NEW_USER" --first-install' <<<"$out")"
eq "omarchy: provision-user" "1" "$(grep -c 'omarchy-provision-user --first-install' <<<"$out")"
eq "omarchy: limine-install y limine-update" "2" "$(grep -cE 'arch-chroot /mnt limine-(install|update)$' <<<"$out")"
eq "omarchy: Windows por limine-entry-tool" "1" "$(grep -c 'limine-entry-tool --add-efi Windows' <<<"$out")"
eq "omarchy: sin limine.conf de Hermit" "0" "$(grep -c 'cat > /mnt/boot/limine.conf' <<<"$out")"
eq "omarchy: llave buena" "0" "$(HERMIT_DIR=$ROOT DRY_RUN=0 bash -c 'source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/distros/omarchy.sh"
  f=$(gpg --homedir "$(mktemp -d)" --show-keys --with-colons "$HERMIT_DIR/keys/omarchy.gpg" 2>/dev/null | awk -F: "\$1==\"fpr\"{print \$10}")
  for k in "${OMARCHY_KEYS[@]}"; do grep -qx "$k" <<<"$f" || echo falta; done' | grep -c falta)"

# Con set -e, como corre hermit: la última entrada de MOUNTS no es / (bug del hito 6)
for d in arch cachyos; do
  eq "pivot_supported con set -e: $d" "listo" "$(HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
    source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/pivot.sh"
    DISTRO=$1 MOUNTS="/dev/vda3:/:ext4:format /dev/vda2:/boot:vfat:format"
    HOST_UEFI=1 SECURE_BOOT=off NEW_USER=a PASSWORD_HASH=x NEW_HOSTNAME=h
    pivot_supported; echo listo' _ "$d" 2>&1)"
done

if [[ $(cat /proc/1/comm 2>/dev/null) == systemd && -d /sys/firmware/efi ]]; then
  out=$(HERMIT_VIRT=kvm "$ROOT/hermit" -n --pivot --config "$tmp/o.env" 2>&1; echo "rc=$?")
  eq "pivot: omarchy con btrfs arranca" "0" "$(grep -c 'rc=1' <<<"$out")"
  sed 's|:/:btrfs:|:/:ext4:|' "$tmp/o.env" >"$tmp/o2.env"
  out=$(HERMIT_VIRT=kvm "$ROOT/hermit" -n --pivot --config "$tmp/o2.env" 2>&1; echo "rc=$?")
  eq "pivot: omarchy en ext4 frena" "1" "$(grep -c 'necesita la raíz formateada en btrfs' <<<"$out")"
fi

# ── Hito 7: LUKS ──
sed -e '/^MOUNTS=/c MOUNTS=/dev/nvme0n1p4:/:ext4:format\\ /dev/nvme0n1p1:/boot:vfat:keep' "$tmp/h5.env" >"$tmp/l.env"
printf 'LUKS=1\nLUKS_PASSPHRASE=%q\n' 'clave con espacios $y' >>"$tmp/l.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/l.env" 2>&1)
eq "luks: luksFormat antes del mkfs" "cryptsetup mkfs.ext4" "$(grep -oE 'cryptsetup luksFormat|mkfs\.ext4' <<<"$out" | sed 's/ luksFormat//' | xargs)"
eq "luks: mkfs sobre el mapper" "1" "$(grep -c 'mkfs.ext4 -F /dev/mapper/hermit-root' <<<"$out")"
eq "luks: montaje del mapper" "1" "$(grep -c 'mount -t ext4 /dev/mapper/hermit-root /mnt' <<<"$out")"
eq "luks: la clave no se muestra" "0" "$(grep -c 'clave con espacios' <<<"$out")"
eq "luks: sd-encrypt en Arch" "1" "$(grep -c 'HOOKS: sd-encrypt' <<<"$out")"
eq "luks: cmdline rd.luks.name" "1" "$(grep -c 'cmdline: rd.luks.name=<UUID de /dev/nvme0n1p4>=root root=/dev/mapper/root rw' <<<"$out")"
sed -e 's/^DISTRO=.*/DISTRO=omarchy/' -e 's|:/:ext4:format|:/:btrfs:format|' "$tmp/l.env" >"$tmp/lo.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/lo.env" 2>&1)
eq "luks: subvolúmenes sobre el mapper" "1" "$(grep -c 'mount -t btrfs -o subvol=@.,compress=zstd:1.,noatime /dev/mapper/hermit-root /mnt$' <<<"$out")"
eq "luks: cryptdevice en Omarchy" "1" "$(grep -c 'KERNEL_CMDLINE\[default\]+="cryptdevice=UUID=<UUID de /dev/nvme0n1p4>:root root=/dev/mapper/root rootflags=subvol=@ rw' <<<"$out")"
eq "luks: guardas" "listo|sin clave|raíz sin formatear|home sin cifrar" "$(HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/pivot.sh"
  t() { ( pivot_supported 2>&1 >/dev/null && echo listo ) | grep -oE "listo|no tiene la clave|tiene que formatearse|/home quedaría" | sed -e "s/no tiene la clave/sin clave/;s/tiene que formatearse/raíz sin formatear/;s|/home quedaría|home sin cifrar|" || true; }
  DISTRO=arch HOST_UEFI=1 SECURE_BOOT=off NEW_USER=a PASSWORD_HASH=x NEW_HOSTNAME=h LUKS=1 LUKS_PASSPHRASE=k
  MOUNTS="/dev/a:/:ext4:format /dev/b:/boot:vfat:keep"; t
  LUKS_PASSPHRASE=""; t; LUKS_PASSPHRASE=k
  MOUNTS="/dev/a:/:ext4:keep /dev/b:/boot:vfat:keep"; t
  MOUNTS="/dev/a:/:ext4:format /dev/b:/boot:vfat:keep /dev/c:/home:ext4:keep"; t' 2>&1 | paste -sd'|')"
eq "luks: hermit.env guarda la clave" "clave con espacios \$y" "$(HERMIT_DIR=$ROOT bash -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/envfile.sh"; read_env "$1"; echo "$LUKS_PASSPHRASE"' _ "$tmp/l.env")"

# ── Hito 8: Secure Boot ──
printf 'SB_SIGN=1\n' | cat "$tmp/h5.env" - >"$tmp/sb.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/sb.env" 2>&1)
eq "sb: sbctl en pacstrap" "1" "$(grep -c 'pacstrap -K /mnt .* sbctl$' <<<"$out")"
eq "sb: claves antes del arranque" "create-keys|enroll-keys -m|default_uki|sign -s /boot/EFI/Linux/hermit-linux.efi|cat > /mnt/boot/limine.conf|sign -s <Limine" \
  "$(grep -oE 'sbctl create-keys|sbctl enroll-keys -m|default_uki|sbctl sign -s /boot/EFI/Linux/hermit-linux.efi|cat > /mnt/boot/limine.conf|sbctl sign -s .<Limine' <<<"$out" | sed 's/^sbctl //;s/sign -s .<Limine/sign -s <Limine/' | paste -sd'|')"
eq "sb: entrada efi al UKI" "1" "$(grep -A2 '^      /Arch Linux' <<<"$out" | grep -c 'path: boot():/EFI/Linux/hermit-linux.efi')"
eq "sb: línea del kernel en el UKI" "1" "$(grep -A1 'cat > /mnt/etc/kernel/cmdline' <<<"$out" | grep -c 'root=UUID=')"
sed -e 's/^DISTRO=.*/DISTRO=omarchy/' -e 's|:/:ext4:format|:/:btrfs:format|' "$tmp/sb.env" >"$tmp/sbo.env"
out=$(HERMIT_LSBLK_FILE=$FIX/dualboot.lsblk "$ROOT/stage2" --dry-run --config "$tmp/sbo.env" 2>&1)
eq "sb: Omarchy firma después de su arranque" "limine-update|sign -s" "$(grep -oE 'limine-update$|sbctl sign -s' <<<"$out" | sed 's/sbctl //' | paste -sd'|')"
eq "sb: Omarchy no arma UKI aparte" "0" "$(grep -c default_uki <<<"$out")"
eq "sb: guardas de --pivot" "listo|setup mode|apagalo|listo" "$(HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/pivot.sh"
  t() { ( pivot_supported 2>&1 >/dev/null && echo listo ) | grep -oE "listo|Setup Mode|Apagalo" | tr "SA" "sa" | sed "s/setup Mode/setup mode/" || true; }
  DISTRO=arch MOUNTS="/dev/a:/:ext4:format /dev/b:/boot:vfat:keep" HOST_UEFI=1 NEW_USER=a PASSWORD_HASH=x NEW_HOSTNAME=h
  SB_SIGN=1 SB_SETUP=1 SB_STATE=off; t
  SB_SIGN=1 SB_SETUP=0 SB_STATE=on; t
  SB_SIGN=0 SB_SETUP=0 SB_STATE=on; t
  SB_SIGN=0 SB_SETUP=0 SB_STATE=off; t' 2>&1 | paste -sd'|')"
out=$(HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/plan.sh"; source "$HERMIT_DIR/lib/install.sh"
  TARGET=$(mktemp -d); DRY_RUN=0 SB_SIGN=1
  mkdir -p "$TARGET/boot/EFI/limine" "$TARGET/boot/EFI/Linux"; touch "$TARGET/boot/EFI/limine/limine_x64.efi" "$TARGET/boot/EFI/Linux/omarchy_linux.efi"
  in_target() { echo "firma $*"; }
  cd /; sb_sign_boot' 2>&1)
eq "sb: encuentra los UKI desde cualquier carpeta" "1" "$(grep -c 'firma sbctl sign -s /boot/EFI/Linux/omarchy_linux.efi' <<<"$out")"

# ── Hito 8: --pivot en hardware real ──
pw=$tmp/power; mkdir -p "$pw/BAT0" "$pw/AC"
echo Battery >"$pw/BAT0/type"; echo Mains >"$pw/AC/type"
metal() { HERMIT_SYSFS_POWER=$pw HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/pivot.sh"; DRY_RUN=${DRY:-0}
  pivot_metal_checks && echo SIGUE' 2>&1 || true; }
echo 0 >"$pw/AC/online"
eq "metal: a batería frena" "1" "$(HOST_RAM_MB=8000 metal | grep -c 'enchufala')"
eq "metal: dry-run solo avisa" "1" "$(DRY=1 HOST_RAM_MB=8000 metal | grep -c 'SIGUE')"
echo 1 >"$pw/AC/online"
eq "metal: enchufada sigue" "1" "$(HOST_RAM_MB=8000 metal | grep -c 'SIGUE')"
echo 0 >"$pw/AC/online"; echo Device >"$pw/BAT0/scope"
eq "metal: la batería de un mouse no frena" "1" "$(HOST_RAM_MB=8000 metal | grep -c 'SIGUE')"
rm "$pw/BAT0/scope"; echo 1 >"$pw/AC/online"
eq "metal: poca RAM frena" "1" "$(HOST_RAM_MB=1500 metal | grep -c 'hacen falta 3072')"
eq "metal: por SSH avisa" "1" "$(SSH_CONNECTION='1 2 3 4' HOST_RAM_MB=8000 metal | grep -c 'Estás por SSH')"

# ── Hito 8: Wi-Fi en la RAM ──
wf=$tmp/wifi; mkdir -p "$wf/bin" "$wf/net/wlan0/wireless" "$wf/net/enp3s0" "$wf/iwd"
cat >"$wf/bin/ip" <<'EOF'
#!/bin/sh
echo "default via 192.168.1.1 dev ${FAKE_DEV:-wlan0} proto dhcp metric 600"
EOF
cat >"$wf/bin/nmcli" <<'EOF'
#!/bin/sh
case "$*" in
  *"GENERAL.CONNECTION device show"*) echo "${FAKE_CON:-Casa}" ;;
  *802-11-wireless.ssid*) echo "${FAKE_SSID:-Casa 5G}" ;;
  *key-mgmt*) echo "${FAKE_MGMT-wpa-psk}" ;;
  *-s*psk*) echo "${FAKE_PSK-clave secreta}" ;;
esac
EOF
chmod +x "$wf/bin/ip" "$wf/bin/nmcli"
wifi() { PATH=$wf/bin:$PATH HERMIT_SYSFS_NET=$wf/net HERMIT_IWD_DIR=$wf/iwd HERMIT_DIR=$ROOT bash -Eeuo pipefail -c '
  source "$HERMIT_DIR/lib/log.sh"; source "$HERMIT_DIR/lib/plan.sh"; source "$HERMIT_DIR/lib/wifi.sh"; source "$HERMIT_DIR/lib/pivot.sh"
  '"$1" 2>&1; }
eq "wifi: interfaz" "wlan0" "$(wifi 'wifi_iface')"
eq "wifi: por cable no hay" "" "$(FAKE_DEV=enp3s0 wifi 'wifi_iface')"
eq "wifi: red y clave de NetworkManager" "Casa 5G|clave secreta" "$(wifi 'wifi_credentials wlan0' | paste -sd'|')"
eq "wifi: red abierta" "Bar|" "$(FAKE_SSID=Bar FAKE_MGMT=none FAKE_PSK= wifi 'wifi_credentials wlan0' | paste -sd'|')"
eq "wifi: empresarial frena" "1" "$(FAKE_MGMT=wpa-eap wifi 'wifi_credentials wlan0 || echo FALLA' | grep -c 'wpa-eap.*FALLA\|FALLA' )"
eq "wifi: clave en el llavero del usuario frena" "1" "$(FAKE_PSK= wifi 'wifi_credentials wlan0 || true' | grep -c 'llavero')"
printf '[Security]\nPassphrase=de iwd\n' >"$wf/iwd/Oficina.psk"
eq "wifi: sin NetworkManager, de iwd" "Oficina|de iwd" "$(FAKE_CON=-- wifi 'iwctl() { echo "  Connected network     Oficina   "; }; wifi_credentials wlan0' | paste -sd'|')"
eq "wifi: nombre de archivo de iwd" "Casa 5G|=636166c3a9" "$(wifi 'iwd_file_name "Casa 5G"; iwd_file_name "café"' | paste -sd'|')"
out=$(wifi 'DRY_RUN=0; r=$(mktemp -d); wifi_stage_setup "$r" "Casa 5G" "clave secreta"; stat -c "%a %n" "$r/var/lib/iwd/Casa 5G.psk" | sed "s|$r||"; cat "$r/var/lib/iwd/Casa 5G.psk"; grep -c EnableNetworkConfiguration=false "$r/etc/iwd/main.conf"; readlink "$r/etc/systemd/system/multi-user.target.wants/iwd.service"')
eq "wifi: archivo de iwd en la RAM" "600 /var/lib/iwd/Casa 5G.psk|[Security]|Passphrase=clave secreta|1|/usr/lib/systemd/system/iwd.service" "$(paste -sd'|' <<<"$out")"
out=$(wifi 'pivot_network; echo "${STAGE_EXTRA_PKGS[*]}"')
eq "wifi: suma iwd a la RAM" "1" "$(tail -1 <<<"$out" | grep -cE '(^| )iwd$')"
eq "wifi: no muestra la clave" "0" "$(grep -c 'clave secreta' <<<"$out")"
eq "wifi: sin clave pide cable" "1" "$(FAKE_PSK= wifi 'pivot_network' | grep -c 'Conectá un cable')"

# ── logo ──
logo=$(NO_COLOR=1 logo_lines)
eq "logo: 7 líneas" "7" "$(wc -l <<<"$logo")"
eq "logo: 22 caracteres por línea" "22" "$(while IFS= read -r l; do echo "${#l}"; done <<<"$logo" | sort -u)"
eq "logo: sin color con NO_COLOR" "0" "$(grep -c $'\e' <<<"$logo")"
eq "logo: 16 colores en la consola de texto" "1" "$(NO_COLOR="" TERM=linux logo_lines | grep -c $'\e\\[1;36m.*\e\\[1;35m.*▀█▄')"
mixed=0
for ((y = 0; y < ${#LOGO_GRID[@]}; y += 2)); do
  for ((x = 0; x < 22; x++)); do
    [[ ${LOGO_GRID[y]:x:1}${LOGO_GRID[y + 1]:x:1} == @(SB|BS) ]] && mixed=1
  done
done
eq "logo: ningún carácter mezcla dos colores" "0" "$mixed"

# ── pantalla de avance ──
pg=$tmp/progress; mkdir -p "$pg"
PROGRESS_STEPS=("Liberar los discos" "Particionar y formatear" "Instalar paquetes" "Configurar el sistema" "Instalar el arranque (Limine)")
PROGRESS_TITLE="instalando Arch Linux" PROGRESS_NAME="Arch Linux" PROGRESS_STATE=$pg/state PROGRESS_LOG=$pg/log PROGRESS_SUMMARY=("Usuario    ana@lab")
printf '1 1000\n2 1003\n3 1009\n' >"$PROGRESS_STATE"
printf 'viejo\n#  1%%\r##  50%%\r### 100%%\n\e[36m✓ con color\e[0m\nBajando…\n%0300d\n' 7 >"$PROGRESS_LOG"
frame() { NO_COLOR=1 progress_frame "$@" | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g'; }
out=$(frame run 80 25 1261)
eq "avance: paso terminado con su tiempo" "1" "$(grep -cE '^ √ Particionar y formatear +0:06$' <<<"$out")"
eq "avance: paso actual con el tiempo corriendo" "1" "$(grep -cE '^ ► Instalar paquetes +4:12$' <<<"$out")"
eq "avance: paso pendiente sin tiempo" "1" "$(grep -cE '^ · Configurar el sistema *$' <<<"$out")"
eq "avance: barra" "1" "$(grep -cE '^ █{16}░{24}  2 de 5$' <<<"$out")"
eq "avance: del \\r queda lo último" "1" "$(grep -c '^ ### 100%$' <<<"$out")"
eq "avance: símbolos que la consola sí tiene" "1" "$(grep -c '^ √ con color$' <<<"$out")"
eq "avance: sin puntos suspensivos de un carácter" "0" "$(grep -c '…' <<<"$out")"
eq "avance: nada pasa del ancho" "1" "$(($(while IFS= read -r l; do echo "${#l}"; done <<<"$out" | sort -n | tail -1) < 80))"
eq "avance: entra en la pantalla" "1" "$(($(wc -l <<<"$out") <= 25))"
eq "avance: con logo en 80x25" "1" "$(grep -c '▀██████████▀' <<<"$out")"
out=$(frame run 40 15 1261)
eq "avance chica: sin logo" "0" "$(grep -c '▀██████████▀' <<<"$out")"
eq "avance chica: muestra el paso" "1" "$(grep -c '► Instalar paquetes' <<<"$out")"
eq "avance chica: entra a lo ancho" "1" "$(($(while IFS= read -r l; do echo "${#l}"; done <<<"$out" | sort -n | tail -1) < 40))"
eq "avance chica: entra a lo alto" "1" "$(($(wc -l <<<"$out") <= 15))"
echo "6 1270" >>"$PROGRESS_STATE"
eq "avance: todo terminado" "1" "$(frame run 80 25 1300 | grep -cE '^ █{40}  5 de 5$')"
sed -i '$d' "$PROGRESS_STATE"
printf '✗ No pude bajar los paquetes\n✗ Falló el armado: desarmando el stage…\n✗ HERMIT-STAGE2: FALLÓ (código 1).\n' >>"$PROGRESS_LOG"
out=$(frame fail 80 25 1261)
eq "falla: marca el paso" "1" "$(grep -cE '^ x Instalar paquetes' <<<"$out")"
eq "falla: dice por qué" "1" "$(grep -c '^ No pude bajar los paquetes$' <<<"$out")"
eq "falla: y lo que pasó justo antes" "1" "$(grep -A3 'No pude bajar' <<<"$out" | grep -c '^ 0000')"
eq "falla: no muestra la limpieza de después" "0" "$(grep -c 'armado\|HERMIT' <<<"$out")"
eq "falla: deja lugar para el menú" "1" "$(($(wc -l <<<"$out") <= 19))"
out=$(frame ok 80 25 1581)
eq "listo: tiempo total" "1" "$(grep -c 'listo en 9:41' <<<"$out")"
eq "listo: resumen" "1" "$(grep -c '^ √ Usuario    ana@lab$' <<<"$out")"
: >"$PROGRESS_STATE"
eq "falla antes del primer paso: igual dice por qué" "1" "$(frame fail 80 25 1261 | grep -c '^ No pude bajar los paquetes$')"
PROGRESS_LOG=$pg/no-existe
eq "sin registro no se rompe" "1" "$(frame fail 80 25 1261 | grep -c 'Se frenó sin explicar')"
eq "tiempo de más de una hora" "1:02:05" "$(progress_time 3725)"
nok "sin terminal no hay pantalla de avance" progress_available "$pg/no-es-tty"
nok "HERMIT_PLAIN la apaga" env HERMIT_PLAIN=1 bash -c 'source "$1"; progress_available /dev/tty' _ "$ROOT/lib/progress.sh"
# Sin gum, el menú es numerado; con la entrada cerrada devuelve error (no se queda en bucle)
eq "menú sin gum" "shell" "$(PROGRESS_GUM=no progress_menu /dev/stdin "¿Qué hacemos?" $'Reiniciar\treboot' $'Consola\tshell' 2>/dev/null <<<$'9\n2')"
nok "menú sin gum ni teclado" env bash -c 'source "$1/lib/logo.sh"; source "$1/lib/progress.sh"; PROGRESS_GUM=no progress_menu /dev/null "¿?" "$(printf "a\tb")" </dev/null' _ "$ROOT"

echo
echo "$pass ok, $fail fallaron"
stage_ok=0
"$ROOT/tests/stage.sh" || stage_ok=1
((fail == 0 && stage_ok == 0))
