# SBX · Encrypted Sandbox

Sandboxes Linux cifrados para Termux, sin root. Ejecuta NetHunter/Kali, Debian, Ubuntu, Alpine o Arch dentro de `proot`, o levanta una máquina virtual QEMU para aislamiento real. Todo se guarda en un único archivo cifrado, con acceso a internet, barras de progreso, menú interactivo y autodestrucción tras intentos fallidos de contraseña.

> **Estado:** probado con rootfs, imágenes y QEMU simulados en Linux (cifrado, apertura, re-cifrado, modos efímero, autodestrucción y menú). Falta validación en dispositivos Android reales con cada distro y con una VM arrancando de verdad.

## Características

- **Cifrado en reposo:** AES-256-CBC con clave derivada por PBKDF2 (600 000 iteraciones). La contraseña se pasa por descriptor de archivo, nunca por argumentos del proceso.
- **Dos tipos de sandbox:**
  - **Contenedor proot:** rápido, con aislamiento básico.
  - **Máquina virtual QEMU (aarch64):** kernel y procesos propios, aislamiento real.
- **Red disponible:** en proot comparte la red del teléfono. En VM se puede activar o desactivar antes de iniciar.
- **Autodestrucción:** tras *N* contraseñas incorrectas seguidas (3 por defecto), el contenedor se sobrescribe con datos aleatorios y se elimina. El intento se cuenta antes de verificar, por lo que terminar el proceso no evita el conteo.
- **Modo efímero:** descarta todos los cambios al salir.
- **Progreso visible:** barras y spinner en descarga, extracción, cifrado y descifrado.
- **Indicador de sesión:** prompt `[sbx:nombre]` con candado, banner y título de ventana. `list` distingue sandboxes cifrados de abiertos.
- **Menú interactivo** con todas las opciones, o comandos directos.
- **Cierre seguro:** al salir (incluido Ctrl+C) se re-cifra y se elimina el contenido en claro.

## Instalación en Termux

1. Actualiza Termux e instala git:

   ```bash
   pkg update -y && pkg upgrade -y
   pkg install -y git
   ```

2. Clona el repositorio:

   ```bash
   git clone https://github.com/growthhacking30/Sandbox-Termux.git
   cd Sandbox-Termux
   ```

3. Concede permisos y ejecuta:

   ```bash
   chmod +x sbx.sh
   bash sbx.sh
   ```

El script instala las dependencias que falten. Para instalarlas manualmente:

```bash
# Contenedores proot
pkg install -y openssl-tool proot proot-distro zstd pv curl xz-utils coreutils

# Solo para máquinas virtuales
pkg install -y qemu-system-aarch64-headless qemu-utils qemu-common ovmf
```

> En Termux el binario `openssl` lo provee el paquete `openssl-tool`; el paquete `openssl` contiene solo la biblioteca.

Para actualizar:

```bash
cd Sandbox-Termux && git pull
```

## Uso

### Menú interactivo

```bash
bash sbx.sh
```

**Crear:** elige el tipo (contenedor proot o VM), la distro o imagen, el tamaño de disco en VM, y si activar la autodestrucción y con cuántos intentos.

**Abrir:** una pantalla de opciones donde pulsas el número para activar o desactivar y Enter para iniciar:

| Opción | Contenedor proot | Máquina virtual |
|---|---|---|
| Efímero | Sí | Sí |
| Red | Siempre compartida | Activada / desactivada |
| Usuario sin privilegios | Sí | — |
| Montar `/sys` (compatibilidad) | Sí | — |
| RAM y CPUs | — | Sí |

### Comandos

| Comando | Descripción |
|---|---|
| `create <nombre> [--distro D] [--url URL] [--file ruta] [--max-attempts N] [--no-selfdestruct]` | Crea un contenedor proot cifrado |
| `vm-create <nombre> [--url URL] [--file imagen] [--size 8G] [--max-attempts N] [--no-selfdestruct]` | Crea una VM QEMU cifrada |
| `open <nombre> [--ephemeral] [--user] [--compat] [--no-net] [-- comando]` | Descifra, abre y re-cifra al salir |
| `close <nombre>` | Recupera y re-cifra una sesión que quedó abierta |
| `list` | Lista los sandboxes y su estado |
| `passwd <nombre>` | Cambia la contraseña |
| `export <nombre> <destino>` | Genera una copia de seguridad (permanece cifrada) |
| `destroy <nombre>` | Destrucción manual e irrecuperable |

### Ejemplos

```bash
# Contenedores
bash sbx.sh create kali --distro nethunter
bash sbx.sh create deb --distro debian --max-attempts 5
bash sbx.sh open kali
bash sbx.sh open kali --ephemeral --user -- ./herramienta

# Máquinas virtuales
bash sbx.sh vm-create lab --size 8G
bash sbx.sh open lab
bash sbx.sh open lab --ephemeral --no-net
```

NetHunter usa por defecto el rootfs mínimo `arm64` de `kali.download`, y la VM la imagen nocloud de Debian 12 arm64. Si alguna URL cambia, indica otra con `--url` o un archivo local con `--file`.

## Máquinas virtuales (QEMU)

La VM tiene su propio kernel, procesos y disco: no comparte nada con Termux salvo lo que expone QEMU.

- El disco se cifra en el mismo contenedor `.sbx`, con la misma contraseña, el mismo conteo de intentos y la misma autodestrucción.
- **Efímero:** QEMU descarta las escrituras del disco y se elimina el directorio temporal.
- **Red:** modo usuario de QEMU (NAT). Da internet sin exponer servicios del teléfono. Desactivada, la VM queda sin red.
- **Salir de la consola:** Ctrl+A y luego X, o `poweroff` dentro de la VM.
- **Sin KVM** la emulación es por software y la VM va lenta. El script avisa cuando ocurre.
- La imagen nocloud de Debian entra como `root` sin contraseña: ejecuta `passwd` dentro de la VM.
- Ajustes por entorno: `SBX_VM_MEM` (MB, 1024 por defecto) y `SBX_VM_CPUS` (2 por defecto).

## Estructura de datos

```
~/.sbx/
├── <nombre>.sbx    # sandbox cifrado (contenedor o VM)
├── <nombre>.meta   # tipo, distro, intentos y límite (sin secretos)
└── run/            # contenido descifrado, solo mientras el sandbox está abierto
```

## Modelo de seguridad y limitaciones

- **La autodestrucción solo protege el uso a través del script.** Si alguien copia el archivo `.sbx` fuera de Termux, puede probar contraseñas sin límite. La protección en ese caso depende de una contraseña larga: el script exige al menos 10 caracteres y se recomienda una frase de cinco palabras o más.
- **El contenido está descifrado mientras el sandbox está abierto**, en el almacenamiento del dispositivo (`~/.sbx/run/`). El indicador de candado señala que estás dentro del sandbox, no que el dispositivo esté protegido.
- **Borrado en memoria flash:** sobrescribir y eliminar no garantiza la ausencia de restos. La destrucción efectiva consiste en eliminar el archivo cifrado y no conservar copias.
- **Sin autenticación de integridad:** el esquema detecta contraseñas incorrectas, pero un `.sbx` alterado deliberadamente podría no detectarse.
- Si Android finaliza Termux durante una sesión, el contenido permanece en claro hasta ejecutar `close <nombre>`.

### Aislamiento

`proot` no es una máquina virtual ni un contenedor de seguridad robusto: corre con el mismo usuario de Android que Termux y comparte la red. SBX reduce la exposición, pero no crea una barrera de kernel.

Medidas incluidas en los contenedores:

- Binds mínimos: no se monta `$HOME`, `~/.sbx` ni almacenamiento compartido; `/sys` solo con `--compat`.
- `--ephemeral`: descarta todos los cambios al salir.
- `--user`: ejecuta como usuario sin privilegios.

Para código no confiable, usa el modo VM, y si es posible combínalo con aislamiento a nivel de Android (perfil de trabajo o espacio privado, firewall por app). Docker y LXC no funcionan en Termux sin un kernel con soporte de namespaces.

## Requisitos

- Android con Termux (se recomienda la versión de F-Droid o GitHub)
- Arquitectura `aarch64` (arm64)
- Espacio libre suficiente: el contenido se descifra por completo al abrir

## Roadmap

- [ ] Cifrado autenticado (AEAD / HMAC)
- [ ] Rootfs en tmpfs cuando sea posible
- [ ] Volúmenes compartidos opcionales
- [ ] Pruebas en más dispositivos y distros

## Uso responsable

Esta herramienta está pensada para proteger tus propios datos y entornos. NetHunter/Kali incluye utilidades de seguridad ofensiva: úsalas únicamente en sistemas propios o con autorización expresa.

## Licencia

MIT. Consulta el archivo [`LICENSE`](LICENSE).
