# shellcheck shell=bash
# La pantalla de avance: logo, pasos con su tiempo, barra y las últimas líneas del registro.
#
# El trabajo escribe en un registro (PROGRESS_LOG) y anota cada paso en PROGRESS_STATE. Un
# proceso aparte lee esos dos archivos y redibuja la terminal cada medio segundo: si ese
# proceso se muere, la instalación sigue igual.
#
#   progress_start "instalando Arch" /dev/tty1 registro.log "Paso uno" "Paso dos"
#   progress_step 1; …; progress_step 2; …
#   PROGRESS_NAME="Arch Linux"; progress_stop ok        (o fail)
#
# Tiene que verse en la consola de texto, que solo trae los símbolos de CP437: √ ► · ░ █ ─ sí;
# ✓ ✗ ⚠ … no. HERMIT_PLAIN=1 la apaga y queda el texto corrido.

PROGRESS_STEPS=() PROGRESS_SUMMARY=()
PROGRESS_TITLE="" PROGRESS_NAME="" PROGRESS_TTY="" PROGRESS_LOG="" PROGRESS_STATE="" PROGRESS_PID=""
readonly PROGRESS_BAR=40    # ancho de la barra
readonly PROGRESS_MENU=6    # filas que se dejan libres para el menú del final

# ¿Se puede dibujar en esta terminal?
progress_available() { # progress_available /dev/tty1
  [[ ${HERMIT_PLAIN:-0} != 1 && -c $1 ]] || return 1
  { stty size <"$1" >/dev/null; } 2>/dev/null
}

progress_time() { # segundos → 4:12 o 1:02:05
  local s=$1
  ((s < 0)) && s=0
  if ((s >= 3600)); then printf '%d:%02d:%02d' $((s / 3600)) $((s % 3600 / 60)) $((s % 60))
  else printf '%d:%02d' $((s / 60)) $((s % 60)); fi
}

# Saca colores y otros controles, y cambia los símbolos que la consola no tiene
_progress_clean() {
  sed -E 's/\r+$//; s/.*\r//; s/\x1b\[[0-9;?]*[A-Za-z]//g; s/\t/  /g; s/[[:cntrl:]]//g
    s/✓/√/g; s/✗/x/g; s/⚠/!/g; s/…/.../g; s/—/-/g; /^[[:space:]]*$/d'
}

# Las últimas n líneas del registro
_progress_tail() { # _progress_tail n
  (($1 > 0)) && [[ -r $PROGRESS_LOG ]] || return 0
  tail -c 8192 "$PROGRESS_LOG" 2>/dev/null | _progress_clean | tail -n "$1"
}

# Por qué se frenó: el último ✗ que no sea un aviso general
_progress_reason() {
  local r=""
  [[ -r $PROGRESS_LOG ]] && r=$(grep -a '✗ ' "$PROGRESS_LOG" | grep -avE 'HERMIT-STAGE2|Falló el armado' | tail -n 1 | _progress_clean | sed 's/^x //')
  echo "${r:-Se frenó sin explicar por qué: mirá el registro.}"
}

# Las líneas justo antes de la falla: dicen más que la limpieza y el diagnóstico de después
_progress_before_fail() { # _progress_before_fail n motivo
  (($1 > 0)) && [[ -r $PROGRESS_LOG ]] || return 0
  tail -c 65536 "$PROGRESS_LOG" | sed '/HERMIT-STAGE2: FALLÓ/,$d; /Falló el armado/,$d' |
    _progress_clean | { grep -vxF "x $2" || true; } | tail -n "$1"
}

# Una pantalla entera. Lee PROGRESS_*; no guarda nada.
progress_frame() { # progress_frame run|ok|fail columnas filas ahora
  local mode=$1 cols=$2 rows=$3 now=$4 LC_ALL=C.UTF-8
  local -a at=()
  local n t cur=0 total=${#PROGRESS_STEPS[@]} used=0 i title=$PROGRESS_TITLE
  local on hot dim bold off eol=$'\e[K\n'
  on=$(color celeste) hot=$(color rosa) dim=$(color gris) bold=$(color negrita) off=$(color no)
  if [[ -r $PROGRESS_STATE ]]; then
    while read -r n t; do at[n]=$t; cur=$n; done <"$PROGRESS_STATE"
  fi
  case $mode in
    ok) title="$PROGRESS_NAME, listo en $(progress_time $((now - ${at[1]:-now})))" ;;
    fail) title="se frenó antes de terminar" ;;
  esac

  if ((cols >= 60 && rows >= 22)); then
    title=${title:0:cols - 27}
    while IFS= read -r n; do printf '%s%s' "$n" "$eol"; done < <(logo_beside "$title")
    used=8
  else
    printf ' %shermit%s %s%s%s%s' "$bold" "$off" "$dim" "${title:0:cols - 10}" "$off" "$eol"
    used=2
  fi
  printf '%s' "$eol"

  if [[ $mode == ok ]]; then
    for n in "${PROGRESS_SUMMARY[@]}"; do printf ' %s√%s %s%s' "$on" "$off" "${n:0:cols - 5}" "$eol"; done
    return 0
  fi

  local mark name took
  for ((i = 1; i <= total; i++)); do
    name=${PROGRESS_STEPS[i - 1]} took=""
    name=${name:0:cols - 14}
    if ((i <= cur)); then took=$(progress_time $((${at[i + 1]:-now} - ${at[i]:-now}))); fi
    if ((i < cur)); then mark="$on√$off $name"
    elif ((i > cur)); then mark="$dim· $name$off"
    elif [[ $mode == fail ]]; then mark="${hot}x $name$off"
    else mark="$hot►$off $bold$name$off"; fi
    [[ -z $took ]] || printf -v took '%*s%s%s%s' $((cols < 60 ? 1 : 32 - ${#name})) '' "$dim" "$took" "$off"
    printf ' %s%s%s' "$mark" "$took" "$eol"
  done
  printf '%s' "$eol"
  used=$((used + total + 1))

  if [[ $mode == fail ]]; then
    n=$(_progress_reason)
    printf ' %s%s%s%s' "$hot" "${n:0:cols - 2}" "$off" "$eol"
    while IFS= read -r t; do
      printf ' %s%s%s%s' "$dim" "${t:0:cols - 2}" "$off" "$eol"
    done < <(_progress_before_fail $((rows - used - PROGRESS_MENU - 2)) "$n")
    return 0
  else
    local bar=$((cols - 14 < PROGRESS_BAR ? cols - 14 : PROGRESS_BAR)) full done=$((cur > 0 ? cur - 1 : 0))
    full=$((bar * done / total))
    printf -v n '%*s' "$full" ''; printf -v t '%*s' $((bar - full)) ''
    printf ' %s%s%s%s%s  %d de %d%s' "$on" "${n// /█}" "$dim" "${t// /░}" "$off" "$done" "$total" "$eol"
    used=$((used + 1))
  fi

  # Lo que sobra de pantalla, para el registro: un renglón vacío, el título y las líneas
  local free=$((rows - used - 3))
  ((free > 12)) && free=12
  ((free > 0)) || return 0
  printf -v n '%*s' $((cols < 60 ? cols - 20 : 40)) ''
  printf '%s %s─ últimas líneas %s%s%s' "$eol" "$dim" "${n// /─}" "$off" "$eol"
  while IFS= read -r n; do
    printf ' %s%s%s%s' "$dim" "${n:0:cols - 2}" "$off" "$eol"
  done < <(_progress_tail "$free")
}

_progress_draw() { # _progress_draw modo
  local rows cols frame
  read -r rows cols < <(stty size <"$PROGRESS_TTY" 2>/dev/null) || true
  ((${rows:-0} > 0 && ${cols:-0} > 0)) || { rows=25 cols=80; }
  frame=$(progress_frame "$1" "$cols" "$rows" "$(date +%s)")
  # Se dibuja encima de lo anterior, sin borrar antes: así no parpadea
  printf '\e[H%s\e[K\n\e[J' "$frame" >"$PROGRESS_TTY"
}

progress_start() { # progress_start título terminal registro paso…
  PROGRESS_TITLE=$1 PROGRESS_TTY=$2 PROGRESS_LOG=$3
  shift 3
  PROGRESS_STEPS=("$@")
  PROGRESS_STATE=$PROGRESS_LOG.pasos
  : >"$PROGRESS_STATE"
  printf '\e[?25l\e[2J' >"$PROGRESS_TTY" || true
  (
    set +e
    trap - EXIT ERR USR1
    trap 'exit 0' TERM
    # Si el principal desaparece, este también
    while kill -0 "$$" 2>/dev/null; do
      _progress_draw run
      sleep 0.5
    done
  ) </dev/null >/dev/null 2>&1 &
  PROGRESS_PID=$!
}

# Empieza el paso n. Sin pantalla de avance no hace nada.
progress_step() {
  [[ -n $PROGRESS_STATE ]] || return 0
  echo "$1 $(date +%s)" >>"$PROGRESS_STATE" || true
}

# Termina: deja dibujada la pantalla final y devuelve el cursor
progress_stop() { # progress_stop ok|fail
  if [[ -n $PROGRESS_PID ]]; then
    kill "$PROGRESS_PID" 2>/dev/null || true
    wait "$PROGRESS_PID" 2>/dev/null || true
    PROGRESS_PID=""
  fi
  [[ -n $PROGRESS_TTY ]] || return 0
  { printf '\e[0m\e[2J'; _progress_draw "$1"; printf '\e[?25h'; } >"$PROGRESS_TTY" 2>/dev/null || true
}

# Menú en una terminal. Imprime el valor elegido; devuelve error si no se puede preguntar.
progress_menu() { # progress_menu terminal "pregunta" "texto<TAB>valor"…
  local tty=$1 header=$2 i n
  shift 2
  if [[ ${PROGRESS_GUM:-} != no ]] && command -v gum >/dev/null; then
    GUM_CHOOSE_HEADER_FOREGROUND=14 GUM_CHOOSE_CURSOR_FOREGROUND=13 GUM_CHOOSE_SELECTED_FOREGROUND=13 \
      gum choose --cursor " ► " --header " $header" --no-show-help --label-delimiter $'\t' "$@" <"$tty" 2>"$tty" && return 0
  fi
  # Sin gum (o si falló): números
  { echo; echo " $header"; for ((i = 1; i <= $#; i++)); do echo "  $i) ${!i%%$'\t'*}"; done; } >&2
  while printf ' Número: ' >&2 && read -r n; do
    if [[ $n =~ ^[1-9]$ ]] && ((n <= $#)); then echo "${!n#*$'\t'}"; return 0; fi
  done <"$tty"
  return 1
}
