# Sandbox-Termux (SBX)

Sandboxes Linux cifrados para Termux, con autodestrucción por contraseña incorrecta, modo proot y modo máquina virtual (QEMU). Un solo script: `sbx.sh`.

Distros: NetHunter/Kali, Debian, Ubuntu, Alpine y Arch.

## Características

- Contenedor cifrado en reposo: AES-256-CBC con PBKDF2 (1.000.000 de iteraciones por defecto).
- Contenedor autenticado (HMAC-SHA256): detecta manipulación o corrupción antes de descifrar.
- Autodestrucción: tras N contraseñas incorrectas seguidas (3 por defecto) se borra el sandbox.
- Contraseña mínima de 12 caracteres, con espacios o al menos 3 tipos de carácter.
- Menú interactivo, barras de progreso e indicador de estado (sandbox activo y cifrado).
- Modo proot endurecido: sesión efímera, usuario no root, montajes mínimos, sin red opcional, seccomp opcional, descifrado en RAM opcional.
- Modo VM (QEMU aarch64) con las mismas distros, disco efímero y red activable o desactivable antes de arrancar.
- Detección de KVM, barra de arranque de la VM y botón de apagado por notificación (Termux:API).
- Cierre rápido: si no cambió nada, no se vuelve a cifrar.
- Comprobación de espacio libre antes de descifrar y wake-lock durante la sesión.
- Comando `doctor` para diagnosticar dependencias, KVM, recursos e integridad del propio script.

## Instalación

```bash
pkg update && pkg install -y openssl-tool proot zstd pv curl xz-utils coreutils proot-distro
git clone https://github.com/growthhacking30/Sandbox-Termux.git
cd Sandbox-Termux
bash sbx.sh doctor
bash sbx.sh
```

Para el modo VM:

```bash
pkg install -y qemu-system-aarch64-headless qemu-utils qemu-common ovmf xorriso netcat-openbsd
```

Opcional: instala la app Termux:API y `pkg install termux-api` para el botón de apagado de la VM y el wake-lock.

El archivo debe llamarse `sbx.sh` (minúsculas). Si el script falla con errores de sintaxis, la copia está cortada: comprueba con `wc -l sbx.sh && bash -n sbx.sh`.

## Uso

Sin argumentos se abre el menú interactivo.

| Comando | Descripción |
|---|---|
| `bash sbx.sh create <nombre> [--distro d] [--url U] [--file ruta]` | Crea un sandbox proot cifrado |
| `bash sbx.sh open <nombre> [opciones]` | Descifra y entra; al salir vuelve a cifrar |
| `bash sbx.sh vm-create <nombre> [--distro d] [--size G]` | Crea una VM cifrada |
| `bash sbx.sh vm-stop <nombre> [--force]` | Apaga una VM en ejecución |
| `bash sbx.sh list` | Lista sandboxes y su estado |
| `bash sbx.sh passwd <nombre>` | Cambia la contraseña |
| `bash sbx.sh export <nombre> <archivo>` | Exporta el contenedor cifrado |
| `bash sbx.sh destroy <nombre>` | Borra un sandbox |
| `bash sbx.sh doctor` | Diagnóstico del sistema y del script |
| `bash sbx.sh help` | Ayuda |

### Opciones de `open`

| Opción | Efecto |
|---|---|
| `--ephemeral` | Nada se guarda: la sesión se descarta al salir |
| `--user` | Entra como usuario sin privilegios |
| `--no-net` | Sin red (en VM, la VM no tiene tarjeta de red) |
| `--seccomp` | Filtro seccomp (VM: sandbox de QEMU) |
| `--ram` | Descifra en RAM si el dispositivo lo permite |
| `--compat` | Montajes adicionales para mayor compatibilidad |

### Opciones de `vm-create`

| Opción | Efecto |
|---|---|
| `--distro` | `alpine`, `debian`, `ubuntu`, `kali`, `arch` |
| `--url`, `--file`, `--sha256` | Imagen propia, con verificación de hash |
| `--size` | Tamaño del disco |
| `--no-seed` | No genera la semilla cloud-init |

Variables de entorno: `SBX_HOME`, `SBX_KDF_ITER`, `SBX_VM_MEM`, `SBX_VM_CPUS`, `SBX_VM_CPU`, `SBX_QEMU_SANDBOX`, `SBX_NOBAR`, `SBX_DEBUG`.

## Máquinas virtuales

El script descarga la imagen cloud, crea el disco, genera una semilla cloud-init (usuario y contraseña) y cifra el conjunto. Al abrir, arranca QEMU con disco efímero (`-snapshot`) salvo que indiques lo contrario.

- **Red:** se decide antes de arrancar. Sin red no existe tarjeta de red en la VM, por lo que no puede activarse desde dentro.
- **Salida:** notificación con botón de apagado, `sbx vm-stop` o apagado ordenado por QMP.
- **Rendimiento:** sin KVM la VM va por emulación y es lenta. Por eso, sin KVM el script usa Alpine por defecto (arranca en segundos). RAM y CPUs se ajustan solos (512 MB para Alpine, 1024 MB para el resto, hasta 4 CPUs) y avisa si la RAM pedida supera lo disponible.
- **KVM:** no se puede instalar con un paquete. Depende del kernel y del dispositivo (normalmente root o Android con virtualización). Desconfía de scripts que prometen "activar KVM".

## Velocidad

- Cierre sin re-cifrar cuando no hay cambios (se detecta por ctime).
- Compresión zstd nivel 1 para VM; nivel 3 para proot.
- Para Kali/NetHunter usa proot: es mucho más rápido que una VM sin KVM.

## Formato del contenedor (SBX2)

```
[0-3]   "SBX2"
[4-7]   iteraciones PBKDF2
[8-15]  sal
[16-47] HMAC de verificación de contraseña
[48..]  cuerpo cifrado (tar | zstd | AES-256-CBC)
[últimos 32] HMAC-SHA256 del cuerpo
```

Los contenedores antiguos (sin cabecera) se leen y se actualizan al siguiente cierre. Un fallo de integridad no cuenta como intento fallido ni dispara la autodestrucción.

## Estructura

```
Sandbox-Termux/
  sbx.sh        Script principal
  README.md
  LICENSE
~/.sbx/         Contenedores (.sbx) y metadatos (.meta)
```

## Límites de seguridad

- proot no es una máquina virtual ni un contenedor de seguridad robusto: no ejecutes código no confiable en él; para eso usa el modo VM.
- Un `.sbx` copiado puede atacarse sin conexión: la fuerza depende de tu contraseña y de las iteraciones PBKDF2.
- Mientras el sandbox está abierto, sus datos están descifrados en disco (usa `--ram` si tu dispositivo lo permite).
- El borrado en memoria flash no se puede garantizar.
- Una VM con red activa puede alcanzar servicios locales del teléfono a través de `10.0.2.2`. Usa `--no-net` si no necesitas red.
- Un fallo de QEMU o del kernel podría permitir escapar de la VM; mantén los paquetes actualizados.
- Docker y LXC no funcionan en Termux sin root; no se usan.

## Hoja de ruta

- Verificación de firmas de imágenes.
- Reglas de red más finas para VM.
- Exportación e importación entre dispositivos.

## Licencia

MIT. Consulta [LICENSE](LICENSE).
