# Sandbox-Termux

# 🔐 SBX · Encrypted Sandbox

Sandboxes Linux **cifrados** para **Termux** (sin root). Corre NetHunter/Kali, Debian, Ubuntu, Alpine, Arch y más dentro de `proot`, guardados en un único archivo cifrado, con **internet funcionando**, barra de progreso animada y **autodestrucción** tras contraseñas incorrectas.

> ⚠️ Estado: probado con rootfs de prueba en Linux (cifrado, apertura, re-cifrado y autodestrucción). Falta validación extensa en dispositivos Android reales con cada distro.

## ✨ Características

- 🔒 **Cifrado en reposo**: AES-256-CBC con clave derivada por PBKDF2 (600 000 iteraciones). La contraseña viaja por descriptor de archivo, nunca por argumentos del proceso.
- 🌐 **Internet intacto**: `proot` comparte la red del teléfono; el script configura DNS y `hosts` dentro del sandbox.
- ☠️ **Autodestrucción**: tras *N* contraseñas incorrectas seguidas (por defecto 3), el contenedor se sobrescribe con datos aleatorios y se borra. El intento se cuenta *antes* de verificar, así que matar el proceso no evita el conteo.
- 📊 **Barras de progreso y spinner** en cada etapa (descarga, extracción, cifrado, descifrado).
- 🔒 **Candado visible**: prompt `🔒[sbx:nombre]`, banner y título de ventana mientras estás dentro. `list` muestra 🔒 cifrado / 🔓 abierto.
- 🧭 **Menú interactivo** (o comandos directos).
- 🐉 **Distros**: NetHunter/Kali (arm64), Debian, Ubuntu, Alpine, Arch… vía `proot-distro`, URL propia o archivo rootfs local.
- 🧹 Al salir (incluso con Ctrl+C) se **re-cifra** y se elimina el contenido en claro.

## 📦 Instalación

```bash
pkg update && pkg install -y git
git clone https://github.com/<tu-usuario>/sbx.git
cd sbx
chmod +x sbx.sh
bash sbx.sh
```

El script instala lo que falte. Si prefieres hacerlo a mano:

```bash
pkg install -y openssl-tool proot proot-distro zstd pv curl xz-utils coreutils
```

> En Termux el binario `openssl` viene en el paquete **`openssl-tool`**.

## 🚀 Uso

### Menú interactivo

```bash
bash sbx.sh
```

### Comandos directos

| Comando | Descripción |
|---|---|
| `create <nombre> [--distro D] [--url URL] [--file ruta] [--max-attempts N] [--no-selfdestruct]` | Crea un sandbox cifrado |
| `open <nombre> [-- comando]` | Descifra, abre shell y re-cifra al salir |
| `close <nombre>` | Recupera y re-cifra una sesión que quedó abierta |
| `list` | Lista sandboxes y su estado |
| `passwd <nombre>` | Cambia la contraseña |
| `export <nombre> <destino>` | Copia de seguridad (sigue cifrada) |
| `destroy <nombre>` | Destrucción manual irrecuperable |

### Ejemplos

```bash
bash sbx.sh create kali --distro nethunter
bash sbx.sh create deb  --distro debian --max-attempts 5
bash sbx.sh open kali
bash sbx.sh open kali -- apt update
```

Para NetHunter se usa por defecto el rootfs mínimo `arm64` de `kali.download`. Si la URL cambia, pasa otra con `--url` o un archivo con `--file`.

## 🗂️ Dónde se guarda

```
~/.sbx/
├── <nombre>.sbx    # sandbox cifrado
├── <nombre>.meta   # distro, intentos, límite (sin secretos)
└── run/            # rootfs descifrado SOLO mientras está abierto
```

## 🛡️ Modelo de seguridad y límites (léelo)

- **La autodestrucción solo protege el uso a través del script.** Si alguien copia el `.sbx` fuera de Termux, puede probar contraseñas sin límite. Ahí te protege únicamente una **contraseña larga** (el script exige ≥10 caracteres; recomendado: frase de 5+ palabras).
- **Mientras el sandbox está abierto, su contenido está descifrado** en el almacenamiento del teléfono (`~/.sbx/run/`). El candado 🔒 indica que estás dentro del sandbox, no que el dispositivo sea inmune.
- **Borrado en memoria flash**: sobrescribir y borrar no garantiza eliminar todos los restos. Lo que hace irrecuperable el sandbox es destruir el archivo cifrado y no conservar copias.
- **Sin autenticación de integridad**: el cifrado detecta contraseña incorrecta, pero un `.sbx` alterado a propósito podría no detectarse (mejora pendiente).
- **Aislamiento**: `proot` no es una máquina virtual ni un contenedor de seguridad fuerte; no lo uses para ejecutar código malicioso confiando en que te aísla.
- Si Android mata Termux a mitad de sesión, el contenido queda en claro hasta que ejecutes `close <nombre>`.

## 🧩 Requisitos

- Android con Termux (versión de F-Droid o GitHub recomendada)
- Arquitectura `aarch64` (arm64) para NetHunter
- Espacio libre suficiente (el rootfs se descifra completo al abrir)

## 🗺️ Roadmap

- [ ] Cifrado autenticado (AEAD / HMAC)
- [ ] Sesión con rootfs en tmpfs cuando sea posible
- [ ] Soporte para volúmenes compartidos opcionales
- [ ] Pruebas en más dispositivos y distros

## ⚖️ Uso responsable

Herramienta pensada para proteger **tus propios datos y entornos**. NetHunter/Kali incluye utilidades de seguridad: úsalas solo en sistemas propios o con autorización expresa.

## 📄 Licencia

MIT — ver `LICENSE`.
