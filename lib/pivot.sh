# shellcheck shell=bash
# Hito 4: mudarse a la RAM.
#
# Arma el stage (stage.sh) en /run/nextroot, le agrega el servicio que va a instalar
# (stage2) y hace `systemctl soft-reboot`: systemd termina todos los procesos, pasa a
# usar el tmpfs como / y arranca el systemd del mini Arch, sin reiniciar el kernel.
# Desde ahí, hermit-stage2.service libera los discos y los prepara.
#
# Para tests: HERMIT_VIRT (simula systemd-detect-virt), HERMIT_MODULES_DIR,
# HERMIT_STAGE2_FINAL (stay|poweroff|reboot), HERMIT_STAGE2_SERIAL (ej. /dev/ttyS0),
# HERMIT_CMDLINE_EXTRA (se suma a la línea del kernel instalado, ej. console=ttyS0),
# HERMIT_PIVOT_DIR (otra carpeta en vez de /run/nextroot), HERMIT_PIVOT_NO_REBOOT=1
# (prepara todo pero no hace el soft-reboot) y HERMIT_SYSFS_POWER (en vez de
# /sys/class/power_supply, para simular una notebook). HERMIT_PLAIN=1 usa texto corrido en
# vez de la pantalla de avance, acá y en stage2.

readonly PIVOT_DIR=/run/nextroot
readonly SYSTEMD_MIN=254   # primera versión con soft-reboot a /run/nextroot

# Que stage.sh trabaje en /run/nextroot
pivot_use_nextroot() {
  STAGE_DIR=${HERMIT_PIVOT_DIR:-$PIVOT_DIR}
  STAGE_ROOT=$STAGE_DIR
  STAGE_DL=$STAGE_ROOT/var/cache/hermit-dl
}

# Lo que el instalador todavía no sabe hacer: mejor frenar antes de tocar nada
pivot_supported() {
  local ready
  ready=$( source "$HERMIT_DIR/distros/${DISTRO:-?}.sh" 2>/dev/null && echo "${DISTRO_READY:-0}" ) || ready=""
  [[ -n $ready ]] || die "No conozco la distro '${DISTRO:-}'."
  ((ready)) || die "Todavía no sé instalar ${DISTRO} desde la RAM."
  local want_fs root_fs
  want_fs=$( source "$HERMIT_DIR/distros/$DISTRO.sh" 2>/dev/null && echo "${DISTRO_ROOT_FS:-}" )
  root_fs=$(for e in $MOUNTS; do IFS=: read -r _ m f a <<<"$e"; if [[ $m == / ]]; then echo "$f:$a"; fi; done)
  if [[ -n $want_fs && $root_fs != "$want_fs:format" ]]; then
    die "${DISTRO} necesita la raíz formateada en $want_fs (el plan dice ${root_fs:-nada})."
  fi
  [[ ${HOST_UEFI:-0} == 1 ]] || die "Limine se instala para UEFI: esta máquina arrancó en modo BIOS."
  # Secure Boot: o se apaga, o se firma con claves propias (y para cargarlas, Setup Mode).
  # SB_SETUP se mide ahora, no cuando corrió la TUI: entre medio pudiste tocar el firmware.
  if [[ ${SB_SIGN:-0} == 1 ]]; then
    [[ ${SB_SETUP:-0} == 1 ]] ||
      die "Para firmar con sbctl, el firmware tiene que estar en Setup Mode (borrá las claves de Secure Boot en el firmware) y todavía no lo está."
  elif [[ ${SB_STATE:-${SECURE_BOOT:-off}} == on ]]; then
    die "Con Secure Boot activo, Limine sin firmar no arrancaría. Apagalo en el firmware, o volvé a correr hermit y elegí firmar con sbctl."
  fi
  [[ -n ${NEW_USER:-} && -n ${PASSWORD_HASH:-} && -n ${NEW_HOSTNAME:-} ]] ||
    die "Al hermit.env le faltan usuario, contraseña o nombre de la máquina."
  if [[ ${LUKS:-0} == 1 ]]; then
    [[ -n ${LUKS_PASSPHRASE:-} ]] || die "LUKS=1 pero el hermit.env no tiene la clave del disco."
    [[ ${root_fs#*:} == format ]] || die "Para cifrar, la raíz tiene que formatearse."
    local e m others=""
    for e in $MOUNTS; do
      IFS=: read -r _ m _ _ <<<"$e"
      if [[ $m != / && $m != /boot ]]; then others+=" $m"; fi
    done
    [[ -z $others ]] ||
      die "Con cifrado, por ahora el plan solo puede tener / y /boot (${others# } quedaría sin cifrar)."
  fi
}

# Cómo va a tener red el mini Arch: por cable, o por Wi-Fi con la misma red y clave que usa
# ahora este sistema. Se decide antes de armarlo, porque el Wi-Fi necesita iwd.
WIFI_IFACE="" WIFI_SSID="" WIFI_PSK=""
pivot_network() {
  local creds
  WIFI_IFACE=$(wifi_iface)
  if [[ -z $WIFI_IFACE ]]; then
    log_ok "Red por cable (o de la VM): el mini Arch pide IP por DHCP"
    return 0
  fi
  creds=$(wifi_credentials "$WIFI_IFACE") ||
    die "Estás por Wi-Fi ($WIFI_IFACE), pero $creds. Conectá un cable de red y volvé a probar."
  WIFI_SSID=$(sed -n 1p <<<"$creds")
  WIFI_PSK=$(sed -n 2p <<<"$creds")
  STAGE_EXTRA_PKGS+=(iwd)
  log_ok "Wi-Fi: el mini Arch se va a conectar a \"$WIFI_SSID\" con iwd"
}

pivot_check() {
  local pid1 ver virt
  pid1=$(cat /proc/1/comm 2>/dev/null || true)
  [[ $pid1 == systemd ]] || die "El pivot usa systemd soft-reboot, y el PID 1 de esta máquina es '$pid1'."
  ver=$(systemctl --version 2>/dev/null | awk 'NR == 1 {print $2}')
  ((${ver:-0} >= SYSTEMD_MIN)) || die "Hace falta systemd $SYSTEMD_MIN o más para soft-reboot (hay ${ver:-?})."
  virt=${HERMIT_VIRT:-$(systemd-detect-virt --vm 2>/dev/null || true)}
  if [[ -z $virt || $virt == none ]]; then
    PIVOT_METAL=1
    log_warn "Hardware real: no hay vuelta atrás si algo falla a mitad de camino."
    pivot_metal_checks
  else
    PIVOT_METAL=0
    log_ok "Máquina virtual detectada ($virt)"
  fi
}

# Lo que en una VM no importa y en una máquina de verdad sí
PIVOT_MIN_RAM_MB=3072   # el mini Arch (~1 GB) + lo que baja pacstrap antes de escribir al disco
pivot_metal_checks() {
  local ps=${HERMIT_SYSFS_POWER:-/sys/class/power_supply} d bat=0 ac=0 problem=""
  for d in "$ps"/*; do
    [[ -r $d/type ]] || continue
    # scope=Device: la batería de un periférico (mouse, teclado, auriculares), no la de la máquina
    [[ $(cat "$d/scope" 2>/dev/null) == Device ]] && continue
    case $(<"$d/type") in
      Battery) bat=1 ;;
      Mains | USB | USB_C | USB_PD) [[ $(cat "$d/online" 2>/dev/null) == 1 ]] && ac=1 ;;
    esac
  done
  if ((bat && !ac)); then problem="la notebook está a batería: enchufala (si se apaga a mitad de camino, no arranca nada)"; fi
  if ((${HOST_RAM_MB:-0} < PIVOT_MIN_RAM_MB)); then
    problem+="${problem:+; }hay ${HOST_RAM_MB:-0} MB de RAM libre y hacen falta $PIVOT_MIN_RAM_MB (cerrá programas)"
  fi
  if [[ -n ${SSH_CONNECTION:-} ]]; then
    log_warn "Estás por SSH: se corta al mudarse. Seguí el avance en la pantalla de la máquina."
  fi
  if [[ -n $problem ]]; then
    ((DRY_RUN)) && { log_warn "Sin --dry-run frenaría: $problem."; return 0; }
    die "Antes de mudarme: $problem."
  fi
  ((bat)) && log_ok "Notebook enchufada"
  log_ok "RAM libre: ${HOST_RAM_MB:-0} MB"
}

# Pide escribir MUDARME en la terminal (sin gum: funciona igual por ssh o consola)
pivot_confirm() {
  local typed
  echo >&2
  log_warn "Después de esto se terminan todos los programas y la máquina pasa a correr desde la RAM."
  log_warn "Se van a formatear: $(formatted_devices "$MOUNTS" "$WIPE_DISK")"
  local want=MUDARME host
  if [[ ${PIVOT_METAL:-0} == 1 ]]; then
    host=$(cat /proc/sys/kernel/hostname 2>/dev/null || echo maquina)
    want="MUDARME $host"
    log_warn "Es hardware real: la pantalla va a quedar con el avance de la instalación y al final te pregunta si reiniciar."
  fi
  printf 'Escribí %s para seguir: ' "$want" >&2
  read -r typed </dev/tty || typed=""
  [[ $typed == "$want" ]] || die "No coincide. No se tocó nada."
}

_unit() { write_file "$@"; }

# Todo lo que se arma en la RAM antes de mudarse
_pivot_build() {
  stage_build "$1"
  # Si falla la preparación, se desarma; después del soft-reboot ya no hay vuelta
  trap '_stage_on_exit' EXIT
  progress_step 5
  pivot_prepare
  trap - EXIT
}

# Ctrl+C a mitad de la preparación: que se entienda y que la terminal quede usable
_pivot_cut() {
  log_err "Se cortó antes de terminar (¿Ctrl+C?)." 2>>"$log"
  progress_stop fail
  log_err "Tus discos siguen como estaban. Registro: $log"
}

# Lo mismo con la pantalla de avance: la salida va a un registro
_pivot_build_tui() {
  local rc
  log=${HERMIT_PIVOT_LOG:-/run/hermit/pivot.log}   # sin local: la usa _pivot_cut al salir
  mkdir -p "$(dirname "$log")"
  : >"$log"
  trap '_pivot_cut' EXIT
  progress_start "preparando la mudanza a la RAM" /dev/tty "$log" \
    "Descargar el mini Arch" "Extraerlo en la RAM" "Preparar pacman" \
    "Instalar herramientas de disco" "Preparar la mudanza"
  # En un subshell y con +e afuera: así adentro sigue valiendo set -e y acá se ve el código
  set +e
  (set -e; _pivot_build "$1") >>"$log" 2>&1
  rc=$?
  set -e
  trap - EXIT
  if ((rc)); then
    progress_stop fail
    die "No me mudé: tus discos siguen como estaban. Registro: $log"
  fi
  progress_step 6   # todos los pasos terminados
  progress_stop run
}

# De hermit.env a la RAM: chequeos, confirmación, preparación y soft-reboot
run_pivot() { # run_pivot hermit.env
  local env_file=$1 errs
  detect_host
  read_env "$env_file"
  errs=$(validate_mounts "${MOUNTS:-}") || die "El hermit.env tiene un plan de discos inválido: ${errs//$'\n'/; }"
  pivot_check
  pivot_supported
  pivot_network
  ((DRY_RUN || ASSUME_YES)) || pivot_confirm
  ((DRY_RUN)) && log_info "Esto es lo que haría --pivot (no se ejecutó nada):"
  pivot_use_nextroot
  if ((!DRY_RUN)) && [[ -t 1 && -t 2 ]] && progress_available /dev/tty; then
    _pivot_build_tui "$env_file"
  else
    _pivot_build "$env_file"
  fi
  pivot_go
}

pivot_prepare() {
  local r=$STAGE_ROOT sd="$STAGE_ROOT/etc/systemd/system" kver mods
  log_info "Preparando el arranque del mini Arch…"

  # Los módulos del kernel que está corriendo: sin esto no se puede cargar ninguno más
  kver=$(uname -r)
  mods=${HERMIT_MODULES_DIR:-/usr/lib/modules/$kver}
  if [[ -d $mods ]]; then
    run mkdir -p "$r/usr/lib/modules"
    run cp -a "$mods" "$r/usr/lib/modules/$kver"
  else
    log_warn "No encontré $mods: el mini Arch no va a poder cargar módulos nuevos."
  fi

  # El systemd de adentro arma su propio /proc, /sys y /dev
  stage_unbind

  # Misma máquina: mismo machine-id, así no arranca como "primer inicio"
  [[ -r /etc/machine-id ]] && run cp /etc/machine-id "$r/etc/machine-id"
  run mkdir -p "$sd"
  run ln -sf /dev/null "$sd/systemd-firstboot.service"
  # Que nadie monte particiones solo (gpt-auto busca ESP y /home en el disco)
  run mkdir -p "$r/etc/systemd/system-generators"
  run ln -sf /dev/null "$r/etc/systemd/system-generators/systemd-gpt-auto-generator"
  run ln -sf /usr/lib/systemd/system/multi-user.target "$sd/default.target"

  # Red: DHCP con systemd-networkd + resolved (vienen con systemd), por cable o por Wi-Fi
  # (iwd se asocia a la red; la IP la pide networkd)
  [[ -n $WIFI_SSID ]] && wifi_stage_setup "$r" "$WIFI_SSID" "$WIFI_PSK"
  _unit "$r/etc/systemd/network/20-hermit.network" "[Match]
Name=en* eth* wl*

[Network]
DHCP=yes"
  run mkdir -p "$sd/multi-user.target.wants" "$sd/network-online.target.wants" "$sd/sockets.target.wants"
  run ln -sf /usr/lib/systemd/system/systemd-networkd.service "$sd/multi-user.target.wants/systemd-networkd.service"
  run ln -sf /usr/lib/systemd/system/systemd-networkd.socket "$sd/sockets.target.wants/systemd-networkd.socket"
  run ln -sf /usr/lib/systemd/system/systemd-networkd-wait-online.service "$sd/network-online.target.wants/systemd-networkd-wait-online.service"
  run ln -sf /usr/lib/systemd/system/systemd-resolved.service "$sd/multi-user.target.wants/systemd-resolved.service"
  run ln -sf /run/systemd/resolve/stub-resolv.conf "$r/etc/resolv.conf"

  _unit "$sd/hermit-stage2.service" "[Unit]
Description=Hermit: instalar desde la RAM
After=systemd-udevd.service systemd-udev-trigger.service network-online.target
Wants=systemd-udev-trigger.service network-online.target

[Service]
Type=oneshot
ExecStart=/opt/hermit/stage2
StandardOutput=journal+console
StandardError=journal+console
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target"
  run mkdir -p "$sd/multi-user.target.wants" "$sd/getty@tty2.service.d" "$sd/getty.target.wants"
  run ln -sf ../hermit-stage2.service "$sd/multi-user.target.wants/hermit-stage2.service"

  # Consola de rescate: root en tty2 sin contraseña (solo vive en la RAM)
  _unit "$sd/getty@tty2.service.d/autologin.conf" "[Service]
ExecStart=
ExecStart=-/usr/bin/agetty --autologin root --noclear %I \$TERM"
  run ln -sf /usr/lib/systemd/system/getty@.service "$sd/getty.target.wants/getty@tty2.service"
  # La tty1 es de stage2 (pantalla de avance y menú): que nadie pida usuario ahí
  run ln -sf /dev/null "$sd/getty@tty1.service"

  _unit "$r/etc/hermit/stage2.conf" "STAGE2_FINAL=${HERMIT_STAGE2_FINAL:-stay}
STAGE2_SERIAL=${HERMIT_STAGE2_SERIAL:-}
STAGE2_CMDLINE_EXTRA=\"${HERMIT_CMDLINE_EXTRA:-}\"
HERMIT_PLAIN=${HERMIT_PLAIN:-0}"
  ((DRY_RUN)) || log_ok "Arranque del mini Arch listo (stage2 + consola en tty2)"
}

pivot_go() {
  log_info "Mudándose a la RAM: systemctl soft-reboot"
  log_info "Seguí el progreso en esta pantalla o en la tty1. Consola de rescate en tty2 (Ctrl+Alt+F2)."
  run sync
  if [[ ${HERMIT_PIVOT_NO_REBOOT:-0} == 1 ]]; then
    log_warn "HERMIT_PIVOT_NO_REBOOT=1: no hago el soft-reboot (el stage queda listo en $STAGE_DIR)."
    return 0
  fi
  run systemctl soft-reboot
}
