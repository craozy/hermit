<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/logo-name-dark.svg">
    <img src="assets/logo-name-light.svg" alt="Hermit" width="420">
  </picture>
</h1>

Cambiá de caparazón: reemplazá tu Linux por **Arch**, **CachyOS** u **Omarchy** desde la
terminal, sin ISO ni pendrive. Hermit pregunta todo con una TUI hecha con
[gum](https://github.com/charmbracelet/gum), se muda a la RAM con `pivot_root` y desde ahí
reinstala el disco, con Limine y dual boot con Windows.

> **Estado: hito 8 terminado.** La TUI está completa, detecta Secure Boot, BitLocker, LUKS y en qué ESP
> está el cargador de Windows y escribe `hermit.env`. `--pivot` se muda a la RAM, formatea
> según el plan e **instala Arch, CachyOS u Omarchy con Limine** (con la entrada de Windows si
> hay), opcionalmente con la raíz cifrada con LUKS2. Las tres distros están probadas de punta a
> punta en una VM UEFI, con y sin cifrado, y también con Secure Boot firmado con claves
> propias. `--pivot` ya corre en hardware real, con red por cable o por Wi-Fi.
> **En hardware real todavía no se probó:** la primera vez, hacelo con backup.

## Ver qué detecta

```bash
./hermit --detect
```

Sin root y sin preguntas: muestra el firmware, Secure Boot, los discos con el rol de cada
partición (ESP, Windows, BitLocker, LUKS, recuperación…), en qué ESP está el cargador de Windows
y los avisos. Con `sudo` además puede montar en solo lectura las ESP que no están montadas.

## Probarlo

```bash
./hermit --dry-run
```

Sin root y sin riesgo: hace todas las preguntas, guarda la configuración en
`$XDG_RUNTIME_DIR/hermit/hermit.env` y muestra los comandos que se correrían sobre los discos.

Con una línea, sin descargar nada antes:

```bash
curl -fsSL https://install.craozy.dev/hermit | bash -s -- --dry-run
```

Para instalar de verdad es el mismo comando con `sudo` y sin `--dry-run`. Reinstala el disco: hacé un
backup antes.

```bash
curl -fsSL https://install.craozy.dev/hermit | sudo bash
```

`get.sh` baja gum (si no está, verificando el checksum) y Hermit a una carpeta temporal, y lo
corre conectado a `/dev/tty` para que gum pueda leer el teclado aunque el script venga por un pipe.

Para probar con otros discos sin tocar los tuyos:

```bash
HERMIT_LSBLK_FILE=tests/fixtures/dualboot.lsblk ./hermit --dry-run
```

Un caso con BitLocker, LUKS, dos ESP y Secure Boot activado:

```bash
F=tests/fixtures
HERMIT_LSBLK_FILE=$F/bitlocker.lsblk HERMIT_EFIBOOTMGR_FILE=$F/efibootmgr-bitlocker.txt \
HERMIT_EFIVARS_DIR=$F/efivars-sb-on ./hermit --dry-run
```

## La pantalla de avance

Al terminar las preguntas podés elegir **Instalar ahora** o **Solo guardar** (para seguir después
con `--pivot`). La preparación y la instalación se siguen en una pantalla con los pasos, el tiempo
de cada uno y las últimas líneas del registro:

```
 √ Liberar los discos              0:03
 √ Particionar y formatear         0:06
 ► Instalar paquetes               4:12
 · Configurar el sistema
 · Instalar el arranque (Limine)

 ████████████████░░░░░░░░░░░░░░░░░░░░░░░░  2 de 5
```

Al final hay un menú para reiniciar, abrir una consola de root o ver el registro. Si algo falla,
dice en qué paso y por qué, con el mismo menú. El registro completo queda en
`/run/hermit/pivot.log` (la preparación) y `/run/hermit/stage2.log` (la instalación).

Con `HERMIT_PLAIN=1`, o si no hay terminal, se ve el texto corrido.

## El sistema en RAM

```bash
./hermit --dry-run --stage --config "$XDG_RUNTIME_DIR/hermit/hermit.env"   # muestra los comandos
sudo ./hermit --stage --config "$XDG_RUNTIME_DIR/hermit/hermit.env" --shell
```

`--stage` lee un `hermit.env` ya generado y:

1. monta un tmpfs de 2 GB en `/run/hermit/stage` (con `STAGE_SIZE=3G` se cambia);
2. descarga `archlinux-bootstrap-x86_64.tar.zst` (~120 MB) del mirror de Arch, verifica el
   sha256 y, si el host tiene el llavero de Arch, también la firma;
3. lo extrae en la RAM, y copia ahí Hermit, gum y `hermit.env`;
4. monta `/proc`, `/sys` y `/dev`, prepara el llavero de pacman y comprueba que `pacman`
   corre adentro del chroot;
5. lo desarma (o lo deja montado con `--keep`; `--shell` abre una shell adentro).

Si algo falla en el medio, desarma todo antes de salir. No toca ningún disco: si cortás la luz,
la RAM se vacía y tu sistema sigue como estaba.

## La mudanza a la RAM y la instalación

```bash
sudo ./hermit --pivot --config "$XDG_RUNTIME_DIR/hermit/hermit.env"
```

Antes de tocar nada comprueba que la máquina arranque en UEFI, que Secure Boot esté apagado o
que se vaya a firmar (con el firmware en Setup Mode) y que `hermit.env` tenga usuario,
contraseña y nombre de la máquina. En hardware real, además: que una notebook esté
enchufada, que haya al menos 3 GB de RAM libre, y avisa si estás por SSH (se corta al
mudarse). La confirmación pasa a ser `MUDARME <nombre-de-la-máquina>`.

**Red.** Si la ruta por defecto sale por una placa Wi-Fi, Hermit toma la red y la clave de
NetworkManager (o de iwd) antes de mudarse y le suma `iwd` al mini Arch, que se vuelve a
conectar solo: `soft-reboot` no reinicia el kernel, así que la placa sigue con su driver y su
firmware. La clave queda en un archivo 600 en la RAM y no se muestra. Si la red es
empresarial (802.1X) o la clave vive en el llavero de tu usuario, frena antes y pide cable.

1. Arma el stage como `--stage`, pero en `/run/nextroot`, y le suma `gptfdisk`, `dosfstools`
   y `e2fsprogs`, y los módulos del kernel que está corriendo.
2. Le agrega `hermit-stage2.service`, red por DHCP (`systemd-networkd` + `resolved`), una
   consola de root en tty2 y apaga lo que podría montar discos solo
   (`systemd-gpt-auto-generator`) o frenar el arranque (`systemd-firstboot`).
3. Pide escribir `MUDARME` y hace `systemctl soft-reboot`: systemd termina todos los procesos,
   pasa a usar el tmpfs como `/` y arranca el systemd del mini Arch, sin reiniciar el kernel.
4. Desde la RAM, `stage2` libera los discos del plan (swap, montajes viejos y mappers de LUKS),
   comprueba que nadie los use, borra las firmas viejas (`wipefs -a`), particiona, formatea,
   verifica los UUID nuevos y monta todo en `/mnt`.
5. Instala (`lib/install.sh`): `pacstrap` con los paquetes del perfil, `genfstab -U`, nombre,
   zona horaria, idioma y teclado, el usuario en `wheel` con sudo (root queda bloqueado), el
   `post_install` del perfil, y Limine en la ESP: `EFI/limine/BOOTX64.EFI`, `limine.conf` con
   el kernel y Windows, la entrada en el firmware (`efibootmgr`) y la ruta de respaldo
   `EFI/BOOT/BOOTX64.EFI` si está libre (en una ESP compartida con Windows no la pisa).
6. Desmonta `/mnt` y muestra el menú final en la tty1 (o apaga/reinicia solo, según
   `HERMIT_STAGE2_FINAL`).

Para probarlo en una VM:

```bash
sudo pacman -S qemu-base
tests/vm.sh                      # Arch
tests/vm.sh --distro cachyos
tests/vm.sh --distro omarchy     # baja varios GB, tarda bastante más
tests/vm.sh --luks               # con la raíz cifrada (se combina con --distro)
tests/vm.sh --secureboot         # OVMF con Secure Boot en Setup Mode: firma y exige firmas
```

`tests/vm.sh` baja la imagen oficial de Arch para VMs (~485 MB) y el bootstrap (~122 MB) a
`~/.cache/hermit` (pregunta antes y verifica los sha256), arranca una VM descartable con KVM y
UEFI (OVMF), le pasa Hermit por SSH y corre `--pivot` con un plan que **formatea la raíz y la
ESP que la VM está usando** e instala Arch. stage2 copia su salida al puerto serie y apaga la
VM. Después el test:

- lee el disco desde afuera: la raíz tiene que tener el sistema de archivos de la distro y un
  UUID nuevo;
- vuelve a arrancar la VM desde el disco, con la NVRAM que quedó: Limine → Arch nuevo;
- entra por la consola serie con el usuario y la contraseña de `hermit.env` y revisa nombre,
  raíz, `/boot` vfat, fstab, zona horaria, idioma, sudo, root bloqueado, NetworkManager y la
  entrada de Limine en el firmware. Con `--distro` suma lo propio: kernel y repos de CachyOS;
  paquetes `omarchy` y `omarchy-boot`, raíz en `@`, snapper y la entrada de `limine-entry-tool`.

Arch tarda unos 10 minutos (la mayor parte es `pacstrap`). Último resultado con Arch: 25 de 25
chequeos. CachyOS también pasó todos (kernel `linux-cachyos`, los 4 repos de x86-64-v4 en
`pacman.conf` y `pacman -Sl cachyos` andando). Omarchy también: raíz btrfs en `@` con los 5 montajes en fstab, `omarchy` y
`omarchy-boot`, snapper y la entrada de `limine-entry-tool`. Tarda unos 10 minutos más que
Arch por la cantidad de paquetes.

## Secure Boot

Con Secure Boot hay dos caminos: apagarlo en el firmware, o que Hermit **firme con claves
propias** (`sbctl`). Para eso el firmware tiene que estar en **Setup Mode** (en el firmware:
borrar las claves de Secure Boot, a veces "Reset to Setup Mode" o "Clear Secure Boot keys").

- Desde la RAM: `sbctl create-keys` y `sbctl enroll-keys -m`. La `-m` mantiene las claves de
  Microsoft, así que Windows y las ROM de las placas de video siguen arrancando.
- Arch y CachyOS arrancan con un **UKI** (`/boot/EFI/Linux/hermit-<kernel>.efi`: kernel,
  imagen de arranque y línea del kernel en un solo `.efi`), que Limine carga con
  `protocol: efi` y el firmware verifica. Omarchy ya arranca así.
- Se firman Limine y los UKI con `sbctl sign -s`: quedan anotados, y los ganchos de pacman y
  de mkinitcpio de sbctl los vuelven a firmar en cada actualización.
- Probado en la VM con las tres distros (CachyOS, además, con la raíz cifrada): después de
  instalar, Secure Boot queda exigiendo firmas y el sistema nuevo arranca igual. En Omarchy,
  su `limine-entry-tool` ya firma Limine con sbctl cuando encuentra las claves.

## Cifrado (LUKS2)

- Cubre la raíz. Con cifrado, el plan solo puede tener `/` (formateada) y `/boot`: un `/home`
  o un swap aparte quedarían sin cifrar, y `--pivot` se niega.
- La clave viaja en `hermit.env`, que por defecto vive en `/run` (RAM) con permisos 600. En
  stage2 pasa a un archivo temporal en la RAM para `cryptsetup` y no se escribe en el disco.
- stage2 hace `cryptsetup luksFormat` y `open` (como `hermit-root`) y recién ahí el mkfs, con
  los subvolúmenes si es btrfs. El fstab queda con el UUID del sistema de archivos de adentro.
- Para que el sistema nuevo pida la clave al encender: Arch y CachyOS suman el hook
  `sd-encrypt` a mkinitcpio y arrancan con `rd.luks.name=<UUID>=root`; Omarchy ya trae el
  hook `encrypt` y arranca con `cryptdevice=UUID=<UUID>:root`.
- `/boot` (la ESP) no se cifra: ahí están el kernel y la imagen de arranque.
- Probado en la VM con Arch (`sd-encrypt`) y Omarchy (`encrypt`): pide la clave al encender,
  la raíz queda sobre LUKS y todo lo demás pasa igual. En Omarchy la prueba apaga su splash
  (`plymouth.enable=0`) para ver el pedido de la clave por la consola serie; en una pantalla
  real lo pide el splash de Omarchy.
- Si un mirror se cuelga, `pacstrap` y la tanda grande de Omarchy se reintentan hasta 3 veces.

## Las distros

| | Arch | CachyOS | Omarchy |
|---|---|---|---|
| Raíz | ext4 | ext4 | btrfs: `@`, `@home`, `@log`, `@pkg` (`compress=zstd:1,noatime`) |
| Kernel | `linux` | `linux-cachyos` | `linux-omarchy` |
| Repos extra | — | los de CachyOS según la CPU (x86-64-v4, v3 o solo `[cachyos]`) | `[omarchy]` |
| Llave | — | `F3B607488DB35A47` del keyserver | `keys/omarchy.gpg`, verificada por huella |
| Escritorio | ninguno | ninguno | Hyprland y todo Omarchy |
| Limine | `limine.conf` de Hermit | `limine.conf` de Hermit | `omarchy-boot`: `limine-entry-tool` + snapshots de snapper |

- **CachyOS** hace lo mismo que su script oficial (`cachyos-repo.sh`): llave, `cachyos-keyring`,
  las listas de mirrors, **su `pacman`** (necesario para `Architecture = auto`) y los repos del
  nivel de la CPU. `pacstrap -P` pasa ese `pacman.conf` al sistema nuevo. La variante znver4
  no se usa (detectarla necesita gcc).
- **Omarchy 4** usa el mirror de Arch que Omarchy congela (`stable-mirror.omarchy.org`), porque
  sus paquetes están compilados contra esas versiones, y se instala como lo hace su ISO: `pacstrap` con `omarchy` y `omarchy-boot` (la
  variante con **Limine**, no la de systemd-boot), el resto de su lista oficial
  (`omarchy-pkg-defaults x86`), y en el chroot `omarchy-apply-system --install-user USER
  --first-install` y `omarchy-provision-user --first-install`. El arranque lo arma
  `limine-entry-tool`: Hermit escribe `/etc/default/limine` antes de `pacstrap`, pone el
  encabezado de Omarchy en `limine.conf` y corre `limine-install` y `limine-update`. Windows en
  la misma ESP entra con `limine-entry-tool --add-efi`; en otra ESP, a mano al final de
  `limine.conf` (falta comprobar que `limine-update` la conserve).

## Qué pregunta

1. **Distro**: Arch, CachyOS (mínimo, sin escritorio) u Omarchy. Si Secure Boot está
   activado, pregunta si lo apagás vos o si se firma Limine con `sbctl`; si el firmware
   está en Setup Mode, ofrece firmar aunque esté apagado.
2. **Disco**, en uno de tres modos:
   - **Solo la partición Linux**: formatea la partición Linux que elijas y conserva la ESP y
     Windows (dual boot).
   - **Formateo completo**: borra un disco entero y crea 1 GB FAT32 para `/boot` y el resto
     ext4 para `/`.
   - **Manual**: a cada partición de cualquier disco le asignás `/`, `/boot`, `/home` o swap,
     y elegís si se formatea o se conserva. Ejemplo: `/` y `/boot` en el NVMe y `/home` en el
     HDD conservando tus archivos.

   En los dos primeros modos también ofrece poner `/home` en otro disco.

   Si Windows tiene BitLocker y se conserva, pide confirmar que tenés la clave de recuperación:
   al cambiar el cargador, el TPM puede notarlo y Windows la va a pedir.
3. **Cuenta**: hostname, usuario, contraseña (se guarda solo el hash SHA-512), zona horaria,
   teclado e idioma. Si el plan es `/` formateada más `/boot`, pregunta si **cifrar la raíz**
   con LUKS2, con la misma contraseña del usuario u otra clave.
4. **Resumen**: para seguir hay que escribir el nombre de lo que se va a formatear.

## Opciones

| Opción | Qué hace |
| --- | --- |
| `-n`, `--dry-run` | No toca nada, no pide root y muestra el plan |
| `-c`, `--config ARCHIVO` | Saltea la TUI y usa un `hermit.env` ya hecho |
| `-o`, `--out ARCHIVO` | Dónde guardar `hermit.env` |
| `-y`, `--yes` | Con `--config`, no pide confirmación |
| `-d`, `--detect` | Muestra lo que detecta y sale |
| `--stage` | Arma el sistema en RAM, lo prueba y lo desarma |
| `--keep` | Con `--stage`, lo deja montado |
| `--shell` | Con `--stage`, abre una shell adentro |
| `--unstage` | Desarma un stage que quedó montado |
| `--pivot` | Se muda a la RAM y corre el plan de discos (solo VM) |

## hermit.env

Es el contrato entre la TUI y la instalación. Los discos van en `MOUNTS`, una lista de
`dispositivo:montaje:fs:acción`:

```bash
MOUNTS=/dev/nvme0n1p4:/:ext4:format\ /dev/nvme0n1p1:/boot:vfat:keep\ /dev/sda1:/home:ext4:keep
```

La entrada de Windows para Limine sale de `WINDOWS_ESP_PARTUUID`: si es la misma partición que
`/boot` usa `boot():`, y si no, `guid(<partuuid>):`. Con `--dry-run` se muestra cómo queda.

Se escribe con permisos `600` y, al leerlo, Hermit solo acepta las variables que conoce y
rechaza valores con `$(...)`, `${...}` o backticks.

## Estructura

```
hermit            entrada: opciones, chequeos y orquestación
get.sh            el instalador de una línea
lib/log.sh        mensajes
lib/detect.sh     host, discos y roles de partición (ESP, Windows, BitLocker, LUKS…). Solo lee
lib/plan.sh       el plan de discos: validación y comandos. Funciones puras
lib/envfile.sh    escribir y leer hermit.env
lib/logo.sh       el logo en la terminal y los colores
lib/progress.sh   la pantalla de avance y el menú final
lib/ui.sh         envoltorios de gum
lib/tui.sh        las pantallas
lib/stage.sh      el sistema en RAM: tmpfs, bootstrap, chroot y desarmado
lib/pivot.sh      la mudanza: arranque del mini Arch y systemctl soft-reboot
lib/install.sh    la instalación: pacstrap, configuración y Limine
lib/secureboot.sh claves propias, UKI y firmas con sbctl
lib/wifi.sh       la red Wi-Fi y su clave, para llevarlas al mini Arch
keys/omarchy.gpg  llave pública del repo de Omarchy (huellas en distros/omarchy.sh)
stage2            corre en la RAM: libera los discos, corre el plan e instala
distros/*.sh      un perfil por distro: paquetes, pre_install, post_install, kernel_files
assets/           el logo en SVG: color, negro, blanco, chico (16 px) y con el nombre
tests/run.sh      tests sin dependencias
```

## Tests

```bash
tests/run.sh
```

`tests/stage.sh` (lo llama `run.sh`) prueba `--stage` de verdad sin root y sin descargar nada:
arma un bootstrap falso con el bash del host y corre Hermit dentro de un user namespace
(`unshare --user --map-root-user --mount`), donde los montajes son solo de ese proceso. También
prepara un `--pivot` completo ahí adentro, sin el soft-reboot, y revisa el árbol que queda.

`tests/vm.sh` es la prueba de punta a punta del pivot y la instalación en QEMU (ver arriba).

## Hoja de ruta

1. ~~La TUI completa con `--dry-run`~~
2. ~~Detección: Secure Boot, BitLocker, LUKS y la ESP de Windows~~
3. ~~Staging en RAM: tmpfs + archlinux-bootstrap~~
4. ~~Mudanza a la RAM con `systemctl soft-reboot` y `stage2` (solo en VM)~~
5. ~~Particionado, pacstrap y Limine con entrada de Windows~~
6. ~~Perfiles de CachyOS y Omarchy completos~~
7. ~~Cifrado opcional de la raíz nueva con LUKS~~
8. ~~Secure Boot (firmar Limine con sbctl), Wi-Fi en la RAM y habilitar `--pivot` en hardware real~~
