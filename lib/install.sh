# shellcheck shell=bash
# Hito 5: instalar la distro en /mnt (lo corre stage2, desde la RAM).
#
# pacstrap con los paquetes del perfil → fstab → nombre, región, idioma, teclado →
# usuario con sudo → post_install del perfil → Limine en la ESP (/boot) con su entrada
# en el firmware y la de Windows si hay.
#
# Usa: DISTRO, MOUNTS, NEW_HOSTNAME, NEW_USER, PASSWORD_HASH, TIMEZONE, KEYMAP, LOCALE,
# WINDOWS_ESP_PARTUUID (de hermit.env) y STAGE2_CMDLINE_EXTRA (de stage2.conf).

# shellcheck source=lib/secureboot.sh
source "$(dirname "${BASH_SOURCE[0]}")/secureboot.sh"

in_target() { run arch-chroot "$TARGET" "$@"; }

# Descargas grandes: un mirror que se cuelga no tiene que tirar abajo la instalación. Lo
# que ya bajó queda en la caché de pacman, así que reintentar es barato.
with_retries() { # with_retries comando…
  local i
  for i in 1 2 3; do
    "$@" && return 0
    ((DRY_RUN)) && return 1
    ((i < 3)) && log_warn "Falló (intento $i de 3), reintento en 15 s: $*" && sleep 15
  done
  return 1
}

# Valor de blkid; en dry-run, un marcador legible
blkid_of() { # blkid_of campo dispositivo
  if ((DRY_RUN)); then
    local i
    if [[ $1 == PARTUUID ]] && i=$(bd_index "$2") && [[ -n ${BD_PARTUUID[i]} ]]; then
      echo "${BD_PARTUUID[i]}"   # no cambia al formatear
    else
      echo "<$1 de $2>"
    fi
    return 0
  fi
  blkid -s "$1" -o value "$2"
}

install_profile() {
  PACSTRAP_OPTS=()
  LUKS_HOOK=sd-encrypt   # el hook de mkinitcpio que abre la raíz cifrada (el perfil lo cambia)
  # shellcheck source=/dev/null
  source "$HERMIT_DIR/distros/$DISTRO.sh" || die "No encontré el perfil de $DISTRO."
  ((${DISTRO_READY:-0})) || die "Todavía no sé instalar $DISTRO_NAME."
}

# Llamar un gancho opcional del perfil (pre_target, post_packages, boot_install)
profile_hook() { declare -F "$1" >/dev/null && "$1"; return 0; }

# La parte de la línea del kernel que dice dónde está la raíz. uuid es el de la partición:
# con LUKS, el de su cabecera.
root_cmdline() { # root_cmdline uuid
  local c="root=UUID=$1"
  if luks_on; then
    case ${LUKS_HOOK:-sd-encrypt} in
      encrypt) c="cryptdevice=UUID=$1:root root=/dev/mapper/root" ;;
      *) c="rd.luks.name=$1=root root=/dev/mapper/root" ;;
    esac
  fi
  root_is_new_btrfs "$MOUNTS" && c+=" rootflags=subvol=@"
  c+=" rw${STAGE2_CMDLINE_EXTRA:+ $STAGE2_CMDLINE_EXTRA}"
  echo "$c"
}

install_packages() {
  sb_on && BASE_PKGS+=(sbctl)
  log_info "Instalando $DISTRO_NAME: ${BASE_PKGS[*]}"
  pre_install
  # machine-id propio desde el principio: limine-entry-tool lo usa para nombrar las entradas
  run systemd-machine-id-setup --root="$TARGET"
  profile_hook pre_target
  with_retries run pacstrap -K "${PACSTRAP_OPTS[@]}" "$TARGET" "${BASE_PKGS[@]}" ||
    die "No pude instalar los paquetes de $DISTRO_NAME (¿hay red?)."
  profile_hook post_packages
  if ((DRY_RUN)); then
    printf '  $ genfstab -U %s >> %s/etc/fstab\n' "$TARGET" "$TARGET"
  else
    genfstab -U "$TARGET" >>"$TARGET/etc/fstab"
    fstab_check
  fi
  ((DRY_RUN)) || log_ok "Paquetes instalados y fstab generado"
}

# Cada montaje del plan tiene que estar en el fstab por UUID: si no, el sistema nuevo
# arrancaría sin /boot o sin /home
fstab_check() {
  local entry dev mnt fs act uuid
  for entry in $MOUNTS; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    dev=$(fs_device "$dev" "$mnt")
    uuid=$(blkid -p -s UUID -o value "$dev" 2>/dev/null || true)
    [[ -n $uuid ]] || die "No pude leer el UUID de $dev."
    [[ $mnt == swap ]] && mnt=none
    grep -Eq "^UUID=$uuid[[:space:]]+$mnt[[:space:]]" "$TARGET/etc/fstab" || {
      cat "$TARGET/etc/fstab" >&2
      die "El fstab no tiene $mnt ($dev, UUID $uuid)."
    }
  done
  log_ok "fstab completo: $(grep -c '^UUID=' "$TARGET/etc/fstab") montajes por UUID"
}

# Con la raíz cifrada, la imagen de arranque tiene que saber abrirla
luks_initramfs() {
  luks_on || return 0
  local conf=$TARGET/etc/mkinitcpio.conf
  if ((DRY_RUN)); then
    printf '  $ (en %s, HOOKS: %s antes de filesystems, si no está)\n' "$conf" "$LUKS_HOOK"
    in_target mkinitcpio -P
    return 0
  elif ! grep -Eqs "^[[:space:]]*HOOKS(\+)?=.*\b$LUKS_HOOK\b" "$conf" "$conf.d"/*.conf; then
    grep -q '^HOOKS=.*\bfilesystems\b' "$conf" || die "No encuentro HOOKS con filesystems en $conf."
    sed -i -E "/^HOOKS=/ s/\bfilesystems\b/$LUKS_HOOK filesystems/" "$conf"
    in_target mkinitcpio -P
  else
    return 0   # el perfil ya lo trae (Omarchy): su arranque se regenera en boot_install
  fi
  log_ok "Imagen de arranque con $LUKS_HOOK: pide la clave del disco al iniciar"
}

install_config() {
  local t=$TARGET tz=${TIMEZONE:-UTC} loc=${LOCALE:-en_US.UTF-8}
  log_info "Configurando: $NEW_HOSTNAME · $tz · $loc · ${KEYMAP:-us}"
  write_file "$t/etc/hostname" "$NEW_HOSTNAME"
  write_file "$t/etc/hosts" "127.0.0.1 localhost
::1       localhost
127.0.1.1 $NEW_HOSTNAME"

  if ((!DRY_RUN)) && [[ ! -e $t/usr/share/zoneinfo/$tz ]]; then
    log_warn "No existe la zona horaria $tz: uso UTC"; tz=UTC
  fi
  run ln -sf "/usr/share/zoneinfo/$tz" "$t/etc/localtime"
  in_target hwclock --systohc

  # El idioma elegido y en_US (muchas cosas lo esperan)
  local l
  for l in "$loc" en_US.UTF-8; do
    run sed -i "s/^#\\(${l//./\\.} UTF-8\\)/\\1/" "$t/etc/locale.gen"
  done
  in_target locale-gen
  write_file "$t/etc/locale.conf" "LANG=$loc"
  write_file "$t/etc/vconsole.conf" "KEYMAP=${KEYMAP:-us}"

  # Usuario: grupo wheel con sudo; root queda bloqueado
  luks_initramfs
  in_target useradd -m -G wheel -s /bin/bash -p "$PASSWORD_HASH" "$NEW_USER"
  in_target passwd -l root
  write_file "$t/etc/sudoers.d/10-hermit-wheel" "%wheel ALL=(ALL:ALL) ALL" 440

  log_info "post_install de $DISTRO_NAME…"
  in_target env NEW_USER="$NEW_USER" bash -c "set -e; $(declare -f post_install); post_install"
  ((DRY_RUN)) || log_ok "Sistema configurado (usuario $NEW_USER, root bloqueado)"
}

# La línea de limine.conf para cada kernel del perfil
limine_conf() { # limine_conf root_uuid boot_partuuid
  local root_uuid=$1 boot_pu=$2 kernel initrd
  read -r kernel initrd <<<"$(kernel_files)"
  printf 'timeout: 5\n\n'
  if sb_on; then
    # UKI firmado: lo verifica el firmware (la línea del kernel va adentro)
    printf '/%s\n    protocol: efi\n    path: boot():/%s\n' "$DISTRO_NAME" "$(sb_uki_path)"
  else
    printf '/%s\n    protocol: linux\n    path: boot():/%s\n' "$DISTRO_NAME" "$kernel"
    printf '    cmdline: %s\n' "$(root_cmdline "$root_uuid")"
    printf '    module_path: boot():/%s\n' "$initrd"
  fi
  if [[ -n ${WINDOWS_ESP_PARTUUID:-} ]]; then
    echo
    limine_windows_entry "$boot_pu" "$WINDOWS_ESP_PARTUUID"
  fi
}

install_limine() {
  local t=$TARGET boot_dev root_dev root_uuid boot_pu disk part name
  boot_dev=$(mount_device "$MOUNTS" /boot)
  root_dev=$(mount_device "$MOUNTS" /)
  log_info "Instalando Limine en $boot_dev…"
  root_uuid=$(blkid_of UUID "$root_dev")
  boot_pu=$(blkid_of PARTUUID "$boot_dev")

  run mkdir -p "$t/boot/EFI/limine"
  run cp "$t/usr/share/limine/BOOTX64.EFI" "$t/boot/EFI/limine/BOOTX64.EFI"
  # Ruta de respaldo (la que el firmware prueba si no hay entradas). En una ESP compartida
  # con Windows puede estar ocupada: ahí no se toca.
  if ((DRY_RUN)) || [[ ! -e $t/boot/EFI/BOOT/BOOTX64.EFI ]]; then
    run mkdir -p "$t/boot/EFI/BOOT"
    run cp "$t/usr/share/limine/BOOTX64.EFI" "$t/boot/EFI/BOOT/BOOTX64.EFI"
  else
    log_info "La ESP ya tiene EFI/BOOT/BOOTX64.EFI: lo dejo como está"
  fi
  sb_uki_setup "$root_uuid"
  write_file "$t/boot/limine.conf" "$(limine_conf "$root_uuid" "$boot_pu")"

  # Entrada en el firmware, primera en el orden de arranque
  name=$(basename "$boot_dev")
  if ((DRY_RUN)) || [[ -r /sys/class/block/$name/partition ]]; then
    if ((DRY_RUN)); then
      disk="<disco de $boot_dev>" part="<n.º de $boot_dev>"
    else
      disk=/dev/$(lsblk -no PKNAME "$boot_dev" | head -1)
      part=$(cat "/sys/class/block/$name/partition")
    fi
    in_target efibootmgr --create --disk "$disk" --part "$part" \
      --loader '\EFI\limine\BOOTX64.EFI' --label "$DISTRO_NAME" --unicode ||
      log_warn "efibootmgr falló: queda la ruta de respaldo EFI/BOOT/BOOTX64.EFI"
  else
    log_warn "$boot_dev no es una partición: sin entrada en el firmware, queda la ruta de respaldo"
  fi
  sb_sign_boot
  ((DRY_RUN)) || log_ok "Limine instalado (entrada \"$DISTRO_NAME\"${WINDOWS_ESP_PARTUUID:+ + Windows})"
}

install_system() {
  install_profile
  progress_step 3
  install_packages
  progress_step 4
  install_config
  progress_step 5
  sb_enroll
  if declare -F boot_install >/dev/null; then
    log_info "Instalando el arranque de $DISTRO_NAME…"
    boot_install
    sb_sign_boot
    ((DRY_RUN)) || log_ok "Limine instalado (a la manera de $DISTRO_NAME)"
  else
    install_limine
  fi
}
