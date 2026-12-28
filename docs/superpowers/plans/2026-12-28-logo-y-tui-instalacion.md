# Logo e instalación en modo TUI: plan

**Goal:** poner el logo y mostrar la instalación en una pantalla con pasos, avance y menú final.

**Architecture:** el trabajo escribe en un registro; un proceso aparte lee ese registro y un archivo de
estado, y redibuja la pantalla cada medio segundo. Si el que dibuja muere, la instalación sigue.

**Tech Stack:** bash, gum. **Spec:** `docs/superpowers/specs/2026-12-28-logo-y-tui-instalacion-design.md`

## Global Constraints

- Símbolos de CP437 y colores `1;36`/`1;35` cuando `TERM=linux`; si no, 117 y 204.
- Entra en 80×25 dejando 6 filas para el menú.
- Sin terminal, `--dry-run` o `HERMIT_PLAIN=1` → texto corrido.

## Review Focus

- Pantalla chica (menos de 60 columnas o 22 filas): sin logo, y ninguna línea se pasa del ancho.
- Registro con `\r`, colores o líneas larguísimas (curl, pacman): se muestra limpio y recortado.
- Falla antes del primer paso: igual se ve el motivo.
- gum ausente o roto en la RAM: menú numerado, sin bucle infinito.
- Falla a mitad de la preparación: se desarma el stage y la terminal queda usable.

### Task 1: el logo
Files: `lib/logo.sh`, `assets/*.svg`, `lib/ui.sh`, `lib/tui.sh`, `README.md`, `tests/run.sh`
- [x] Test: `logo_lines` da 7 líneas de 22 caracteres (sin color) y usa `1;36` con `TERM=linux`
- [x] `logo_lines`, `logo_beside texto…`; bienvenida con logo; SVG y README

### Task 2: la pantalla de avance
Files: `lib/progress.sh`, `tests/run.sh`
Produces: `progress_available tty`, `progress_start título tty registro paso…`, `progress_step n`,
`progress_stop ok|fail`, `progress_frame modo columnas filas ahora`, `progress_menu tty título opción…`
- [x] Tests de `progress_frame`: pasos, tiempos, barra, ancho, pantalla chica, limpieza del registro, falla
- [x] Implementar

### Task 3: `--pivot` y fin de las preguntas
Files: `hermit`, `lib/pivot.sh`, `lib/stage.sh`, `tests/stage.sh`
- [x] Tests: tty1 sin getty, `STAGE2_PLAIN` en stage2.conf
- [x] `run_pivot`, "Instalar ahora / Solo guardar"

### Task 4: `stage2`
Files: `stage2`, `lib/install.sh`
- [x] Pasos 1 a 5, pantalla final y menú; `--dry-run` igual que antes
- [x] Probar en una terminal de verdad (tmux y tty1)
- [ ] Instalación completa en VM (`tests/vm.sh`, necesita KVM)
