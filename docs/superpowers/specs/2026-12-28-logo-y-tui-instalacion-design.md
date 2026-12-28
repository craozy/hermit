# Logo e instalación en modo TUI

**Para qué:** que Hermit tenga identidad y que la instalación se siga en una pantalla clara, no en
texto corrido. Aprobado: logo A y las tres pantallas (instalando, listo, falla).

## Qué cambia

- **Logo "Ermitaño pixel"**: cangrejo de 22×13 píxeles, caparazón celeste y cuerpo rosa. La misma
  grilla se dibuja en la terminal (medios bloques) y en los SVG de `assets/`: color, negro, blanco,
  versión chica (16 px) y con el nombre. Va en el README y en la bienvenida.
- **Instalando**: logo, pasos con su tiempo, barra "2 de 5" y las últimas líneas del registro.
  Se usa en la preparación (`--pivot`) y en `stage2`, en la tty1.
- **Al terminar**: menú para reiniciar, abrir una consola o ver el registro.
- **Si falla**: qué paso, por qué, y un menú con registro, consola de rescate y reiniciar.
- **Fin de las preguntas**: "Instalar ahora" o "Solo guardar". Se mantiene escribir `MUDARME`.

## Límites

- La consola de texto (tty1) solo tiene los símbolos de CP437 y 16 colores: nada de `✓ ✗ ⚠ …`.
- Sin terminal, con `--dry-run` o con `HERMIT_PLAIN=1`: texto corrido como hasta ahora.
- La TUI nunca puede frenar la instalación: si no puede dibujar, la instalación sigue.
- Todo queda en un archivo: `/run/hermit/pivot.log` y `/run/hermit/stage2.log`.
- `HERMIT_STAGE2_FINAL=poweroff|reboot` no muestra menú (lo usa `tests/vm.sh`).

## Alternativas

- **bash + gum (elegida)**: ya se usan y ya viajan a la RAM.
- **dialog/whiptail**: otro paquete para bajar y otra estética.
- **Un binario propio (Go/Rust)**: más vistoso, pero hay que compilarlo y distribuirlo.

## Fuera de alcance

Manual de marca, mockups y cambios en lo que se instala.
