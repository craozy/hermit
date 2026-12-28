# shellcheck shell=bash
# Hito 3: el sistema en RAM.
#
# Monta un tmpfs, extrae ahí el archlinux-bootstrap oficial, copia Hermit, gum y
# hermit.env, y deja todo listo para entrar con chroot. Por sí solo no cambia nada del
# sistema actual: se puede desarmar con stage_teardown. El pivot (pivot.sh) lo usa
# montado en /run/nextroot.
#
#   /run/hermit/stage              tmpfs = raíz del mini Arch (STAGE_DIR = STAGE_ROOT)
#   ├── opt/hermit/                una copia de Hermit
#   ├── usr/local/bin/gum
#   ├── etc/hermit/hermit.env
#   └── var/cache/hermit-dl/       la descarga; se borra después de extraer
#
# Para tests y desarrollo:
#   HERMIT_STAGE_DIR             otra carpeta en vez de /run/hermit/stage
#   HERMIT_BOOTSTRAP_TARBALL     usar un tarball local en vez de descargarlo
#   HERMIT_BOOTSTRAP_SHA256      el sha256 esperado de ese tarball
#   HERMIT_MIRROR                otro mirror de Arch

STAGE_DIR=${HERMIT_STAGE_DIR:-/run/hermit/stage}
STAGE_ROOT=$STAGE_DIR
STAGE_DL=$STAGE_ROOT/var/cache/hermit-dl
# Paquetes que se suman al bootstrap: lo que stage2 necesita para particionar y formatear
STAGE_EXTRA_PKGS=(gptfdisk dosfstools e2fsprogs btrfs-progs)
STAGE_SIZE=${STAGE_SIZE:-2G}
HERMIT_MIRROR=${HERMIT_MIRROR:-https://geo.mirror.pkgbuild.com}
readonly BOOTSTRAP_FILE="archlinux-bootstrap-x86_64.tar.zst"
readonly ARCH_KEYRING="/usr/share/pacman/keyrings/archlinux.gpg"
# Lo que el mini Arch tiene que traer para poder instalar después
readonly STAGE_REQUIRED=(usr/bin/bash usr/bin/pacman usr/bin/pacman-key usr/bin/pacstrap usr/bin/arch-chroot)
# Lo que se monta (rbind) desde el host para que el chroot funcione. /run no: ahí está el stage.
readonly STAGE_BINDS=(proc sys dev)

# "2G" → 2048, "512M" → 512
size_to_mb() {
  local n=${1%[GgMm]} u=${1: -1}
  case $u in
    G|g) echo $((n * 1024)) ;;
    M|m) echo "$n" ;;
    *) echo "$1" ;;
  esac
}

stage_check() {
  [[ $(uname -m) == x86_64 ]] || die "El bootstrap de Arch es solo para x86_64 (esta máquina es $(uname -m))."
  local need=$(( $(size_to_mb "$STAGE_SIZE") + 512 ))
  ((HOST_RAM_MB >= need)) || die "Hacen falta ~${need} MB de RAM libre para el sistema en RAM (hay ${HOST_RAM_MB} MB)."
  local c
  for c in tar zstd sha256sum mount umount chroot; do
    command -v "$c" >/dev/null || die "Falta '$c'."
  done
  [[ -n ${HERMIT_BOOTSTRAP_TARBALL:-} ]] || command -v curl >/dev/null || die "Falta 'curl'."
  return 0
}

stage_is_mounted() { mountpoint -q "$STAGE_DIR" 2>/dev/null; }

# ── Descarga y verificación ─────────────────────────────────────────────

# Verifica la firma con el llavero de Arch si está (hosts Arch y derivados).
# Devuelve 0 si la firma es buena, 1 si es mala, 2 si no se pudo verificar.
verify_signature() {
  local file=$1 sig=$2 kr
  [[ -r $ARCH_KEYRING ]] && command -v gpg >/dev/null && command -v gpgv >/dev/null || return 2
  kr=$(mktemp)
  gpg --dearmor <"$ARCH_KEYRING" >"$kr" 2>/dev/null || { rm -f "$kr"; return 2; }
  if gpgv --keyring "$kr" "$sig" "$file" >/dev/null 2>&1; then rm -f "$kr"; return 0; fi
  rm -f "$kr"
  return 1
}

# Deja el tarball en $1 (verificado). Imprime nada; avisa por stderr.
stage_fetch() {
  local dest=$1 want got base="$HERMIT_MIRROR/iso/latest"
  if [[ -n ${HERMIT_BOOTSTRAP_TARBALL:-} ]]; then
    log_info "Usando el bootstrap local $HERMIT_BOOTSTRAP_TARBALL"
    run cp "$HERMIT_BOOTSTRAP_TARBALL" "$dest"
    want=${HERMIT_BOOTSTRAP_SHA256:-}
  else
    log_info "Descargando $BOOTSTRAP_FILE (~120 MB) de $HERMIT_MIRROR…"
    run curl -fL --progress-bar -o "$dest" "$base/$BOOTSTRAP_FILE"
    run curl -fsSL -o "$dest.sig" "$base/$BOOTSTRAP_FILE.sig"
    ((DRY_RUN)) && return 0
    want=$(curl -fsSL "$base/sha256sums.txt" | awk -v f="$BOOTSTRAP_FILE" '$2 == f {print $1}')
    [[ -n $want ]] || die "No encontré el sha256 de $BOOTSTRAP_FILE en el mirror."
  fi
  ((DRY_RUN)) && return 0
  if [[ -n $want ]]; then
    got=$(sha256sum "$dest" | cut -d' ' -f1)
    [[ $got == "$want" ]] || die "El sha256 del bootstrap no coincide (esperado $want, obtenido $got). No sigo."
    log_ok "sha256 del bootstrap verificado"
  else
    log_warn "No tengo un sha256 para comparar el bootstrap local: sigo sin verificarlo."
  fi
  if [[ -f $dest.sig ]]; then
    local rc=0
    verify_signature "$dest" "$dest.sig" || rc=$?
    case $rc in
      0) log_ok "Firma del bootstrap verificada con el llavero de Arch" ;;
      1) die "La firma del bootstrap NO es válida. No sigo." ;;
      *) log_warn "No pude verificar la firma (falta el llavero de Arch o gpg): queda verificado solo por sha256." ;;
    esac
  fi
}

# ── Armado ──────────────────────────────────────────────────────────────

stage_mount() {
  run mkdir -p "$STAGE_DIR"
  if stage_is_mounted; then
    die "Ya hay un stage montado en $STAGE_DIR. Desarmalo con 'sudo ./hermit --unstage'."
  fi
  run mount -t tmpfs -o "size=$STAGE_SIZE,mode=0755" hermit-stage "$STAGE_DIR"
  run mkdir -p "$STAGE_DL"
}

stage_extract() {
  local tarball=$1
  log_info "Extrayendo el bootstrap en la RAM…"
  # El tarball trae todo dentro de root.x86_64/
  run tar --zstd -xpf "$tarball" -C "$STAGE_ROOT" --strip-components=1 --numeric-owner
  run rm -f "$tarball" "$tarball.sig"
  ((DRY_RUN)) && return 0
  local f missing=()
  for f in "${STAGE_REQUIRED[@]}"; do [[ -e $STAGE_ROOT/$f ]] || missing+=("$f"); done
  ((${#missing[@]} == 0)) || die "Al bootstrap le falta: ${missing[*]}"
  log_ok "Bootstrap extraído ($(du -sh "$STAGE_ROOT" 2>/dev/null | cut -f1))"
}

stage_configure() {
  local env_file=$1
  # Mirror fijo y conocido: el del host puede ser de otra distro
  run mkdir -p "$STAGE_ROOT/etc/pacman.d"
  if ((DRY_RUN)); then
    printf '  $ echo %q > %q\n' "Server = $HERMIT_MIRROR/\$repo/os/\$arch" "$STAGE_ROOT/etc/pacman.d/mirrorlist"
  else
    printf 'Server = %s/$repo/os/$arch\n' "$HERMIT_MIRROR" >"$STAGE_ROOT/etc/pacman.d/mirrorlist"
  fi
  # DNS: el chroot comparte la red del host. -L sigue el link de systemd-resolved.
  [[ -e /etc/resolv.conf ]] && run cp -L /etc/resolv.conf "$STAGE_ROOT/etc/resolv.conf"
  # Hermit, gum y la configuración viajan a la RAM
  run mkdir -p "$STAGE_ROOT/opt/hermit" "$STAGE_ROOT/usr/local/bin" "$STAGE_ROOT/etc/hermit"
  run cp -a "$HERMIT_DIR/." "$STAGE_ROOT/opt/hermit/"
  if command -v gum >/dev/null; then
    run install -m 755 "$(command -v gum)" "$STAGE_ROOT/usr/local/bin/gum"
  fi
  run install -m 600 "$env_file" "$STAGE_ROOT/etc/hermit/hermit.env"
}

stage_bind() {
  local d
  for d in "${STAGE_BINDS[@]}"; do
    run mkdir -p "$STAGE_ROOT/$d"
    run mount --rbind "/$d" "$STAGE_ROOT/$d"
    run mount --make-rslave "$STAGE_ROOT/$d"
  done
}

# Corre un comando dentro del mini Arch, con un entorno limpio
chroot_run() {
  run chroot "$STAGE_ROOT" /usr/bin/env -i HOME=/root TERM="${TERM:-linux}" LANG=C.UTF-8 \
    PATH=/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/sbin "$@"
}

stage_keyring() {
  log_info "Preparando el llavero de pacman…"
  if ((DRY_RUN)); then
    chroot_run pacman-key --init
    chroot_run pacman-key --populate archlinux
    return 0
  fi
  chroot_run pacman-key --init >/dev/null 2>&1 || die "Falló 'pacman-key --init' dentro del stage."
  chroot_run pacman-key --populate archlinux >/dev/null 2>&1 || die "Falló 'pacman-key --populate' dentro del stage."
  # pacman-key deja un gpg-agent corriendo adentro: si queda, no se puede desmontar
  chroot_run gpgconf --homedir /etc/pacman.d/gnupg --kill all >/dev/null 2>&1 || true
  log_ok "Llavero de pacman listo"
}

stage_extra_packages() {
  log_info "Instalando en la RAM: ${STAGE_EXTRA_PKGS[*]}…"
  if ((DRY_RUN)); then
    chroot_run pacman -Sy --noconfirm --needed "${STAGE_EXTRA_PKGS[@]}"
    return 0
  fi
  chroot_run pacman -Sy --noconfirm --needed "${STAGE_EXTRA_PKGS[@]}" >/dev/null 2>&1 ||
    die "No pude instalar ${STAGE_EXTRA_PKGS[*]} en el stage (¿hay red?)."
  chroot_run pacman -Scc --noconfirm >/dev/null 2>&1 || true   # la caché ocupa RAM
  log_ok "Herramientas de disco instaladas en la RAM"
}

# Chequeo final: que el mini Arch ande de verdad desde adentro
stage_verify() {
  ((DRY_RUN)) && { chroot_run pacman --version; return 0; }
  local v
  v=$(chroot_run pacman --version 2>&1 | grep -m1 -o 'Pacman v[0-9.]*' || true)
  [[ -n $v ]] || die "El chroot no responde: pacman no corre adentro."
  log_ok "El mini Arch anda: $v desde adentro del chroot"
  [[ -s $STAGE_ROOT/etc/hermit/hermit.env ]] || die "No llegó hermit.env al stage."
  log_ok "Hermit, gum y hermit.env copiados a la RAM"
}

stage_build() {
  local env_file=$1
  stage_check
  stage_mount
  # Si algo falla de acá en adelante (error o die), se desarma todo al salir
  trap '_stage_on_exit' EXIT
  progress_step 1
  stage_fetch "$STAGE_DL/$BOOTSTRAP_FILE"
  progress_step 2
  stage_extract "$STAGE_DL/$BOOTSTRAP_FILE"
  stage_configure "$env_file"
  stage_bind
  progress_step 3
  stage_keyring
  progress_step 4
  stage_extra_packages
  stage_verify
  trap - EXIT
  ((DRY_RUN)) || log_ok "Sistema en RAM listo en $STAGE_ROOT ($(df -h --output=used "$STAGE_DIR" | tail -1 | tr -d ' ') de $STAGE_SIZE usados)"
}

# Desmonta /proc, /sys y /dev del stage. umount -R solo puede fallar con submontajes
# protegidos (ej. /sys/fs/fuse/connections): ahí se desprende el bind completo con -l.
stage_unbind() {
  local i d
  for ((i = ${#STAGE_BINDS[@]} - 1; i >= 0; i--)); do
    d=$STAGE_ROOT/${STAGE_BINDS[i]}
    if ((DRY_RUN)); then run umount -R "$d"; continue; fi
    mountpoint -q "$d" 2>/dev/null || continue
    umount -R "$d" 2>/dev/null || umount -l "$d" 2>/dev/null || true
  done
}

_stage_on_exit() {
  local rc=$?
  ((rc == 0)) && return 0
  log_err "Falló el armado: desarmando el stage…"
  stage_teardown || true
  exit "$rc"
}

stage_shell() {
  log_info "Entrando al mini Arch. 'exit' para salir."
  chroot_run /usr/bin/bash -l || true
}

stage_teardown() {
  if ((DRY_RUN)); then
    run umount -R "$STAGE_DIR"
    return 0
  fi
  stage_is_mounted || return 0
  stage_unbind
  umount "$STAGE_DIR" 2>/dev/null || umount -l "$STAGE_DIR" 2>/dev/null || true
  if stage_is_mounted; then
    log_err "No pude desmontar $STAGE_DIR. Revisá con: findmnt -R $STAGE_DIR"
    return 1
  fi
  rmdir "$STAGE_DIR" 2>/dev/null || true
  log_ok "Stage desarmado: la RAM quedó libre"
}
