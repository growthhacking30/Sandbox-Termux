# SBX · Encrypted Sandbox

Sandboxes Linux cifrados para Termux, sin root. Ejecuta NetHunter/Kali, Debian, Ubuntu, Alpine o Arch dentro de `proot`, o levanta una máquina virtual QEMU para un aislamiento real. Cada sandbox se guarda en un único archivo cifrado y autenticado, con acceso a internet, barras de progreso, menú interactivo y autodestrucción tras intentos fallidos de contraseña.

> **Estado:** probado en Linux con rootfs, imágenes y QEMU simulados (cifrado, firma de integridad, apertura, re-cifrado, modos efímero, autodestrucción y menú). Falta validación en dispositivos Android reales, con cada distro y con una VM arrancando de verdad.

## Características

- **Cifrado autenticado en reposo:** AES-256-CBC con clave derivada por PBKDF2 (1 000 000 de iteraciones por defecto) y firma HMAC-SHA256 del contenido. Un archivo alterado o dañado se rechaza antes de descifrar. La contraseña se pasa por descriptor de archivo, nunca por argumentos del proceso.
- **Dos tipos de sandbox:**
  - **Contenedor proot:** rápido, con aislamiento básico.
  - **Máquina virtual QEMU (aarch64):** kernel y procesos propios, aislamiento real.
- **Red:** en proot comparte la red del teléfono. En VM se activa o desactiva antes de iniciar; sin red, la VM se lanza sin tarjeta de red y no puede activarse desde dentro.
- **Autodestrucción:** tras *N* contraseñas incorrectas seguidas (3 por defecto), el contenedor se sobrescribe con datos aleatorios y se elimina. El intento se cuenta antes de verificar, por lo que terminar el proceso no evita el conteo. Un archivo alterado o dañado no cuenta como intento fallido.
- **Modo efímero:** descarta todos los cambios al salir.
- **VM con las mismas distros:** Debian, Ubuntu, Alpine y Kali. El script crea el usuario y la contraseña de la VM automáticamente con cloud-init.
- **Salida cómoda de la VM:** comando `salir` dentro de la VM, botón en la notificación y `vm-stop`.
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

> El archivo debe llamarse `sbx.sh` (en minúsculas). Descárgalo completo del repositorio; si lo copias a mano y se corta, `bash -n sbx.sh` mostrará un error de sintaxis.

El script instala las dependencias que falten. Para instalarlas manualmente:

```bash
# Contenedores proot
pkg install -y openssl-tool proot proot-distro zstd pv curl xz-utils coreutils

# Máquinas virtuales
pkg install -y qemu-system-aarch64-headless qemu-utils qemu-common ovmf xorriso

# Opcionales: apagado ordenado de la VM y botón de notificación
pkg install -y netcat-openbsd termux-api
```

> En Termux el binario `openssl` lo provee el paquete `openssl-tool`; el paquete `openssl` contiene solo la biblioteca. La instalación de QEMU ocupa cerca de 1 GB.

Para actualizar:

```bash
cd Sandbox-Termux && git pull
```

## Uso

### Menú interactivo

```bash
bash sbx.sh
```

**Crear:** elige el tipo (contenedor proot o VM), la distro, el tamaño de disco en VM, y si activar la autodestrucción y con cuántos intentos.

**Abrir:** una pantalla de opciones donde pulsas el número para activar o desactivar y Enter para iniciar:

| Opción | Contenedor proot | Máquina virtual |
|---|---|---|
| Efímero | Sí | Sí |
| Red | Siempre compartida | Activada o desactivada |
| Usuario sin privilegios | Sí | n/a |
| Montar `/sys` (compatibilidad) | Sí | n/a |
| RAM y CPUs | n/a | Sí |
| Filtro seccomp de QEMU | n/a | Sí (experimental) |
| Descifrar en RAM | Si el dispositivo lo permite | Si el dispositivo lo permite |

El menú también permite cerrar sesiones colgadas, cambiar la contraseña, exportar, destruir y apagar una VM en ejecución.

### Comandos

| Comando | Descripción |
|---|---|
| `create <nombre> [--distro D] [--url URL] [--file ruta] [--max-attempts N] [--no-selfdestruct]` | Crea un contenedor proot cifrado |
| `vm-create <nombre> [--distro debian\|ubuntu\|alpine\|kali] [--url URL] [--file imagen] [--size 8G] [--sha256 HASH] [--no-seed] [--max-attempts N] [--no-selfdestruct]` | Crea una VM QEMU cifrada |
| `open <nombre> [--ephemeral] [--user] [--compat] [--no-net] [--seccomp] [--ram] [-- comando]` | Descifra, abre y re-cifra al salir |
| `vm-stop <nombre> [--force]` | Apaga una VM en ejecución |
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
bash sbx.sh vm-create lab --distro ubuntu --size 10G
bash sbx.sh open lab
bash sbx.sh open lab --ephemeral --no-net
bash sbx.sh vm-stop lab
```

NetHunter usa por defecto el rootfs mínimo `arm64` de `kali.download`. Si una URL cambia, indica otra con `--url` o un archivo local con `--file`.

## Máquinas virtuales (QEMU)

La VM tiene su propio kernel, procesos y disco: no comparte nada con Termux salvo lo que expone QEMU. No hay carpetas compartidas ni USB.

### Distros disponibles

| Distro | Imagen |
|---|---|
| Debian 12 | cloud `genericcloud` arm64 (por defecto) |
| Ubuntu 24.04 | cloud image oficial arm64 |
| Alpine | última estable, resuelta al descargar |
| NetHunter/Kali | imagen cloud oficial de Kali, resuelta al descargar |
| Arch | sin imagen oficial aarch64; usa `--url` o `--file` |

En una VM, NetHunter equivale a Kali sin la app de NetHunter, que solo existe en Android. Si no se puede resolver la imagen de Kali o Alpine, descárgala manualmente y pásala con `--file` o `--url`. Con `--sha256 <hash>` el script verifica la imagen descargada; sin él avisa que no se verificó.

### Estructura de la creación

1. **Entrada:** nombre válido, distro o `--url`/`--file`, tamaño de disco, intentos fallidos y autodestrucción.
2. **Comprobaciones:** dependencias, que el nombre no exista y una contraseña de cifrado nueva.
3. **Imagen:** descarga por HTTPS, verificación opcional del hash y extracción del disco si viene en `.tar.xz` o `.tar.gz`.
4. **Disco:** conversión a `qcow2` si hace falta y ampliación con `--size`.
5. **Semilla cloud-init:** el script pide la contraseña de la VM, crea el usuario `sbx` con sudo, fija la misma contraseña para `root` e instala el comando `salir`, todo en `seed.iso`.
6. **Sellado:** disco y semilla se empaquetan, comprimen, cifran y firman en `~/.sbx/<nombre>.sbx`.
7. **Metadatos** en `~/.sbx/<nombre>.meta`: tipo, distro, intentos y límite (sin secretos).

### Operación

- **Iniciar sesión:** usuario `sbx` y la contraseña que elegiste al crear.
- **Salir de la VM**, de la más cómoda a la más brusca:
  1. Escribe `salir` dentro de la VM (solo en VMs creadas con esta versión; en las anteriores, `sudo poweroff`).
  2. Botón **Apagar** de la notificación (requiere Termux:API y su paquete).
  3. Desde otra sesión de Termux: `bash sbx.sh vm-stop <nombre>`, o `--force` para cerrar de golpe.
  4. Ctrl+A y luego X en la consola de QEMU (cierra sin apagar el sistema de la VM).
- **Efímero:** QEMU descarta las escrituras del disco y se elimina el directorio temporal.
- **Sin KVM** la emulación es por software y la VM va lenta. El script avisa cuando ocurre.
- **Ajustes por entorno:** `SBX_VM_MEM` (MB, 1024 por defecto), `SBX_VM_CPUS` (2 por defecto), `SBX_KDF_ITER` (iteraciones PBKDF2 de los contenedores nuevos).

### Red de la VM

- **Con red:** modo usuario de QEMU (NAT). Da internet, pero la VM también puede alcanzar servicios que escuchen en el localhost del teléfono a través de `10.0.2.2`. No existe una opción de slirp que conserve internet y bloquee solo ese acceso. Antes de iniciar, el script revisa los puertos locales abiertos y te pide confirmar.
- **Sin red (`--no-net`):** la VM se lanza sin tarjeta de red. No hay interfaz que activar desde dentro: la red solo se decide al iniciar, desde fuera.

## Formato y estructura de datos

```
~/.sbx/
├── <nombre>.sbx    # sandbox cifrado (contenedor o VM)
├── <nombre>.meta   # tipo, distro, intentos y límite (sin secretos)
└── run/            # contenido descifrado, solo mientras el sandbox está abierto
```

Los contenedores usan el formato `SBX2`: cabecera con iteraciones PBKDF2, sal y verificador de contraseña; cuerpo cifrado con AES-256-CBC; y firma HMAC-SHA256 al final. La clave de la firma se deriva con una sal propia, distinta de la de cifrado. Los contenedores antiguos se abren normalmente y se convierten al formato nuevo al cerrar.

## Modelo de seguridad y limitaciones

Medidas incluidas:

- Cifrado autenticado: un contenedor alterado se rechaza y no cuenta como intento fallido.
- Contraseña nueva de al menos 12 caracteres, con una frase con espacios o una mezcla de tres tipos de carácter.
- Borrado acotado: el script nunca elimina rutas fuera de `~/.sbx`.
- Descargas solo por HTTPS (TLS 1.2 o superior).
- QEMU sin dispositivos por defecto y sin monitor; filtro seccomp opcional (`--seccomp`, experimental en Android).
- La contraseña por variable de entorno solo existe en modo de pruebas.

Limitaciones:

- **La autodestrucción solo protege el uso a través del script.** Si alguien copia el archivo `.sbx` fuera de Termux, puede probar contraseñas sin límite. La protección en ese caso es el coste de derivación de clave y, sobre todo, una contraseña larga.
- **El contenido está descifrado mientras el sandbox está abierto**, en el almacenamiento del dispositivo (`~/.sbx/run/`). La opción `--ram` solo funciona si el dispositivo ofrece un RAM-disk escribible, algo poco común en Android sin root. El indicador de candado señala que estás dentro del sandbox, no que el dispositivo esté protegido.
- **Borrado en memoria flash:** sobrescribir y eliminar no garantiza la ausencia de restos. La destrucción efectiva consiste en eliminar el archivo cifrado y no conservar copias.
- **Fallos de QEMU:** una vulnerabilidad en QEMU podría permitir salir de la VM. Mantén los paquetes actualizados con `pkg upgrade`.
- Si Android finaliza Termux durante una sesión, el contenido permanece en claro hasta ejecutar `close <nombre>`.

### Aislamiento

`proot` no es una máquina virtual ni un contenedor de seguridad robusto: corre con el mismo usuario de Android que Termux y comparte la red. SBX reduce la exposición, pero no crea una barrera de kernel.

Medidas incluidas en los contenedores:

- Binds mínimos: no se monta `$HOME`, `~/.sbx` ni almacenamiento compartido; `/sys` solo con `--compat`.
- `--ephemeral`: descarta todos los cambios al salir.
- `--user`: ejecuta como usuario sin privilegios.

Para código no confiable, usa una VM con `--ephemeral --no-net` y, si es posible, combínala con aislamiento a nivel de Android (perfil de trabajo o espacio privado, firewall por app). Docker y LXC no funcionan en Termux sin un kernel con soporte de namespaces.

## Requisitos

- Android con Termux (se recomienda la versión de F-Droid o GitHub)
- Arquitectura `aarch64` (arm64)
- Espacio libre suficiente: el contenido se descifra por completo al abrir

## Roadmap

- [ ] Pruebas en más dispositivos y distros
- [ ] Verificación automática de hashes oficiales de las imágenes
- [ ] Volúmenes compartidos opcionales
- [ ] Cifrado con AEAD nativo en lugar de AES-CBC más HMAC

## Uso responsable

Esta herramienta está pensada para proteger tus propios datos y entornos. NetHunter/Kali incluye utilidades de seguridad ofensiva: úsalas únicamente en sistemas propios o con autorización expresa.

## Licencia

MIT. Consulta el archivo [`LICENSE`](LICENSE).
