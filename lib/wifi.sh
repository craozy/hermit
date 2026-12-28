# shellcheck shell=bash
# Hito 8: Wi-Fi en la RAM.
#
# soft-reboot no reinicia el kernel: la placa Wi-Fi sigue con su driver y su firmware ya
# cargados. Al mini Arch solo le falta quien se conecte (iwd) y la clave de la red, que se
# toma de NetworkManager o de iwd del sistema actual, antes de mudarse.
#
# Para los tests:
#   HERMIT_SYSFS_NET   en vez de /sys/class/net
#   HERMIT_IWD_DIR     en vez de /var/lib/iwd

# La interfaz por la que sale la ruta por defecto, si es inalámbrica
wifi_iface() {
  local net=${HERMIT_SYSFS_NET:-/sys/class/net} ifc
  ifc=$(ip -o route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}')
  [[ -n $ifc && -d $net/$ifc/wireless ]] && echo "$ifc"
  return 0
}

# Red y clave de la conexión activa en ifc. Imprime dos líneas: SSID y clave (vacía si es
# abierta). Falla si no la encuentra o si es de un tipo que iwd no puede usar así.
wifi_credentials() { # wifi_credentials ifc
  local ifc=$1 con ssid="" psk="" mgmt="" f
  if command -v nmcli >/dev/null 2>&1; then
    con=$(nmcli -g GENERAL.CONNECTION device show "$ifc" 2>/dev/null || true)
    if [[ -n $con && $con != -- ]]; then
      ssid=$(nmcli -g 802-11-wireless.ssid connection show "$con" 2>/dev/null || true)
      mgmt=$(nmcli -g 802-11-wireless-security.key-mgmt connection show "$con" 2>/dev/null || true)
      psk=$(nmcli -s -g 802-11-wireless-security.psk connection show "$con" 2>/dev/null || true)
    fi
  fi
  if [[ -z $ssid ]] && command -v iwctl >/dev/null 2>&1; then
    ssid=$(iwctl station "$ifc" show 2>/dev/null | sed -n 's/.*Connected network[[:space:]]*//p' | sed 's/[[:space:]]*$//')
  fi
  [[ -n $ssid ]] || { echo "no sé a qué red Wi-Fi está conectada $ifc"; return 1; }
  if [[ -z $mgmt ]]; then   # sin NetworkManager: lo que diga iwd
    f=${HERMIT_IWD_DIR:-/var/lib/iwd}/$(iwd_file_name "$ssid")
    if [[ -r $f.psk ]]; then
      mgmt=wpa-psk
      psk=$(sed -n 's/^Passphrase=//p' "$f.psk")
    elif [[ -r $f.open ]]; then
      mgmt=none
    fi
  fi
  case $mgmt in
    wpa-psk | sae) [[ -n $psk ]] || { echo "no encuentro la clave de \"$ssid\" (¿la guarda el llavero de tu usuario y no el sistema?)"; return 1; } ;;
    none) psk="" ;;
    "") echo "no sé qué seguridad usa \"$ssid\""; return 1 ;;
    *) echo "\"$ssid\" usa $mgmt (empresarial o WEP), que Hermit no sabe llevar a la RAM"; return 1 ;;
  esac
  printf '%s\n%s\n' "$ssid" "$psk"
}

# Nombre del archivo de iwd para una red: el SSID tal cual si es simple, si no "=" + hex
iwd_file_name() {
  local LC_ALL=C   # que [A-Za-z] sea ASCII: con UTF-8 también entra la é
  if [[ $1 =~ ^[A-Za-z0-9_\ -]+$ ]]; then
    echo "$1"
  else
    printf '=%s' "$(printf '%s' "$1" | od -An -tx1 | tr -d ' \n')"
    echo
  fi
}

# Deja iwd configurado en el mini Arch (r) para conectarse solo a esa red
wifi_stage_setup() { # wifi_stage_setup r ssid psk
  local r=$1 ssid=$2 psk=$3 name sd=$1/etc/systemd/system
  name=$(iwd_file_name "$ssid")
  _unit "$r/etc/iwd/main.conf" "[General]
# La IP la pide systemd-networkd, igual que por cable
EnableNetworkConfiguration=false"
  if [[ -n $psk ]]; then
    if ((DRY_RUN)); then
      printf '  $ (clave de "%s" en %s/var/lib/iwd/%s.psk, 600)\n' "$ssid" "$r" "$name"
    else
      mkdir -p "$r/var/lib/iwd"
      chmod 700 "$r/var/lib/iwd"
      (umask 077; printf '[Security]\nPassphrase=%s\n' "$psk" >"$r/var/lib/iwd/$name.psk")
    fi
  else
    _unit "$r/var/lib/iwd/$name.open" "[Settings]
AutoConnect=true"
  fi
  run mkdir -p "$sd/multi-user.target.wants"
  run ln -sf /usr/lib/systemd/system/iwd.service "$sd/multi-user.target.wants/iwd.service"
}
