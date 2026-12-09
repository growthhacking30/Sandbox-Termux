#!/usr/bin/env bash
# =============================================================================
#  sbx — Sandboxes Linux CIFRADOS para Termux (NetHunter/Kali, Debian, Ubuntu…)
#
#  · Sin root (usa proot) · La red del teléfono se comparte: internet funciona
#  · Reposo: el sandbox vive en UN archivo cifrado (AES-256-CBC + PBKDF2 600k)
#  · Al abrir: descifra -> entras -> al salir se vuelve a cifrar y se borra el
#    contenido en claro
#  · Autodestrucción: N contraseñas incorrectas seguidas => se destruye el archivo
#  · Barras de progreso animadas y spinner en cada etapa
#
#  Uso:  bash sbx.sh   (menu interactivo)  |  bash sbx.sh help
# =============================================================================
set -Eeuo pipefail
umask 077
# La contrasena por variable de entorno SOLO existe para pruebas automaticas.
[ "${SBX_TESTING:-}" = 1 ] || unset SBX_PASS

VERSION="1.18"
SBX_SELF="$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "$0")"
SBX_HOME="${SBX_HOME:-$HOME/.sbx}"          # contenedores cifrados + metadatos
SBX_RUN="${SBX_RUN:-$SBX_HOME/run}"         # rootfs descifrado (solo mientras está abierto)
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
PBKDF_ITER=600000                              # solo para contenedores antiguos (sin cabecera)
NEW_ITER="${SBX_KDF_ITER:-1000000}"            # iteraciones PBKDF2 de los contenedores nuevos
DEFAULT_MAX_ATTEMPTS=3
NH_URL_DEFAULT="https://kali.download/nethunter-images/current/rootfs/kali-nethunter-rootfs-minimal-arm64.tar.xz"

# ---------- UI ---------------------------------------------------------------
if [ -t 1 ]; then
  R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[34m'; C=$'\e[36m'; D=$'\e[2m'; N=$'\e[0m'; BO=$'\e[1m'
else R=;G=;Y=;B=;C=;D=;N=;BO=; fi
info(){ printf '%s[*]%s %s\n' "$C" "$N" "$*"; }
ok(){   printf '%s[✔]%s %s\n' "$G" "$N" "$*"; }
warn(){ printf '%s[!]%s %s\n' "$Y" "$N" "$*" >&2; }
die(){  printf '%s[✘]%s %s\n' "$R" "$N" "$*" >&2; exit 1; }

banner(){
cat <<EOF
${C}${BO}  ┌─────────────────────────────────────────┐
  │   🔐  SBX · Encrypted Sandbox  v$VERSION       │
  │   Termux · NetHunter · Debian · Ubuntu  │
  └─────────────────────────────────────────┘${N}
EOF
}

# Spinner animado para tareas sin tamaño conocido: spin "mensaje" comando...
spin(){
  local msg="$1"; shift
  local f=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏') i=0 t0=$SECONDS
  "$@" >/dev/null 2>&1 & local pid=$!
  tput civis 2>/dev/null || true
  while kill -0 "$pid" 2>/dev/null; do
    printf '\r%s%s%s %s %s(%ss)%s ' "$C" "${f[i++ % 10]}" "$N" "$msg" "$D" "$((SECONDS-t0))" "$N"
    sleep 0.1
  done
  tput cnorm 2>/dev/null || true
  local rc=0; wait "$pid" || rc=$?
  if [ $rc -eq 0 ]; then printf '\r%s[✔]%s %s %s(%ss)%s      \n' "$G" "$N" "$msg" "$D" "$((SECONDS-t0))" "$N"
  else printf '\r%s[✘]%s %s      \n' "$R" "$N" "$msg"; fi
  return $rc
}

# Barra de progreso animada en un pipe:  ... | progress <bytes|""> "Etiqueta" | ...
# (pv pinta la barra en la terminal; los datos pasan intactos por stdout)
progress(){
  local size="${1:-0}" label="$2"
  if command -v pv >/dev/null 2>&1 && { [ -t 2 ] || [ -n "${SBX_FORCE_BAR:-}" ]; }; then
    if [ "$size" -gt 0 ] 2>/dev/null; then pv -p -t -e -r -b -s "$size" -N "$label" -w 60
    else pv -t -r -b -N "$label" -w 60; fi
  else cat; fi
}

# ---------- Dependencias -----------------------------------------------------
need_deps(){
  local missing=() c
  for c in proot openssl zstd tar pv curl xz sha256sum shred; do
    command -v "$c" >/dev/null 2>&1 || missing+=("$c")
  done
  [ ${#missing[@]} -eq 0 ] && return 0
  warn "Faltan: ${missing[*]}"
  command -v pkg >/dev/null 2>&1 || die "Instala manualmente: ${missing[*]}"
  local pk=()
  for c in "${missing[@]}"; do
    case $c in xz) pk+=(xz-utils);; openssl) pk+=(openssl-tool);; tar) pk+=(tar);; numfmt) pk+=(coreutils);; sha256sum|shred) pk+=(coreutils);; *) pk+=("$c");; esac
  done
  info "Instalando paquetes: ${pk[*]}"
  local log; log="$(mktemp)"
  { pkg install -y "${pk[@]}" >"$log" 2>&1; } || {
    warn "pkg falló; actualizando repositorios y reintentando…"
    { pkg update -y >"$log" 2>&1 && pkg install -y "${pk[@]}" >>"$log" 2>&1; } || {
      tail -8 "$log" >&2; rm -f "$log"
      die "No se pudo instalar: ${pk[*]}  ->  prueba manual: pkg update && pkg install ${pk[*]}"; }
  }
  rm -f "$log"
}

# ---------- Rutas / metadatos ------------------------------------------------
cpath(){ echo "$SBX_HOME/$1.sbx"; }
mpath(){ echo "$SBX_HOME/$1.meta"; }
rpath(){ echo "$SBX_RUN/$1"; }
valid_name(){ [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,31}$ ]] || die "Nombre inválido (letras/números/_.-, máx 32)"; }
meta_get(){ grep -E "^$2=" "$(mpath "$1")" 2>/dev/null | head -1 | cut -d= -f2- || true; }
meta_set(){ # meta_set name key value
  local f; f="$(mpath "$1")"; touch "$f"
  grep -vE "^$2=" "$f" > "$f.tmp" 2>/dev/null || true
  echo "$2=$3" >> "$f.tmp"; mv "$f.tmp" "$f"
}
exists(){ [ -f "$(cpath "$1")" ]; }

# ---------- Contraseña -------------------------------------------------------
ask_pass(){ # ask_pass "prompt" -> PASS
  local p=""
  if [ -n "${SBX_PASS:-}" ]; then PASS="$SBX_PASS"; return; fi   # automatización/tests
  read -r -s -p "$1" p </dev/tty || die "Se necesita una terminal interactiva para pedir la contrasena"
  echo >&2; PASS="$p"
}
pass_ok(){ # >=12 caracteres y (frase con espacios o >=3 tipos de caracter)
  local p="$1" c=0
  [ ${#p} -ge 12 ] || return 1
  [[ "$p" == *" "* ]] && return 0
  [[ "$p" =~ [a-z] ]] && c=$((c+1)); [[ "$p" =~ [A-Z] ]] && c=$((c+1))
  [[ "$p" =~ [0-9] ]] && c=$((c+1)); [[ "$p" =~ [^A-Za-z0-9] ]] && c=$((c+1))
  [ $c -ge 3 ]
}
ask_new_pass(){
  local a b
  while true; do
    ask_pass "  Nueva contraseña (12+ caracteres: frase con espacios o mezcla de 3 tipos): "; a="$PASS"
    pass_ok "$a" || { warn "Debil: usa 12+ caracteres y una frase con espacios, o mezcla mayusculas, minusculas, numeros y simbolos."; [ -n "${SBX_PASS:-}" ] && die "contraseña debil"; continue; }
    ask_pass "  Repite la contraseña: "; b="$PASS"
    [ "$a" = "$b" ] && { PASS="$a"; return; }
    warn "No coinciden."; [ -n "${SBX_PASS:-}" ] && die "no coinciden"
  done
}

# ---------- Cifrado (la clave viaja por fd, nunca por argv) ------------------
enc(){ openssl enc -aes-256-cbc -pbkdf2 -iter "$PBKDF_ITER" -salt -pass fd:3 3<<<"$PASS"; }
dec(){ openssl enc -d -aes-256-cbc -pbkdf2 -iter "$PBKDF_ITER" -salt -pass fd:3 3<<<"$PASS"; }

# ---- Formato SBX2 ----------------------------------------------------------
#  [0..3] "SBX2"  [4..7] iteraciones PBKDF2  [8..15] sal MAC  [16..47] verificador
#  [48..N-33] cuerpo cifrado (AES-256-CBC)   [N-32..N-1] HMAC-SHA256 del cuerpo
#  La clave MAC se deriva con PBKDF2 y una sal propia, distinta de la de cifrado.
HDR=48; TAG=32
bin2hex(){ od -An -v -tx1 | tr -d ' \n'; }
hexbin(){ printf "$(printf '%s' "$1" | sed 's/../\\x&/g')"; }

hmac_hex(){ # hmac_hex <clave_hex_64>  (mensaje por stdin) -> HMAC-SHA256 en hex
  local k="$1" i b ipad="" opad="" inner
  for ((i=0;i<32;i++)); do
    b=$((16#${k:2*i:2}))
    ipad+="$(printf '\\x%02x' $((b ^ 0x36)))"; opad+="$(printf '\\x%02x' $((b ^ 0x5c)))"
  done
  for ((i=32;i<64;i++)); do ipad+='\x36'; opad+='\x5c'; done
  inner="$({ printf "$ipad"; cat; } | openssl dgst -sha256 -binary | bin2hex)"
  { printf "$opad"; hexbin "$inner"; } | openssl dgst -sha256 -binary | bin2hex
}
mac_key(){ # mac_key <sal_hex16> <iter> -> clave hex (la contrasena va por fd, no por argv)
  openssl enc -aes-256-cbc -pbkdf2 -iter "$2" -S "$1" -P -pass fd:3 3<<<"$PASS" 2>/dev/null \
    | sed -n 's/^key=//p' | tr 'A-F' 'a-f'
}
is_v2(){ [ "$(head -c 4 "$1" 2>/dev/null)" = "SBX2" ]; }
hdr_hex(){ tail -c +"$(($2+1))" "$1" | head -c "$3" | bin2hex; }   # hdr_hex file offset len

body_of(){ # cuerpo cifrado del contenedor (v2: sin cabecera ni etiqueta; antiguo: todo)
  if is_v2 "$1"; then tail -c +$((HDR+1)) "$1" | head -c $(( $(stat -c %s "$1") - HDR - TAG ))
  else cat "$1"; fi
}

container_header(){ # container_header <archivo>  (usa $PASS, $PBKDF_ITER) -> escribe cabecera, fija $CK
  local salt
  salt="$(head -c 8 /dev/urandom | bin2hex)"
  CK="$(mac_key "$salt" "$PBKDF_ITER")"; [ "${#CK}" -eq 64 ] || return 1
  { printf 'SBX2'; hexbin "$(printf '%08x' "$PBKDF_ITER")"; hexbin "$salt"
    hexbin "$(printf 'sbx-verify' | hmac_hex "$CK")"; } > "$1"
}
container_finish(){ # container_finish <archivo> -> anade el HMAC del cuerpo
  # (aun no hay etiqueta al final: el cuerpo es todo lo que sigue a la cabecera)
  hexbin "$(tail -c +$((HDR+1)) "$1" | hmac_hex "$CK")" >> "$1"
}

# Comprueba la contrasena. v2: verificador HMAC; antiguo: magic de zstd en el 1er bloque.
check_pass(){ # check_pass <archivo>   (fija $PBKDF_ITER y $CK)
  local f="$1" it salt chk magic
  if is_v2 "$f"; then
    it=$((16#$(hdr_hex "$f" 4 4)))
    { [ "$it" -ge 100000 ] && [ "$it" -le 50000000 ]; } || return 1
    PBKDF_ITER="$it"; salt="$(hdr_hex "$f" 8 8)"
    CK="$(mac_key "$salt" "$it")"; [ "${#CK}" -eq 64 ] || return 1
    chk="$(printf 'sbx-verify' | hmac_hex "$CK")"
    [ "$chk" = "$(hdr_hex "$f" 16 32)" ]
  else
    PBKDF_ITER=600000
    magic="$(head -c 4096 "$f" | dec 2>/dev/null | head -c 4 | od -An -tx1 | tr -d ' \n' || true)"
    [ "$magic" = "28b52ffd" ]
  fi
}
# Integridad: el cuerpo no fue modificado ni esta danado (solo v2; requiere check_pass previo)
verify_integrity(){
  is_v2 "$1" || return 0
  [ "$(body_of "$1" | hmac_hex "$CK")" = "$(tail -c "$TAG" "$1" | bin2hex)" ]
}

# ---------- Borrado seguro del contenedor -----------------------------------
wipe_file(){ # sobrescribe con aleatorio (best-effort en flash) y borra
  local f="$1" sz
  [ -f "$f" ] || return 0
  sz="$(stat -c %s "$f")"
  head -c "$sz" /dev/urandom 2>/dev/null | dd of="$f" bs=1M conv=notrunc status=none 2>/dev/null || true
  sync 2>/dev/null || true
  rm -f "$f"
}
wipe_dir(){ # Seguridad: solo borra rutas dentro de $SBX_HOME (nunca vacias, nunca "/")
  local d="$1"
  [ -n "$d" ] && [ -n "${SBX_HOME:-}" ] || return 0
  case "$d" in "$SBX_HOME"/?*|"$SBX_RUN"/?*) ;; *) warn "wipe_dir rechazo borrar fuera de $SBX_HOME: $d"; return 0;; esac
  if [ -d "$d" ]; then chmod -R u+rwX "$d" 2>/dev/null || true; rm -rf -- "$d"; fi
  return 0
}

self_destruct(){
  local n="$1"
  printf '\n%s%s  ☠  AUTODESTRUCCIÓN: demasiados intentos fallidos  ☠%s\n' "$R" "$BO" "$N" >&2
  wipe_dir "$(rpath "$n")"
  wipe_file "$(cpath "$n")"
  rm -f "$(mpath "$n")"
  printf '%s[✘]%s Sandbox "%s" destruido de forma irrecuperable.\n' "$R" "$N" "$n" >&2
  exit 99
}

# ---------- Empaquetar rootfs -> archivo cifrado ----------------------------
seal(){ # seal <name> <rootfs_dir>  (usa $PASS)
  local n="$1" dir="$2" out tmp size
  out="$(cpath "$n")"; tmp="$out.new"
  size="$(du -sb "$dir" 2>/dev/null | cut -f1 || echo 0)"
  info "Cifrando sandbox ($(numfmt --to=iec "$size" 2>/dev/null || echo "$size") B)…"
  # tar -> zstd -> barra -> AES -> archivo
  local zl=3
  if [ -n "${ZL:-}" ]; then zl="$ZL"; elif [ "$(meta_get "$n" type)" = "vm" ]; then zl=1; fi
  PBKDF_ITER="$NEW_ITER"
  container_header "$tmp" || { rm -f "$tmp"; die "No se pudo derivar la clave; el sandbox NO se tocó."; }
  if ! tar -C "$dir" --numeric-owner -cf - . 2>/dev/null | progress "$size" "Empaquetando" \
      | zstd -q -T0 -"$zl" | enc >> "$tmp"; then
    rm -f "$tmp"; die "Falló el cifrado; el sandbox NO se tocó."
  fi
  container_finish "$tmp" || { rm -f "$tmp"; die "No se pudo sellar (HMAC); sandbox sin cambios."; }
  { check_pass "$tmp" && verify_integrity "$tmp"; } || { rm -f "$tmp"; die "Verificación del cifrado falló; sandbox sin cambios."; }
  mv -f "$tmp" "$out"
  meta_set "$n" size "$size"
  meta_set "$n" sha256 "$(sha256sum "$out" | cut -d' ' -f1)"
  ok "Sandbox cifrado en $(basename "$out")"
}

# ---------- Descifrar -> directorio de trabajo ------------------------------
unseal(){ # unseal <name>  (usa $PASS)
  local n="$1" run size; run="${2:-$(rpath "$n")}"; size="$(meta_get "$n" size)"
  mkdir -p "$run"
  if [ -n "$size" ]; then need_space "$run" "$((size + size/10 + 134217728))" "descifrar '$n'"; fi
  info "Descifrando…"
  if ! body_of "$(cpath "$n")" | dec | zstd -dcq | progress "${size:-0}" "Descifrando" | tar -C "$run" -xpf - --numeric-owner 2>/dev/null; then
    wipe_dir "$run"; die "Error al descifrar/extraer (¿archivo dañado?)"
  fi
}

# ---------- Autenticación con contador + autodestrucción --------------------
authenticate(){ # authenticate <name>
  local n="$1" f att max sd
  f="$(cpath "$n")"
  max="$(meta_get "$n" max_attempts)"; max="${max:-$DEFAULT_MAX_ATTEMPTS}"
  sd="$(meta_get "$n" selfdestruct)"; sd="${sd:-1}"
  att="$(meta_get "$n" attempts)"; att="${att:-0}"
  ask_pass "  🔑 Contraseña de '$n': "
  # Se cuenta el intento ANTES de verificar: matar el proceso no evita el conteo.
  meta_set "$n" attempts "$((att+1))"
  if check_pass "$f"; then
    if ! verify_integrity "$f"; then
      meta_set "$n" attempts "$att"     # no es una contrasena incorrecta: no cuenta
      die "El contenedor '$n' esta ALTERADO o DANADO (la firma HMAC no coincide). No se abrira."
    fi
    meta_set "$n" attempts 0
    return 0
  fi
  att=$((att+1))
  if [ "$sd" = "1" ] && [ "$att" -ge "$max" ]; then self_destruct "$n"; fi
  if [ "$sd" = "1" ]; then
    warn "Contraseña incorrecta. Intentos restantes antes de autodestruir: $((max-att))"
  else warn "Contraseña incorrecta."; fi
  return 1
}

# ---------- proot ------------------------------------------------------------
# Ejecuta un comando dentro del rootfs con el conjunto MINIMO de binds.
#   - Nunca se monta $HOME, ~/.sbx, /sdcard ni /data de Termux.
#   - /sys solo en modo --compat.
_px(){ # _px <rootfs> <cmd…>
  local root="$1"; shift
  local P=(proot --kill-on-exit --link2symlink -0 -r "$root" -w /root
    -b /dev -b /dev/urandom:/dev/random -b /proc
    -b "$root/tmp:/dev/shm"
    -b /proc/self/fd:/dev/fd -b /proc/self/fd/0:/dev/stdin
    -b /proc/self/fd/1:/dev/stdout -b /proc/self/fd/2:/dev/stderr)
  [ "${G_COMPAT:-0}" = 1 ] && P+=(-b /sys)
  unset LD_PRELOAD
  PROOT_TMP_DIR="${TMPDIR:-$PREFIX/tmp}" "${P[@]}" \
    /usr/bin/env -i HOME=/root USER=root SBX_NAME="${G_NAME:-sbx}" LANG=C.UTF-8 TERM="${TERM:-xterm-256color}" \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

proot_run(){ # proot_run <rootfs> [cmd…]
  local root="$1"; shift
  # Red: resolv.conf + hosts dentro del rootfs => internet con el DNS del teléfono/público
  mkdir -p "$root/etc" "$root/tmp" "$root/root"
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\nnameserver 8.8.8.8\n' > "$root/etc/resolv.conf"
  grep -q localhost "$root/etc/hosts" 2>/dev/null || printf '127.0.0.1 localhost\n::1 localhost\n' > "$root/etc/hosts"
  mkdir -p "$root/etc/profile.d"
  cat > "$root/etc/profile.d/00-sbx-lock.sh" <<'LOCK'
# Candado SBX: visible aunque .bashrc redefina PS1
[ -n "${SBX_NAME:-}" ] || SBX_NAME="$(cat /etc/sbx-lock 2>/dev/null)"
if [ -n "${SBX_NAME:-}" ] && [ -n "${BASH_VERSION:-}" ]; then
  __sbx_lock(){ case "$PS1" in "🔒"*) ;; *) PS1="🔒[sbx:$SBX_NAME] $PS1";; esac; printf '\033]0;🔒 SBX:%s\007' "$SBX_NAME"; }
  PROMPT_COMMAND="__sbx_lock${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
  printf '\n\033[1;32m🔒 SANDBOX ACTIVO: %s\033[0m\n   Modo: %s · red: compartida con el telefono\n\n' "$SBX_NAME" "$(cat /etc/sbx-mode 2>/dev/null)"
fi
LOCK
  echo "$G_NAME" > "$root/etc/sbx-lock"
  local mode="normal"
  [ "${G_EPH:-0}" = 1 ] && mode="efimero (se descarta al salir)"
  [ "${G_USER:-0}" = 1 ] && mode="$mode · usuario no root"
  echo "$mode" > "$root/etc/sbx-mode"

  local cmd=("$@"); [ ${#cmd[@]} -gt 0 ] || cmd=(/bin/bash -l)
  [ -x "$root/bin/bash" ] || { [ ${#cmd[@]} -eq 2 ] && [ "${cmd[0]}" = "/bin/bash" ] && cmd=(/bin/sh -l); }

  if [ "${G_USER:-0}" = 1 ]; then
    # Crea (una vez) el usuario sin privilegios "sbx" y ejecuta como él
    _px "$root" /bin/sh -c 'id sbx >/dev/null 2>&1 || useradd -m -s /bin/bash sbx 2>/dev/null || adduser -D -s /bin/sh sbx 2>/dev/null || true' || true
    if [ $# -eq 0 ]; then cmd=(su -l sbx)
    else cmd=(su -l sbx -c "$(printf '%q ' "$@")"); fi
  fi
  _px "$root" "${cmd[@]}"
}

FAKEROOT=(); command -v proot >/dev/null 2>&1 && FAKEROOT=(proot --link2symlink -0)
# ---------- Instalar rootfs desde distro / URL / archivo --------------------
fetch_tarball(){ # fetch_tarball <url> <dest>
  info "Descargando: $1"
  curl -fL --proto '=https' --tlsv1.2 --retry 3 --progress-bar -o "$2" "$1" || die "Descarga fallida"
}
extract_tarball(){ # extract_tarball <file> <dest>
  local tb="$1" dest="$2" strip=0 top size
  top="$(tar -tf "$tb" 2>/dev/null | head -50 | cut -d/ -f1 | sed 's/^\.$//' | sort -u | grep -v '^$' || true)"
  # Un solo directorio raíz (p.ej. kali-arm64/) => quitarlo
  if [ "$(echo "$top" | wc -l)" -eq 1 ] && [ -n "$top" ] && [ "$top" != "bin" ] && [ "$top" != "etc" ]; then strip=1; fi
  size="$(stat -c %s "$tb")"
  mkdir -p "$dest"
  info "Extrayendo rootfs…"
  case "$tb" in
    *.tar.xz|*.txz)  xz -dc "$tb" ;;
    *.tar.gz|*.tgz)  gzip -dc "$tb" ;;
    *.tar.zst)       zstd -dcq "$tb" ;;
    *.tar)           cat "$tb" ;;
    *) die "Formato no soportado: $tb" ;;
  esac | progress "" "Extrayendo" \
    | ${FAKEROOT[@]+"${FAKEROOT[@]}"} tar -C "$dest" -xpf - --strip-components="$strip" --exclude='dev/*' 2>/dev/null \
    || die "Falló la extracción"
  : "$size"
}
find_pd_rootfs(){ # busca el rootfs que dejó proot-distro (layout viejo y nuevo)
  local n="$1" p
  for p in "$PREFIX/var/lib/proot-distro/installed-rootfs/$n" \
           "$PREFIX/var/lib/proot-distro/containers/$n/rootfs"; do
    [ -d "$p" ] && { echo "$p"; return 0; }
  done; return 1
}

# =============================================================================
cmd_create(){
  local name="${1:-}" distro="nethunter" url="" file="" max="$DEFAULT_MAX_ATTEMPTS" sd=1
  [ -n "$name" ] || die "Uso: sbx create <nombre> [--distro nethunter|debian|ubuntu|alpine|…] [--url URL] [--file ruta.tar.*] [--max-attempts N] [--no-selfdestruct]"
  shift; valid_name "$name"
  while [ $# -gt 0 ]; do case "$1" in
    --distro) distro="$2"; shift 2;;
    --url) url="$2"; shift 2;;
    --file) file="$2"; shift 2;;
    --max-attempts) max="$2"; shift 2;;
    --no-selfdestruct) sd=0; shift;;
    *) die "Opción desconocida: $1";; esac; done
  [[ "$max" =~ ^[0-9]+$ ]] && [ "$max" -ge 1 ] || die "--max-attempts debe ser ≥1"
  exists "$name" && die "Ya existe un sandbox llamado '$name'"
  need_deps; mkdir -p "$SBX_HOME" "$SBX_RUN"
  banner
  info "Creando sandbox ${BO}$name${N} (distro: $distro)"
  ask_new_pass
  local run tmpd; run="$(rpath "$name")"; wipe_dir "$run"; mkdir -p "$run"
  tmpd="$(mktemp -d "$SBX_HOME/.dl.XXXXXX")"
  trap 'wipe_dir "$tmpd"; wipe_dir "$run"' EXIT

  if [ -n "$file" ]; then
    [ -f "$file" ] || die "No existe: $file"; extract_tarball "$file" "$run"
  elif [ -n "$url" ] || [ "$distro" = "nethunter" ] || [ "$distro" = "kali" ]; then
    url="${url:-$NH_URL_DEFAULT}"
    fetch_tarball "$url" "$tmpd/rootfs.tar.${url##*.}"
    extract_tarball "$tmpd/rootfs.tar.${url##*.}" "$run"
  else
    command -v proot-distro >/dev/null 2>&1 || { info "Instalando proot-distro"; pkg install -y proot-distro >/dev/null 2>&1 || die "No se pudo instalar proot-distro"; }
    local alias="sbx-$name-$$"
    info "Instalando $distro con proot-distro…"
    proot-distro install -n "$alias" "$distro" 2>/dev/null || proot-distro install --override-alias "$alias" "$distro" \
      || die "proot-distro no pudo instalar '$distro'"
    local src; src="$(find_pd_rootfs "$alias")" || die "No encuentro el rootfs de proot-distro"
    info "Moviendo rootfs al área privada…"
    tar -C "$src" -cf - . 2>/dev/null | progress "$(du -sb "$src" | cut -f1)" "Copiando" | tar -C "$run" -xpf - 2>/dev/null
    proot-distro remove "$alias" >/dev/null 2>&1 || true
  fi
  [ -d "$run/etc" ] || die "El rootfs no parece válido (sin /etc)"

  seal "$name" "$run"
  meta_set "$name" distro "$distro"; meta_set "$name" max_attempts "$max"
  meta_set "$name" selfdestruct "$sd"; meta_set "$name" attempts 0
  meta_set "$name" created "$(date -Iseconds)"
  wipe_dir "$run"; trap - EXIT; wipe_dir "$tmpd"
  ok "Listo. Entra con:  ${BO}bash sbx.sh open $name${N}"
  if [ "$sd" = "1" ]; then warn "Autodestrucción ACTIVA: $max contraseñas incorrectas seguidas borran el sandbox."; fi
}

cmd_open(){
  local name="${1:-}"; [ -n "$name" ] || die "Uso: sbx open <nombre> [--ephemeral] [--user] [--compat] [-- comando]"; shift || true
  G_EPH=0; G_USER=0; G_COMPAT=0; G_NONET=0; G_SECCOMP=0; G_RAM=0; G_NOCHANGE=0; G_MARK=""; G_TOOLS=""
  while [ $# -gt 0 ]; do case "$1" in
    --ephemeral|--efimero) G_EPH=1; shift;;
    --user)    G_USER=1; shift;;
    --compat)  G_COMPAT=1; shift;;
    --no-net)  G_NONET=1; shift;;
    --seccomp) G_SECCOMP=1; shift;;
    --ram)     G_RAM=1; shift;;
    --tools)   G_TOOLS="basico"; if [ "${2:-}" = basico ] || [ "${2:-}" = completo ] || [ "${2:-}" = vpn ]; then G_TOOLS="$2"; shift; fi; shift;;
    --) shift; break;;
    *) break;; esac; done
  valid_name "$name"; exists "$name" || die "No existe '$name'"
  need_deps; banner
  if [ "$G_RAM" = 1 ]; then
    if [ -d /dev/shm ] && [ -w /dev/shm ]; then SBX_RUN="/dev/shm/sbx-$(id -u)"; mkdir -p "$SBX_RUN"; info "Contenido descifrado en RAM: $SBX_RUN"
    else warn "Este dispositivo no ofrece un RAM-disk escribible (comun en Android sin root); sigo usando disco."; fi
  fi
  if [ "$(meta_get "$name" type)" = "vm" ]; then need_vm_deps; fi
  local run lock; run="$(rpath "$name")"; lock="$SBX_HOME/$name.lock"
  if [ "$G_EPH" = 1 ]; then run="$SBX_RUN/$name.eph.$$"; fi
  if [ -f "$lock" ] && kill -0 "$(cat "$lock")" 2>/dev/null; then die "'$name' ya está abierto (pid $(cat "$lock"))"; fi
  if [ "$G_EPH" != 1 ] && [ -d "$run" ]; then warn "Quedó una sesión previa sin cerrar; se recuperará al volver a cifrar."; fi

  local tries=0
  until authenticate "$name"; do
    tries=$((tries+1)); [ $tries -ge 10 ] && die "Demasiados intentos."
  done
  ok "Contraseña correcta."
  G_NAME="$name"; G_RUN="$run"; G_LOCK="$lock"; G_PASS="$PASS"; G_MARK=""
  if [ ! -d "$run" ] || [ -z "$(ls -A "$run" 2>/dev/null)" ]; then
    unseal "$name" "$run"
    # Marcador: si al salir nada cambio (por ctime), se omite el re-cifrado completo.
    G_MARK="$SBX_HOME/.mark.$name.$$"; : > "$G_MARK"; sleep 0.2
  fi
  if [ -n "$G_TOOLS" ] && [ "$(meta_get "$name" type)" != "vm" ]; then
    mkdir -p "$run/root" && tools_script > "$run/root/sbx-tools.sh" && chmod 700 "$run/root/sbx-tools.sh"
    info "Kit de herramientas listo. Dentro del sandbox ejecuta:  ${BO}sh /root/sbx-tools.sh $G_TOOLS${N}"
  fi
  echo $$ > "$lock"
  if command -v termux-wake-lock >/dev/null 2>&1; then timeout 5 termux-wake-lock >/dev/null 2>&1 || true; fi

  # Siempre re-cifrar y limpiar al salir (salida normal, Ctrl+C, cierre de Termux)
  _close(){
    trap - EXIT INT TERM HUP
    echo; info "Cerrando sandbox…"
    PASS="$G_PASS"
    if [ "$G_EPH" = 1 ]; then
      wipe_dir "$G_RUN"; printf '\033]0;Termux\007'
      ok "Sesion efimera descartada: ningun cambio se guardo."
    elif [ "$G_NOCHANGE" = 1 ] || { [ -n "$G_MARK" ] && [ -f "$G_MARK" ] && ! run_changed "$G_RUN" "$G_MARK"; }; then
      wipe_dir "$G_RUN"; printf '\033]0;Termux\007'
      ok "Sin cambios: no hace falta volver a cifrar (cierre rapido). El contenedor sigue intacto."
    elif seal "$G_NAME" "$G_RUN"; then wipe_dir "$G_RUN"; ok "Datos en claro eliminados."; printf '\033]0;Termux\007'; printf '%s🔐 Sandbox cerrado y cifrado%s\n' "$C" "$N"; else warn "Revisa $G_RUN (no se pudo sellar)"; fi
    rm -f "$G_LOCK" "$G_MARK"
    if command -v termux-wake-unlock >/dev/null 2>&1; then timeout 5 termux-wake-unlock >/dev/null 2>&1 || true; fi
  }
  trap _close EXIT; trap 'exit 130' INT TERM HUP

  printf '\033]0;🔒 SBX:%s\007' "$name"
  printf '%s%s 🔒 SANDBOX ACTIVO: %s %s\n' "$G" "$BO" "$name" "$N"
  if [ "$(meta_get "$name" type)" != "vm" ]; then ok "Internet: comparte la red del teléfono · escribe 'exit' para salir"; fi
  if [ "$(meta_get "$name" type)" = "vm" ]; then
    vm_run "$run" || true
  else
    proot_run "$run" "$@" || true
  fi
}

cmd_close(){ # recuperar sesión colgada: re-cifra y limpia
  local name="${1:-}"; [ -n "$name" ] || die "Uso: sbx close <nombre>"; valid_name "$name"
  need_deps; local run; run="$(rpath "$name")"
  [ -d "$run" ] || die "No hay sesión abierta de '$name'"
  authenticate "$name" || exit 1
  seal "$name" "$run" && wipe_dir "$run" && rm -f "$SBX_HOME/$name.lock"
}

cmd_list(){
  mkdir -p "$SBX_HOME"; banner
  printf '%s%-18s %-12s %-10s %-9s %s%s\n' "$BO" NOMBRE DISTRO TAMAÑO AUTODEST ESTADO "$N"
  local f n any=0
  for f in "$SBX_HOME"/*.sbx; do [ -e "$f" ] || continue; any=1
    n="$(basename "$f" .sbx)"
    printf '%-18s %-12s %-10s %-9s %s\n' "$n" "$(meta_get "$n" distro)" \
      "$(numfmt --to=iec "$(stat -c %s "$f")" 2>/dev/null || stat -c %s "$f")" \
      "$([ "$(meta_get "$n" selfdestruct)" = 1 ] && echo "$(meta_get "$n" max_attempts) fallos" || echo no)" \
      "$([ -d "$(rpath "$n")" ] && echo "${Y}🔓 ABIERTO (en claro)${N}" || echo "${G}🔒 cifrado${N}")"
  done; [ $any -eq 1 ] || echo "(sin sandboxes)"
  echo; echo "Aceleracion de VM: $(kvm_label)"
}

cmd_destroy(){
  local name="${1:-}"; [ -n "$name" ] || die "Uso: sbx destroy <nombre>"; valid_name "$name"
  exists "$name" || die "No existe '$name'"
  local c; read -r -p "  ⚠ Destruir '$name' PARA SIEMPRE. Escribe el nombre para confirmar: " c </dev/tty
  [ "$c" = "$name" ] || die "Cancelado."
  wipe_dir "$(rpath "$name")"; wipe_file "$(cpath "$name")"; rm -f "$(mpath "$name")" "$SBX_HOME/$name.lock"
  ok "'$name' destruido."
}

cmd_passwd(){
  local name="${1:-}"; [ -n "$name" ] || die "Uso: sbx passwd <nombre>"; valid_name "$name"; exists "$name" || die "No existe"
  need_deps; authenticate "$name" || exit 1
  local old="$PASS" run; run="$(rpath "$name")"
  unseal "$name"
  ask_new_pass; seal "$name" "$run"; wipe_dir "$run"; : "$old"
  ok "Contraseña cambiada."
}

cmd_export(){ # copia el archivo cifrado (backup) — sigue protegido por la contraseña
  local name="${1:-}" dst="${2:-}"; [ -n "$name" ] && [ -n "$dst" ] || die "Uso: sbx export <nombre> <destino>"
  exists "$name" || die "No existe"; cp "$(cpath "$name")" "$dst" && ok "Copia cifrada en $dst"
}

cmd_help(){ banner; cat <<EOF
${BO}Sin argumentos abre el menu interactivo.${N}
${BO}Comandos${N}
  create  <nombre> [--distro nethunter|debian|ubuntu|alpine|archlinux|…]
                   [--url URL_rootfs.tar.xz] [--file rootfs.tar.*]
                   [--max-attempts N] [--no-selfdestruct]
  vm-create <nombre> [--distro debian|ubuntu|alpine|kali] [--url URL|--file img]
                     [--size 8G] [--no-seed]   Crea una VM QEMU cifrada
  log <nombre> [--copy]           Registro de la ultima sesion de una VM (--copy lo copia al portapapeles)
  doctor                          Diagnostico: dependencias, KVM, espacio, integridad del script
  vm-stop <nombre> [--force]      Apaga una VM en ejecucion (tambien: 'salir' dentro de la VM)
  open    <nombre> [--ephemeral] [--user] [--compat] [--no-net] [-- comando]
                          Descifra, abre shell, re-cifra al salir
                          --ephemeral  descarta TODOS los cambios al salir
                          --user       entra como usuario sin privilegios
                          --compat     monta /sys (menos aislamiento)
                          --no-net     VM sin tarjeta de red
                          --seccomp    filtro seccomp de QEMU (experimental)
                          --ram        descifra en RAM si el dispositivo lo permite
                          --tools [basico|completo|vpn]  ofrece el kit de herramientas de seguridad dentro del sandbox
  close   <nombre>                Recupera/re-cifra una sesión que quedó abierta
  list                            Lista sandboxes
  passwd  <nombre>                Cambia la contraseña
  export  <nombre> <destino>      Copia de seguridad (sigue cifrada)
  destroy <nombre>                Destrucción manual irrecuperable

${BO}Ejemplos${N}
  bash sbx.sh create kali --distro nethunter
  bash sbx.sh create deb  --distro debian --max-attempts 5
  bash sbx.sh open kali
  bash sbx.sh open kali -- apt update

Datos en: $SBX_HOME
EOF
}


# =============================================================================
#  MODO VM (QEMU): aislamiento real con maquina virtual
#  - El guest NO comparte kernel, procesos ni sistema de archivos con Termux.
#  - Disco cifrado en reposo igual que los sandboxes proot (mismo contenedor .sbx).
#  - Red en modo usuario (SLIRP): internet sin exponer servicios del telefono;
#    con --no-net la VM queda sin red.
# =============================================================================
VM_DEFAULT_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-arm64.qcow2"

need_vm_deps(){
  local c missing=0
  for c in qemu-system-aarch64 qemu-img; do command -v "$c" >/dev/null 2>&1 || missing=1; done
  [ -f "$PREFIX/share/qemu/edk2-aarch64-code.fd" ] || missing=1
  [ $missing -eq 0 ] && return 0
  warn "Faltan paquetes de QEMU"
  command -v pkg >/dev/null 2>&1 || die "Instala: qemu-system-aarch64-headless qemu-utils qemu-common ovmf"
  local log; log="$(mktemp)"
  { pkg install -y qemu-system-aarch64-headless qemu-utils qemu-common ovmf >"$log" 2>&1; } || {
    tail -8 "$log" >&2; rm -f "$log"
    die "No se pudo instalar QEMU. Prueba: pkg update && pkg install qemu-system-aarch64-headless qemu-utils qemu-common ovmf"; }
  rm -f "$log"
}


# ---- Imagenes de VM por distro --------------------------------------------
vm_image_url(){ # vm_image_url <distro> -> imprime URL (o falla con mensaje)
  local base f
  case "$1" in
    debian) echo "$VM_DEFAULT_URL";;
    ubuntu) echo "https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img";;
    alpine)
      base="https://dl-cdn.alpinelinux.org/alpine/latest-stable/releases/cloud"
      local idx; idx="$(curl -fsSL "$base/" 2>/dev/null)"
      # Nombres actuales: alpine-X.Y.Z-aarch64-cloudinit-rN.qcow2 (sin 'metal' ni 'tiny'); se mantiene el formato antiguo como respaldo
      f="$(printf '%s' "$idx" | grep -o 'alpine-[0-9.]*-aarch64-cloudinit-r[0-9]*\.qcow2' | sort -uV | tail -1)"
      [ -n "$f" ] || f="$(printf '%s' "$idx" | grep -o 'nocloud_alpine-[0-9.]*-aarch64-uefi-cloudinit-r[0-9]*\.qcow2' | sort -uV | tail -1)"
      [ -n "$f" ] || { warn "No pude resolver la imagen de Alpine; usa --url."; return 1; }
      echo "$base/$f";;
    kali|nethunter)
      for base in "https://kali.download/cloud-images/current" "https://cdimage.kali.org/current"; do
        f="$(curl -fsSL "$base/" 2>/dev/null | grep -o 'kali-linux-[0-9.]*-cloud-genericcloud-arm64\.tar\.xz' | sort -uV | tail -1)"
        [ -n "$f" ] && { echo "$base/$f"; return 0; }
      done
      warn "No pude resolver la imagen cloud de Kali. Descargala de kali.org/get-kali (seccion Cloud, arm64) y usa --file o --url."
      return 1;;
    arch|archlinux)
      warn "Arch Linux no publica imagen de VM aarch64 oficial. Usa --url o --file con una imagen qcow2 arm64 propia."
      return 1;;
    *) warn "Distro de VM desconocida: $1"; return 1;;
  esac
}

# Extrae el disco de un archivo (tar.xz/tar.gz con .raw/.img/.qcow2) o lo copia tal cual.
vm_extract_disk(){ # vm_extract_disk <origen> <destino>
  local src="$1" dst="$2" magic member
  magic="$(head -c 4 "$src" | od -An -tx1 | tr -d ' \n')"
  case "$magic" in
    fd377a58|1f8b*)
      member="$(tar -tf "$src" 2>/dev/null | grep -E '\.(raw|img|qcow2)$' | head -1)"
      [ -n "$member" ] || die "No encontre un disco (.raw/.img/.qcow2) dentro del archivo"
      info "Extrayendo disco: $member"
      tar -xOf "$src" "$member" | progress "" "Extrayendo" > "$dst" || die "Fallo la extraccion del disco";;
    *) cp "$src" "$dst";;
  esac
}

# Semilla cloud-init: crea el usuario "sbx" con la contrasena que elijas (sin ella
# las imagenes cloud no permiten iniciar sesion).
vm_make_seed(){ # vm_make_seed <dir>
  local d="$1" mk="" pw1 pw2 hash
  for c in xorriso genisoimage mkisofs; do command -v "$c" >/dev/null 2>&1 && { mk="$c"; break; }; done
  if [ -z "$mk" ]; then
    info "Instalando xorriso (para la semilla cloud-init)…"
    pkg install -y xorriso >/dev/null 2>&1 || die "No pude instalar xorriso (pkg install xorriso)"; mk=xorriso
  fi
  echo "  Usuario dentro de la VM: ${BO}sbx${N} (con sudo). Elige su contrasena."
  while true; do
    ask_pass "  Contrasena de 'sbx' en la VM: "; pw1="$PASS"
    ask_pass "  Repite: "; pw2="$PASS"
    [ -n "$pw1" ] && [ "$pw1" = "$pw2" ] && break
    warn "Vacia o no coinciden."; [ -n "${SBX_PASS:-}" ] && die "contrasena invalida"
  done
  hash="$(openssl passwd -6 -stdin <<<"$pw1")"
  mkdir -p "$d/seed"
  printf 'instance-id: sbx-%s\nlocal-hostname: sbx\n' "$RANDOM" > "$d/seed/meta-data"
  cat > "$d/seed/user-data" <<UD
#cloud-config
users:
  - name: sbx
    shell: /bin/bash
    groups: [sudo, wheel]
    sudo: ALL=(ALL) NOPASSWD:ALL
    lock_passwd: false
    passwd: '$hash'
ssh_pwauth: true
write_files:
  - path: /usr/local/bin/salir
    permissions: '0755'
    content: |
      #!/bin/sh
      echo 'Apagando la VM...'
      if [ "\$(id -u)" = 0 ]; then exec poweroff
      elif command -v sudo >/dev/null 2>&1; then exec sudo poweroff
      elif command -v doas >/dev/null 2>&1; then exec doas poweroff
      else exec su -c poweroff; fi
  - path: /etc/profile.d/sbx-net.sh
    permissions: '0644'
    content: |
      # Aviso de SBX: se muestra solo si la VM tiene ruta de red
      if grep -qs '^[^ ]*[[:space:]]00000000[[:space:]]' /proc/net/route; then
        printf '\n  *** RED ACTIVA ***\n  Usala solo para descargar codigo y repositorios.\n  No ejecutes ese codigo con internet. Escribe: salir\n  y reabre la VM con la red desactivada.\n\n'
      fi
disable_root: false
chpasswd:
  expire: false
  list: |
    root:$hash
UD
  if [ "$mk" = "xorriso" ]; then xorriso -as mkisofs -V cidata -J -r -o "$d/seed.iso" "$d/seed" >/dev/null 2>&1
  else "$mk" -V cidata -J -r -o "$d/seed.iso" "$d/seed" >/dev/null 2>&1; fi
  [ -f "$d/seed.iso" ] || die "No se pudo crear seed.iso"
  wipe_dir "$d/seed"
  ok "Semilla cloud-init creada (usuario: sbx)"
}

cmd_vm_create(){
  local name="${1:-}" url="" file="" size="" max="$DEFAULT_MAX_ATTEMPTS" sd=1 vdistro="" seed=-1 sha=""
  [ -n "$name" ] || die "Uso: sbx vm-create <nombre> [--distro debian|ubuntu|alpine|kali] [--url URL|--file imagen] [--size 8G] [--no-seed] [--max-attempts N] [--no-selfdestruct]"
  shift; valid_name "$name"
  while [ $# -gt 0 ]; do case "$1" in
    --distro) vdistro="$2"; shift 2;;
    --url) url="$2"; shift 2;;
    --file) file="$2"; shift 2;;
    --size) size="$2"; shift 2;;
    --no-seed) seed=0; shift;;
    --sha256) sha="$2"; shift 2;;
    --max-attempts) max="$2"; shift 2;;
    --no-selfdestruct) sd=0; shift;;
    *) die "Opcion desconocida: $1";; esac; done
  exists "$name" && die "Ya existe '$name'"
  if [ -z "$vdistro" ]; then
    if kvm_ok; then vdistro="debian"; else vdistro="alpine"; info "Sin KVM: se usa Alpine por defecto (arranca en segundos). Cambia con --distro."; fi
  fi
  # Todas las imagenes llevan cloud-init: el script crea el usuario y la contrasena solo.
  if [ "$seed" = "-1" ]; then seed=1; fi
  need_deps; need_vm_deps; mkdir -p "$SBX_HOME" "$SBX_RUN"; banner
  if ! { [ -r /dev/kvm ] && [ -w /dev/kvm ]; } && [ "$vdistro" != "alpine" ]; then
    warn "Este dispositivo no tiene KVM: Debian/Ubuntu/Kali en VM arrancan muy lento (minutos) y pueden dejar el telefono sin respuesta."
    warn "Recomendado sin KVM: --distro alpine (arranca en segundos). Para Kali/NetHunter usa un contenedor proot."
  fi
  info "Creando VM cifrada ${BO}$name${N} (QEMU aarch64)"
  ask_new_pass
  local run tmpd; run="$(rpath "$name")"; wipe_dir "$run"; mkdir -p "$run"
  tmpd="$(mktemp -d "$SBX_HOME/.dl.XXXXXX")"
  trap 'wipe_dir "$tmpd"; wipe_dir "$run"' EXIT
  local src
  if [ -n "$file" ]; then
    [ -f "$file" ] || die "No existe: $file"; src="$file"
  else
    if [ -z "$url" ]; then url="$(vm_image_url "$vdistro")" || die "Sin imagen para '$vdistro'"; fi
    src="$tmpd/download"; fetch_tarball "$url" "$src"
    if [ -n "$sha" ]; then
      echo "$sha  $src" | sha256sum -c - >/dev/null 2>&1 || die "El SHA-256 de la imagen NO coincide. Descarga descartada."
      ok "SHA-256 de la imagen verificado"
    else
      warn "Imagen descargada SIN verificar (usa --sha256 <hash oficial> para comprobarla)."
    fi
  fi
  vm_extract_disk "$src" "$run/disk.img"
  [ -f "$tmpd/download" ] && rm -f "$tmpd/download"
  local fmt; fmt="$(qemu-img info "$run/disk.img" 2>/dev/null | awk '/file format/{print $3}')"
  [ -n "$fmt" ] || die "Imagen de disco no reconocida por qemu-img"
  if [ "$fmt" != "qcow2" ]; then
    spin "Convirtiendo a qcow2" qemu-img convert -O qcow2 "$run/disk.img" "$run/disk.qcow2" || die "Conversion fallida"
    rm -f "$run/disk.img"
  else mv "$run/disk.img" "$run/disk.qcow2"; fi
  if [ -n "$size" ]; then spin "Ampliando disco a $size" qemu-img resize "$run/disk.qcow2" "$size" || die "No se pudo ampliar"; fi
  if [ "$seed" = "1" ]; then vm_make_seed "$run"; fi
  ZL=1 seal "$name" "$run"
  meta_set "$name" type vm; meta_set "$name" distro "vm-$vdistro"
  meta_set "$name" max_attempts "$max"; meta_set "$name" selfdestruct "$sd"; meta_set "$name" attempts 0
  meta_set "$name" created "$(date -Iseconds)"
  wipe_dir "$run"; trap - EXIT; wipe_dir "$tmpd"
  ok "VM lista. Abrela con:  ${BO}bash sbx.sh open $name${N}"
  if [ "$seed" = "1" ]; then info "Inicia sesion en la VM con el usuario 'sbx' y la contrasena que elegiste."
  else warn "Sin semilla: usa las credenciales por defecto de la imagen."; fi
}

# Lanza la VM. $1 = directorio con disk.qcow2
vm_run(){
  local d="$1" accel cpu fw net
  fw="$PREFIX/share/qemu/edk2-aarch64-code.fd"
  [ -f "$d/efi.img" ] || { truncate -s 64m "$d/efi.img"; dd if="$fw" of="$d/efi.img" conv=notrunc status=none; }
  info "$(kvm_label)"
  if kvm_ok; then accel="kvm"; cpu="host"
  else
    # "-cpu max" activa pointer-authentication, que en emulacion por software es muy lenta.
    # cortex-a72 arranca Debian/Ubuntu/Alpine/Kali arm64 sin ese coste.
    accel="tcg,thread=multi,tb-size=$(vm_tb_size "${SBX_VM_MEM:-$(vm_default_mem "$G_NAME")}")"; cpu="${SBX_VM_CPU:-cortex-a72}"
    warn "Sin KVM: emulacion por software. El primer arranque puede tardar 2-5 minutos sin mostrar nada; espera el prompt 'login:'."
  fi
  # Sin red: la VM se lanza SIN dispositivo de red (-nic none). Dentro no existe ninguna
  # interfaz que activar; la configuracion de QEMU no es accesible desde el invitado.
  local netargs=(-netdev "user,id=n0" -device virtio-net-pci,netdev=n0)
  if [ "${G_NONET:-0}" = 1 ]; then netargs=(-nic none); fi
  local seccomp=()
  if [ "${G_SECCOMP:-0}" = 1 ] || [ "${SBX_QEMU_SANDBOX:-0}" = 1 ]; then
    seccomp=(-sandbox "on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny")
    info "Filtro seccomp de QEMU activado (experimental en Android: si QEMU no arranca, reintenta sin --seccomp)"
  fi
  local snap=() seedargs=(); [ "${G_EPH:-0}" = 1 ] && snap=(-snapshot)
  [ -f "$d/seed.iso" ] && seedargs=(-drive "file=$d/seed.iso,if=virtio,format=raw,readonly=on")
  local toolargs=()
  if [ -n "${G_TOOLS:-}" ]; then
    if tools_prepare_vm "$d"; then
      local tdev="/dev/vdb"; [ -f "$d/seed.iso" ] && tdev="/dev/vdc"
      toolargs=(-drive "file=$d/tools.iso,if=virtio,format=raw,readonly=on")
      info "Kit de herramientas adjunto. Dentro de la VM (como root):"
      printf '    %smount -t iso9660 -o ro %s /mnt && sh /mnt/instalar.sh %s%s\n' "$BO" "$tdev" "$G_TOOLS" "$N"
      if [ "${G_NONET:-0}" = 1 ]; then warn "Esta VM esta sin red: el kit necesita internet para instalar. Reabre con la red activada."; fi
    else warn "No pude crear el kit de herramientas; sigo sin el."; fi
  fi
  if [ "${G_NONET:-0}" != 1 ]; then vm_check_listeners || return 1; fi
  local vmem="${SBX_VM_MEM:-$(vm_default_mem "$G_NAME")}" vcpus="${SBX_VM_CPUS:-$(vm_default_cpus)}" av
  av="$(mem_avail_mb)"
  if [ -n "$av" ] && [ "$vmem" -gt $((av*7/10)) ]; then
    warn "La VM pide ${vmem} MB pero solo hay ${av} MB libres: Android podria cerrar Termux. Reduce con SBX_VM_MEM=<MB>."
  fi
  info "VM: ${vmem} MB de RAM · ${vcpus} CPU(s)"
  local eb; eb="$(vm_boot_base "$G_NAME")"
  info "Arranque estimado: ~$(fmt_t "$eb") ($(kvm_ok && echo con KVM || echo "sin KVM, emulacion")). Veras la barra de etapas abajo y el tiempo restante."
  local ctl="$SBX_HOME/$G_NAME.vmctl"
  echo "$d" > "$ctl"
  printf '%s%s 🔒 VM ACTIVA: %s %s\n' "$G" "$BO" "$G_NAME" "$N"
  info "Para APAGARLA: escribe ${BO}salir${N} dentro de la VM"
  info "  · o usa el boton 'Apagar' de la notificacion (requiere Termux:API)"
  info "  · o desde otra sesion de Termux: bash sbx.sh vm-stop $G_NAME"
  info "  · o Ctrl+A y luego X (cierra de golpe)"
  if [ "${G_NONET:-0}" = 1 ]; then info "Red de la VM: ${R}${BO}SIN TARJETA DE RED${N} (no se puede activar desde dentro)"
  else
    printf '\n%s%s  RED ACTIVA: usala solo para DESCARGAR  %s\n' "$R" "$BO" "$N"
    echo "   - Con internet: clona repositorios y descarga paquetes (git clone, apt/apk)."
    echo "   - NO ejecutes ni pruebes ese codigo con internet encendido."
    echo "   - Termina de descargar, escribe ${BO}salir${N} y reabre la VM con la red DESACTIVADA"
    echo "     (menu > opcion 2 'Red de la VM', o  bash sbx.sh open $G_NAME --no-net)."
    echo "   - La VM tambien alcanza servicios del telefono en 10.0.2.2: no dejes nada sensible escuchando."
    echo
  fi
  : > "$SBX_HOME/logs/vm-$G_NAME.steps" 2>/dev/null || true
  vm_step "notificacion (Termux:API)"
  vm_notify_on "$G_NAME"
  vm_step "notificacion ok; preparando QEMU"
  local rc=0 dbg=() barpid="" rows=24 slog="$d/serial.log"
  : > "$slog"
  local gate=0
  if [ -t 1 ] && [ "${SBX_NOBAR:-0}" != 1 ] && [ "${SBX_SHOWBOOT:-0}" != 1 ]; then gate=1; fi
  if [ "${SBX_DEBUG:-0}" = 1 ]; then
    dbg=(-d guest_errors,unimp -D "$SBX_HOME/qemu-debug.log")
    info "DEBUG: registro de QEMU en $SBX_HOME/qemu-debug.log"
  fi
  local lf logdir="$SBX_HOME/logs" syncpid=""
  mkdir -p "$logdir"; lf="$(vm_logfile "$G_NAME")"
  [ -f "$lf" ] && mv -f "$lf" "$lf.prev" 2>/dev/null; rm -f "$lf.boot"
  vm_log_header "$lf" "$G_NAME" "$accel" "$cpu" "$vmem" "$vcpus"
  vm_log_sync "$slog" "$lf.boot" & syncpid=$!
  local wdpid=""
  ( sleep 150; if [ ! -s "$slog" ]; then
      printf '\n[!] 150 s sin salida de la VM. En emulacion el firmware UEFI tarda mucho. Si sigue igual:\n    - cierra con Ctrl+A y X, y reintenta con menos recursos: SBX_VM_CPUS=1 SBX_VM_MEM=384\n    - o usa un proot (Debian/Alpine/Kali) en vez de VM: es inmediato sin KVM.\n' >&2
    fi ) & wdpid=$!
  local qargs=(-M virt -accel "$accel" -cpu "$cpu" -m "$vmem" -smp "$vcpus"
    -nodefaults -display none -monitor none
    -chardev "stdio,id=c0,mux=on,signal=off,logfile=$slog" -serial chardev:c0 "${seccomp[@]}" "${dbg[@]}"
    -pidfile "$d/qemu.pid" -qmp "unix:$d/qmp.sock,server,nowait"
    -drive if=pflash,format=raw,file="$d/efi.img"
    -drive file="$d/disk.qcow2",if=virtio,format=qcow2 "${snap[@]}" "${seedargs[@]}" "${toolargs[@]}"
    "${netargs[@]}" -device virtio-rng-pci)
  { printf 'cmd: qemu-system-aarch64'; printf ' %q' "${qargs[@]}"; echo; echo "--- inicio $(date +%T) ---"; } >> "$lf" 2>/dev/null || true
  vm_step "lanzando QEMU"
  local t_start=$SECONDS
  if [ "$gate" = 1 ]; then
    info "Mostrando barra de arranque; la consola aparece sola al estar lista (SBX_SHOWBOOT=1 para ver todo el texto)."
    TMPDIR="$d" qemu-system-aarch64 "${qargs[@]}" 2> >(tee -a "$lf" >&2) | vm_gate "$slog" "$G_NAME" "$(kvm_plain)" "$(vm_boot_base "$G_NAME")" "$lf" || rc=$?
  else
    TMPDIR="$d" qemu-system-aarch64 "${qargs[@]}" 2> >(tee -a "$lf" >&2) || rc=$?
  fi
  kill "$syncpid" 2>/dev/null || true; wait "$syncpid" 2>/dev/null || true
  { echo "--- fin: codigo de salida $rc · duracion $((SECONDS-t_start)) s ---"
    echo "--- consola (solo hasta el login; lo que escribes despues no se guarda) ---"
    vm_boot_part "$slog"; } >> "$lf" 2>/dev/null || true
  rm -f "$lf.boot"
  echo; info "Registro guardado: $lf   (ver: bash sbx.sh log $G_NAME)"
  if [ "$rc" != 0 ]; then warn "QEMU termino con error $rc. Ultimas lineas del registro:"; tail -n 8 "$lf" | sed 's/^/    /'; fi
  kill "$wdpid" 2>/dev/null || true; wait "$wdpid" 2>/dev/null || true
  if [ "${G_NONET:-0}" != 1 ]; then
    echo; warn "Esta sesion tuvo internet. Para ejecutar el codigo descargado, reabre la VM con la red desactivada (--no-net)."
  fi
  if [ -n "$barpid" ]; then
    kill "$barpid" 2>/dev/null || true; wait "$barpid" 2>/dev/null || true
    printf '\e[r\e[%d;1H\e[2K' "$rows"
  fi
  vm_notify_off
  rm -f "$ctl" "$d/qmp.sock" "$d/qemu.pid" "$slog" "$d/tools.iso"
  return $rc
}

# Puertos que escuchan en el telefono y que una VM con red NAT podria alcanzar (10.0.2.2)
local_listeners(){
  local f line ip st port out=""
  for f in /proc/net/tcp /proc/net/tcp6; do
    [ -r "$f" ] || return 2
    while read -r _ local _ st _; do
      [ "$st" = "0A" ] || continue
      ip="${local%:*}"; port=$((16#${local##*:}))
      case "$ip" in 0100007F|00000000|00000000000000000000000001000000|00000000000000000000000000000000) out+="$port ";; esac
    done < <(tail -n +2 "$f")
  done
  printf '%s' "$out"
}
vm_check_listeners(){
  local ports rc=0 a
  ports="$(local_listeners)" || rc=$?
  if [ $rc -eq 2 ]; then warn "No pude comprobar servicios locales (Android restringe /proc/net)."; return 0; fi
  [ -n "${ports// /}" ] || return 0
  warn "Servicios escuchando en el telefono, alcanzables desde la VM por 10.0.2.2: puertos ${ports}"
  if [ -r /dev/tty ] && [ -z "${SBX_TESTING:-}" ]; then
    read -r -p "  Continuar con la red activada? [s/N]: " a </dev/tty || a=n
    [[ "$a" =~ ^[sSyY] ]] || { warn "Cancelado. Detén esos servicios o usa --no-net."; return 1; }
  fi
  return 0
}



# ---- Utilidades de rendimiento y robustez ----------------------------------
free_bytes(){ local d="$1"; while [ ! -d "$d" ] && [ "$d" != / ]; do d="$(dirname "$d")"; done; df -Pk "$d" 2>/dev/null | awk 'NR==2{print $4*1024}' | grep . || echo 0; }
need_space(){ # need_space <ruta> <bytes> <descripcion>
  local av; av="$(free_bytes "$1")"; av="${av:-0}"
  if [ "$av" -lt "$2" ]; then
    die "Espacio insuficiente para $3: faltan $(( ($2-av)/1048576 )) MB libres (hay $((av/1048576)) MB, se necesitan ~$(($2/1048576)) MB)."
  fi
}
mem_avail_mb(){ awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo 2>/dev/null; }

# Detecta si algo cambio dentro del rootfs desde el marcador (por ctime: no se puede falsear).
# Ignora solo los archivos que el propio script reescribe en cada sesion.
run_changed(){ # run_changed <dir> <marcador>
  local r="$1" m="$2" x
  x="$(find "$r" -mindepth 1 \( \( -path "$r/etc/resolv.conf" -o -path "$r/etc/hosts" \
        -o -path "$r/etc/profile.d/00-sbx-lock.sh" -o -path "$r/etc/sbx-lock" -o -path "$r/etc/sbx-mode" \
        \) -prune \) -o \( -path "$r/etc" -o -path "$r/etc/profile.d" \) -o -cnewer "$m" -print -quit 2>/dev/null)"
  [ -n "$x" ]
}

# Recursos adaptados al dispositivo: se deja la mitad de los nucleos y buena parte de la RAM a Android.
vm_default_cpus(){
  local n h; n="$(nproc 2>/dev/null || echo 2)"; h=$((n/2))
  [ "$h" -gt 4 ] && h=4; [ "$h" -lt 1 ] && h=1
  if ! kvm_ok && [ "$h" -gt 2 ]; then h=2; fi   # en emulacion, mas de 2 hilos suele empeorar
  echo "$h"
}
vm_default_mem(){ # vm_default_mem <nombre>: RAM objetivo limitada a ~25% de la memoria disponible
  local want=1024 av cap; case "$(meta_get "$1" distro)" in vm-alpine) want=512;; esac
  av="$(mem_avail_mb)"; av="${av:-0}"
  if [ "$av" -gt 0 ]; then
    cap=$((av/4)); [ "$cap" -lt 256 ] && cap=256
    [ "$want" -gt "$cap" ] && want=$cap
  fi
  echo "$want"
}
vm_tb_size(){ [ "$1" -le 512 ] && echo 128 || echo 256; }  # cache de traduccion TCG (MB)

# Diagnostico: comprueba todo lo que el script necesita y da recomendaciones
cmd_doctor(){
  banner
  local ok_=0 bad=0 c
  chk(){ if eval "$2" >/dev/null 2>&1; then printf '  %s[ok]%s  %s\n' "$G" "$N" "$1"; ok_=$((ok_+1)); else printf '  %s[!!]%s  %s %s(%s)%s\n' "$R" "$N" "$1" "$D" "$3" "$N"; bad=$((bad+1)); fi; }
  echo "${BO}Script${N}"
  chk "Sintaxis completa de $(basename "$SBX_SELF") ($(wc -l < "$SBX_SELF") lineas)" 'bash -n "$SBX_SELF"' "archivo cortado o corrupto: vuelve a descargarlo"
  chk "Termina con el 'esac' final" '[ "$(tail -n1 "$SBX_SELF")" = "esac" ]' "archivo incompleto"
  echo "${BO}Contenedores proot${N}"
  for c in proot openssl zstd pv curl xz tar sha256sum; do chk "$c" "command -v $c" "pkg install $( [ $c = openssl ] && echo openssl-tool || ([ $c = xz ] && echo xz-utils || echo $c) )"; done
  chk "openssl con PBKDF2" 'openssl enc -pbkdf2 -aes-256-cbc -k x -in /dev/null -out /dev/null' "openssl-tool desactualizado"
  chk "proot-distro (para Debian/Ubuntu/Alpine/Arch)" 'command -v proot-distro' "pkg install proot-distro"
  echo "${BO}Maquinas virtuales${N}"
  chk "qemu-system-aarch64" 'command -v qemu-system-aarch64' "pkg install qemu-system-aarch64-headless"
  chk "qemu-img" 'command -v qemu-img' "pkg install qemu-utils"
  chk "firmware UEFI" '[ -f "$PREFIX/share/qemu/edk2-aarch64-code.fd" ]' "pkg install ovmf"
  chk "xorriso/genisoimage (semilla cloud-init)" 'command -v xorriso || command -v genisoimage || command -v mkisofs' "pkg install xorriso"
  chk "nc (apagado ordenado de la VM)" 'command -v nc' "pkg install netcat-openbsd"
  chk "Termux:API (boton de apagado y wake-lock)" 'command -v termux-notification' "pkg install termux-api + app Termux:API"
  echo "${BO}Dispositivo${N}"
  echo "  $(kvm_label)"
  printf '  CPUs: %s · RAM libre: %s MB · Espacio libre en ~/.sbx: %s MB\n' "$(nproc 2>/dev/null || echo ?)" "$(mem_avail_mb)" "$(( $(free_bytes "$SBX_HOME")/1048576 ))"
  echo
  printf '%sResultado:%s %s correctas, %s por resolver\n' "$BO" "$N" "$ok_" "$bad"
  echo "${BO}Recomendaciones${N}"
  if kvm_ok; then echo "  - KVM disponible: cualquier distro en VM sera fluida."
  else
    echo "  - Sin KVM: usa Alpine para VM (arranca en segundos) y proot para Kali/NetHunter."
    echo "  - No ejecutes 'desbloqueadores de KVM' descargados con curl | sh."
  fi
  echo "  - Mantén Termux cargando durante sesiones largas y deja el wake-lock activo."
}

# ---- KVM -------------------------------------------------------------------
kvm_ok(){ [ -r /dev/kvm ] && [ -w /dev/kvm ]; }
kvm_label(){ # texto corto con color
  if kvm_ok; then echo "${G}${BO}KVM: SI${N} ${D}(VM acelerada por hardware)${N}"
  elif [ -e /dev/kvm ]; then echo "${Y}${BO}KVM: NO${N} ${D}(existe /dev/kvm pero sin permiso; emulacion lenta)${N}"
  else echo "${Y}${BO}KVM: NO${N} ${D}(este telefono no lo expone a Termux; VM por emulacion, lenta)${N}"; fi
}
kvm_plain(){ if kvm_ok; then echo "KVM: si"; else echo "KVM: no (emulacion)"; fi; }

# ---- Barra de estado de la VM (linea fija inferior) ------------------------
# Progreso de arranque deducido de la salida serie de la VM (hitos reales):
#  firmware 15% - cargador 30% - kernel 45% - init 65% - cloud-init 85% - login 100%
# Tiempo base de arranque (s) por distro. Con KVM se divide entre 10. Se afina solo durante el arranque.
vm_boot_base(){ # vm_boot_base <nombre>
  local b
  case "$(meta_get "$1" distro)" in
    vm-alpine) b=150;; vm-ubuntu) b=480;; vm-kali|vm-nethunter) b=450;; *) b=420;;
  esac
  if kvm_ok; then b=$((b/10)); [ "$b" -lt 15 ] && b=15; fi
  echo "$b"
}
# Filtro de salida de QEMU. Mientras la VM arranca descarta el texto y dibuja una barra de
# progreso en una sola linea (con \r, sin depender de /dev/tty ni de regiones de scroll).
# Al estar lista limpia la pantalla y deja pasar la consola en directo.
vm_gate(){ # vm_gate <serial.log> <nombre> <texto_kvm> <base_s> [logfile]
  local slog="$1" name="$2" kvm="$3" base="${4:-420}" lf="${5:-}" t0=$SECONDS el=0 lastp=-1 junk
  local -a F=(3 15 28 42 65 85 100)
  local -a L=("QEMU iniciado" "Firmware UEFI" "Cargador" "Kernel Linux" "Sistema y servicios" "cloud-init" "Listo")
  local -a T=(0 -1 -1 -1 -1 -1 -1)
  local st=0 new f nf speed=1000 pct rem span cur eta sz psz=-1 idle=0 fill bar i w=16 cols line rc
  printf '\033[?25l'
  while [ $st -lt 6 ]; do
    rc=0; IFS= read -r -t 1 -N 4096 junk || rc=$?
    [ $rc -gt 0 ] && [ $rc -le 128 ] && break          # QEMU cerro la salida
    el=$((SECONDS-t0)); [ "$el" = "$lastp" ] && continue; lastp=$el
    new=$st
    if   grep -aqE 'login:' "$slog" 2>/dev/null;                                  then new=6
    elif grep -aqiE 'cloud-init' "$slog" 2>/dev/null;                             then new=5
    elif grep -aqE 'systemd\[1\]|OpenRC|Run /init|Welcome to|Mounting root|mounted filesystem' "$slog" 2>/dev/null; then new=4
    elif grep -aqE 'Linux version|Booting Linux|EFI stub' "$slog" 2>/dev/null;     then new=3
    elif grep -aqE 'GRUB|Booting `|BdsDxe|Welcome to GRUB' "$slog" 2>/dev/null;    then new=2
    elif grep -aqiE 'UEFI|EDK II|Tiano' "$slog" 2>/dev/null;                       then new=1
    fi
    if [ $new -gt $st ]; then st=$new; T[$st]=$el; [ -n "$lf" ] && echo "[+${el}s] etapa: ${L[$st]}" >> "$lf"; fi
    sz="$(stat -c %s "$slog" 2>/dev/null || echo 0)"
    if [ "$sz" = "$psz" ]; then idle=$((idle+1)); else idle=0; fi; psz="$sz"
    # Sistema ya iniciado y 180 s sin salida nueva: se muestra la consola aunque no haya "login:"
    if [ $st -ge 3 ] && [ $idle -ge 180 ]; then [ -n "$lf" ] && echo "[+${el}s] consola mostrada por inactividad (sin 'login:')" >> "$lf"; break; fi
    [ $st -eq 6 ] && break
    f=${F[$st]}; nf=${F[$((st+1))]}
    if [ $st -ge 1 ] && [ "${T[$st]}" -gt 0 ]; then
      speed=$(( ${T[$st]} * 100000 / (base * f) )); [ $speed -lt 300 ] && speed=300; [ $speed -gt 6000 ] && speed=6000
    fi
    cur=$(( el - ${T[$st]} )); [ $cur -lt 0 ] && cur=0
    span=$(( base * speed / 1000 )); [ $span -lt 1 ] && span=1
    pct=$(( f + cur * 100 / span )); [ $pct -ge $nf ] && pct=$((nf-1))
    rem=$(( base * speed / 1000 * (100 - f) / 100 - cur )); [ $rem -lt 0 ] && rem=0
    if [ $rem -eq 0 ]; then eta="mas de lo normal"; else eta="resta ~$(fmt_t $rem)"; fi
    fill=$((pct*w/100)); bar=""
    for ((i=0;i<w;i++)); do if [ $i -lt $fill ]; then bar+="█"; else bar+="░"; fi; done
    [ $idle -ge 10 ] && eta="$eta · sin salida ${idle}s (vivo, sigue iniciando)"
    line="$name [$bar] ${pct}% ${L[$st]} · $eta · $(fmt_t "$el")"
    cols="$(tput cols 2>/dev/null || echo 80)"; [ "${#line}" -gt $((cols-1)) ] && line="${line:0:$((cols-2))}"
    printf '\r\033[2K\033[1;33m%s\033[0m' "$line"
  done
  el=$((SECONDS-t0))
  printf '\033[?25h\033[2J\033[H\033[1;32m== Consola de la VM %s lista (arranco en %s) · escribe "salir" para apagarla · pulsa Enter ==\033[0m\r\n  Si aun no ves "login:", el sistema sigue iniciando (emulado puede tardar varios minutos): espera y pulsa Enter.\r\n\r\n' "$name" "$(fmt_t "$el")"
  tail -n 4 "$slog" 2>/dev/null | tr -d '\000'
  cat
}
# ---- Kit de herramientas de seguridad (se ejecuta DENTRO del sandbox) ----------------
tools_script(){
  cat <<'TOOLS_EOF'
#!/bin/sh
# SBX · kit de herramientas de seguridad. Uso: sh instalar.sh [basico|completo]
# Usalo solo en sistemas propios o con autorizacion por escrito.
PERFIL="${1:-basico}"
[ "$(id -u)" = 0 ] || { echo "Ejecuta como root (sudo sh $0)"; exit 1; }

if command -v apk >/dev/null 2>&1; then MGR=apk
elif command -v apt-get >/dev/null 2>&1; then MGR=apt
else echo "Gestor de paquetes no soportado (se necesita apk o apt)."; exit 1; fi

echo "== Comprobando red =="
if command -v curl >/dev/null 2>&1; then curl -fsS -m 8 -o /dev/null http://example.com 2>/dev/null; R=$?
else wget -q -T 8 -O /dev/null http://example.com 2>/dev/null; R=$?; fi
if [ "$R" != 0 ]; then
  echo "Sin red. Sal con 'salir' y abre el sandbox con la red ACTIVADA para instalar."; exit 1
fi

if [ "$MGR" = apk ]; then
  BASICO="nmap nmap-scripts nmap-ncat netcat-openbsd socat tcpdump bind-tools whois curl wget openssh-client git python3 py3-pip tmux vim"
  EXTRA="tshark hydra sqlmap nikto aircrack-ng masscan binwalk radare2 gdb strace ltrace gobuster ffuf john perl-image-exiftool"
  VPN="curl wget iproute2 iptables openssh-client socat bind-tools openvpn wireguard-tools openconnect tailscale proxychains-ng tor torsocks"
  sed -i 's/^#\(.*\/community\)$/\1/' /etc/apk/repositories 2>/dev/null
  apk update >/dev/null 2>&1 || { echo "No pude actualizar el indice de paquetes"; exit 1; }
  inst(){ apk add "$1" >/dev/null 2>&1; }
else
  BASICO="nmap netcat-openbsd socat tcpdump dnsutils whois curl wget openssh-client git python3 python3-pip tmux vim"
  EXTRA="tshark hydra sqlmap nikto aircrack-ng masscan binwalk radare2 gdb strace ltrace gobuster ffuf john libimage-exiftool-perl"
  VPN="curl wget iproute2 iptables openssh-client socat dnsutils openvpn wireguard-tools openconnect tailscale proxychains4 tor torsocks"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update >/dev/null 2>&1 || { echo "No pude actualizar el indice de paquetes"; exit 1; }
  inst(){ apt-get install -y "$1" >/dev/null 2>&1; }
fi

LISTA="$BASICO"; [ "$PERFIL" = completo ] && LISTA="$BASICO $EXTRA"; [ "$PERFIL" = vpn ] && LISTA="$VPN"
OK=0; FALTA=""
echo "== Instalando perfil: $PERFIL ($MGR) =="
for p in $LISTA; do
  if inst "$p"; then echo "  ok     $p"; OK=$((OK+1)); else echo "  falta  $p"; FALTA="$FALTA $p"; fi
done


if [ "$PERFIL" = vpn ]; then
  cat > /usr/local/bin/sbx-vpn <<'VPN_EOF'
#!/bin/sh
# sbx-vpn: ayuda para usar VPN dentro del sandbox
tun(){ [ -c /dev/net/tun ]; }
case "$1" in
  check)
    echo "== Entorno =="
    if tun; then echo "TUN: disponible (VPN completa posible: WireGuard/OpenVPN)"
    else echo "TUN: NO disponible (proot sin root). Usa: 'sbx-vpn socks', 'sbx-vpn ts' o la VPN del telefono."; fi
    echo "== Rutas =="; ip route 2>/dev/null | head -5
    echo "== IP publica (consulta a un servicio externo) =="
    curl -fsS -m 8 https://ifconfig.me 2>/dev/null || echo "sin respuesta"; echo;;
  wg)
    tun || { echo "Sin /dev/net/tun: WireGuard del kernel no funciona aqui. Prueba 'sbx-vpn ts' o la VPN del telefono."; exit 1; }
    [ -f "$2" ] || { echo "Uso: sbx-vpn wg archivo.conf"; exit 1; }
    wg-quick up "$2";;
  ovpn)
    tun || { echo "Sin /dev/net/tun: OpenVPN no puede crear la interfaz aqui. Usa la VPN del telefono o una VM."; exit 1; }
    [ -f "$2" ] || { echo "Uso: sbx-vpn ovpn archivo.ovpn"; exit 1; }
    openvpn --config "$2" --daemon --log /tmp/openvpn.log && echo "Iniciado; log en /tmp/openvpn.log";;
  down)
    for f in $(wg show interfaces 2>/dev/null); do wg-quick down "$f"; done; pkill openvpn 2>/dev/null; pkill tailscaled 2>/dev/null; echo "VPN detenida";;
  socks)
    [ -n "$2" ] || { echo "Uso: sbx-vpn socks usuario@servidor [puerto_local=1080]"; exit 1; }
    echo "Proxy SOCKS5 en 127.0.0.1:${3:-1080} (Ctrl+C para cerrar). Usalo con: proxychains4 comando  o  curl --socks5-hostname 127.0.0.1:${3:-1080} URL"
    exec ssh -N -D "127.0.0.1:${3:-1080}" "$2";;
  ts)
    command -v tailscaled >/dev/null 2>&1 || { echo "tailscale no esta instalado"; exit 1; }
    tailscaled --tun=userspace-networking --socks5-server=127.0.0.1:1055 --state=/var/lib/tailscale/tailscaled.state >/tmp/tailscaled.log 2>&1 &
    sleep 2; tailscale up
    echo "Tailscale en modo usuario. Proxy SOCKS5: 127.0.0.1:1055  (curl --socks5-hostname 127.0.0.1:1055 ...)";;
  *)
    cat <<USO
sbx-vpn check                     estado: TUN, rutas, IP publica
sbx-vpn wg archivo.conf           WireGuard (necesita TUN: VM o root)
sbx-vpn ovpn archivo.ovpn         OpenVPN (necesita TUN: VM o root)
sbx-vpn socks usuario@servidor    tunel SSH -D como proxy SOCKS5 (funciona en proot)
sbx-vpn ts                        Tailscale modo usuario, sin TUN (funciona en proot)
sbx-vpn down                      detener todo
USO
    ;;
esac
VPN_EOF
  chmod +x /usr/local/bin/sbx-vpn
  mkdir -p /var/lib/tailscale 2>/dev/null
  echo "Helper instalado: sbx-vpn  (ejecuta: sbx-vpn check)"
fi

if [ "$PERFIL" = completo ] && command -v pip >/dev/null 2>&1; then
  echo "== Python: scapy, pwntools, impacket, requests =="
  pip install --break-system-packages scapy pwntools impacket requests >/dev/null 2>&1 \
    || pip install scapy pwntools impacket requests >/dev/null 2>&1 \
    || echo "  (pip no pudo instalar alguno; reintenta a mano)"
fi

echo
echo "Listo: $OK paquetes instalados."
[ -n "$FALTA" ] && echo "No disponibles en este sistema:$FALTA  (busca con: $( [ $MGR = apk ] && echo 'apk search -v' || echo 'apt-cache search' ) nombre)"
if [ "$PERFIL" = vpn ]; then
  echo "VPN: en proot no hay TUN; la forma mas simple es activar una app VPN en Android (WireGuard u OpenVPN): el sandbox usa la red del telefono."
  echo "Dentro de una VM si hay TUN: usa 'sbx-vpn wg' o 'sbx-vpn ovpn'. Revisa con 'sbx-vpn check'."
else
  echo "Ahora escribe 'salir' y reabre con la red DESACTIVADA para ejecutar y probar."
fi
TOOLS_EOF
}

# Prepara el kit: en VM genera una ISO de solo lectura; en proot copia el script al rootfs.
tools_prepare_vm(){ # tools_prepare_vm <dir_vm>  -> crea <dir>/tools.iso
  local d="$1" mk="" c
  for c in xorriso genisoimage mkisofs; do command -v "$c" >/dev/null 2>&1 && { mk="$c"; break; }; done
  [ -n "$mk" ] || { warn "Falta xorriso para crear el kit (pkg install xorriso)"; return 1; }
  rm -rf "$d/tools"; mkdir -p "$d/tools"; tools_script > "$d/tools/instalar.sh"
  if [ "$mk" = xorriso ]; then xorriso -as mkisofs -V SBXTOOLS -J -r -o "$d/tools.iso" "$d/tools" >/dev/null 2>&1
  else "$mk" -V SBXTOOLS -J -r -o "$d/tools.iso" "$d/tools" >/dev/null 2>&1; fi
  rm -rf "$d/tools"
  [ -f "$d/tools.iso" ]
}

# ---- Registro de diagnostico de VM (nunca guarda lo que escribes en la consola) ----
vm_step(){ mkdir -p "$SBX_HOME/logs" 2>/dev/null; echo "[$(date +%T)] $*" >> "$SBX_HOME/logs/vm-$G_NAME.steps" 2>/dev/null || true; }
vm_logfile(){ echo "$SBX_HOME/logs/vm-$1.log"; }
vm_boot_part(){ # parte del log serie hasta el login (o las ultimas 300 lineas si nunca llego)
  local f="$1"; [ -s "$f" ] || return 0
  if grep -aq 'login:' "$f" 2>/dev/null; then sed -n '1,/login:/p' "$f" | tail -n 400
  else tail -n 300 "$f"; fi | tr -d '\000' | sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g'
}
vm_log_header(){ # vm_log_header <logfile> <nombre> <accel> <cpu> <mem> <cpus>
  local lf="$1"
  {
    echo "=== SBX VM log · $(date '+%F %T %z') · script v$VERSION ==="
    echo "vm=$2 distro=$(meta_get "$2" distro) accel=$3 cpu=$4 mem=${5}MB cpus=$6 red=$([ "${G_NONET:-0}" = 1 ] && echo NO || echo SI) efimero=${G_EPH:-0} seccomp=${G_SECCOMP:-0}"
    echo "kvm: $(kvm_plain)"
    echo "qemu: $(qemu-system-aarch64 --version 2>/dev/null | head -1)"
    echo "uname: $(uname -srm)"
    echo "android: $(getprop ro.build.version.release 2>/dev/null) · modelo: $(getprop ro.product.model 2>/dev/null) · soc: $(getprop ro.soc.model 2>/dev/null)"
    echo "cpus=$(nproc 2>/dev/null) · RAM libre=$(mem_avail_mb) MB · espacio libre=$(( $(free_bytes "$SBX_HOME")/1048576 )) MB"
  } > "$lf" 2>&1
}
vm_log_sync(){ # vm_log_sync <serial.log> <logfile.boot>: copia periodica de la parte de arranque (por si Android mata Termux)
  local slog="$1" out="$2"
  while sleep 5; do
    vm_boot_part "$slog" > "$out.tmp" 2>/dev/null && mv -f "$out.tmp" "$out" 2>/dev/null
    grep -aq 'login:' "$slog" 2>/dev/null && break
  done
}
cmd_log(){ # sbx log [nombre] [--copy]
  local n="" copy=0 a lf
  for a in "$@"; do case "$a" in --copy) copy=1;; *) n="$a";; esac; done
  if [ -z "$n" ]; then
    echo "Registros disponibles en $SBX_HOME/logs:"; ls -1 "$SBX_HOME/logs" 2>/dev/null | sed 's/^/  /' || true
    echo; echo "Uso: bash sbx.sh log <nombre> [--copy]"; return 0
  fi
  lf="$(vm_logfile "$n")"
  [ -f "$lf" ] || [ -f "$lf.boot" ] || [ -f "$SBX_HOME/logs/vm-$n.steps" ] || die "No hay registro para '$n' (abre la VM primero)."
  if [ -f "$SBX_HOME/logs/vm-$n.steps" ]; then echo "--- pasos del script ---"; cat "$SBX_HOME/logs/vm-$n.steps"; echo; fi
  [ -f "$lf" ] && cat "$lf"
  if [ -f "$lf.boot" ]; then echo; echo "--- arranque (copia parcial: la sesion no termino con normalidad) ---"; cat "$lf.boot"; fi
  if [ "$copy" = 1 ]; then
    if command -v termux-clipboard-set >/dev/null 2>&1; then { [ -f "$lf" ] && cat "$lf"; [ -f "$lf.boot" ] && cat "$lf.boot"; } | timeout 5 termux-clipboard-set && ok "Registro copiado al portapapeles."
    else warn "Instala termux-api (pkg install termux-api) para copiar al portapapeles."; fi
  fi
  echo; info "Archivo: $lf"
}
fmt_t(){ printf '%02d:%02d' $(($1/60)) $(($1%60)); }

# Barra de arranque con etapas y tiempo restante estimado.
# La estimacion parte de un tiempo base y se corrige con la velocidad real medida en cada etapa.
vm_statusbar(){ # vm_statusbar <serial.log> <nombre> <texto_kvm> <base_s> [fichero_listo]
  local log="$1" name="$2" kvm="$3" base="${4:-420}" ready="${5:-}" t0=$SECONDS rows last=0 sz=0 psz=-1 idle=0
  local el w=20 fill bar i sp=('|' '/' '-' '\\') tick=0 line
  local -a F=(3 15 28 42 65 85 100)
  local -a L=("QEMU iniciado" "Firmware UEFI" "Cargador de arranque" "Kernel Linux" "Servicios del sistema" "cloud-init (crea tu usuario)" "Listo")
  local -a T=(0 -1 -1 -1 -1 -1 -1)
  local st=0 new f nf speed=1000 pct rem span cur eta
  while sleep 1; do
    tick=$((tick+1)); el=$((SECONDS-t0))
    rows="$(stty size </dev/tty 2>/dev/null | cut -d' ' -f1)"; rows="${rows:-24}"
    if [ "$rows" != "$last" ]; then printf '\e7\e[1;%dr\e8' $((rows-1)) >/dev/tty; last="$rows"; fi
    if [ $st -lt 6 ]; then
      new=$st
      if   grep -aqE 'login:' "$log" 2>/dev/null;                                  then new=6
      elif grep -aqiE 'cloud-init' "$log" 2>/dev/null;                             then new=5
      elif grep -aqE 'systemd\[1\]|OpenRC|Run /init|Welcome to' "$log" 2>/dev/null; then new=4
      elif grep -aqE 'Linux version|Booting Linux|EFI stub' "$log" 2>/dev/null;     then new=3
      elif grep -aqE 'GRUB|Booting `|BdsDxe|Welcome to GRUB' "$log" 2>/dev/null;    then new=2
      elif grep -aqiE 'UEFI|EDK II|Tiano' "$log" 2>/dev/null;                       then new=1
      fi
      if [ $new -gt $st ]; then st=$new; T[$st]=$el; fi
    fi
    # Sin "login:" pero con el sistema ya iniciado y 25 s sin salida nueva: se muestra la consola igualmente
    sz="$(stat -c %s "$log" 2>/dev/null || echo 0)"
    if [ "$sz" = "$psz" ]; then idle=$((idle+1)); else idle=0; fi; psz="$sz"
    if [ -n "$ready" ] && [ ! -e "$ready" ]; then
      if [ $st -eq 6 ] || { [ $st -ge 3 ] && [ $idle -ge 25 ]; }; then : > "$ready"; fi
    fi
    if [ $st -eq 6 ]; then
      [ -n "${boot_t:-}" ] || boot_t=$el
      line="$(printf '\e[1;32m🔒 VM %s │ LISTA (arranco en %s) │ %s │ activa %s │ escribe: salir\e[0m' "$name" "$(fmt_t "$boot_t")" "$kvm" "$(fmt_t "$el")")"
    else
      f=${F[$st]}; nf=${F[$((st+1))]}
      # velocidad real = tiempo medido / tiempo esperado hasta la etapa actual (en milesimas)
      if [ $st -ge 1 ] && [ "${T[$st]}" -gt 0 ]; then speed=$(( ${T[$st]} * 100000 / (base * f) )); [ $speed -lt 300 ] && speed=300; [ $speed -gt 6000 ] && speed=6000; fi
      # avance dentro de la etapa: sube con el tiempo pero nunca alcanza la siguiente hasta verla
      cur=$(( el - ${T[$st]} )); [ $cur -lt 0 ] && cur=0
      span=$(( base * speed / 1000 )); [ $span -lt 1 ] && span=1
      pct=$(( f + cur * 100 / span )); [ $pct -ge $nf ] && pct=$((nf-1))
      rem=$(( base * speed / 1000 * (100 - f) / 100 - cur )); [ $rem -lt 0 ] && rem=0
      if [ $rem -eq 0 ]; then eta="tardando mas de lo normal"; else eta="resta ~$(fmt_t $rem)"; fi
      fill=$((pct*w/100)); bar=""
      for ((i=0;i<w;i++)); do if [ $i -lt $fill ]; then bar+="█"; else bar+="░"; fi; done
      line="$(printf '\e[1;33m🔒 %s │ [%s] %3d%% %s │ %s │ %s %s\e[0m' "$name" "$bar" "$pct" "${L[$st]}" "$eta" "$(fmt_t "$el")" "${sp[tick%4]}")"
    fi
    printf '\e7\e[%d;1H\e[2K%s\e8' "$rows" "$line" >/dev/tty
  done
}

# Notificacion persistente con botones Apagar / Forzar (Termux:API)
vm_notify_on(){
  command -v termux-notification >/dev/null 2>&1 || return 0
  timeout 5 termux-notification --id sbx-vm --ongoing --priority high \
    --title "🔒 VM activa: $1" --content "Toca Apagar para cerrarla de forma ordenada" \
    --button1 "Apagar" --button1-action "bash '$SBX_SELF' vm-stop '$1'" \
    --button2 "Forzar" --button2-action "bash '$SBX_SELF' vm-stop '$1' --force" >/dev/null 2>&1 || true
}
vm_notify_off(){
  command -v termux-notification-remove >/dev/null 2>&1 && timeout 5 termux-notification-remove sbx-vm >/dev/null 2>&1 || true
}

# Apaga una VM en ejecucion (desde otra sesion, el menu o el boton)
cmd_vm_stop(){
  local name="${1:-}" force=0; [ -n "$name" ] || die "Uso: sbx vm-stop <nombre> [--force]"
  [ "${2:-}" = "--force" ] && force=1
  valid_name "$name"
  local ctl="$SBX_HOME/$name.vmctl" d pid
  [ -f "$ctl" ] || die "'$name' no esta en ejecucion"
  d="$(cat "$ctl")"; pid="$(cat "$d/qemu.pid" 2>/dev/null || true)"
  if [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then rm -f "$ctl"; die "La VM ya no esta activa"; fi
  if [ $force -eq 0 ] && [ -S "$d/qmp.sock" ] && command -v nc >/dev/null 2>&1; then
    printf '%s\n' '{"execute":"qmp_capabilities"}' '{"execute":"system_powerdown"}' | nc -U -w 2 "$d/qmp.sock" >/dev/null 2>&1 || true
    ok "Senal de apagado enviada. La VM se cerrara y se re-cifrara sola."
  elif [ $force -eq 0 ]; then
    warn "Falta 'nc' (pkg install netcat-openbsd) para el apagado ordenado; usando cierre directo."
    kill -TERM "$pid" 2>/dev/null || true
  else
    kill -TERM "$pid" 2>/dev/null || true; sleep 2; kill -KILL "$pid" 2>/dev/null || true
    ok "VM forzada a cerrar."
  fi
}

# =============================================================================
#  MENU INTERACTIVO
# =============================================================================
tty_read(){ local __v; read -r -p "$1" __v </dev/tty || exit 0; printf '%s' "$__v"; }
pause(){ read -r -s -n1 -p "  ${D}Pulsa una tecla para continuar…${N}" </dev/tty || true; echo; }

list_names(){ local f; for f in "$SBX_HOME"/*.sbx; do if [ -e "$f" ]; then basename "$f" .sbx; fi; done; return 0; }

state_label(){ if [ -d "$(rpath "$1")" ]; then echo "${Y}🔓 abierto${N}"; else echo "${G}🔒 cifrado${N}"; fi; }

pick_sandbox(){ # imprime el nombre elegido en stdout (el menu va a stderr)
  local names=() n i=1 sel
  while IFS= read -r n; do if [ -n "$n" ]; then names+=("$n"); fi; done < <(list_names)
  if [ ${#names[@]} -eq 0 ]; then warn "No hay sandboxes. Crea uno primero."; return 1; fi
  for n in "${names[@]}"; do
    printf '   %s%d)%s %-16s %s\n' "$C" "$i" "$N" "$n" "$(state_label "$n")" >&2
    i=$((i+1))
  done
  sel="$(tty_read "  Elige numero (Enter = cancelar): ")"
  if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#names[@]} ]; then
    printf '%s' "${names[$((sel-1))]}"
  else
    return 1
  fi
}

menu_create(){
  local name kind d choice url file size max sd
  local args=()
  name="$(tty_read "  Nombre del sandbox: ")"
  if [ -z "$name" ]; then return 0; fi

  echo
  echo "  ${BO}Tipo de sandbox${N}"
  echo "   ${C}1)${N} Contenedor proot  ${D}(rapido; aislamiento basico)${N}"
  echo "   ${C}2)${N} Maquina virtual QEMU  ${D}(aislamiento real; mas lenta)${N}"
  kind="$(tty_read "  Opcion [1]: ")"; kind="${kind:-1}"

  if [ "$kind" = "2" ]; then
    echo
    echo "  ${BO}Distro de la VM${N}"
    echo "   ${C}1)${N} Debian 12 ${D}(por defecto)${N}"
    echo "   ${C}2)${N} Ubuntu 24.04"
    echo "   ${C}3)${N} Alpine (ultima estable) ${G}[recomendada sin KVM: arranca en segundos]${N}"
    echo "   ${C}4)${N} NetHunter / Kali (imagen cloud oficial)"
    echo "   ${C}5)${N} Arch Linux ${D}(requiere tu propia imagen)${N}"
    echo "   ${C}6)${N} URL de imagen qcow2/img/tar.xz arm64"
    echo "   ${C}7)${N} Archivo de imagen local"
    local defc=1; kvm_ok || defc=3
    choice="$(tty_read "  Opcion [$defc]: ")"; choice="${choice:-$defc}"
    case "$choice" in
      1) args+=(--distro debian);;
      2) args+=(--distro ubuntu);;
      3) args+=(--distro alpine);;
      4) args+=(--distro kali);;
      5) warn "Arch no tiene imagen oficial aarch64; indica una."
         url="$(tty_read "  URL de tu imagen (Enter para usar archivo local): ")"
         if [ -n "$url" ]; then args+=(--distro arch --url "$url")
         else file="$(tty_read "  Ruta del archivo: ")"; args+=(--distro arch --file "$file"); fi;;
      6) url="$(tty_read "  URL: ")"; args+=(--url "$url");;
      7) file="$(tty_read "  Ruta del archivo: ")"; args+=(--file "$file");;
      *) warn "Opcion invalida"; return 0;;
    esac
    size="$(tty_read "  Tamano de disco, ej. 8G [Enter = el de la imagen]: ")"
    if [ -n "$size" ]; then args+=(--size "$size"); fi
  else
    echo
    echo "  ${BO}Distro${N}"
    echo "   ${C}1)${N} NetHunter / Kali (arm64)"
    echo "   ${C}2)${N} Debian"
    echo "   ${C}3)${N} Ubuntu"
    echo "   ${C}4)${N} Alpine"
    echo "   ${C}5)${N} Arch Linux"
    echo "   ${C}6)${N} URL de rootfs personalizada"
    echo "   ${C}7)${N} Archivo rootfs local"
    choice="$(tty_read "  Opcion [1]: ")"; choice="${choice:-1}"
    case "$choice" in
      1) d=nethunter;;
      2) d=debian;;
      3) d=ubuntu;;
      4) d=alpine;;
      5) d=archlinux;;
      6) url="$(tty_read "  URL (.tar.xz/.tar.gz): ")"; d=custom; args+=(--url "$url");;
      7) file="$(tty_read "  Ruta del archivo: ")"; d=custom; args+=(--file "$file");;
      *) warn "Opcion invalida"; return 0;;
    esac
    args+=(--distro "$d")
  fi

  echo
  sd="$(tty_read "  Autodestruccion por contrasena incorrecta? [S/n]: ")"
  if [[ "$sd" =~ ^[nN] ]]; then
    args+=(--no-selfdestruct)
  else
    max="$(tty_read "  Intentos fallidos permitidos [3]: ")"; max="${max:-3}"
    args+=(--max-attempts "$max")
  fi

  if [ "$kind" = "2" ]; then ( cmd_vm_create "$name" "${args[@]}" ) || true
  else ( cmd_create "$name" "${args[@]}" ) || true; fi
}

cmd_list_compact(){
  local n any=0
  echo "  ${BO}Aceleracion de VM:${N} $(kvm_label)"
  echo
  echo "  ${BO}Sandboxes:${N}"
  for n in $(list_names); do
    any=1
    printf '   • %-16s %-12s %s\n' "$n" "$(meta_get "$n" distro)" "$(state_label "$n")"
  done
  if [ $any -eq 0 ]; then echo "   ${D}(ninguno todavia)${N}"; fi
}

menu_open(){
  local n="$1" t="" eph=0 usr=0 nonet=0 compat=0 seccomp=0 ram=0 tools=0 mem="$(vm_default_mem "$n")" cpus="$(vm_default_cpus)" op v
  if [ "$(meta_get "$n" type)" = "vm" ]; then t="vm"; fi
  while true; do
    clear 2>/dev/null || true
    banner
    echo "  ${BO}Abrir: $n${N}  ${D}($([ "$t" = vm ] && echo 'maquina virtual QEMU' || echo 'contenedor proot'))${N}"
    if [ "$t" = "vm" ]; then echo "  $(kvm_label)"; fi
    echo
    echo "  Opciones (numero para activar/desactivar):"
    echo "   ${C}1)${N} [$([ $eph -eq 1 ] && echo X || echo ' ')] Efimero: descarta todos los cambios al salir"
    if [ "$t" = "vm" ]; then
      echo "   ${C}2)${N} Red de la VM: $([ $nonet -eq 1 ] && echo "${R}${BO}DESACTIVADA${N} ${D}(sin internet)${N}" || echo "${G}${BO}ACTIVADA${N} ${D}(internet via NAT)${N}")"
    else
      echo "   ${C}2)${N} ${D}Red: siempre compartida con el telefono (proot)${N}"
    fi
    if [ "$t" = "vm" ]; then
      echo "   ${C}3)${N} RAM de la VM: ${BO}${mem} MB${N}"
      echo "   ${C}4)${N} CPUs de la VM: ${BO}${cpus}${N}"
      echo "   ${C}5)${N} [$([ $seccomp -eq 1 ] && echo X || echo ' ')] Filtro seccomp de QEMU ${D}(experimental)${N}"
    else
      echo "   ${C}3)${N} [$([ $usr -eq 1 ] && echo X || echo ' ')] Usuario sin privilegios (no root)"
      echo "   ${C}4)${N} [$([ $compat -eq 1 ] && echo X || echo ' ')] Compatibilidad: montar /sys ${D}(menos aislamiento)${N}"
    fi
    echo "   ${C}6)${N} [$([ $ram -eq 1 ] && echo X || echo ' ')] Descifrar en RAM ${D}(solo si el dispositivo lo permite)${N}"
    echo "   ${C}7)${N} Kit de herramientas de seguridad: $([ $tools -eq 0 ] && echo "${D}no${N}" || ([ $tools -eq 1 ] && echo "${BO}basico${N}" || ([ $tools -eq 2 ] && echo "${BO}completo${N}" || echo "${BO}vpn${N}"))) ${D}(se instala dentro; necesita red)${N}"
    echo
    echo "   ${G}Enter)${N} Abrir ahora      ${R}0)${N} Cancelar"
    echo
    op="$(tty_read "  > ")"
    case "$op" in
      1) eph=$((1-eph));;
      2) if [ "$t" = vm ]; then nonet=$((1-nonet)); else warn "En proot la red no se puede desactivar; usa una VM para eso"; sleep 2; fi;;
      3) if [ "$t" = vm ]; then v="$(tty_read "  RAM en MB [$mem]: ")"; [[ "$v" =~ ^[0-9]+$ ]] && mem="$v"
         else usr=$((1-usr)); fi;;
      4) if [ "$t" = vm ]; then v="$(tty_read "  CPUs [$cpus]: ")"; [[ "$v" =~ ^[0-9]+$ ]] && cpus="$v"
         else compat=$((1-compat)); fi;;
      5) if [ "$t" = vm ]; then seccomp=$((1-seccomp)); fi;;
      6) ram=$((1-ram));;
      7) tools=$(( (tools+1) % 4 ));;
      0) return 0;;
      "") break;;
      *) ;;
    esac
  done
  local args=()
  [ $eph -eq 1 ] && args+=(--ephemeral)
  [ $nonet -eq 1 ] && args+=(--no-net)
  [ $usr -eq 1 ] && args+=(--user)
  [ $compat -eq 1 ] && args+=(--compat)
  [ $seccomp -eq 1 ] && args+=(--seccomp)
  [ $ram -eq 1 ] && args+=(--ram)
  [ $tools -eq 1 ] && args+=(--tools basico)
  [ $tools -eq 2 ] && args+=(--tools completo)
  [ $tools -eq 3 ] && args+=(--tools vpn)
  ( SBX_VM_MEM="$mem" SBX_VM_CPUS="$cpus" cmd_open "$n" "${args[@]}" ) || true
}

menu_vm_stop(){
  local f n names=() i=1 sel
  for f in "$SBX_HOME"/*.vmctl; do
    if [ -e "$f" ]; then names+=("$(basename "$f" .vmctl)"); fi
  done
  if [ ${#names[@]} -eq 0 ]; then warn "No hay VMs en ejecucion."; return 0; fi
  for n in "${names[@]}"; do echo "   ${C}$i)${N} $n"; i=$((i+1)); done
  sel="$(tty_read "  Elige numero (Enter = cancelar): ")"
  if [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -ge 1 ] && [ "$sel" -le ${#names[@]} ]; then
    n="${names[$((sel-1))]}"
    sel="$(tty_read "  1) Apagado ordenado  2) Forzar [1]: ")"
    if [ "$sel" = "2" ]; then ( cmd_vm_stop "$n" --force ) || true; else ( cmd_vm_stop "$n" ) || true; fi
  fi
}

menu_export(){
  local n="$1" dst
  dst="$(tty_read "  Destino [$HOME/$n.sbx.bak]: ")"
  ( cmd_export "$n" "${dst:-$HOME/$n.sbx.bak}" ) || true
}

menu_main(){
  if [ ! -r /dev/tty ]; then die "El menu necesita una terminal interactiva."; fi
  mkdir -p "$SBX_HOME"
  local op n
  while true; do
    clear 2>/dev/null || true
    banner
    cmd_list_compact
    echo
    echo "   ${C}1)${N} 🚀 Abrir sandbox"
    echo "   ${C}2)${N} ➕ Crear sandbox"
    echo "   ${C}3)${N} 🔐 Cerrar / recuperar sesion colgada"
    echo "   ${C}4)${N} 🔑 Cambiar contrasena"
    echo "   ${C}5)${N} 💾 Exportar copia cifrada"
    echo "   ${C}6)${N} ☠  Destruir sandbox"
    echo "   ${C}7)${N} ⏻  Apagar una VM en ejecucion"
    echo "   ${C}8)${N} 🩺 Diagnostico del sistema"
    echo "   ${C}9)${N} 📄 Ver registro de una VM"
    echo "   ${C}0)${N} Salir"
    echo
    op="$(tty_read "  > ")"
    n=""
    case "$op" in
      1) echo; if n="$(pick_sandbox)"; then menu_open "$n"; fi; pause;;
      2) echo; menu_create; pause;;
      3) echo; if n="$(pick_sandbox)"; then ( cmd_close "$n" ) || true; fi; pause;;
      4) echo; if n="$(pick_sandbox)"; then ( cmd_passwd "$n" ) || true; fi; pause;;
      5) echo; if n="$(pick_sandbox)"; then menu_export "$n"; fi; pause;;
      6) echo; if n="$(pick_sandbox)"; then ( cmd_destroy "$n" ) || true; fi; pause;;
      7) echo; menu_vm_stop; pause;;
      8) echo; ( cmd_doctor ) || true; pause;;
      9) echo; if n="$(pick_sandbox)"; then ( cmd_log "$n" ) || true; fi; pause;;
      0|q|Q) echo "Hasta luego 👋"; exit 0;;
      *) ;;
    esac
  done
}

case "${1:-menu}" in
  menu) menu_main;;
  create) shift; cmd_create "$@";;
  vm-create|vm) shift; cmd_vm_create "$@";;
  vm-stop) shift; cmd_vm_stop "$@";;
  doctor|check) cmd_doctor;;
  log|logs) shift; cmd_log "$@";;
  open|start|login) shift; cmd_open "$@";;
  close) shift; cmd_close "$@";;
  list|ls) cmd_list;;
  passwd) shift; cmd_passwd "$@";;
  export) shift; cmd_export "$@";;
  destroy|rm) shift; cmd_destroy "$@";;
  help|-h|--help) cmd_help;;
  *) cmd_help; exit 1;;
esac
