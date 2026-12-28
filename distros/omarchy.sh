# shellcheck shell=bash
# Omarchy 4: instala los paquetes de Omarchy y corre su configuración en el chroot, como
# hace su ISO (omarchy-apply-system + omarchy-provision-user). El arranque es Limine
# (paquete omarchy-boot), con sus entradas manejadas por limine-entry-tool y snapshots de
# btrfs con snapper, por eso la raíz va en btrfs con los subvolúmenes de Omarchy.
#
# La llave del repo de Omarchy viaja con Hermit (keys/omarchy.gpg); se verifican sus
# huellas antes de confiar en ella.
# shellcheck disable=SC2034
DISTRO_ID="omarchy"
DISTRO_NAME="Omarchy"
DISTRO_DESC="Arch + Hyprland listo para usar"
DISTRO_READY=1
DISTRO_ROOT_FS=btrfs
# Las fuentes van explícitas: si no, pacman cumple ttf-font con maplemono-nf-cn, que choca
# con la maplemono-nf-cn-basic de la lista de Omarchy.
BASE_PKGS=(base linux-omarchy linux-firmware btrfs-progs sudo efibootmgr
  omarchy-keyring maplemono-nf-cn-basic noto-fonts omarchy omarchy-boot)

# El pacman.conf de la RAM (con [omarchy]) pasa al sistema nuevo: sin él, el resto de los
# paquetes de Omarchy no se encuentran y algunos se instalan viejos desde [extra].
PACSTRAP_OPTS=(-P)
LUKS_HOOK=encrypt   # las imágenes de Omarchy ya traen el hook encrypt (cryptdevice=)
OMARCHY_REPO_URL=${HERMIT_OMARCHY_URL:-https://pkgs.omarchy.org/stable/\$arch}
# Omarchy congela Arch en su propio mirror: sus paquetes están compilados contra esas
# versiones (con el mirror normal de Arch faltan, por ejemplo, libdisplay-info.so=3).
# pacstrap copia este mirrorlist al sistema nuevo, como en una instalación oficial.
OMARCHY_MIRROR_URL=${HERMIT_OMARCHY_MIRROR:-https://stable-mirror.omarchy.org/\$repo/os/\$arch}
OMARCHY_KEYS=(40DFB630FF42BCFFB047046CF0134EE680CAC571 0C370F6E842C95CE724A651F8421F6BC798B6132)

pre_install() {   # en la RAM, antes de pacstrap
  local k fprs
  fprs=$(gpg --homedir "$(mktemp -d)" --show-keys --with-colons "$HERMIT_DIR/keys/omarchy.gpg" 2>/dev/null |
    awk -F: '$1 == "fpr" {print $10}')
  for k in "${OMARCHY_KEYS[@]}"; do
    ((DRY_RUN)) || grep -qx "$k" <<<"$fprs" || die "keys/omarchy.gpg no tiene la llave $k: no confío en ella."
  done
  run pacman-key --add "$HERMIT_DIR/keys/omarchy.gpg"
  for k in "${OMARCHY_KEYS[@]}"; do run pacman-key --lsign-key "$k"; done
  write_file /etc/pacman.d/mirrorlist "Server = $OMARCHY_MIRROR_URL"
  if ((DRY_RUN)); then
    printf '  $ (en /etc/pacman.conf, antes de [core])\n      [omarchy]\n      Server = %s\n' "$OMARCHY_REPO_URL"
  else
    local tmp
    tmp=$(mktemp)
    awk -v repo="[omarchy]"$'\n'"Server = $OMARCHY_REPO_URL"$'\n' '
      /^\[core\]/ && !done { print repo; done = 1 }
      { print }' /etc/pacman.conf >"$tmp"
    install -m 644 "$tmp" /etc/pacman.conf
    rm -f "$tmp"
    pacman -Syy || die "No pude leer el repo de Omarchy."
  fi
}

# Antes de pacstrap: al instalarse el kernel, limine-mkinitcpio-hook ya arma la entrada,
# así que su configuración tiene que estar.
pre_target() {
  local root_uuid
  root_uuid=$(blkid_of UUID "$(mount_device "$MOUNTS" /)")
  write_file "$TARGET/etc/default/limine" "ESP_PATH=\"/boot\"
KERNEL_CMDLINE[default]+=\"$(root_cmdline "$root_uuid") quiet splash\"
UEFI_BOOT_ORDER=first"
}

# Después de pacstrap: el resto de los paquetes de Omarchy (la misma lista que su ISO)
post_packages() {
  local pkgs
  in_target pacman-key --populate omarchy   # el llavero nuevo de -K tiene que confiar en Omarchy
  if ((DRY_RUN)); then
    in_target pacman -S --needed --noconfirm '<omarchy-pkg-defaults x86>'
    return 0
  fi
  pkgs=$(arch-chroot "$TARGET" env OMARCHY_PATH=/usr/share/omarchy /usr/share/omarchy/bin/omarchy-pkg-defaults x86) ||
    die "No pude leer la lista de paquetes de Omarchy."
  # shellcheck disable=SC2086
  with_retries in_target pacman -S --needed --noconfirm $pkgs
}

post_install() {  # dentro de arch-chroot /mnt, con NEW_USER
  export OMARCHY_PATH=/usr/share/omarchy PATH=/usr/share/omarchy/bin:$PATH
  omarchy-apply-system --install-user "$NEW_USER" --first-install
  runuser -u "$NEW_USER" -- env OMARCHY_PATH=/usr/share/omarchy PATH="$PATH" \
    omarchy-provision-user --first-install
}

# Limine a la manera de Omarchy: encabezado de Omarchy + limine-install + limine-update
boot_install() {
  local boot_dev boot_pu
  boot_dev=$(mount_device "$MOUNTS" /boot)
  boot_pu=$(blkid_of PARTUUID "$boot_dev")
  run cp "$TARGET/usr/share/omarchy/default/limine/limine.conf" "$TARGET/boot/limine.conf"
  in_target limine-install
  in_target limine-update
  if [[ -n ${WINDOWS_ESP_PARTUUID:-} ]]; then
    if [[ ${WINDOWS_ESP_PARTUUID,,} == "${boot_pu,,}" ]]; then
      in_target limine-entry-tool --add-efi "Windows" "/EFI/Microsoft/Boot/bootmgfw.efi"
    else
      # En otra ESP: limine-entry-tool no la ve. Va a mano al final de limine.conf.
      if ((DRY_RUN)); then
        printf '  $ cat >> %s/boot/limine.conf\n' "$TARGET"
        limine_windows_entry "$boot_pu" "$WINDOWS_ESP_PARTUUID" | sed 's/^/      /'
      else
        { echo; limine_windows_entry "$boot_pu" "$WINDOWS_ESP_PARTUUID"; } >>"$TARGET/boot/limine.conf"
      fi
    fi
  fi
}

kernel_files() { echo "vmlinuz-linux-omarchy initramfs-linux-omarchy.img"; }
