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
  create  <nombre> [--distro nethunter|debian|ubuntu|alpine|archlinux|…]
                   [--url URL_rootfs.tar.xz] [--file rootfs.tar.*]
                   [--max-attempts N] [--no-selfdestruct]
  vm-create <nombre> [--url URL|--file img] [--size 8G]   Crea una VM QEMU cifrada
  open    <nombre> [--ephemeral] [--user] [--compat] [--no-net] [-- comando]
                          Descifra, abre shell, re-cifra al salir
                          --ephemeral  descarta TODOS los cambios al salir
                          --user       entra como usuario sin privilegios
                          --compat     monta /sys (menos aislamiento)
                          --no-net     VM sin red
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
VM_DEFAULT_URL="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-nocloud-arm64.qcow2"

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

cmd_vm_create(){
  local name="${1:-}" url="" file="" size="" max="$DEFAULT_MAX_ATTEMPTS" sd=1
  [ -n "$name" ] || die "Uso: sbx vm-create <nombre> [--url URL|--file imagen.qcow2] [--size 8G] [--max-attempts N] [--no-selfdestruct]"
  shift; valid_name "$name"
  while [ $# -gt 0 ]; do case "$1" in
    --url) url="$2"; shift 2;;
    --file) file="$2"; shift 2;;
    --size) size="$2"; shift 2;;
    --max-attempts) max="$2"; shift 2;;
    --no-selfdestruct) sd=0; shift;;
    *) die "Opcion desconocida: $1";; esac; done
  exists "$name" && die "Ya existe '$name'"
  need_deps; need_vm_deps; mkdir -p "$SBX_HOME" "$SBX_RUN"; banner
  info "Creando VM cifrada ${BO}$name${N} (QEMU aarch64)"
  ask_new_pass
  local run tmpd; run="$(rpath "$name")"; wipe_dir "$run"; mkdir -p "$run"
  tmpd="$(mktemp -d "$SBX_HOME/.dl.XXXXXX")"
  trap 'wipe_dir "$tmpd"; wipe_dir "$run"' EXIT
  if [ -n "$file" ]; then
    [ -f "$file" ] || die "No existe: $file"; cp "$file" "$run/disk.img"
  else
    url="${url:-$VM_DEFAULT_URL}"; fetch_tarball "$url" "$run/disk.img"
  fi
  local fmt; fmt="$(qemu-img info "$run/disk.img" 2>/dev/null | awk '/file format/{print $3}')"
  [ -n "$fmt" ] || die "Imagen de disco no reconocida por qemu-img"
  if [ "$fmt" != "qcow2" ]; then
    spin "Convirtiendo a qcow2" qemu-img convert -O qcow2 "$run/disk.img" "$run/disk.qcow2" || die "Conversion fallida"
    rm -f "$run/disk.img"
  else mv "$run/disk.img" "$run/disk.qcow2"; fi
  if [ -n "$size" ]; then spin "Ampliando disco a $size" qemu-img resize "$run/disk.qcow2" "$size" || die "No se pudo ampliar"; fi
  seal "$name" "$run"
  meta_set "$name" type vm; meta_set "$name" distro "vm-qemu"
  meta_set "$name" max_attempts "$max"; meta_set "$name" selfdestruct "$sd"; meta_set "$name" attempts 0
  meta_set "$name" created "$(date -Iseconds)"
  wipe_dir "$run"; trap - EXIT; wipe_dir "$tmpd"
  ok "VM lista. Abrela con:  ${BO}bash sbx.sh open $name${N}"
  warn "Imagen nocloud de Debian: entra como root SIN contrasena. Ejecuta 'passwd' dentro de la VM."
}

# Lanza la VM. $1 = directorio con disk.qcow2
vm_run(){
  local d="$1" accel cpu fw net
  fw="$PREFIX/share/qemu/edk2-aarch64-code.fd"
  [ -f "$d/efi.img" ] || { truncate -s 64m "$d/efi.img"; dd if="$fw" of="$d/efi.img" conv=notrunc status=none; }
  if [ -r /dev/kvm ] && [ -w /dev/kvm ]; then accel="kvm"; cpu="host"; info "KVM disponible: aceleracion por hardware"
  else accel="tcg"; cpu="max"; warn "Sin KVM: emulacion por software (lenta pero maximo aislamiento)."; fi
  net="user,id=n0"; [ "${G_NONET:-0}" = 1 ] && net="user,id=n0,restrict=on"
  local snap=(); [ "${G_EPH:-0}" = 1 ] && snap=(-snapshot)
  printf '%s%s 🔒 VM ACTIVA: %s %s\n' "$G" "$BO" "$G_NAME" "$N"
  info "Salir de la consola QEMU: Ctrl+A y luego X  (o 'poweroff' dentro de la VM)"
  [ "${G_NONET:-0}" = 1 ] && info "Red de la VM: DESACTIVADA"
  qemu-system-aarch64 -M virt -accel "$accel" -cpu "$cpu" \
    -m "${SBX_VM_MEM:-1024}" -smp "${SBX_VM_CPUS:-2}" -nographic \
    -drive if=pflash,format=raw,file="$d/efi.img" \
    -drive file="$d/disk.qcow2",if=virtio,format=qcow2 "${snap[@]}" \
    -netdev "$net" -device virtio-net-pci,netdev=n0 -device virtio-rng-pci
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
    echo "  ${BO}Imagen de la VM${N}"
    echo "   ${C}1)${N} Debian 12 nocloud arm64 ${D}(por defecto)${N}"
    echo "   ${C}2)${N} URL de imagen qcow2/img arm64"
    echo "   ${C}3)${N} Archivo de imagen local"
    choice="$(tty_read "  Opcion [1]: ")"; choice="${choice:-1}"
    case "$choice" in
      1) ;;
      2) url="$(tty_read "  URL: ")"; args+=(--url "$url");;
      3) file="$(tty_read "  Ruta del archivo: ")"; args+=(--file "$file");;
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
  echo "  ${BO}Sandboxes:${N}"
  for n in $(list_names); do
    any=1
    printf '   • %-16s %-12s %s\n' "$n" "$(meta_get "$n" distro)" "$(state_label "$n")"
  done
  if [ $any -eq 0 ]; then echo "   ${D}(ninguno todavia)${N}"; fi
}

menu_open(){
  local n="$1" t="" eph=0 usr=0 nonet=0 compat=0 mem="1024" cpus="2" op v
  if [ "$(meta_get "$n" type)" = "vm" ]; then t="vm"; fi
  while true; do
    clear 2>/dev/null || true
    banner
    echo "  ${BO}Abrir: $n${N}  ${D}($([ "$t" = vm ] && echo 'maquina virtual QEMU' || echo 'contenedor proot'))${N}"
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
    else
      echo "   ${C}3)${N} [$([ $usr -eq 1 ] && echo X || echo ' ')] Usuario sin privilegios (no root)"
      echo "   ${C}4)${N} [$([ $compat -eq 1 ] && echo X || echo ' ')] Compatibilidad: montar /sys ${D}(menos aislamiento)${N}"
    fi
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
  ( SBX_VM_MEM="$mem" SBX_VM_CPUS="$cpus" cmd_open "$n" "${args[@]}" ) || true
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
      0|q|Q) echo "Hasta luego 👋"; exit 0;;
      *) ;;
    esac
  done
}

case "${1:-menu}" in
  menu) menu_main;;
  create) shift; cmd_create "$@";;
  vm-create|vm) shift; cmd_vm_create "$@";;
  open|start|login) shift; cmd_open "$@";;
  close) shift; cmd_close "$@";;
  list|ls) cmd_list;;
  passwd) shift; cmd_passwd "$@";;
  export) shift; cmd_export "$@";;
  destroy|rm) shift; cmd_destroy "$@";;
  help|-h|--help) cmd_help;;
  *) cmd_help; exit 1;;
esac
