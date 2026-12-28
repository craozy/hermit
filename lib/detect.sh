# shellcheck shell=bash
# Detección de la máquina y de los discos. Solo lee. La única excepción es
# esp_windows_state, que como root puede montar una ESP en solo lectura para mirarla.
#
# Para tests y demos, todo lo que se lee de la máquina se puede reemplazar:
#   HERMIT_LSBLK_FILE       salida guardada de lsblk -P
#   HERMIT_EFIBOOTMGR_FILE  salida guardada de efibootmgr -v
#   HERMIT_EFIVARS_DIR      carpeta con variables EFI (SecureBoot-…, SetupMode-…)

# GUIDs de tipo de partición (GPT)
readonly GUID_ESP="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
readonly GUID_XBOOTLDR="bc13c2ff-59e6-4262-a352-b275fd6f7172"
readonly GUID_MSR="e3c9e316-0b5c-4db8-817d-f92df00215ae"
readonly GUID_WINRE="de94bba4-06d1-4d40-a16a-bfd50179d6ac"
readonly EFI_GLOBAL_GUID="8be4df61-93ca-11d2-aa0d-00e098032b8c"

# ── Host ────────────────────────────────────────────────────────────────

detect_host() {
  HOST_OS="Linux"
  if [[ -r /etc/os-release ]]; then
    HOST_OS=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${NAME:-Linux}}")
  fi
  HOST_UEFI=0
  [[ -d /sys/firmware/efi ]] && HOST_UEFI=1
  HOST_RAM_MB=$(awk '/^MemAvailable:/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
  HOST_NET=0
  getent hosts archlinux.org >/dev/null 2>&1 && HOST_NET=1
  HOST_TZ=$(timedatectl show -p Timezone --value 2>/dev/null || true)
  [[ -n $HOST_TZ ]] || HOST_TZ=$(readlink /etc/localtime 2>/dev/null | sed 's|.*/zoneinfo/||')
  [[ -n $HOST_TZ ]] || HOST_TZ="UTC"
  detect_secure_boot
}

# ── Secure Boot ─────────────────────────────────────────────────────────
# Las variables EFI son 4 bytes de atributos y después el valor (1 byte acá).

efivar_byte() {
  local f="${HERMIT_EFIVARS_DIR:-/sys/firmware/efi/efivars}/$1-$EFI_GLOBAL_GUID"
  [[ -r $f ]] || return 0
  od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' \n'
}

# SB_STATE: on | off | unknown.  SB_SETUP: 1 si el firmware está en Setup Mode
# (se pueden cargar claves propias con sbctl sin borrar nada a mano).
detect_secure_boot() {
  local sb sm
  sb=$(efivar_byte SecureBoot)
  sm=$(efivar_byte SetupMode)
  case $sb in
    1) SB_STATE=on ;;
    0) SB_STATE=off ;;
    *) SB_STATE=unknown ;;
  esac
  SB_SETUP=0
  [[ $sm == 1 ]] && SB_SETUP=1
  return 0
}

# ── Discos y particiones ────────────────────────────────────────────────
# Se cargan en arrays paralelos BD_* (un índice por dispositivo).
# HERMIT_LSBLK_FILE permite usar una salida guardada de lsblk (para tests y demos).

LSBLK_COLS="NAME,TYPE,SIZE,FSTYPE,PARTTYPE,PARTUUID,PTTYPE,MOUNTPOINT,PKNAME,TRAN,ROTA,LABEL"

_lsblk_raw() {
  if [[ -n ${HERMIT_LSBLK_FILE:-} ]]; then
    cat "$HERMIT_LSBLK_FILE"
  else
    lsblk -P -b -p -o "$LSBLK_COLS"
  fi
}

load_blockdevs() {
  BD_NAME=() BD_TYPE=() BD_SIZE=() BD_FSTYPE=() BD_PARTTYPE=()
  BD_MOUNT=() BD_PK=() BD_TRAN=() BD_ROTA=() BD_LABEL=() BD_PARTUUID=() BD_PTTYPE=()
  local line key val
  local -A row
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    row=()
    # lsblk -P da pares KEY="valor"; las comillas internas vienen como \x22
    while [[ $line =~ ^[[:space:]]*([A-Z:_-]+)=\"([^\"]*)\"(.*)$ ]]; do
      key=${BASH_REMATCH[1]} val=${BASH_REMATCH[2]} line=${BASH_REMATCH[3]}
      [[ $val == *\\x* ]] && printf -v val '%b' "$val"   # lsblk escapa como \x22
      row[$key]=$val
    done
    case ${row[TYPE]:-} in disk|part) ;; *) continue ;; esac
    BD_NAME+=("${row[NAME]:-}")
    BD_TYPE+=("${row[TYPE]:-}")
    BD_SIZE+=("${row[SIZE]:-0}")
    BD_FSTYPE+=("${row[FSTYPE]:-}")
    BD_PARTTYPE+=("${row[PARTTYPE]:-}")
    BD_MOUNT+=("${row[MOUNTPOINT]:-}")
    BD_PK+=("${row[PKNAME]:-}")
    BD_TRAN+=("${row[TRAN]:-}")
    BD_ROTA+=("${row[ROTA]:-0}")
    BD_LABEL+=("${row[LABEL]:-}")
    local pu=${row[PARTUUID]:-}
    BD_PARTUUID+=("${pu,,}")
    BD_PTTYPE+=("${row[PTTYPE]:-}")
  done < <(_lsblk_raw)
}

# Índice de un dispositivo por nombre (o 1 si no existe)
bd_index() {
  local i
  for i in "${!BD_NAME[@]}"; do
    [[ ${BD_NAME[i]} == "$1" ]] && { echo "$i"; return 0; }
  done
  return 1
}

human_size() {
  local h
  h=$(numfmt --to=iec-i --format='%.1f' "$1" 2>/dev/null) || { echo "$1"; return; }
  h=${h/.0/}
  echo "${h}B"
}

# Qué es una partición: esp, xbootldr, msr, winre, windows, bitlocker, luks, linux, swap, otra
part_role() {
  local i=$1 fs=${BD_FSTYPE[$1]} pt=${BD_PARTTYPE[$1],,}
  case $pt in
    "$GUID_ESP") echo esp; return ;;
    "$GUID_XBOOTLDR") echo xbootldr; return ;;
    "$GUID_MSR") echo msr; return ;;
    "$GUID_WINRE") echo winre; return ;;
  esac
  case $fs in
    ntfs) echo windows ;;
    BitLocker) echo bitlocker ;;
    crypto_LUKS) echo luks ;;
    ext2|ext3|ext4|btrfs|xfs|f2fs) echo linux ;;
    swap) echo swap ;;
    vfat) echo fat ;;
    *) echo otra ;;
  esac
  : "$i"
}

role_label() {
  case $1 in
    esp) echo "ESP (arranque EFI)" ;;
    xbootldr) echo "/boot extendido" ;;
    msr) echo "reservada de Microsoft" ;;
    winre) echo "recuperación de Windows" ;;
    windows) echo "Windows" ;;
    bitlocker) echo "Windows con BitLocker" ;;
    luks) echo "cifrada (LUKS)" ;;
    linux) echo "Linux" ;;
    swap) echo "swap" ;;
    fat) echo "FAT" ;;
    *) echo "otra" ;;
  esac
}

# Roles que Hermit no ofrece para formatear sin avisar fuerte
role_is_foreign() {
  case $1 in msr|winre|windows|bitlocker|luks) return 0 ;; *) return 1 ;; esac
}

disk_kind() {
  local i=$1
  if [[ ${BD_TRAN[i]} == usb ]]; then echo USB
  elif [[ ${BD_TRAN[i]} == nvme || ${BD_NAME[i]} == */nvme* ]]; then echo NVMe
  elif [[ ${BD_ROTA[i]} == 1 ]]; then echo HDD
  else echo SSD
  fi
}

list_disks() {
  local i
  for i in "${!BD_NAME[@]}"; do
    [[ ${BD_TYPE[i]} == disk && ${BD_NAME[i]} != */zram* && ${BD_NAME[i]} != */loop* ]] && echo "$i"
  done
  return 0
}

list_parts() {
  local i
  for i in "${!BD_NAME[@]}"; do
    [[ ${BD_TYPE[i]} == part ]] && { [[ -z ${1:-} || ${BD_PK[i]} == "$1" ]]; } && echo "$i"
  done
  return 0
}

parts_with_role() {
  local i
  for i in $(list_parts); do
    [[ $(part_role "$i") == "$1" ]] && echo "$i"
  done
  return 0
}

has_windows() {
  [[ -n $(parts_with_role windows)$(parts_with_role bitlocker) ]]
}

# ── Windows: en qué ESP está su cargador ────────────────────────────────

_efibootmgr_raw() {
  if [[ -n ${HERMIT_EFIBOOTMGR_FILE:-} ]]; then
    cat "$HERMIT_EFIBOOTMGR_FILE"
  else
    efibootmgr -v 2>/dev/null || true
  fi
}

# PARTUUIDs de las ESP que el firmware usa para arrancar Windows (una por línea).
# Sale de las entradas de arranque: HD(1,GPT,<partuuid>,…)/\EFI\Microsoft\Boot\bootmgfw.efi
windows_boot_partuuids() {
  _efibootmgr_raw | grep -i 'bootmgfw\.efi' |
    grep -oiE 'HD\([0-9]+,GPT,[0-9a-f-]{36}' | sed -E 's/.*,//' | tr 'A-F' 'a-f' | sort -u
  return 0
}

# ¿La ESP (índice) tiene el cargador de Windows?  Imprime yes | no | unknown
#  1. si una entrada de arranque de Windows apunta a su PARTUUID: yes
#  2. si está montada: se mira el archivo
#  3. si somos root (y son discos reales): se monta en solo lectura un momento
esp_windows_state() {
  local i=$1 pu=${BD_PARTUUID[$1]} m=${BD_MOUNT[$1]} tmp
  if [[ -n $pu ]] && windows_boot_partuuids | grep -qx "$pu"; then
    echo yes; return
  fi
  if [[ -n $m && -d $m && -z ${HERMIT_LSBLK_FILE:-} ]]; then
    if [[ -f $m/EFI/Microsoft/Boot/bootmgfw.efi ]]; then echo yes; else echo no; fi
    return
  fi
  if ((EUID == 0)) && [[ -z ${HERMIT_LSBLK_FILE:-} ]]; then
    tmp=$(mktemp -d)
    if mount -o ro,noexec,nosuid,nodev "${BD_NAME[i]}" "$tmp" 2>/dev/null; then
      if [[ -f $tmp/EFI/Microsoft/Boot/bootmgfw.efi ]]; then echo yes; else echo no; fi
      umount "$tmp"
      rmdir "$tmp"
      return
    fi
    rmdir "$tmp"
  fi
  echo unknown
}

# Se calcula una vez por ESP (puede montar o llamar a efibootmgr) y se guarda
declare -gA ESP_WIN=()
cache_esp_states() {
  local i
  ESP_WIN=()
  for i in $(parts_with_role esp); do ESP_WIN[$i]=$(esp_windows_state "$i"); done
}
esp_win() { echo "${ESP_WIN[$1]:-$(esp_windows_state "$1")}"; }

# Índices de las ESP con Windows (yes) — la primera es la que se usa para Limine
windows_esps() {
  local i
  for i in $(parts_with_role esp); do
    [[ $(esp_win "$i") == yes ]] && echo "$i"
  done
  return 0
}

# Avisos sobre la máquina, uno por línea (para la bienvenida y --detect)
host_warnings() {
  ((HOST_UEFI)) || echo "Arrancó en modo BIOS: Hermit por ahora instala Limine solo en UEFI."
  ((HOST_RAM_MB >= 2048)) || echo "Hay menos de 2 GB de RAM libre: el sistema en RAM puede no entrar."
  ((HOST_NET)) || echo "No hay red: la instalación descarga todo de internet."
  [[ $SB_STATE == on ]] && echo "Secure Boot está activado y Limine no viene firmado: hay que apagarlo o firmar con sbctl."
  if has_bitlocker; then
    echo "Hay BitLocker: al cambiar el arranque, Windows puede pedir la clave de recuperación. Tenela a mano (aka.ms/myrecoverykey)."
  fi
  has_luks && echo "Hay particiones cifradas con LUKS: si el plan formatea una, su contenido se pierde (se cierra antes de formatear)."
  if has_windows && [[ -z $(windows_esps) ]]; then
    if ((EUID == 0)); then echo "Hay Windows pero no encontré su cargador en ninguna ESP: Limine no va a tener la entrada."
    else echo "Hay Windows pero no pude confirmar en qué ESP está su cargador (con sudo se revisa montándolas en solo lectura)."
    fi
  fi
  return 0
}

has_bitlocker() { [[ -n $(parts_with_role bitlocker) ]]; }
has_luks() { [[ -n $(parts_with_role luks) ]]; }
