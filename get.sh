#!/usr/bin/env bash
# Instalador de una línea de Hermit:
#
#   curl -fsSL https://raw.githubusercontent.com/craozy/hermit/main/get.sh | sudo bash
#   curl -fsSL .../get.sh | bash -s -- --dry-run      # para probar sin root y sin riesgo
#
# Baja gum (si no está) y Hermit a una carpeta temporal y lo corre con la terminal.
# Solo necesita curl, tar y sha256sum.
set -Eeuo pipefail

HERMIT_REPO=${HERMIT_REPO:-craozy/hermit}
HERMIT_REF=${HERMIT_REF:-main}
GUM_VERSION=${GUM_VERSION:-2.0.2}
# HERMIT_SRC=/ruta/al/repo usa una copia local en vez de bajarla (para desarrollo)

say() { printf '\e[36m%s\e[0m\n' "$*" >&2; }
die() { printf '\e[31m✗ %s\e[0m\n' "$*" >&2; exit 1; }

for c in curl tar sha256sum; do
  command -v "$c" >/dev/null || die "Falta '$c'."
done

tmp=$(mktemp -d -t hermit.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

# ── gum ──
if ! command -v gum >/dev/null || [[ ${HERMIT_FORCE_GUM_DOWNLOAD:-0} == 1 ]]; then
  case $(uname -m) in
    x86_64) arch=x86_64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "No hay gum para la arquitectura $(uname -m)." ;;
  esac
  name="gum_${GUM_VERSION}_Linux_${arch}"
  base="https://github.com/charmbracelet/gum/releases/download/v${GUM_VERSION}"
  say "Bajando gum $GUM_VERSION…"
  curl -fsSL "$base/$name.tar.gz" -o "$tmp/gum.tar.gz"
  curl -fsSL "$base/checksums.txt" -o "$tmp/checksums.txt"
  (cd "$tmp" && grep " $name.tar.gz\$" checksums.txt | sed "s|$name.tar.gz|gum.tar.gz|" | sha256sum -c --quiet -) ||
    die "El checksum de gum no coincide. No sigo."
  mkdir -p "$tmp/gum"
  tar -xzf "$tmp/gum.tar.gz" -C "$tmp/gum" --strip-components=1
  mkdir -p "$tmp/bin"
  install -m 755 "$tmp/gum/gum" "$tmp/bin/gum"
  export PATH="$tmp/bin:$PATH"
fi

# ── hermit ──
if [[ -n ${HERMIT_SRC:-} ]]; then
  src=$HERMIT_SRC
else
  say "Bajando Hermit ($HERMIT_REPO@$HERMIT_REF)…"
  mkdir -p "$tmp/hermit"
  curl -fsSL "https://github.com/$HERMIT_REPO/archive/$HERMIT_REF.tar.gz" |
    tar -xz -C "$tmp/hermit" --strip-components=1
  src=$tmp/hermit
fi

# Con curl | bash, la entrada estándar es el script: gum necesita leer el teclado.
# -r /dev/tty no alcanza: sin terminal de control existe pero no se puede abrir.
if { exec 3</dev/tty; } 2>/dev/null; then
  "$src/hermit" "$@" <&3
else
  "$src/hermit" "$@"
fi
