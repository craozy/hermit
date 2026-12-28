# shellcheck shell=bash
# Mensajes a la terminal. Todo va a stderr para no ensuciar lo que se captura con $(...).

_c() { [[ -t 2 && -z ${NO_COLOR:-} ]] && printf '\e[%sm' "$1"; }

log_info() { printf '%s%s%s\n' "$(_c 36)" "$*" "$(_c 0)" >&2; }
log_ok()   { printf '%s✓%s %s\n' "$(_c 36)" "$(_c 0)" "$*" >&2; }
log_warn() { printf '%s⚠ %s%s\n' "$(_c 35)" "$*" "$(_c 0)" >&2; }
log_err()  { printf '%s✗ %s%s\n' "$(_c 31)" "$*" "$(_c 0)" >&2; }

die() {
  log_err "$*"
  exit 1
}

# Escribe un archivo, o con DRY_RUN=1 muestra qué escribiría. write_file ruta contenido [modo]
write_file() {
  if ((${DRY_RUN:-0})); then
    printf '  $ cat > %s\n' "$1"
    sed 's/^/      /' <<<"$2"
  else
    mkdir -p "$(dirname "$1")"
    printf '%s\n' "$2" >"$1"
    [[ -z ${3:-} ]] || chmod "$3" "$1"
  fi
}

# Corre un comando, o con DRY_RUN=1 solo lo muestra. Para todo lo que cambia el sistema.
run() {
  if ((${DRY_RUN:-0})); then
    printf '  $'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}
