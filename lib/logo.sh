# shellcheck shell=bash
# El logo de Hermit: un cangrejo ermitaño de píxeles. S = caparazón, B = cuerpo.
# assets/logo.svg es esta misma grilla. En la terminal, cada carácter muestra dos píxeles
# (medios bloques ▀ ▄ █), que también existen en la consola de texto (tty1).

# La primera fila vacía hace que caparazón y patas nunca compartan un carácter
readonly LOGO_GRID=(
  "......................"
  ".....SSSSSS..........."
  "...SSSSSSSSSS........."
  "..SSS......SSS........"
  ".SSS.SSSSSS.SSS.B.B..."
  ".SS.SSS..SSS.SS.B.B..."
  ".SS.SS.SS.SS.SS.B.B.BB"
  ".SS.SS.SSSSS.SSBBBB.B."
  ".SS.SSS.SSS.SSSBBBBBB."
  ".SSS.......SSSSBBBB.BB"
  "..SSSSSSSSSSSSBBBBB..."
  "...SSSSSSSSSS.BBBB...."
  "...BB..BB..BB..BB....."
  "..BB..BB..BB..BB......"
)

# Colores de Hermit como secuencia de escape. La consola de texto (TERM=linux) tiene 16
# colores: ahí van el celeste y el rosa más parecidos.
color() { # color celeste|rosa|gris|negrita|no
  [[ -z ${NO_COLOR:-} ]] || return 0
  local c
  case $1 in
    celeste) c='1;36'; [[ ${TERM:-linux} == linux ]] || c='38;5;117' ;;
    rosa) c='1;35'; [[ ${TERM:-linux} == linux ]] || c='38;5;204' ;;
    gris) c='1;30'; [[ ${TERM:-linux} == linux ]] || c='38;5;245' ;;
    negrita) c=1 ;;
    *) c=0 ;;
  esac
  printf '\e[%sm' "$c"
}

# Imprime las 7 líneas del logo, de 22 caracteres cada una
logo_lines() {
  local y x up down cell prev line s b off
  s=$(color celeste) b=$(color rosa) off=$(color no)
  for ((y = 0; y < ${#LOGO_GRID[@]}; y += 2)); do
    line="" prev=""
    for ((x = 0; x < 22; x++)); do
      up=${LOGO_GRID[y]:x:1} down=${LOGO_GRID[y + 1]:x:1}
      case $up$down in
        ..) line+=" "; continue ;;
        .?) cell=▄ ;;
        ?.) cell=▀ ;;
        *) cell=█ ;;
      esac
      [[ $up == . ]] && up=$down
      if [[ $up != "$prev" ]]; then
        line+=$off
        if [[ $up == S ]]; then line+=$s; else line+=$b; fi
        prev=$up
      fi
      line+=$cell
    done
    printf '%s%s\n' "$line" "$off"
  done
}

# El logo con "hermit" y una línea de texto al costado
logo_beside() { # logo_beside "texto"
  local i=0 line
  while IFS= read -r line; do
    case $i in
      2) line+="  $(color negrita)hermit$(color no)" ;;
      3) line+="  $(color gris)$1$(color no)" ;;
    esac
    printf ' %s\n' "$line"
    i=$((i + 1))
  done < <(logo_lines)
}
