# shellcheck shell=bash
# Envoltorios de gum con los colores de Hermit (celeste 117, rosa 204).

export GUM_CHOOSE_HEADER_FOREGROUND=117 GUM_CHOOSE_CURSOR_FOREGROUND=204
export GUM_CHOOSE_SELECTED_FOREGROUND=204 GUM_CHOOSE_CURSOR="❯ "
export GUM_INPUT_HEADER_FOREGROUND=117 GUM_INPUT_PROMPT_FOREGROUND=204
export GUM_INPUT_CURSOR_FOREGROUND=204 GUM_INPUT_PROMPT="❯ "
export GUM_FILTER_HEADER_FOREGROUND=117 GUM_FILTER_INDICATOR_FOREGROUND=204
export GUM_CONFIRM_PROMPT_FOREGROUND=117 GUM_CONFIRM_SELECTED_BACKGROUND=204

# Pantalla nueva con el logo grande (bienvenida y mudanza)
ui_welcome() {
  [[ ${HERMIT_NO_CLEAR:-0} == 1 ]] || clear
  logo_beside "$1"
  if ((DRY_RUN)); then gum style --foreground 204 "  modo prueba (--dry-run): no se borra nada"; fi
  echo
}

# Se llama casi siempre dentro de $(...), que es un subshell: por eso además de
# salir le avisa al proceso principal ($$ sigue siendo el PID de hermit).
ui_abort() {
  echo >&2
  log_warn "Cancelado. No se tocó nada."
  kill -USR1 "$$" 2>/dev/null
  exit 130
}

# Pantalla nueva con el título en un recuadro
ui_header() {
  [[ ${HERMIT_NO_CLEAR:-0} == 1 ]] || clear
  gum style --border rounded --border-foreground 117 --padding "0 2" \
    "$(gum style --bold "hermit") $(gum style --faint "· $1")"
  if ((DRY_RUN)); then gum style --foreground 204 "  modo prueba (--dry-run): no se borra nada"; fi
  echo
}

ui_text()  { gum style "$@"; }
ui_faint() { gum style --faint "$@"; }
ui_warn()  { gum style --foreground 204 "⚠ $*"; }
ui_ok()    { gum style --foreground 117 "✓ $*"; }

# ui_choose "pregunta" "texto visible<TAB>valor" ...  → imprime el valor elegido
ui_choose() {
  local header=$1
  shift
  gum choose --header "$header" --label-delimiter $'\t' "$@" || ui_abort
}

# ui_input "pregunta" [valor inicial] [placeholder]
ui_input() {
  gum input --header "$1" --value "${2:-}" --placeholder "${3:-}" || ui_abort
}

ui_password() {
  gum input --password --header "$1" --placeholder "••••••••" || ui_abort
}

# Devuelve 0 si dice que sí, 1 si dice que no. Ctrl+C cancela todo.
ui_confirm() {
  local rc=0
  gum confirm --affirmative "${2:-Sí}" --negative "${3:-No}" "$1" || rc=$?
  ((rc == 130)) && ui_abort
  return "$rc"
}

ui_pause() {
  gum input --header "${1:-Enter para seguir}" --placeholder "" >/dev/null || ui_abort
}
