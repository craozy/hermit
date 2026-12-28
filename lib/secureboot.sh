# shellcheck shell=bash
# Hito 8: Secure Boot con claves propias (sbctl). Lo corre stage2, desde la RAM.
#
# 1. El firmware tiene que estar en Setup Mode: ahí se pueden cargar claves nuevas.
# 2. sbctl create-keys + enroll-keys -m (la -m mantiene las de Microsoft: Windows y las ROM
#    de las placas de video siguen arrancando).
# 3. Limine no verifica la firma de un kernel común, así que con Secure Boot el kernel va
#    como UKI (kernel + imagen de arranque + línea del kernel en un .efi), que Limine carga
#    con protocol: efi y el firmware verifica. Omarchy ya arranca así.
# 4. Se firman Limine y los UKI con sbctl sign -s: quedan anotados y el gancho de pacman de
#    sbctl los vuelve a firmar en cada actualización; el de mkinitcpio firma los UKI nuevos.

sb_on() { [[ ${SB_SIGN:-0} == 1 ]]; }

same_file() { # same_file a b: mismo contenido (falso si falta alguno)
  [[ -f $1 && -f $2 ]] || return 1
  [[ $(sha256sum <"$1") == "$(sha256sum <"$2")" ]]
}

# Nombre del kernel (linux, linux-cachyos…) a partir de su archivo en /boot
sb_kernel_name() { local k; read -r k _ <<<"$(kernel_files)"; echo "${k#vmlinuz-}"; }
sb_uki_path() { echo "EFI/Linux/hermit-$(sb_kernel_name).efi"; }

# Claves propias, cargadas en el firmware
sb_enroll() {
  sb_on || return 0
  log_info "Secure Boot: creando claves propias y cargándolas en el firmware…"
  in_target sbctl create-keys
  in_target sbctl enroll-keys -m ||
    die "sbctl no pudo cargar las claves: ¿el firmware sigue en Setup Mode?"
  ((DRY_RUN)) || log_ok "Claves de Secure Boot cargadas (con las de Microsoft)"
}

# Arch y CachyOS: el kernel pasa a ser un UKI firmado
sb_uki_setup() { # sb_uki_setup root_uuid
  sb_on || return 0
  local kname preset uki
  kname=$(sb_kernel_name)
  preset=$TARGET/etc/mkinitcpio.d/$kname.preset
  uki=$(sb_uki_path)
  write_file "$TARGET/etc/kernel/cmdline" "$(root_cmdline "$1")"
  if ((DRY_RUN)); then
    printf '  $ (en %s: default_uki="/boot/%s")\n' "$preset" "$uki"
  else
    [[ -f $preset ]] || die "No encuentro $preset para armar el UKI."
    printf '\n# Hermit (Secure Boot): kernel + imagen + línea del kernel en un .efi firmado\ndefault_uki="/boot/%s"\n' "$uki" >>"$preset"
  fi
  run mkdir -p "$TARGET/boot/EFI/Linux"
  in_target mkinitcpio -p "$kname"
  in_target sbctl sign -s "/boot/$uki"
}

# Firmar los .efi del arranque (Limine y, si hay, la ruta de respaldo y los UKI)
sb_sign_boot() {
  sb_on || return 0
  local f files=()
  if ((DRY_RUN)); then
    in_target sbctl sign -s '<Limine y los UKI de /boot/EFI>'
    return 0
  fi
  # El patrón se expande adentro de $TARGET/boot, no en la carpeta actual
  for f in "$TARGET"/boot/EFI/limine/BOOTX64.EFI "$TARGET"/boot/EFI/limine/limine_x64.efi "$TARGET"/boot/EFI/Linux/*.efi; do
    [[ -f $f ]] && files+=("${f#"$TARGET"}")
  done
  # La ruta de respaldo solo si es nuestro Limine (en una ESP compartida puede ser de otro)
  # (sha256sum y no cmp: cmp viene en diffutils, que el mini Arch de la RAM no trae)
  if [[ -f $TARGET/boot/EFI/BOOT/BOOTX64.EFI ]] &&
    { same_file "$TARGET/boot/EFI/BOOT/BOOTX64.EFI" "$TARGET/usr/share/limine/BOOTX64.EFI" ||
      same_file "$TARGET/boot/EFI/BOOT/BOOTX64.EFI" "$TARGET/boot/EFI/limine/limine_x64.efi"; }; then
    files+=(/boot/EFI/BOOT/BOOTX64.EFI)
  fi
  ((${#files[@]})) || die "No encontré los .efi del arranque para firmar."
  for f in "${files[@]}"; do in_target sbctl sign -s "$f"; done
  log_ok "Secure Boot: firmados ${files[*]#/boot/}"
}
