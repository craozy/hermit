# shellcheck shell=bash
# Las pantallas de Hermit. Cada paso deja sus resultados en variables globales
# (las de ENV_VARS en envfile.sh). Un paso devuelve 1 para volver al anterior.

# ── Perfiles de distro ──────────────────────────────────────────────────

# Una línea por perfil: id<TAB>nombre<TAB>descripción
list_distros() {
  local f
  for f in "$HERMIT_DIR"/distros/*.sh; do
    (
      # shellcheck source=/dev/null
      source "$f"
      printf '%s\t%s\t%s\n' "$DISTRO_ID" "$DISTRO_NAME" "$DISTRO_DESC"
    )
  done
}

# Sistema de archivos que el perfil pide para la raíz (ext4 si no dice)
distro_root_fs() {
  ( source "$HERMIT_DIR/distros/$1.sh" 2>/dev/null && echo "${DISTRO_ROOT_FS:-ext4}" ) || echo ext4
}

distro_name() {
  local id name desc
  while IFS=$'\t' read -r id name desc; do
    [[ $id == "$1" ]] && { echo "$name"; return; }
  done < <(list_distros)
  echo "$1"
}

# ── Textos reutilizables ────────────────────────────────────────────────

short() { echo "${1#/dev/}"; }

# Rellena a w caracteres (printf %-Ns cuenta bytes y desalinea "—" o acentos)
pad() { local s=$1 w=$2; printf '%s%*s' "$s" $((w > ${#s} ? w - ${#s} : 0)) ''; }

part_line() { # índice → "nvme0n1p4   276.4GiB  ext4   Linux · ubuntu · montada en /"
  local i=$1 role extra=""
  role=$(part_role "$i")
  [[ -n ${BD_LABEL[i]} ]] && extra+=" · ${BD_LABEL[i]//[$'\t'|]/ }"   # sin TAB: es el separador de gum
  [[ -n ${BD_MOUNT[i]} ]] && extra+=" · montada en ${BD_MOUNT[i]}"
  if [[ $role == esp ]]; then
    [[ $(esp_win "$i") == yes ]] && extra+=" · cargador de Windows"
    ((BD_SIZE[i] < ESP_MIN_BYTES)) && extra+=" · chica para /boot"
  fi
  printf '%s %9s  %s %s%s' "$(pad "$(short "${BD_NAME[i]}")" 12)" "$(human_size "${BD_SIZE[i]}")" \
    "$(pad "${BD_FSTYPE[i]:-—}" 11)" "$(role_label "$role")" "$extra"
}

disk_line() {
  local i=$1
  printf '%s  %s  %s' "$(short "${BD_NAME[i]}")" "$(disk_kind "$i")" "$(human_size "${BD_SIZE[i]}")"
}

show_disks() {
  local d p
  for d in $(list_disks); do
    gum style --bold --foreground 117 "$(disk_line "$d")"
    for p in $(list_parts "${BD_NAME[d]}"); do
      echo "  $(part_line "$p")"
    done
  done
  echo
}

# ── 1. Bienvenida y distro ──────────────────────────────────────────────

step_welcome() {
  ui_welcome "cambiá de caparazón"
  local net="sin red" uefi="BIOS"
  ((HOST_NET)) && net="red ✓"
  ((HOST_UEFI)) && uefi="UEFI"
  ui_faint "Ahora corriendo: $HOST_OS · $uefi · ${HOST_RAM_MB} MB de RAM libre · $net"
  echo
  local w
  while IFS= read -r w; do [[ -n $w ]] && ui_warn "$w"; done < <(host_warnings)
  [[ -n $(host_warnings) ]] && echo

  local opts=() id name desc
  while IFS=$'\t' read -r id name desc; do
    opts+=("$(printf '%-12s %s' "$name" "$desc")"$'\t'"$id")
  done < <(list_distros)
  DISTRO=$(ui_choose "¿Qué distro querés instalar?" "${opts[@]}")
  ROOT_FS=$(distro_root_fs "$DISTRO")
  SECURE_BOOT=$SB_STATE
  SB_SIGN=0
  if [[ $SB_STATE == on ]]; then
    step_secure_boot
  elif ((SB_SETUP)) && ui_confirm "El firmware está en Setup Mode. ¿Firmo Limine con claves propias (sbctl) para que arranque con Secure Boot?" "Firmar" "No"; then
    SB_SIGN=1
  fi
  return 0
}

step_secure_boot() {
  echo
  local sign_txt="Firmar con sbctl           Hermit crea claves propias y firma Limine"
  ((SB_SETUP)) || sign_txt+=" (antes poné el firmware en Setup Mode)"
  local c
  c=$(ui_choose "Secure Boot está activado. ¿Qué hacemos?" \
    "Lo apago yo en el firmware  antes de reiniciar en el sistema nuevo"$'\t'"off" \
    "$sign_txt"$'\t'"sign")
  if [[ $c == sign ]]; then
    SB_SIGN=1
    ui_faint "Se cargan con 'sbctl enroll-keys -m': la -m mantiene las claves de Microsoft para que Windows siga arrancando."
    ((SB_SETUP)) || ui_warn "Sin Setup Mode, sbctl no puede cargar las claves. Activalo en el firmware antes de instalar."
    ui_pause
  fi
}

# ── 2. Disco ────────────────────────────────────────────────────────────

step_disk() {
  ui_header "disco"
  show_disks
  local opts=()
  if [[ -n $(parts_with_role linux)$(parts_with_role luks) && -n $(parts_with_role esp) ]]; then
    opts+=("Solo la partición Linux   respeta el dual boot"$'\t'"linux")
  fi
  opts+=("Formateo completo         borra un disco entero"$'\t'"full")
  opts+=("Manual                    elegís qué va en cada partición"$'\t'"manual")
  opts+=("← Volver"$'\t'"back")
  DISK_MODE=$(ui_choose "¿Cómo usamos el espacio?" "${opts[@]}")
  case $DISK_MODE in
    back) return 1 ;;
    linux) disk_linux_only || step_disk ;;
    full) disk_full || step_disk ;;
    manual) disk_manual || step_disk ;;
  esac
}

pick_part() { # pick_part "pregunta" índices... → imprime el dispositivo o "back"
  local header=$1 i opts=()
  shift
  for i in "$@"; do opts+=("$(part_line "$i")"$'\t'"${BD_NAME[i]}"); done
  opts+=("← Volver"$'\t'"back")
  ui_choose "$header" "${opts[@]}"
}

check_esp_size() { # dispositivo → 0 si alcanza o si el usuario sigue igual
  local i
  i=$(bd_index "$1") || return 0
  ((BD_SIZE[i] >= ESP_MIN_BYTES)) && return 0
  ui_warn "La ESP $(short "$1") tiene $(human_size "${BD_SIZE[i]}"). Para el kernel, el initramfs y Limine conviene tener 400 MB o más."
  ui_faint "Si no entra, usá el modo manual con una partición /boot FAT32 aparte."
  ui_confirm "¿Seguir igual con esta ESP?" "Seguir" "Volver"
}

disk_linux_only() {
  local root esp
  # shellcheck disable=SC2046
  root=$(pick_part "¿Qué partición Linux se reemplaza? (se formatea)" $(parts_with_role linux) $(parts_with_role luks))
  [[ $root == back ]] && return 1
  local esps
  esps=$(parts_with_role esp)
  if [[ $(wc -w <<<"$esps") == 1 ]]; then
    esp=${BD_NAME[esps]}
  else
    # shellcheck disable=SC2086
    esp=$(pick_part "Hay varias ESP. ¿En cuál va Limine? (se conserva)" $esps)
    [[ $esp == back ]] && return 1
  fi
  check_esp_size "$esp" || return 1
  WIPE_DISK=""
  MOUNTS=$(plan_linux_only "$root" "$esp")
  offer_home
}

disk_full() {
  local d opts=() disk
  for d in $(list_disks); do opts+=("$(disk_line "$d")"$'\t'"${BD_NAME[d]}"); done
  opts+=("← Volver"$'\t'"back")
  disk=$(ui_choose "¿Qué disco se borra entero?" "${opts[@]}")
  [[ $disk == back ]] && return 1
  echo
  ui_warn "Se borra todo $(short "$disk"):"
  local p
  for p in $(list_parts "$disk"); do echo "  $(part_line "$p")"; done
  echo
  for p in $(list_parts "$disk"); do
    [[ $(part_role "$p") == bitlocker ]] && ui_warn "$(short "${BD_NAME[p]}") tiene BitLocker: sus datos se pierden aunque tengas la clave."
  done
  ui_faint "Queda: 1 GB FAT32 para /boot (Limine) y el resto ext4 para /."
  ui_confirm "¿Usar $(short "$disk")?" "Sí, ese" "Volver" || return 1
  WIPE_DISK=$disk
  MOUNTS=$(plan_full_disk "$disk")
  offer_home
}

# Ofrece usar una partición de otro disco como /home (ej: el HDD)
offer_home() {
  local i cands=() used=" $MOUNTS "
  for i in $(list_parts); do
    [[ -n $WIPE_DISK && ${BD_PK[i]} == "$WIPE_DISK" ]] && continue
    [[ $used == *" ${BD_NAME[i]}:"* ]] && continue
    case $(part_role "$i") in linux|otra) cands+=("$i") ;; esac
  done
  ((${#cands[@]})) || return 0
  echo
  ui_confirm "¿Querés poner /home en otra partición? (por ejemplo, en el HDD)" "Sí" "No, /home va en /" || return 0
  local dev act
  dev=$(pick_part "¿Qué partición va como /home?" "${cands[@]}")
  [[ $dev == back ]] && return 0
  i=$(bd_index "$dev")
  act=$(ui_choose "¿Qué hacemos con $(short "$dev")?" \
    "Conservar los datos     se monta como está"$'\t'"keep" \
    "Formatear               ext4 nuevo, se borra todo"$'\t'"format")
  if [[ $act == keep ]]; then
    MOUNTS+=" $dev:/home:${BD_FSTYPE[i]:-ext4}:keep"
  else
    MOUNTS+=" $dev:/home:ext4:format"
  fi
}

# ── 2b. Manual ──

declare -gA MAN_MNT=() MAN_FS=() MAN_ACT=()

manual_mounts() {
  local i dev out=()
  for i in $(list_parts); do
    dev=${BD_NAME[i]}
    [[ -n ${MAN_MNT[$dev]:-} ]] && out+=("$dev:${MAN_MNT[$dev]}:${MAN_FS[$dev]}:${MAN_ACT[$dev]}")
  done
  echo "${out[*]}"
}

disk_manual() {
  local i dev sel errs line act
  WIPE_DISK=""
  # Arranque razonable: si hay una sola ESP, ya va como /boot
  local esps
  esps=$(parts_with_role esp)
  if [[ ${#MAN_MNT[@]} == 0 && $(wc -w <<<"$esps") == 1 ]]; then
    dev=${BD_NAME[esps]}
    MAN_MNT[$dev]=/boot MAN_FS[$dev]=vfat MAN_ACT[$dev]=keep
  fi
  while true; do
    ui_header "particiones manuales"
    local opts=() d
    for d in $(list_disks); do
      for i in $(list_parts "${BD_NAME[d]}"); do
        dev=${BD_NAME[i]}
        if [[ -n ${MAN_MNT[$dev]:-} ]]; then
          act="conservar"
          [[ ${MAN_ACT[$dev]} == format ]] && act="formatear ${MAN_FS[$dev]}"
          line="$(printf '%-7s %-18s' "${MAN_MNT[$dev]}" "$act")"
        else
          line="$(pad "—" 7) $(pad "" 18)"
        fi
        opts+=("$line $(part_line "$i")  [$(disk_kind "$d")]"$'\t'"$dev")
      done
    done
    opts+=("✓ Listo"$'\t'"done" "← Volver"$'\t'"back")
    sel=$(ui_choose "Elegí una partición para cambiar dónde se monta (MONTAJE  FORMATO  PARTICIÓN)" "${opts[@]}")
    case $sel in
      back) return 1 ;;
      done)
        MOUNTS=$(manual_mounts)
        if errs=$(validate_mounts "$MOUNTS"); then
          local boot_dev
          boot_dev=$(tr ' ' '\n' <<<"$MOUNTS" | awk -F: '$2=="/boot" && $4=="keep" {print $1}')
          [[ -z $boot_dev ]] || check_esp_size "$boot_dev" || continue
          return 0
        fi
        echo
        while IFS= read -r line; do ui_warn "$line"; done <<<"$errs"
        ui_pause "Enter para corregirlo"
        ;;
      *) manual_assign "$sel" ;;
    esac
  done
}

manual_assign() {
  local dev=$1 i role mnt act cur_fs
  i=$(bd_index "$dev")
  role=$(part_role "$i")
  cur_fs=${BD_FSTYPE[i]}
  if role_is_foreign "$role"; then
    echo
    ui_warn "$(short "$dev") es $(role_label "$role"). Si la usás, lo que tiene se puede perder."
    ui_confirm "¿Usarla igual?" "Usarla" "No" || return 0
  fi
  mnt=$(ui_choose "¿Dónde se monta $(short "$dev")?" \
    "/        raíz del sistema"$'\t'"/" \
    "/boot    Limine y kernels (FAT32)"$'\t'"/boot" \
    "/home    tus archivos"$'\t'"/home" \
    "swap     memoria de intercambio"$'\t'"swap" \
    "ninguno  no se toca"$'\t'"none")
  if [[ $mnt == none ]]; then
    unset "MAN_MNT[$dev]" "MAN_FS[$dev]" "MAN_ACT[$dev]"
    return 0
  fi
  if [[ $mnt == swap || -z $cur_fs ]]; then
    act=format
  else
    act=$(ui_choose "¿Formatear $(short "$dev") o conservar lo que tiene ($cur_fs)?" \
      "Formatear   $(fs_for_mount "$mnt") nuevo, se borra todo"$'\t'"format" \
      "Conservar   se monta como está"$'\t'"keep")
  fi
  MAN_MNT[$dev]=$mnt MAN_ACT[$dev]=$act
  if [[ $act == format ]]; then MAN_FS[$dev]=$(fs_for_mount "$mnt"); else MAN_FS[$dev]=$cur_fs; fi
}

# ¿Queda algún Windows después del plan?
compute_windows() {
  local i dev
  WINDOWS_DETECTED=0
  for i in $(parts_with_role windows) $(parts_with_role bitlocker); do
    dev=${BD_NAME[i]}
    [[ -n $WIPE_DISK && ${BD_PK[i]} == "$WIPE_DISK" ]] && continue
    [[ " $MOUNTS " == *" $dev:"* ]] && continue
    WINDOWS_DETECTED=1
  done
  # La ESP con el cargador de Windows tiene que sobrevivir (ni borrada ni formateada)
  WINDOWS_ESP_PARTUUID=""
  ((WINDOWS_DETECTED)) || return 0
  local entry
  for i in $(windows_esps); do
    dev=${BD_NAME[i]}
    [[ -n $WIPE_DISK && ${BD_PK[i]} == "$WIPE_DISK" ]] && continue
    entry=$(tr ' ' '\n' <<<"$MOUNTS" | grep "^$dev:" || true)
    [[ $entry == *:format ]] && continue
    WINDOWS_ESP_PARTUUID=${BD_PARTUUID[i]}
    break
  done
  return 0
}

# ── 2c. BitLocker ──
# Si Windows con BitLocker sigue instalado, cambiar el arranque puede hacer que pida
# la clave de recuperación (el TPM ve otro cargador). Que la tenga antes de seguir.
step_bitlocker() {
  BITLOCKER_ACK=0
  local i keep=0
  for i in $(parts_with_role bitlocker); do
    [[ -n $WIPE_DISK && ${BD_PK[i]} == "$WIPE_DISK" ]] && continue
    [[ " $MOUNTS " == *" ${BD_NAME[i]}:"* ]] && continue
    keep=1
  done
  ((keep)) || return 0
  ui_header "BitLocker"
  ui_text "Windows está cifrado con BitLocker y se conserva."
  echo
  ui_text "Cuando Limine pase a ser el primer cargador, el TPM puede notar el cambio y"
  ui_text "Windows te va a pedir la clave de recuperación (48 dígitos) la próxima vez."
  echo
  ui_faint "La encontrás en aka.ms/myrecoverykey con tu cuenta de Microsoft, o en Windows:"
  ui_faint "  manage-bde -protectors -get C:"
  ui_faint "Otra opción: suspender BitLocker en Windows por un reinicio antes de usar Hermit."
  echo
  ui_confirm "¿Tenés la clave de recuperación anotada?" "La tengo" "Volver" || return 1
  BITLOCKER_ACK=1
}

# ── 3. Cuenta ───────────────────────────────────────────────────────────

# El cifrado (hito 7) cubre un plan con / formateada y /boot, nada más
luks_allowed() {
  local e m a ok=1 root=0
  for e in $MOUNTS; do
    IFS=: read -r _ m _ a <<<"$e"
    case $m in
      /) [[ $a == format ]] && root=1 ;;
      /boot) ;;
      *) ok=0 ;;
    esac
  done
  ((ok && root))
}

step_account() {
  ui_header "tu cuenta"
  local v
  while true; do
    v=$(ui_input "Nombre de la máquina (hostname)" "${NEW_HOSTNAME:-hermit}")
    [[ $v =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]] && break
    ui_warn "Solo letras, números y guiones (sin espacios)."
  done
  NEW_HOSTNAME=$v
  while true; do
    v=$(ui_input "Usuario" "${NEW_USER:-}" "en minúsculas, sin espacios")
    [[ $v =~ ^[a-z_][a-z0-9_-]{0,31}$ && $v != root ]] && break
    ui_warn "Usá minúsculas, números, - o _, y que empiece con una letra."
  done
  NEW_USER=$v
  local p1 p2
  while true; do
    p1=$(ui_password "Contraseña de $NEW_USER (también para sudo)")
    [[ -n $p1 ]] || { ui_warn "La contraseña no puede quedar vacía."; continue; }
    p2=$(ui_password "Repetila")
    [[ $p1 == "$p2" ]] && break
    ui_warn "No coinciden. Probá de nuevo."
  done
  PASSWORD_HASH=$(printf '%s' "$p1" | openssl passwd -6 -stdin)

  LUKS=0 LUKS_PASSPHRASE=""
  if luks_allowed && ui_confirm "¿Cifrar la raíz con LUKS? Al encender vas a escribir una clave para abrir el disco." "Cifrar" "Sin cifrado"; then
    LUKS=1
    if ui_confirm "¿La clave del disco es la misma contraseña de $NEW_USER?" "Sí, la misma" "Otra"; then
      LUKS_PASSPHRASE=$p1
    else
      while true; do
        p2=$(ui_password "Clave del disco")
        [[ ${#p2} -ge 8 ]] || { ui_warn "Usá al menos 8 caracteres."; continue; }
        [[ $p2 == "$(ui_password "Repetila")" ]] && break
        ui_warn "No coinciden. Probá de nuevo."
      done
      LUKS_PASSPHRASE=$p2
    fi
  fi
  unset p1 p2

  if ui_confirm "¿Zona horaria ${TIMEZONE:-$HOST_TZ}?" "Sí" "Cambiar"; then
    TIMEZONE=${TIMEZONE:-$HOST_TZ}
  else
    TIMEZONE=$( (timedatectl list-timezones 2>/dev/null || (cd /usr/share/zoneinfo && find . -type f | sed 's|^\./||' | sort)) |
      gum filter --header "Buscá tu zona horaria" --placeholder "ej: Buenos_Aires") || ui_abort
  fi

  local keymaps=(us la-latin1 es br-abnt2 pt-latin1 fr de it uk)
  KEYMAP=$(gum choose --header "Distribución del teclado" --selected "${KEYMAP:-la-latin1}" "${keymaps[@]}") || ui_abort
  local locales=(es_AR.UTF-8 es_ES.UTF-8 es_MX.UTF-8 es_CL.UTF-8 en_US.UTF-8 pt_BR.UTF-8)
  local cur_locale=${LOCALE:-${LANG:-es_AR.UTF-8}}
  cur_locale=${cur_locale/.utf8/.UTF-8}
  LOCALE=$(gum choose --header "Idioma del sistema" --selected "$cur_locale" "${locales[@]}") || ui_abort
}

# ── 4. Resumen y confirmación ───────────────────────────────────────────

print_summary() {
  local entry dev mnt fs act what
  printf '  %s %s\n' "$(pad "Distro" 11)" "$(distro_name "$DISTRO")"
  [[ -n $WIPE_DISK ]] && printf '  %s %s\n' "$(pad "Se borra" 11)" "$WIPE_DISK (entero)"
  while read -r entry; do
    [[ -n $entry ]] || continue
    IFS=: read -r dev mnt fs act <<<"$entry"
    if [[ $act == format ]]; then what="→ $fs, se formatea"; else what="($fs, se conserva)"; fi
    printf '  %-11s %s %s\n' "$mnt" "$dev" "$what"
  done < <(sorted_mounts "$MOUNTS")
  if ((WINDOWS_DETECTED)) && [[ -n $WINDOWS_ESP_PARTUUID ]]; then what="se conserva + entrada en Limine"
  elif ((WINDOWS_DETECTED)); then what="se conserva, pero sin entrada en Limine (no encontré su cargador)"
  else what="no hay o se borra"; fi
  printf '  %s %s\n' "$(pad "Windows" 11)" "$what"
  printf '  %s %s\n' "$(pad "Bootloader" 11)" "Limine (UEFI)"
  case ${SECURE_BOOT:-unknown}:${SB_SIGN:-0} in
    on:1) what="activado · se firma con sbctl" ;;
    on:*) what="activado · lo apagás vos en el firmware" ;;
    off:*) what="apagado" ;;
    *) what="no sé" ;;
  esac
  printf '  %s %s\n' "$(pad "Secure Boot" 11)" "$what"
  if [[ ${LUKS:-0} == 1 ]]; then what="LUKS2 en la raíz · pide la clave al encender"; else what="no"; fi
  printf '  %s %s\n' "$(pad "Cifrado" 11)" "$what"
  printf '  %s %s\n' "$(pad "Cuenta" 11)" "$NEW_USER@$NEW_HOSTNAME"
  printf '  %s %s · %s · %s\n' "$(pad "Región" 11)" "$TIMEZONE" "$KEYMAP" "$LOCALE"
}

step_confirm() {
  ui_header "resumen"
  print_summary
  echo
  local w
  while IFS= read -r w; do [[ -n $w ]] && ui_warn "$w"; done < <(warn_mounts "$MOUNTS")
  local targets expect typed
  targets=$(formatted_devices "$MOUNTS" "$WIPE_DISK")
  expect=$(for d in $targets; do printf '%s ' "$(short "$d")"; done)
  expect=${expect% }
  echo
  ui_warn "Esto borra el sistema actual y no se puede deshacer."
  ui_faint "Hacé backup de lo que quieras conservar antes de seguir."
  echo
  if [[ -z $expect ]]; then
    ui_confirm "¿Seguir?" "Mudarme" "Volver" || return 1
    return 0
  fi
  while true; do
    typed=$(ui_input "Escribí  $expect  para seguir (o vacío para volver)")
    [[ -z $typed ]] && return 1
    [[ $typed == "$expect" ]] && return 0
    ui_warn "No coincide con: $expect"
  done
}

# ── Orquestación con "volver" ───────────────────────────────────────────

tui_run() {
  local steps=(step_welcome step_disk step_bitlocker step_account step_confirm) n=0
  while ((n < ${#steps[@]})); do
    if "${steps[n]}"; then
      [[ ${steps[n]} == step_disk ]] && compute_windows
      n=$((n + 1))
    else
      ((n > 0)) && n=$((n - 1))
    fi
  done
}

# ── --detect: informe sin preguntas ─────────────────────────────────────

detect_report() {
  local sb uefi="BIOS (legacy)" net="no" d p w
  ((HOST_UEFI)) && uefi="UEFI"
  ((HOST_NET)) && net="sí"
  case $SB_STATE in
    on) sb="activado" ;;
    off) sb="apagado" ;;
    *) sb="no sé (no pude leer las variables EFI)" ;;
  esac
  ((SB_SETUP)) && sb+=" · firmware en Setup Mode (sbctl puede cargar claves)"
  echo "hermit $HERMIT_SELF_VERSION · detección (solo lectura)"
  echo
  echo "Máquina"
  echo "  Sistema actual: $HOST_OS"
  echo "  Firmware: $uefi"
  echo "  Secure Boot: $sb"
  echo "  RAM libre: ${HOST_RAM_MB} MB"
  echo "  Red: $net"
  echo "  Zona horaria: $HOST_TZ"
  echo
  echo "Discos"
  for d in $(list_disks); do
    echo "  $(disk_line "$d") · ${BD_PTTYPE[d]:-sin tabla}"
    for p in $(list_parts "${BD_NAME[d]}"); do
      echo "    $(part_line "$p")"
    done
  done
  echo
  local warns
  warns=$(host_warnings)
  if [[ -n $warns ]]; then
    echo "Para tener en cuenta"
    while IFS= read -r w; do echo "  ⚠ $w"; done <<<"$warns"
  else
    echo "Nada raro: se puede seguir."
  fi
}
