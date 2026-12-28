# shellcheck shell=bash
# CachyOS mínimo: base de Arch + kernel y repos de CachyOS, sin escritorio.
# La idea es instalar la shell o el escritorio después, a mano.
#
# Hace lo mismo que el script oficial (cachyos-repo.sh): importa la llave de CachyOS,
# instala su llavero, sus listas de mirrors y su pacman, y agrega los repos según el
# nivel de la CPU (x86-64-v4 o v3; si no llega a v3, solo [cachyos]). La variante
# znver4 del script oficial no se usa: detectarla necesita gcc.
# shellcheck disable=SC2034
DISTRO_ID="cachyos"
DISTRO_NAME="CachyOS"
DISTRO_DESC="mínimo: kernel CachyOS, sin escritorio"
DISTRO_READY=1
BASE_PKGS=(base linux-cachyos linux-firmware networkmanager sudo limine efibootmgr
  cachyos-keyring cachyos-mirrorlist cachyos-v3-mirrorlist cachyos-v4-mirrorlist)
PACSTRAP_OPTS=(-P)   # el pacman.conf con los repos de CachyOS pasa al sistema nuevo

CACHYOS_KEY=F3B607488DB35A47
CACHYOS_REPO_URL=${HERMIT_CACHYOS_URL:-https://mirror.cachyos.org/repo/x86_64/cachyos}

# v4, v3 o "" según lo que soporte la CPU
cachyos_level() {
  local l
  for l in v4 v3; do
    /lib/ld-linux-x86-64.so.2 --help 2>/dev/null | grep -q "x86-64-$l (supported, searched)" && { echo "$l"; return 0; }
  done
  echo ""
}

# Los repos que van antes de [core], según el nivel
cachyos_repos() { # cachyos_repos nivel
  local l=$1 r
  if [[ -n $l ]]; then
    for r in "cachyos-$l" "cachyos-core-$l" "cachyos-extra-$l"; do
      printf '[%s]\nInclude = /etc/pacman.d/cachyos-%s-mirrorlist\n\n' "$r" "$l"
    done
  fi
  printf '[cachyos]\nInclude = /etc/pacman.d/cachyos-mirrorlist\n\n'
}

# El nombre de archivo más nuevo de un paquete en el repo de CachyOS
cachyos_pkg_file() { # cachyos_pkg_file listado nombre
  grep -oE "\"$2-[0-9][^\"/]*-(any|x86_64)\.pkg\.tar\.zst\"" <<<"$1" | tr -d '"' | sort -V | tail -1
}

pre_install() {   # en la RAM, antes de pacstrap
  local level listing f urls=() p
  level=$(cachyos_level)
  if [[ -n $level ]]; then log_info "CachyOS: la CPU soporta x86-64-$level"
  else log_info "CachyOS: la CPU no llega a x86-64-v3, uso solo el repo genérico"; fi
  run pacman-key --recv-keys "$CACHYOS_KEY" --keyserver hkps://keyserver.ubuntu.com
  run pacman-key --lsign-key "$CACHYOS_KEY"
  if ((DRY_RUN)); then
    listing='"cachyos-keyring-1-1-any.pkg.tar.zst" "cachyos-mirrorlist-1-1-any.pkg.tar.zst" "cachyos-v3-mirrorlist-1-1-any.pkg.tar.zst" "cachyos-v4-mirrorlist-1-1-any.pkg.tar.zst" "pacman-7-1-x86_64.pkg.tar.zst"'
  else
    listing=$(curl -fsSL "$CACHYOS_REPO_URL/") || die "No pude leer el repo de CachyOS ($CACHYOS_REPO_URL)."
  fi
  for p in cachyos-keyring cachyos-mirrorlist cachyos-v3-mirrorlist cachyos-v4-mirrorlist pacman; do
    f=$(cachyos_pkg_file "$listing" "$p")
    [[ -n $f ]] || die "No encontré $p en el repo de CachyOS."
    urls+=("$CACHYOS_REPO_URL/$f")
  done
  # Los paquetes vienen firmados con la llave de arriba: pacman verifica las .sig
  run pacman -U --noconfirm "${urls[@]}"

  # Repos de CachyOS antes de [core] y Architecture = auto (la arquitectura v3/v4)
  if ((DRY_RUN)); then
    printf '  $ (en /etc/pacman.conf, antes de [core])\n'
    cachyos_repos "$level" | sed 's/^/      /'
  else
    local tmp
    tmp=$(mktemp)
    awk -v repos="$(cachyos_repos "$level")" '
      /^\[core\]/ && !done { print repos; done = 1 }
      /^#?Architecture *=/ { print "Architecture = auto"; next }
      { print }' /etc/pacman.conf >"$tmp"
    install -m 644 "$tmp" /etc/pacman.conf
    rm -f "$tmp"
    pacman -Sy || die "No pude leer los repos de CachyOS."
  fi
}

post_install() {  # dentro de arch-chroot /mnt
  pacman-key --populate cachyos
  systemctl enable NetworkManager
}

kernel_files() { echo "vmlinuz-linux-cachyos initramfs-linux-cachyos.img"; }
