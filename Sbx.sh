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

VERSION="1.5.1"
SBX_HOME="${SBX_HOME:-$HOME/.sbx}"          # contenedores cifrados + metadatos
SBX_RUN="${SBX_RUN:-$SBX_HOME/run}"         # rootfs descifrado (solo mientras está abierto)
PREFIX="${PREFIX:-/data/data/com.termux/files/usr}"
PBKDF_ITER=600000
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
  local p
  if [ -n "${SBX_PASS:-}" ]; then PASS="$SBX_PASS"; return; fi   # automatización/tests
  read -r -s -p "$1" p </dev/tty; echo >&2; PASS="$p"
}
ask_new_pass(){
  local a b
  while true; do
    ask_pass "  Nueva contraseña (mín. 10 caracteres): "; a="$PASS"
    [ ${#a} -ge 10 ] || { warn "Muy corta."; [ -n "${SBX_PASS:-}" ] && die "contraseña corta"; continue; }
    ask_pass "  Repite la contraseña: "; b="$PASS"
    [ "$a" = "$b" ] && { PASS="$a"; return; }
    warn "No coinciden."; [ -n "${SBX_PASS:-}" ] && die "no coinciden"
  done
}

# ---------- Cifrado (la clave viaja por fd, nunca por argv) ------------------
enc(){ openssl enc -aes-256-cbc -pbkdf2 -iter "$PBKDF_ITER" -salt -pass fd:3 3<<<"$PASS"; }
dec(){ openssl enc -d -aes-256-cbc -pbkdf2 -iter "$PBKDF_ITER" -salt -pass fd:3 3<<<"$PASS"; }

# Comprueba la contraseña descifrando solo el 1er bloque: debe salir el magic de zstd.
check_pass(){ # check_pass file
  local magic
  magic="$(head -c 4096 "$1" | dec 2>/dev/null | head -c 4 | od -An -tx1 | tr -d ' \n' || true)"
  [ "$magic" = "28b52ffd" ]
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
wipe_dir(){ if [ -d "$1" ]; then chmod -R u+rwX "$1" 2>/dev/null || true; rm -rf "$1"; fi; return 0; }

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
  if ! tar -C "$dir" --numeric-owner -cf - . 2>/dev/null | progress "$size" "Empaquetando" \
      | zstd -q -T0 -3 | enc > "$tmp"; then
    rm -f "$tmp"; die "Falló el cifrado; el sandbox NO se tocó."
  fi
  check_pass "$tmp" || { rm -f "$tmp"; die "Verificación del cifrado falló; sandbox sin cambios."; }
  mv -f "$tmp" "$out"
  meta_set "$n" size "$size"
  meta_set "$n" sha256 "$(sha256sum "$out" | cut -d' ' -f1)"
  ok "Sandbox cifrado en $(basename "$out")"
}

# ---------- Descifrar -> directorio de trabajo ------------------------------
unseal(){ # unseal <name>  (usa $PASS)
  local n="$1" run size; run="${2:-$(rpath "$n")}"; size="$(meta_get "$n" size)"
  mkdir -p "$run"
  info "Descifrando…"
  if ! dec < "$(cpath "$n")" | zstd -dcq | progress "${size:-0}" "Descifrando" | tar -C "$run" -xpf - --numeric-owner 2>/dev/null; then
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
  curl -fL --retry 3 --progress-bar -o "$2" "$1" || die "Descarga fallida"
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
  G_EPH=0; G_USER=0; G_COMPAT=0; G_NONET=0
  while [ $# -gt 0 ]; do case "$1" in
    --ephemeral|--efimero) G_EPH=1; shift;;
    --user)    G_USER=1; shift;;
    --compat)  G_COMPAT=1; shift;;
    --no-net)  G_NONET=1; shift;;
    --) shift; break;;
    *) break;; esac; done
  valid_name "$name"; exists "$name" || die "No existe '$name'"
  need_deps; banner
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
  G_NAME="$name"; G_RUN="$run"; G_LOCK="$lock"; G_PASS="$PASS"
  if [ ! -d "$run" ] || [ -z "$(ls -A "$run" 2>/dev/null)" ]; then unseal "$name" "$run"; fi
  echo $$ > "$lock"

  # Siempre re-cifrar y limpiar al salir (salida normal, Ctrl+C, cierre de Termux)
  _close(){
    trap - EXIT INT TERM HUP
    echo; info "Cerrando sandbox…"
    PASS="$G_PASS"
    if [ "$G_EPH" = 1 ]; then
      wipe_dir "$G_RUN"; printf '\033]0;Termux\007'
      ok "Sesion efimera descartada: ningun cambio se guardo."
    elif seal "$G_NAME" "$G_RUN"; then wipe_dir "$G_RUN"; ok "Datos en claro eliminados."; printf '\033]0;Termux\007'; printf '%s🔐 Sandbox cerrado y cifrado%s\n' "$C" "$N"; else warn "Revisa $G_RUN (no se pudo sellar)"; fi
    rm -f "$G_LOCK"
  }
  trap _close EXIT; trap 'exit 130' INT TERM HUP

  printf '\033]0;🔒 SBX:%s\007' "$name"
  printf '%s%s 🔒 SANDBOX ACTIVO: %s %s\n' "$G" "$BO" "$name" "$N"
  ok "Internet: comparte la red del teléfono · escribe 'exit' para salir"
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
  crea
