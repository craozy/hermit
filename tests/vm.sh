#!/usr/bin/env bash
# Prueba de punta a punta de los hitos 4 y 5 en una VM (QEMU + KVM + UEFI). Nunca toca
# tus discos.
#
#  1. baja (una vez, a ~/.cache/hermit) la imagen oficial de Arch para VMs y el bootstrap,
#     y verifica sus sha256
#  2. arranca una VM UEFI sobre una copia descartable (overlay) de la imagen
#  3. por SSH (usuario arch/arch de la imagen) copia Hermit y corre `hermit --pivot` con un
#     plan que FORMATEA LA RAÍZ Y LA ESP DE LA PROPIA VM, las que está usando
#  4. desde la RAM, stage2 instala Arch con Limine y apaga la VM (su salida va al puerto serie)
#  5. desde afuera: la raíz tiene que haber pasado de btrfs a ext4
#  6. vuelve a arrancar la VM desde el disco: Limine → la distro nueva; entra por la consola serie
#     con el usuario creado y revisa nombre, raíz, sudo, red y la entrada en el firmware
#
# Uso: tests/vm.sh [--yes] [--distro arch|cachyos|omarchy] [--luks]
#   --yes     no pregunta antes de descargar
#   --luks    cifra la raíz nueva; en el segundo arranque escribe la clave por la consola
#   --secureboot  firmware con Secure Boot en Setup Mode: Hermit carga claves propias y
#             firma; el segundo arranque tiene que pasar con Secure Boot exigiendo firmas
#   --distro  qué instalar (arch por defecto). Omarchy usa raíz btrfs y una ESP de 2 GB en un
#             segundo disco, porque guarda ahí los kernels y los snapshots.
# Necesita: qemu-system-x86_64 y qemu-img (sudo pacman -S qemu-base), /dev/kvm, ssh, mkfs.fat
set -Eeuo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
CACHE=${XDG_CACHE_HOME:-$HOME/.cache}/hermit
IMAGES=https://geo.mirror.pkgbuild.com/images/latest
ISO=https://geo.mirror.pkgbuild.com/iso/latest
IMG=Arch-Linux-x86_64-basic.qcow2
BOOT=archlinux-bootstrap-x86_64.tar.zst
TIMEOUT=${VM_TIMEOUT:-2400}
OVMF=${OVMF_DIR:-/usr/share/edk2/x64}
YES=0 DISTRO=arch LUKS=0 SB=0
while (($#)); do
  case $1 in
    --yes) YES=1 ;;
    --distro) DISTRO=${2:?}; shift ;;
    --luks) LUKS=1 ;;
    --secureboot) SB=1 ;;
    *) echo "Opción desconocida: $1" >&2; exit 1 ;;
  esac
  shift
done
case $DISTRO in
  arch) ROOT_FS=ext4 DISTRO_NAME="Arch Linux" ;;
  cachyos) ROOT_FS=ext4 DISTRO_NAME="CachyOS" ;;
  omarchy) ROOT_FS=btrfs DISTRO_NAME="Omarchy"; TIMEOUT=${VM_TIMEOUT:-5400} ;;
  *) echo "Distro desconocida: $DISTRO" >&2; exit 1 ;;
esac

say() { printf '\e[36m%s\e[0m\n' "$*" >&2; }
ok() { printf '\e[36m✓\e[0m %s\n' "$*" >&2; }
die() { printf '\e[31m✗ %s\e[0m\n' "$*" >&2; exit 1; }

for c in qemu-system-x86_64 qemu-img ssh scp blkid sfdisk openssl python3; do
  command -v $c >/dev/null || die "Falta $c (QEMU: sudo pacman -S qemu-base)."
done
[[ -r $OVMF/OVMF_CODE.4m.fd && -r $OVMF/OVMF_VARS.4m.fd ]] || die "Falta OVMF (sudo pacman -S edk2-ovmf)."
OVMF_CODE=$OVMF/OVMF_CODE.4m.fd
if ((SB)); then
  OVMF_CODE=$OVMF/OVMF_CODE.secboot.4m.fd
  [[ -r $OVMF_CODE ]] || die "Falta $OVMF_CODE (viene con edk2-ovmf)."
fi
[[ -w /dev/kvm ]] || die "No puedo usar /dev/kvm."

# ── Descargas (con sha256) ──
fetch() { # fetch url-base archivo tamaño-aprox → imprime el sha256
  local base=$1 f=$2 size=$3 want got a
  mkdir -p "$CACHE"
  want=$(curl -fsSL "$base/sha256sums.txt" 2>/dev/null | awk -v f="$f" '$2 == f {print $1}' || true)
  [[ -n $want ]] || want=$(curl -fsSL "$base/$f.SHA256" 2>/dev/null | awk '{print $1}' || true)
  [[ -n $want ]] || die "No encontré el sha256 de $f."
  if [[ -f $CACHE/$f ]] && [[ $(sha256sum "$CACHE/$f" | cut -d' ' -f1) == "$want" ]]; then
    ok "$f ya está en $CACHE"
  else
    if ((!YES)); then
      read -rp "Descargar $f ($size) de $base a $CACHE? [s/N] " a
      [[ $a == [sS]* ]] || die "Cancelado."
    fi
    curl -fL --progress-bar -o "$CACHE/$f.part" "$base/$f"
    got=$(sha256sum "$CACHE/$f.part" | cut -d' ' -f1)
    [[ $got == "$want" ]] || die "sha256 de $f no coincide."
    mv "$CACHE/$f.part" "$CACHE/$f"
    ok "$f descargado y verificado"
  fi
  echo "$want"
}
fetch "$IMAGES" "$IMG" "~485 MB" >/dev/null
BOOT_SHA=$(fetch "$ISO" "$BOOT" "~122 MB")

# ── VM descartable ──
work=$(mktemp -d -t hermit-vm.XXXXXX)
qpid=""
cleanup() {
  [[ -n $qpid ]] && kill "$qpid" 2>/dev/null || true
  rm -f "$work/disk.qcow2" "$work/disk.raw" "$work/esp.img" "$work/vars.fd" "$work/askpass" "$work/serial.sock"
  say "Consola serie: $work/serial.log"
}
trap cleanup EXIT

# Mismo tamaño que la imagen (40G): achicar el overlay cortaría la partición raíz
qemu-img create -q -f qcow2 -b "$CACHE/$IMG" -F qcow2 "$work/disk.qcow2"
cp "$OVMF/OVMF_VARS.4m.fd" "$work/vars.fd"   # la NVRAM de la VM: ahí queda la entrada de Limine
port=$((20000 + RANDOM % 20000))
QEMU=(qemu-system-x86_64 -enable-kvm -cpu host -m 4096 -smp 2)
# Secure Boot en OVMF necesita q35 con SMM. La NVRAM arranca vacía: Setup Mode.
((SB)) && QEMU+=(-machine q35,smm=on -global driver=cfi.pflash01,property=secure,value=on)
QEMU+=(
  -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE"
  -drive if=pflash,format=raw,file="$work/vars.fd"
  -drive file="$work/disk.qcow2",if=virtio,format=qcow2
  -display none -monitor none -no-reboot)
if [[ $DISTRO == omarchy ]]; then
  truncate -s 2G "$work/esp.img"   # vacío: se particiona adentro de la VM
  QEMU+=(-drive file="$work/esp.img",if=virtio,format=raw)
fi

say "Arrancando la VM (UEFI)…"
"${QEMU[@]}" -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:$port-:22 \
  -serial file:"$work/serial.log" &
qpid=$!

# SSH con la contraseña de la imagen (arch) sin sshpass
printf '#!/bin/sh\necho arch\n' >"$work/askpass"; chmod 700 "$work/askpass"
SSHO=(-p "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR
  -o ConnectTimeout=5 -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive)
vm() { SSH_ASKPASS=$work/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x ssh "${SSHO[@]}" arch@127.0.0.1 "$@" </dev/null; }

for i in $(seq 60); do
  kill -0 "$qpid" 2>/dev/null || die "QEMU se cerró."
  vm true 2>/dev/null && break
  ((i < 60)) || die "La VM no respondió por SSH en 5 minutos."
  sleep 5
done
ok "VM arriba (SSH en el puerto $port)"

# Hermit y el bootstrap adentro
tar -C "$ROOT" -cf - --exclude=.git . | SSH_ASKPASS=$work/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x \
  ssh "${SSHO[@]}" arch@127.0.0.1 'mkdir -p hermit && tar -C hermit -xf -'
SSH_ASKPASS=$work/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x \
  scp -q -P "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -o PubkeyAuthentication=no "$CACHE/$BOOT" arch@127.0.0.1:
root_dev=$(vm "findmnt -no SOURCE / | sed 's/\[.*//'")
root_fs=$(vm "findmnt -no FSTYPE /")
root_uuid=$(vm "findmnt -no UUID /")
if [[ $DISTRO == omarchy ]]; then
  vm "printf 'label: gpt\n,,U\n' > esp.sfdisk && echo arch | sudo -S -p '' sh -c 'sfdisk -q /dev/vdb < esp.sfdisk && udevadm settle'" ||
    die "No pude particionar /dev/vdb en la VM."
  esp_dev=/dev/vdb1
else
  esp_dev=$(vm "lsblk -lnpo NAME,PARTTYPE /dev/vda | awk '\$2 ~ /c12a7328/ {print \$1}'")
fi
ok "Hermit adentro. Raíz viva de la VM: $root_dev ($root_fs) · ESP: $esp_dev"
[[ $root_dev == /dev/vda* && $esp_dev == /dev/vd* ]] || die "Discos inesperados: $root_dev / $esp_dev"

# El hermit.env de la prueba (como lo escribiría la TUI)
PASS=hermit-vm-$RANDOM
LUKS_PASS="disco $RANDOM-$RANDOM"   # distinta de la del usuario, y con un espacio
# El splash de Omarchy pide la clave en pantalla (gráfica): sin él, el hook encrypt la pide
# por la consola, que es lo que la prueba ve. Plymouth y el splash respetan esta opción.
CMDLINE_LUKS=""
((LUKS)) && [[ $DISTRO == omarchy ]] && CMDLINE_LUKS=" plymouth.enable=0"
{
  echo "DISTRO=$DISTRO"
  printf 'MOUNTS=%q\n' "$root_dev:/:$ROOT_FS:format $esp_dev:/boot:vfat:format"
  echo "NEW_HOSTNAME=hermit-vm"
  echo "NEW_USER=ana"
  printf 'PASSWORD_HASH=%q\n' "$(openssl passwd -6 "$PASS")"
  echo "TIMEZONE=America/Argentina/Buenos_Aires"
  echo "KEYMAP=us"
  echo "LOCALE=es_AR.UTF-8"
  if ((SB)); then echo "SECURE_BOOT=off"; echo "SB_SIGN=1"; else echo "SECURE_BOOT=off"; fi
  if ((LUKS)); then
    echo "LUKS=1"
    printf 'LUKS_PASSPHRASE=%q\n' "$LUKS_PASS"
  fi
} >"$work/h.env"
SSH_ASKPASS=$work/askpass SSH_ASKPASS_REQUIRE=force DISPLAY=x \
  scp -q -P "$port" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
  -o PubkeyAuthentication=no "$work/h.env" arch@127.0.0.1:h.env

# La mudanza. La sesión SSH se corta con el soft-reboot: es lo esperado.
say "Corriendo hermit --pivot en la VM…"
vm "echo arch | sudo -S -p '' env HERMIT_BOOTSTRAP_TARBALL=\$HOME/$BOOT HERMIT_BOOTSTRAP_SHA256=$BOOT_SHA \
    HERMIT_STAGE2_FINAL=poweroff HERMIT_STAGE2_SERIAL=/dev/ttyS0 NO_COLOR=1 \
    HERMIT_CMDLINE_EXTRA='console=tty0 console=ttyS0,115200$CMDLINE_LUKS' \
    ./hermit/hermit --pivot --yes --config h.env" 2>&1 | sed -u 's/^/  vm│ /' >&2 && rc=0 || rc=${PIPESTATUS[0]}
# Si Hermit falló antes de mudarse, ssh devuelve su código; con el soft-reboot la conexión
# se corta (255) o Hermit llega a salir bien (0). Con otro código, la prueba esperaría a un
# apagado que nunca llega.
((rc == 0 || rc == 255)) || die "hermit --pivot terminó con código $rc antes de mudarse a la RAM."

# Esperar a que stage2 apague la VM
for ((t = 0; t < TIMEOUT; t += 5)); do
  kill -0 "$qpid" 2>/dev/null || break
  sleep 5
done
if kill -0 "$qpid" 2>/dev/null; then
  tail -30 "$work/serial.log" >&2
  die "La VM no se apagó en ${TIMEOUT}s."
fi
wait "$qpid" 2>/dev/null || true
qpid=""

echo "── stage2 (consola serie) ──" >&2
tr -d '\r' <"$work/serial.log" | sed 's/^/  serie│ /' >&2

fails=0
check() { if grep -q -- "$2" "$work/serial.log"; then ok "$1"; else printf '\e[31m✗\e[0m %s\n' "$1" >&2; fails=$((fails + 1)); fi; }
check "stage2 arrancó desde la RAM" "stage2: corriendo desde la RAM"
check "discos liberados con el sistema vivo" "Discos libres"
check "$root_dev formateado" "$root_dev formateado (UUID nuevo"
check "discos montados en /mnt" "HERMIT-STAGE2: discos listos"
check "$DISTRO_NAME instalado" "HERMIT-STAGE2: $DISTRO_NAME instalado"
check "Limine instalado" "Limine instalado"

# Prueba final, desde afuera: qué hay ahora en la partición raíz del disco de la VM
qemu-img convert -O raw "$work/disk.qcow2" "$work/disk.raw"
n=${root_dev##*[!0-9]}
start=$(sfdisk -d "$work/disk.raw" | awk -v p="$work/disk.raw$n" '$1 == p {sub(",", "", $4); print $4}')
now=$(blkid -p -O $((start * 512)) -s TYPE -o value "$work/disk.raw" 2>/dev/null || true)
now_uuid=$(blkid -p -O $((start * 512)) -s UUID -o value "$work/disk.raw" 2>/dev/null || true)
want_type=$ROOT_FS
((LUKS)) && want_type=crypto_LUKS
if [[ $now == "$want_type" && -n $now_uuid && $now_uuid != "$root_uuid" ]]; then
  ok "Desde afuera: la raíz de la VM era $root_fs ($root_uuid) y ahora es $now ($now_uuid)"
else
  printf '\e[31m✗\e[0m Desde afuera: la raíz es %s %s (antes %s %s)\n' "${now:-?}" "${now_uuid:-?}" "$root_fs" "$root_uuid" >&2
  fails=$((fails + 1))
fi

((fails == 0)) || die "$fails chequeos fallaron (antes de arrancar el sistema nuevo)."

# ── El sistema nuevo arranca solo, desde el disco ──
say "Arrancando la VM desde el disco: Limine → $DISTRO_NAME nuevo…"
"${QEMU[@]}" -nic user,model=virtio-net-pci -serial unix:"$work/serial.sock",server=on,wait=off &
qpid=$!
for _ in $(seq 50); do [[ -S $work/serial.sock ]] && break; sleep 0.2; done
luks_arg=()
((LUKS)) && luks_arg=("$LUKS_PASS")
export VM_EXPECT_SB=$SB
python3 -I "$ROOT/tests/vm_login.py" "$work/serial.sock" "$work/serial2.log" ana "$PASS" 900 "$DISTRO" "${luks_arg[@]}" ||
  fails=$((fails + 1))
kill "$qpid" 2>/dev/null || true
wait "$qpid" 2>/dev/null || true
qpid=""

((fails == 0)) || die "$fails chequeos fallaron. Consola del arranque nuevo: $work/serial2.log"
ok "$DISTRO_NAME: instalado y arrancado de punta a punta en la VM"
