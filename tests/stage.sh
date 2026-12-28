#!/usr/bin/env bash
# Tests del sistema en RAM (hito 3) sin root y sin descargar nada:
#  - arma un "bootstrap" falso con bash y las librerías del host, y pacman/pacman-key de mentira
#  - corre hermit --stage de verdad dentro de un user namespace (unshare), donde somos
#    "root" solo para nuestros propios montajes: el sistema real no se toca
# Uso: tests/stage.sh
set -uo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

if ! unshare --user --map-root-user --mount true 2>/dev/null; then
  echo "(sin user namespaces: salteo los tests de stage)"
  exit 0
fi

pass=0 fail=0
eq() { if [[ $2 == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf '✗ %s\n  esperado: %q\n  obtenido: %q\n' "$1" "$2" "$3"; fi; }
has() { if grep -q -- "$2" <<<"$3"; then pass=$((pass + 1)); else fail=$((fail + 1)); printf '✗ %s\n  no aparece: %s\n--- salida ---\n%s\n--------------\n' "$1" "$2" "$3"; fi; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ── bootstrap falso ──
make_bootstrap() { # make_bootstrap destino.tar.zst [sin-pacman]
  local r=$tmp/build/root.x86_64 bin lib
  rm -rf "$tmp/build"
  mkdir -p "$r/usr/bin" "$r/usr/lib" "$r/etc/pacman.d/gnupg" "$r/root"
  ln -s usr/bin "$r/bin"; ln -s usr/lib "$r/lib"; ln -s usr/lib "$r/lib64"
  for bin in bash env grep cat; do
    cp -L "$(command -v $bin)" "$r/usr/bin/"
    for lib in $(ldd "$(command -v $bin)" | grep -oE '/[^ ]+\.so[^ ]*'); do
      cp -Ln "$lib" "$r/usr/lib/" 2>/dev/null || true
    done
  done
  ln -s bash "$r/usr/bin/sh"
  if [[ ${2:-} != sin-pacman ]]; then
    printf '#!/usr/bin/bash\necho " .--.  Pacman v7.0.0 - libalpm v15.0.0"\n' >"$r/usr/bin/pacman"
  fi
  # Solo builtins de bash: el bootstrap falso no trae mkdir ni nada más
  printf '#!/usr/bin/bash\necho "$@" >> /etc/pacman.d/gnupg/llamadas\n' >"$r/usr/bin/pacman-key"
  printf '#!/usr/bin/bash\nexit 0\n' | tee "$r/usr/bin/pacstrap" "$r/usr/bin/arch-chroot" "$r/usr/bin/gpgconf" >/dev/null
  chmod 755 "$r"/usr/bin/*
  tar --zstd -cf "$1" -C "$tmp/build" --owner=0 --group=0 root.x86_64
}

make_bootstrap "$tmp/bootstrap.tar.zst"
make_bootstrap "$tmp/roto.tar.zst" sin-pacman
sha=$(sha256sum "$tmp/bootstrap.tar.zst" | cut -d' ' -f1)

cat >"$tmp/hermit.env" <<'EOF'
DISTRO=arch
DISK_MODE=manual
MOUNTS=/dev/vda2:/:ext4:format\ /dev/vda1:/boot:vfat:keep
NEW_USER=ana
NEW_HOSTNAME=lab
PASSWORD_HASH='$6$x$y'
EOF

# Corre un script dentro de un namespace nuevo (montajes propios, root falso)
in_ns() {
  unshare --user --map-root-user --mount env \
    HERMIT_STAGE_DIR="$tmp/stage" HERMIT_BOOTSTRAP_TARBALL="$tmp/bootstrap.tar.zst" \
    HERMIT_BOOTSTRAP_SHA256="$sha" STAGE_SIZE=256M HERMIT="$ROOT/hermit" ENVF="$tmp/hermit.env" \
    STAGE="$tmp/stage" bash -c "$1" 2>&1
}

# 1. Armar, probar y desarmar
out=$(in_ns '"$HERMIT" --stage --config "$ENVF"; echo "rc=$?"; mountpoint -q "$STAGE" && echo montado || echo desmontado')
has "stage: sale bien" "rc=0" "$out"
has "stage: sha256 verificado" "sha256 del bootstrap verificado" "$out"
has "stage: pacman anda en el chroot" "El mini Arch anda: Pacman v7.0.0" "$out"
has "stage: llavero" "Llavero de pacman listo" "$out"
has "stage: hermit.env adentro" "hermit.env copiados a la RAM" "$out"
has "stage: se desarma" "Stage desarmado" "$out"
has "stage: no queda montado" "desmontado" "$out"

# 2. --keep deja todo montado y --unstage lo desarma (en el mismo namespace)
out=$(in_ns '"$HERMIT" --stage --keep --config "$ENVF" >/dev/null 2>&1
  echo "montado=$(mountpoint -q "$STAGE" && echo si || echo no)"
  echo "permisos_env=$(stat -c %a "$STAGE/etc/hermit/hermit.env")"
  echo "hermit=$([[ -x $STAGE/opt/hermit/hermit ]] && echo si || echo no)"
  echo "gum=$([[ -x $STAGE/usr/local/bin/gum ]] && echo si || echo no)"
  echo "mirror=$(cat "$STAGE/etc/pacman.d/mirrorlist")"
  echo "dev=$(mountpoint -q "$STAGE/dev" && echo si || echo no)"
  echo "tarball_borrado=$([[ -e $STAGE/var/cache/hermit-dl/archlinux-bootstrap-x86_64.tar.zst ]] && echo no || echo si)"
  echo "keyring=$(tr "\n" " " < "$STAGE/etc/pacman.d/gnupg/llamadas")"
  "$HERMIT" --unstage >/dev/null 2>&1
  echo "despues=$(mountpoint -q "$STAGE" && echo montado || echo desmontado)"')
has "keep: queda montado" "montado=si" "$out"
has "keep: hermit.env con 600" "permisos_env=600" "$out"
has "keep: copia de hermit" "hermit=si" "$out"
has "keep: gum" "gum=si" "$out"
has "keep: mirror de Arch" 'mirror=Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' "$out"
has "keep: /dev montado adentro" "dev=si" "$out"
has "keep: borra el tarball" "tarball_borrado=si" "$out"
has "keep: pacman-key init y populate" "keyring=--init --populate archlinux" "$out"
has "unstage: desarma" "despues=desmontado" "$out"

# 3. sha256 equivocado: no sigue y desarma
out=$(in_ns 'HERMIT_BOOTSTRAP_SHA256=0000 "$HERMIT" --stage --config "$ENVF"; echo "rc=$?"; mountpoint -q "$STAGE" && echo montado || echo desmontado')
has "sha malo: falla" "rc=1" "$out"
has "sha malo: avisa" "no coincide" "$out"
has "sha malo: desarma" "desmontado" "$out"

# 4. bootstrap sin pacman: no sigue y desarma
out=$(in_ns 'HERMIT_BOOTSTRAP_TARBALL='"$tmp"'/roto.tar.zst HERMIT_BOOTSTRAP_SHA256= "$HERMIT" --stage --config "$ENVF"; echo "rc=$?"; mountpoint -q "$STAGE" && echo montado || echo desmontado')
has "roto: falla" "rc=1" "$out"
has "roto: dice qué falta" "le falta: usr/bin/pacman" "$out"
has "roto: desarma" "desmontado" "$out"

# 5. sin RAM suficiente: no monta nada
out=$(in_ns 'STAGE_SIZE=99999G "$HERMIT" --stage --config "$ENVF"; echo "rc=$?"; mountpoint -q "$STAGE" && echo montado || echo desmontado')
has "RAM: falla" "rc=1" "$out"
has "RAM: avisa" "Hacen falta" "$out"
has "RAM: no monta" "desmontado" "$out"

# 6. sin root: no hace nada
out=$("$ROOT/hermit" --stage --config "$tmp/hermit.env" 2>&1; echo "rc=$?")
has "sin root: falla" "rc=1" "$out"
has "sin root: lo dice" "necesita root" "$out"

# 7. --pivot sin soft-reboot: el árbol queda listo para que arranque systemd
mkdir -p "$tmp/mods/fake-kernel/kernel"; echo m >"$tmp/mods/fake-kernel/modules.dep"
out=$(in_ns 'HERMIT_PIVOT_DIR="$STAGE" HERMIT_PIVOT_NO_REBOOT=1 HERMIT_VIRT=kvm HERMIT_MODULES_DIR='"$tmp"'/mods/fake-kernel \
  HERMIT_STAGE2_FINAL=poweroff "$HERMIT" --pivot --yes --config "$ENVF"; echo "rc=$?"
  sd="$STAGE/etc/systemd/system"
  echo "unit=$(grep -c "ExecStart=/opt/hermit/stage2" "$sd/hermit-stage2.service")"
  echo "wants=$(readlink "$sd/multi-user.target.wants/hermit-stage2.service")"
  echo "firstboot=$(readlink "$sd/systemd-firstboot.service")"
  echo "gptauto=$(readlink "$STAGE/etc/systemd/system-generators/systemd-gpt-auto-generator")"
  echo "default=$(readlink "$sd/default.target")"
  echo "getty=$(grep -c autologin "$sd/getty@tty2.service.d/autologin.conf")"
  echo "tty1=$(readlink "$sd/getty@tty1.service")"
  echo "plain=$(grep -c "^HERMIT_PLAIN=0$" "$STAGE/etc/hermit/stage2.conf")"
  echo "final=$(tr "\n" " " < "$STAGE/etc/hermit/stage2.conf" | sed "s/ $//")"
  echo "modulos=$(ls "$STAGE/usr/lib/modules/")"
  echo "stage2=$([[ -x $STAGE/opt/hermit/stage2 ]] && echo si || echo no)"
  echo "binds=$(mountpoint -q "$STAGE/dev" && echo montados || echo sueltos)"
  echo "machineid=$([[ -s $STAGE/etc/machine-id ]] && echo si || echo no)"')
has "pivot: sale bien" "rc=0" "$out"
has "pivot: no hace soft-reboot en tests" "no hago el soft-reboot" "$out"
has "pivot: servicio stage2" "unit=1" "$out"
has "pivot: stage2 habilitado" "wants=../hermit-stage2.service" "$out"
has "pivot: sin firstboot" "firstboot=/dev/null" "$out"
has "pivot: sin gpt-auto" "gptauto=/dev/null" "$out"
has "pivot: multi-user" "default=/usr/lib/systemd/system/multi-user.target" "$out"
has "pivot: consola en tty2" "getty=1" "$out"
has "pivot: la tty1 queda para el avance" "tty1=/dev/null" "$out"
has "pivot: stage2 sabe si va con pantalla" "plain=1" "$out"
has "pivot: final configurable" "final=STAGE2_FINAL=poweroff STAGE2_SERIAL=" "$out"
has "pivot: módulos del kernel" "modulos=$(uname -r)" "$out"
has "pivot: stage2 adentro" "stage2=si" "$out"
has "pivot: suelta /dev /proc /sys" "binds=sueltos" "$out"
has "pivot: machine-id" "machineid=si" "$out"

# 8. --pivot en una notebook a batería: frena antes de armar nada
pw=$(mktemp -d); mkdir -p "$pw/BAT0" "$pw/AC"; echo Battery >"$pw/BAT0/type"; echo Mains >"$pw/AC/type"; echo 0 >"$pw/AC/online"
out=$(in_ns 'HERMIT_SYSFS_POWER='"$pw"' HERMIT_PIVOT_DIR="$STAGE" HERMIT_PIVOT_NO_REBOOT=1 HERMIT_VIRT=none "$HERMIT" --pivot --yes --config "$ENVF"; echo "rc=$?"; mountpoint -q "$STAGE" && echo montado || echo desmontado')
has "pivot metal: falla" "rc=1" "$out"
has "pivot metal: lo explica" "enchufala" "$out"
has "pivot metal: no monta" "desmontado" "$out"

echo
echo "stage: $pass ok, $fail fallaron"
((fail == 0))
