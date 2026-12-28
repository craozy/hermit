# shellcheck shell=bash
# El plan de discos. Funciones puras: reciben texto, devuelven texto. Sin efectos.
#
# MOUNTS es una lista separada por espacios de entradas "dispositivo:montaje:fs:acción"
#   montaje: /  /boot  /home  swap
#   fs:      con acción format, el fs nuevo; con keep, el fs que ya tiene
#   acción:  format | keep
# Ejemplo:
#   /dev/nvme0n1p3:/:ext4:format /dev/nvme0n1p1:/boot:vfat:keep /dev/sda1:/home:ext4:keep

readonly ESP_MIN_BYTES=$((400 * 1024 * 1024))   # kernel + initramfs + fallback + Limine
readonly MOUNT_CHOICES=("/" "/boot" "/home" "swap")

# Nombre de la partición n de un disco: nvme0n1 → nvme0n1p1, sda → sda1
part_name() {
  local disk=$1 n=$2
  if [[ $disk =~ [0-9]$ ]]; then echo "${disk}p${n}"; else echo "${disk}${n}"; fi
}

# fs que se crea al formatear según el montaje
# Sistema de archivos al formatear. ROOT_FS lo fija el perfil de la distro (Omarchy: btrfs).
fs_for_mount() {
  case $1 in
    /boot) echo vfat ;;
    swap) echo swap ;;
    /) echo "${ROOT_FS:-ext4}" ;;
    *) echo ext4 ;;
  esac
}

# Subvolúmenes de una raíz btrfs nueva (los mismos que usa Omarchy). @home solo si
# /home no va en otra partición.
readonly BTRFS_OPTS="compress=zstd:1,noatime"
btrfs_subvols() { # btrfs_subvols mounts → "subvol:montaje" por línea
  echo "@:/"
  [[ -n $(mount_device "$1" /home) ]] || echo "@home:/home"
  echo "@log:/var/log"
  echo "@pkg:/var/cache/pacman/pkg"
}

# ¿La raíz del plan es una btrfs nueva? (con subvolúmenes)
root_is_new_btrfs() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    [[ $mnt == / && $fs == btrfs && $act == format ]] && return 0
  done
  return 1
}

plan_full_disk() {
  local disk=$1
  echo "$(part_name "$disk" 1):/boot:vfat:format $(part_name "$disk" 2):/:$(fs_for_mount /):format"
}

plan_linux_only() {
  local root=$1 esp=$2
  echo "$root:/:$(fs_for_mount /):format $esp:/boot:vfat:keep"
}

# Itera las entradas: mounts_each "$MOUNTS" callback  → callback dev mount fs action
mounts_each() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    "$2" "$dev" "$mnt" "$fs" "$act"
  done
}

# Errores que impiden seguir. Imprime uno por línea; devuelve 1 si hay alguno.
validate_mounts() {
  local mounts=$1 entry dev mnt fs act errs=() roots=0 boots=0
  local -A seen_dev=() seen_mnt=()
  for entry in $mounts; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    if [[ -z $dev || -z $mnt || -z $fs || -z $act ]]; then
      errs+=("entrada mal formada: $entry"); continue
    fi
    case $act in format|keep) ;; *) errs+=("$dev: acción desconocida '$act'") ;; esac
    case $mnt in /|/boot|/home|swap) ;; *) errs+=("$dev: montaje no soportado '$mnt'") ;; esac
    [[ -n ${seen_dev[$dev]:-} ]] && errs+=("$dev aparece dos veces")
    seen_dev[$dev]=1
    if [[ $mnt != swap ]]; then
      [[ -n ${seen_mnt[$mnt]:-} ]] && [[ $mnt != / && $mnt != /boot ]] && errs+=("hay más de un $mnt")
      seen_mnt[$mnt]=1
    fi
    [[ $mnt == / ]] && roots=$((roots + 1))
    [[ $mnt == /boot ]] && boots=$((boots + 1))
    [[ $mnt == /boot && $fs != vfat ]] && errs+=("/boot tiene que ser FAT32 para Limine: formateala")
    [[ $mnt == swap && $act == keep && $fs != swap ]] && errs+=("$dev: para usarla de swap hay que formatearla")
  done
  ((roots == 0)) && errs+=("falta asignar /")
  ((roots > 1)) && errs+=("hay más de una /")
  ((boots == 0)) && errs+=("falta /boot (la ESP, donde va Limine)")
  ((boots > 1)) && errs+=("hay más de un /boot")
  ((${#errs[@]} == 0)) && return 0
  printf '%s\n' "${errs[@]}"
  return 1
}

# Avisos que no impiden seguir
warn_mounts() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    [[ $mnt == / && $act == keep ]] && echo "/ no se formatea: lo nuevo queda mezclado con lo viejo"
    [[ $mnt == /home && $act == keep ]] && echo "$dev se conserva como /home: el usuario nuevo tiene que tener el mismo UID que el dueño de los archivos"
  done
  return 0
}

# Dispositivos que se van a formatear (con el disco entero si se borra todo)
formatted_devices() {
  local mounts=$1 wipe=${2:-} entry dev mnt fs act out=()
  [[ -n $wipe ]] && out+=("$wipe")
  for entry in $mounts; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    [[ $act == format ]] && [[ -z $wipe || $dev != "$wipe"* ]] && out+=("$dev")
  done
  echo "${out[*]}"
}

# Orden de montaje: / primero, después /boot y /home, swap al final
_mount_rank() {
  case $1 in /) echo 0 ;; /boot) echo 1 ;; /home) echo 2 ;; swap) echo 9 ;; *) echo 5 ;; esac
}

sorted_mounts() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    echo "$(_mount_rank "$mnt") $entry"
  done | sort -n -k1,1 | cut -d' ' -f2-
}

# Los comandos que va a correr stage2, en orden. Uno por línea.
# LUKS (hito 7): la raíz nueva cifrada. En la RAM se abre como hermit-root (para no chocar
# con un mapper del sistema viejo); el sistema instalado la llama root.
LUKS_STAGE_NAME=hermit-root
LUKS_KEYFILE=/run/hermit/luks.key
luks_on() { [[ ${LUKS:-0} == 1 ]]; }
# Dónde está el sistema de archivos de un montaje: con LUKS, la raíz está en el mapper
fs_device() { # fs_device dev mnt
  if [[ $2 == / ]] && luks_on; then echo "/dev/mapper/$LUKS_STAGE_NAME"; else echo "$1"; fi
}

plan_commands() {
  local mounts=$1 wipe=${2:-} target=${3:-/mnt} entry dev mnt fs act
  if [[ -n $wipe ]]; then
    echo "sgdisk --zap-all $wipe"
    echo "sgdisk -n1:0:+1G -t1:ef00 -c1:EFI -n2:0:0 -t2:8304 -c2:root $wipe"
    echo "udevadm settle"
  fi
  for entry in $mounts; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    [[ $act == format ]] || continue
    echo "wipefs -a $dev"
    if [[ $mnt == / ]] && luks_on; then
      echo "cryptsetup luksFormat --type luks2 --batch-mode --key-file $LUKS_KEYFILE $dev"
      echo "cryptsetup open --key-file $LUKS_KEYFILE $dev $LUKS_STAGE_NAME"
      dev=$(fs_device "$dev" /)
    fi
    case $fs in
      vfat) echo "mkfs.fat -F 32 -n EFI $dev" ;;
      swap) echo "mkswap $dev" ;;
      btrfs) echo "mkfs.btrfs -f $dev" ;;
      *) echo "mkfs.$fs -F $dev" ;;
    esac
  done
  while read -r entry; do
    [[ -n $entry ]] || continue
    IFS=: read -r dev mnt fs act <<<"$entry"
    dev=$(fs_device "$dev" "$mnt")
    case $mnt in
      swap) echo "swapon $dev" ;;
      /)
        if [[ $fs == btrfs && $act == format ]]; then
          local sv svs=()
          while IFS=: read -r sv _; do svs+=("$target/$sv"); done < <(btrfs_subvols "$mounts")
          echo "mount -t btrfs $dev $target"
          echo "btrfs subvolume create ${svs[*]}"
          echo "umount $target"
          while IFS=: read -r sv m; do
            if [[ $m == / ]]; then
              echo "mount -t btrfs -o subvol=$sv,$BTRFS_OPTS $dev $target"
            else
              echo "mount --mkdir -t btrfs -o subvol=$sv,$BTRFS_OPTS $dev $target$m"
            fi
          done < <(btrfs_subvols "$mounts")
        else
          echo "mount -t $fs $dev $target"
        fi
        ;;
      *) echo "mount --mkdir -t $fs $dev $target$mnt" ;;
    esac
  done < <(sorted_mounts "$mounts")
}

# Entrada de Limine para Windows.
#   boot_pu: PARTUUID de la partición /boot (vacío si es nueva)
#   win_pu:  PARTUUID de la ESP que tiene EFI/Microsoft/Boot/bootmgfw.efi
# Si son la misma partición alcanza con boot(); si no, se apunta por GUID.
limine_windows_entry() {
  local boot_pu=${1,,} win_pu=${2,,} vol="boot()"
  [[ -n $win_pu ]] || return 0
  [[ $win_pu == "$boot_pu" ]] || vol="guid($win_pu)"
  printf '/Windows\n    protocol: efi\n    path: %s:/EFI/Microsoft/Boot/bootmgfw.efi\n' "$vol"
}

# Dispositivo que va en un montaje dado (vacío si no hay)
mount_device() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    [[ $mnt == "$2" ]] && { echo "$dev"; return 0; }
  done
  return 0
}

# Todos los dispositivos que el plan usa (formatea o monta), uno por línea
plan_devices() {
  local entry dev mnt fs act
  for entry in $1; do
    IFS=: read -r dev mnt fs act <<<"$entry"
    echo "$dev"
  done
}
