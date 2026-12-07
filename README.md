# SBX · Encrypted Sandbox

Sandboxes Linux cifrados para Termux, sin root. Ejecuta NetHunter/Kali, Debian, Ubuntu, Alpine o Arch dentro de `proot`, almacenados en un único archivo cifrado, con acceso a internet, barras de progreso y autodestrucción tras intentos fallidos de contraseña.

> **Estado:** probado con un rootfs de prueba en Linux (cifrado, apertura, re-cifrado y autodestrucción). Falta validación en dispositivos Android reales con cada distro.

## Características

- **Cifrado en reposo:** AES-256-CBC con clave derivada por PBKDF2 (600 000 iteraciones). La contraseña se pasa por descriptor de archivo, nunca por argumentos del proceso.
- **Red disponible:** `proot` comparte la red del teléfono y el script configura DNS y `hosts` dentro del sandbox.
- **Autodestrucción:** tras *N* contraseñas incorrectas seguidas (3 por defecto), el contenedor se sobrescribe con datos aleatorios y se elimina. El intento se cuenta antes de verificar, por lo que terminar el proceso no evita el conteo.
- **Progreso visible:** barras y spinner en descarga, extracción, cifrado y descifrado.
- **Indicador de sesión:** prompt `[sbx:nombre]` con candado, banner y título de ventana mientras estás dentro. `list` distingue sandboxes cifrados de abiertos.
- **Menú interactivo** o comandos directos.
- **Distros:** NetHunter/Kali (arm64), Debian, Ubuntu, Alpine, Arch, vía `proot-distro`, URL propia o archivo rootfs local.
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
pkg install -y openssl-tool proot proot-distro zstd pv curl xz-utils coreutils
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

### Comandos

| Comando | Descripción |
|---|---|
| `create <nombre> [--distro D] [--url URL] [--file ruta] [--max-attempts N] [--no-selfdestruct]` | Crea un sandbox cifrado |
| `open <nombre> [-- comando]` | Descifra, abre una shell y re-cifra al salir |
| `close <nombre>` | Recupera y re-cifra una sesión que quedó abierta |
| `list` | Lista los sandboxes y su estado |
| `passwd <nombre>` | Cambia la contraseña |
| `export <nombre> <destino>` | Genera una copia de seguridad (permanece cifrada) |
| `destroy <nombre>` | Destrucción manual e irrecuperable |

### Ejemplos

```bash
bash sbx.sh create kali --distro nethunter
bash sbx.sh create deb --distro debian --max-attempts 5
bash sbx.sh open kali
bash sbx.sh open kali -- apt update
```

NetHunter usa por defecto el rootfs mínimo `arm64` de `kali.download`. Si la URL cambia, indica otra con `--url` o un archivo local con `--file`.

## Estructura de datos

```
~/.sbx/
├── <nombre>.sbx    # sandbox cifrado
├── <nombre>.meta   # distro, intentos y límite (sin secretos)
└── run/            # rootfs descifrado, solo mientras el sandbox está abierto
```

## Modelo de seguridad y limitaciones

- **La autodestrucción solo protege el uso a través del script.** Si alguien copia el archivo `.sbx` fuera de Termux, puede probar contraseñas sin límite. La protección en ese caso depende de una contraseña larga: el script exige al menos 10 caracteres y se recomienda una frase de cinco palabras o más.
- **El contenido está descifrado mientras el sandbox está abierto**, en el almacenamiento del dispositivo (`~/.sbx/run/`). El indicador de candado señala que estás dentro del sandbox, no que el dispositivo esté protegido.
- **Borrado en memoria flash:** sobrescribir y eliminar no garantiza la ausencia de restos. La destrucción efectiva consiste en eliminar el archivo cifrado y no conservar copias.
- **Sin autenticación de integridad:** el esquema detecta contraseñas incorrectas, pero un `.sbx` alterado deliberadamente podría no detectarse.
- **Aislamiento limitado:** `proot` no es una máquina virtual ni un contenedor de seguridad robusto. No lo uses para ejecutar código no confiable.
- Si Android finaliza Termux durante una sesión, el contenido permanece en claro hasta ejecutar `close <nombre>`.

## Requisitos

- Android con Termux (se recomienda la versión de F-Droid o GitHub)
- Arquitectura `aarch64` (arm64) para NetHunter
- Espacio libre suficiente: el rootfs se descifra por completo al abrir

## Roadmap

- [ ] Cifrado autenticado (AEAD / HMAC)
- [ ] Rootfs en tmpfs cuando sea posible
- [ ] Volúmenes compartidos opcionales
- [ ] Pruebas en más dispositivos y distros

## Uso responsable

Esta herramienta está pensada para proteger tus propios datos y entornos. NetHunter/Kali incluye utilidades de seguridad ofensiva: úsalas únicamente en sistemas propios o con autorización expresa.

## Licencia

MIT. Consulta el archivo [`LICENSE`](LICENSE).
