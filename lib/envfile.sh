# shellcheck shell=bash
# hermit.env: el contrato entre la TUI (hermit) y la instalación (stage2).

readonly ENV_VARS=(
  HERMIT_VERSION DISTRO DISK_MODE WIPE_DISK MOUNTS
  WINDOWS_DETECTED NEW_HOSTNAME NEW_USER PASSWORD_HASH
  TIMEZONE KEYMAP LOCALE
  SECURE_BOOT SB_SIGN WINDOWS_ESP_PARTUUID BITLOCKER_ACK
  LUKS LUKS_PASSPHRASE
)

write_env() {
  local file=$1 v dir
  dir=$(dirname "$file")
  mkdir -p "$dir"
  (
    umask 077
    {
      echo "# hermit.env — generado por hermit el $(date '+%Y-%m-%d %H:%M')"
      echo "# Lo lee stage2. Contiene el hash de la contraseña y, si ciframos, la clave del"
      echo "# disco: no lo compartas (por defecto vive en /run, en RAM)."
      for v in "${ENV_VARS[@]}"; do
        printf '%s=%q\n' "$v" "${!v-}"
      done
    } >"$file"
  )
}

# Carga un hermit.env. Solo acepta líneas VAR=valor de las variables conocidas.
read_env() {
  local file=$1 line name value
  local unsafe='(^|[^\\])(\$[({]|`)'
  [[ -r $file ]] || die "No puedo leer $file"
  while IFS= read -r line; do
    [[ -z $line || $line == \#* ]] && continue
    name=${line%%=*} value=${line#*=}
    [[ " ${ENV_VARS[*]} " == *" $name "* ]] || die "$file: variable desconocida '$name'"
    # Los valores vienen de printf %q: nunca traen $(...), ${...} ni backticks sin escapar
    [[ $value =~ $unsafe ]] && die "$file: valor no permitido en $name"
    eval "$name=$value"
  done <"$file"
}
