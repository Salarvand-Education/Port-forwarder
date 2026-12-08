#!/usr/bin/env bash
#
# Port Forwarder - manage Xray tunnel (dokodemo-door) inbounds.
#
# Interactive menu by default; every action is also available as a
# command so the tool can be scripted:
#
#   install.sh add --name web --dest 10.0.0.5 --dport 80 --port 8080
#   install.sh range --ports 1000-1010 --dest 10.0.0.5
#   install.sh list --json
#
# Config is written atomically, validated with `xray run -test` when the
# binary is available, backed up before every change, and the service is
# restarted only when something actually changed (with rollback on failure).
#
# Requires: bash 4+, jq, curl (core install only), root for config changes.

set -uo pipefail

VERSION="2.0.0"

CONFIG_PATH="${XRAY_CONFIG:-/usr/local/etc/xray/config.json}"
SERVICE_NAME="${XRAY_SERVICE:-xray}"
XRAY_BIN="${XRAY_BIN:-/usr/local/bin/xray}"
BACKUP_DIR="${XRAY_BACKUP_DIR:-/usr/local/etc/xray/backups}"
MAX_BACKUPS="${XRAY_MAX_BACKUPS:-50}"

DRY_RUN=0
ASSUME_YES=0
CHANGED=0
LAST_BACKUP=""
DEFAULT_NETWORK="tcp,udp"
DEFAULT_TAG_PREFIX="doko"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'
  C_BLUE=$'\033[34m'; C_CYAN=$'\033[36m'; C_BOLD=$'\033[1m'; C_RESET=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_CYAN=""; C_BOLD=""; C_RESET=""
fi

info() { printf '%s%s%s\n' "$C_BLUE" "$*" "$C_RESET"; }
ok()   { printf '%s%s%s\n' "$C_GREEN" "$*" "$C_RESET"; }
warn() { printf '%s%s%s\n' "$C_YELLOW" "$*" "$C_RESET" >&2; }
err()  { printf '%s%s%s\n' "$C_RED" "$*" "$C_RESET" >&2; }
die()  { err "$*"; exit 1; }

hr() { printf '%s\n' "------------------------------------------------------------------------"; }

confirm() {
  (( ASSUME_YES )) && return 0
  local ans
  read -rp "$1 [y/N]: " ans || return 1
  [[ ${ans:-} =~ ^[yY]([eE][sS])?$ ]]
}

# ---------------------------------------------------------------------------
# Preconditions
# ---------------------------------------------------------------------------

need_root() {
  [[ ${EUID:-0} -eq 0 ]] || die "this action changes $CONFIG_PATH - run as root (sudo)."
}

need_jq() {
  command -v jq >/dev/null 2>&1 || die "jq is required. Install it: apt install jq"
}

writable_config_dir() {
  local dir
  dir=$(dirname "$CONFIG_PATH")
  [[ -d $dir && -w $dir ]] || die "cannot write to $dir - run as root (sudo)."
}

# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------

valid_host() {
  local h="$1"
  [[ -n $h && ${#h} -le 253 && $h =~ ^[][A-Za-z0-9._:%-]+$ ]]
}

valid_port_num() {
  [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

valid_network() {
  case "$1" in tcp|udp|tcp,udp|udp,tcp) return 0 ;; *) return 1 ;; esac
}

valid_tag() {
  [[ -n $1 && ${#1} -le 64 && ! $1 =~ [[:cntrl:]] ]]
}

# Parse "80,1000-1010" into "start end" lines. Rejects anything malformed.
parse_portspec() {
  local spec="$1" part a b
  local -a parts
  [[ -n $spec ]] || return 1
  IFS=',' read -ra parts <<< "$spec"
  for part in "${parts[@]}"; do
    part="${part//[[:space:]]/}"
    [[ -n $part ]] || return 1
    if [[ $part =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}
    elif [[ $part =~ ^[0-9]+$ ]]; then
      a=$part; b=$part
    else
      return 1
    fi
    (( 10#$a >= 1 && 10#$b <= 65535 && 10#$a <= 10#$b )) || return 1
    echo "$((10#$a)) $((10#$b))"
  done
}

count_ports() {
  local s e n=0
  while IFS=' ' read -r s e; do
    [[ -n ${s:-} ]] || continue
    n=$(( n + e - s + 1 ))
  done <<< "$1"
  echo "$n"
}

# Existing inbound listen ports as "start end" lines; optionally skip one tag.
existing_port_intervals() {
  local exclude="${1:-}"
  local spec
  jq -r --arg ex "$exclude" '
      .inbounds[]?
      | select($ex == "" or (.tag // "") != $ex)
      | (.port // empty) | tostring
    ' "$CONFIG_PATH" 2>/dev/null | while IFS= read -r spec; do
      parse_portspec "$spec" 2>/dev/null || true
    done
}

# Candidate interval text ("start end" lines) must not overlap existing ports.
check_port_conflicts() {
  local candidate="$1" exclude="${2:-}"
  local -a existing=()
  local iv cs ce es ee
  while IFS= read -r iv; do
    [[ -n $iv ]] && existing+=("$iv")
  done < <(existing_port_intervals "$exclude")

  while IFS=' ' read -r cs ce; do
    [[ -n ${cs:-} ]] || continue
    for iv in ${existing[@]+"${existing[@]}"}; do
      es=${iv%% *}; ee=${iv##* }
      if (( cs <= ee && es <= ce )); then
        err "port conflict: $cs-$ce overlaps an existing inbound range ($es-$ee)"
        return 1
      fi
    done
  done <<< "$candidate"
}

tag_exists() {
  jq -e --arg t "$1" 'any(.inbounds[]?; (.tag // "") == $t)' "$CONFIG_PATH" >/dev/null 2>&1
}

tag_count() {
  jq --arg t "$1" '[.inbounds[]? | select((.tag // "") == $t)] | length' "$CONFIG_PATH" 2>/dev/null || echo 0
}

# Ports already listened on by other processes (pids of our own xray excluded).
check_os_port_use() {
  local intervals="$1" net="${2:-tcp}"
  command -v ss >/dev/null 2>&1 || return 0
  local xray_pids
  xray_pids=" $(systemctl show -p MainPID --value "$SERVICE_NAME" 2>/dev/null) $(pgrep -f "$XRAY_BIN" 2>/dev/null | tr '\n' ' ') "

  local -a rows=()
  local line port pid comm s e
  if [[ $net == *udp* ]]; then
    while IFS= read -r line; do rows+=("$line"); done < <(ss -H -tlnup 2>/dev/null)
  else
    while IFS= read -r line; do rows+=("$line"); done < <(ss -H -tlnp 2>/dev/null)
  fi

  local conflict=0 proto state q1 q2 localaddr rest
  for line in ${rows[@]+"${rows[@]}"}; do
    read -r proto state q1 q2 localaddr rest <<< "$line"
    port="${localaddr##*:}"     # keep the port of the local address
    [[ $port =~ ^[0-9]+$ ]] || continue
    pid=""; comm=""
    if [[ $line =~ pid=([0-9]+) ]]; then pid="${BASH_REMATCH[1]}"; fi
    if [[ $line =~ \(\"([^\"]+)\" ]]; then comm="${BASH_REMATCH[1]}"; fi
    [[ -n $pid && $xray_pids == *" $pid "* ]] && continue
    while IFS=' ' read -r s e; do
      [[ -n ${s:-} ]] || continue
      if (( port >= s && port <= e )); then
        err "port $port is already in use by ${comm:-unknown process}${pid:+ (pid $pid)}"
        conflict=1
        break
      fi
    done <<< "$intervals"
  done
  (( conflict == 0 )) || return 1
}

# ---------------------------------------------------------------------------
# Config handling
# ---------------------------------------------------------------------------

ensure_config() {
  writable_config_dir || return 1
  mkdir -p "$(dirname "$CONFIG_PATH")" "$BACKUP_DIR"

  if [[ ! -f $CONFIG_PATH ]]; then
    warn "no config at $CONFIG_PATH - creating a minimal one"
    local tmpc
    tmpc=$(mktemp "$(dirname "$CONFIG_PATH")/.config.tmp.XXXXXX.json") || return 1
    cat > "$tmpc" <<'EOF'
{
  "log": { "loglevel": "warning" },
  "inbounds": [],
  "outbounds": [ { "protocol": "freedom", "tag": "direct" } ]
}
EOF
    fix_config_perms "$tmpc"
    mv "$tmpc" "$CONFIG_PATH" || { rm -f "$tmpc"; return 1; }
  fi

  jq -e . "$CONFIG_PATH" >/dev/null 2>&1 \
    || die "config is not valid JSON: $CONFIG_PATH (fix it by hand or restore a backup with: $0 restore)"

  if [[ $(jq '.outbounds // [] | length' "$CONFIG_PATH") -eq 0 ]]; then
    warn "no outbound in config - adding a freedom outbound"
    apply_filter '.outbounds = ((.outbounds // []) + [{"protocol":"freedom","tag":"direct"}])' >/dev/null
  fi
}

validate_config() {
  local file="$1" out out2
  if [[ ! -x $XRAY_BIN ]]; then
    warn "xray binary not found ($XRAY_BIN) - skipping config test"
    return 0
  fi
  out=$("$XRAY_BIN" run -test -config "$file" 2>&1) && return 0
  out2=$("$XRAY_BIN" -test -config "$file" 2>&1) && return 0
  err "xray config test failed:"
  printf '%s\n' "${out2:-$out}" | tail -n 6 >&2
  return 1
}

backup_config() {
  [[ -f $CONFIG_PATH ]] || return 0
  mkdir -p "$BACKUP_DIR"
  local f
  f="$BACKUP_DIR/config-$(date +%Y%m%d-%H%M%S)-$$.json"
  cp -p "$CONFIG_PATH" "$f" || { warn "backup failed (continuing)"; return 0; }
  LAST_BACKUP="$f"
  # keep the newest $MAX_BACKUPS backups
  ls -1t "$BACKUP_DIR"/config-*.json 2>/dev/null \
    | tail -n +"$((MAX_BACKUPS + 1))" \
    | while IFS= read -r old; do rm -f "$old"; done
}

# Apply a jq filter to the config atomically.
#   0 = applied, 1 = failed (config untouched), 2 = nothing changed
apply_filter() {
  local filter="$1"; shift
  local tmp
  # xray detects the config format from the extension, so the temp name ends in .json
  tmp=$(mktemp "$(dirname "$CONFIG_PATH")/.config.tmp.XXXXXX.json") || return 1

  if ! jq "$@" "$filter" "$CONFIG_PATH" > "$tmp"; then
    rm -f "$tmp"
    err "failed to build the new config (jq) - nothing changed"
    return 1
  fi

  if cmp -s "$tmp" "$CONFIG_PATH"; then
    rm -f "$tmp"
    return 2
  fi

  if ! validate_config "$tmp"; then
    rm -f "$tmp"
    return 1
  fi

  if (( DRY_RUN )); then
    info "dry run - new config would be:"
    cat "$tmp"
    rm -f "$tmp"
    return 0
  fi

  fix_config_perms "$tmp"

  backup_config
  mv "$tmp" "$CONFIG_PATH" || { rm -f "$tmp"; err "could not replace $CONFIG_PATH"; return 1; }
  CHANGED=1
  return 0
}

service_exists() {
  systemctl cat "$SERVICE_NAME" >/dev/null 2>&1
}

service_user() {
  local u
  u=$(systemctl show -p User --value "$SERVICE_NAME" 2>/dev/null)
  echo "${u:-root}"
}

# Keep the config readable by the service user (xray runs as its own user).
fix_config_perms() {
  local file="$1" u
  u=$(service_user)
  if [[ -f $CONFIG_PATH ]]; then
    chmod --reference="$CONFIG_PATH" "$file" 2>/dev/null || true
    chown --reference="$CONFIG_PATH" "$file" 2>/dev/null || true
  elif [[ $u != "root" ]] && id "$u" >/dev/null 2>&1; then
    chown "root:$u" "$file" 2>/dev/null && chmod 640 "$file" || chmod 644 "$file"
  else
    chmod 644 "$file" || true
  fi
}

# Restart the service if the config changed; roll back when it fails.
commit_changes() {
  (( CHANGED )) || return 0
  CHANGED=0

  if (( DRY_RUN )); then
    info "dry run - not restarting $SERVICE_NAME"
    return 0
  fi

  if ! service_exists; then
    warn "service '$SERVICE_NAME' not found - config saved, but nothing restarted"
    return 0
  fi

  info "restarting $SERVICE_NAME..."
  if systemctl restart "$SERVICE_NAME" && sleep 1 && systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "service restarted and running"
    return 0
  fi

  err "service failed to start with the new config"
  if [[ -n $LAST_BACKUP && -f $LAST_BACKUP ]]; then
    warn "rolling back to $(basename "$LAST_BACKUP")"
    cp -p "$LAST_BACKUP" "$CONFIG_PATH"
    if systemctl restart "$SERVICE_NAME" && sleep 1 && systemctl is-active --quiet "$SERVICE_NAME"; then
      ok "rolled back - previous config is running"
    else
      err "rollback restart also failed; check: journalctl -u $SERVICE_NAME -n 50"
    fi
  fi
  systemctl status --no-pager --lines=8 "$SERVICE_NAME" >&2 || true
  return 1
}

# ---------------------------------------------------------------------------
# Core install / uninstall
# ---------------------------------------------------------------------------

cmd_install_core() {
  need_root
  command -v curl >/dev/null 2>&1 || die "curl is required. Install it: apt install curl"
  info "installing Xray core from the official installer..."
  if ! bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install; then
    err "Xray installation failed"
    return 1
  fi
  if [[ -x $XRAY_BIN ]]; then
    ok "Xray installed: $("$XRAY_BIN" version 2>/dev/null | head -n 1)"
  else
    err "installer finished but $XRAY_BIN is missing"
    return 1
  fi
}

cmd_uninstall_core() {
  need_root
  confirm "Uninstall the Xray core? Forwards stay in $CONFIG_PATH." || return 0
  bash -c "$(curl -L https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ remove
  ok "Xray core uninstalled (config kept)"
}

# ---------------------------------------------------------------------------
# Forwards (dokodemo-door inbounds)
# ---------------------------------------------------------------------------

# Build one inbound object with jq -n so values are always JSON-safe.
build_inbound() {
  local tag="$1" dest="$2" dport="$3" net="$4" portspec="$5" listen="$6"
  jq -n \
    --arg tag "$tag" --arg addr "$dest" --arg net "$net" \
    --argjson dport "$dport" --arg ports "$portspec" --arg listen "$listen" \
    '{
       listen: (if $listen == "" then null else $listen end),
       port: ($ports | tonumber? // $ports),
       protocol: "dokodemo-door",
       settings: {
         address: $addr,
         port: $dport,
         network: $net,
         followRedirect: false
       },
       tag: $tag
     }'
}

prompt_add_fields() {
  # fills ADD_* globals
  while [[ -z ${ADD_NAME:-} ]]; do
    read -rp "Forward name (tag, e.g. web): " ADD_NAME || return 1
    valid_tag "${ADD_NAME:-}" || { err "invalid name"; ADD_NAME=""; }
    tag_exists "$ADD_NAME" && { err "a forward named '$ADD_NAME' already exists"; ADD_NAME=""; }
  done
  while [[ -z ${ADD_DEST:-} ]]; do
    read -rp "Destination host/IP: " ADD_DEST || return 1
    valid_host "${ADD_DEST:-}" || { err "invalid host/IP"; ADD_DEST=""; }
  done
  while [[ -z ${ADD_DPORT:-} ]]; do
    read -rp "Destination port: " ADD_DPORT || return 1
    valid_port_num "${ADD_DPORT:-}" || { err "invalid port (1-65535)"; ADD_DPORT=""; }
  done
  while [[ -z ${ADD_PORTS:-} ]]; do
    read -rp "Listen port or range (e.g. 8080 or 1000-1010): " ADD_PORTS || return 1
    parse_portspec "${ADD_PORTS:-}" >/dev/null || { err "invalid port spec"; ADD_PORTS=""; }
  done
  local nchoice
  read -rp "Network type - 1) TCP  2) UDP  3) Both [3]: " nchoice || true
  case "${nchoice:-3}" in
    1) ADD_NET="tcp" ;; 2) ADD_NET="udp" ;; *) ADD_NET="tcp,udp" ;;
  esac
  read -rp "Listen address (empty = all interfaces): " ADD_LISTEN || true
  ADD_LISTEN="${ADD_LISTEN:-}"
}

cmd_add() {
  local name="" dest="" dport="" ports="" net="$DEFAULT_NETWORK" listen=""
  while (($#)); do
    case "$1" in
      --name) name="${2:-}"; shift 2 ;;
      --dest|--address) dest="${2:-}"; shift 2 ;;
      --dport) dport="${2:-}"; shift 2 ;;
      --port|--ports) ports="${2:-}"; shift 2 ;;
      --network) net="${2:-}"; shift 2 ;;
      --listen) listen="${2:-}"; shift 2 ;;
      *) err "add: unknown option $1"; return 2 ;;
    esac
  done

  need_jq; need_root
  if [[ -z $name || -z $dest || -z $dport || -z $ports ]]; then
    ADD_NAME=$name ADD_DEST=$dest ADD_DPORT=$dport ADD_PORTS=$ports ADD_NET=$net ADD_LISTEN=$listen
    prompt_add_fields || return 1
    name=$ADD_NAME dest=$ADD_DEST dport=$ADD_DPORT ports=$ADD_PORTS net=$ADD_NET listen=$ADD_LISTEN
  fi

  valid_tag "$name" || { err "invalid name: '$name' (1-64 printable characters)"; return 1; }
  valid_host "$dest" || { err "invalid destination: '$dest'"; return 1; }
  valid_port_num "$dport" || { err "invalid destination port: '$dport'"; return 1; }
  valid_network "$net" || { err "invalid network: '$net' (tcp, udp or tcp,udp)"; return 1; }
  [[ -z $listen ]] || valid_host "$listen" || { err "invalid listen address: '$listen'"; return 1; }
  local iv
  iv=$(parse_portspec "$ports") || { err "invalid listen port spec: '$ports'"; return 1; }

  ensure_config || return 1
  tag_exists "$name" && { err "a forward named '$name' already exists"; return 1; }
  check_port_conflicts "$iv" || return 1
  check_os_port_use "$iv" "$net" || return 1

  local inbound
  inbound=$(build_inbound "$name" "$dest" "$dport" "$net" "$ports" "$listen") || return 1

  local rc
  apply_filter '.inbounds = ((.inbounds // []) + [$inbound])' --argjson inbound "$inbound"
  rc=$?
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "forward '$name' added: $ports -> $dest:$dport ($net)"
  commit_changes || return 1
}

cmd_remove() {
  local name=""
  while (($#)); do
    case "$1" in
      --name) name="${2:-}"; shift 2 ;;
      *) err "remove: unknown option $1"; return 2 ;;
    esac
  done
  need_jq; need_root
  if [[ -z $name ]]; then
    read -rp "Name of the forward to remove: " name || return 1
  fi
  ensure_config || return 1
  local n; n=$(tag_count "$name")
  (( n > 0 )) || { err "no forward named '$name'"; return 1; }
  (( n == 1 )) || { err "$n inbounds share the tag '$name' - fix the config by hand first"; return 1; }
  confirm "Remove forward '$name'?" || return 0

  local rc
  apply_filter 'del(.inbounds[] | select((.tag // "") == $t))' --arg t "$name"
  rc=$?
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "forward '$name' removed"
  commit_changes || return 1
}

cmd_edit() {
  local name="" dest="" dport="" ports="" net="" listen="" have_listen=0
  while (($#)); do
    case "$1" in
      --name) name="${2:-}"; shift 2 ;;
      --dest|--address) dest="${2:-}"; shift 2 ;;
      --dport) dport="${2:-}"; shift 2 ;;
      --port|--ports) ports="${2:-}"; shift 2 ;;
      --network) net="${2:-}"; shift 2 ;;
      --listen) listen="${2:-}"; have_listen=1; shift 2 ;;
      *) err "edit: unknown option $1"; return 2 ;;
    esac
  done
  need_jq; need_root
  [[ -n $name ]] || { err "edit: --name is required"; return 1; }
  if [[ -z $dest && -z $dport && -z $ports && -z $net ]] && (( ! have_listen )); then
    err "edit: give at least one of --dest --dport --port --network --listen"
    return 1
  fi
  ensure_config || return 1
  (( $(tag_count "$name") == 1 )) || { err "forward '$name' not found (or duplicated)"; return 1; }

  [[ -z $dest ]] || valid_host "$dest" || { err "invalid destination: '$dest'"; return 1; }
  [[ -z $dport ]] || valid_port_num "$dport" || { err "invalid destination port: '$dport'"; return 1; }
  [[ -z $net ]] || valid_network "$net" || { err "invalid network: '$net'"; return 1; }
  if [[ -n $ports ]]; then
    local iv
    iv=$(parse_portspec "$ports") || { err "invalid listen port spec: '$ports'"; return 1; }
    check_port_conflicts "$iv" "$name" || return 1
    check_os_port_use "$iv" "${net:-tcp}" || return 1
  fi

  local filter='
    .inbounds |= map(
      if (.tag // "") == $t then
        . + (if $dest != "" then {settings: (.settings + {address: $dest})} else {} end)
          + (if $dport != "" then {settings: (.settings + {port: ($dport | tonumber)})} else {} end)
          + (if $net != "" then {settings: (.settings + {network: $net})} else {} end)
          + (if $ports != "" then {port: ($ports | tonumber? // $ports)} else {} end)
          + (if $set_listen then {listen: (if $listen == "" then null else $listen end)} else {} end)
      else . end
    )'
  local rc
  apply_filter "$filter" --arg t "$name" --arg dest "$dest" --arg dport "$dport" \
    --arg net "$net" --arg ports "$ports" --arg listen "$listen" --argjson set_listen "$have_listen"
  rc=$?
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "forward '$name' updated"
  commit_changes || return 1
}

cmd_copy() {
  local from="" name="" ports=""
  while (($#)); do
    case "$1" in
      --from) from="${2:-}"; shift 2 ;;
      --name) name="${2:-}"; shift 2 ;;
      --port|--ports) ports="${2:-}"; shift 2 ;;
      *) err "copy: unknown option $1"; return 2 ;;
    esac
  done
  need_jq; need_root
  [[ -n $from && -n $name && -n $ports ]] || { err "copy: --from, --name and --port are required"; return 1; }
  valid_tag "$name" || { err "invalid name: '$name'"; return 1; }
  ensure_config || return 1
  (( $(tag_count "$from") == 1 )) || { err "forward '$from' not found (or duplicated)"; return 1; }
  tag_exists "$name" && { err "a forward named '$name' already exists"; return 1; }
  local iv rc
  iv=$(parse_portspec "$ports") || { err "invalid listen port spec: '$ports'"; return 1; }
  check_port_conflicts "$iv" || return 1

  apply_filter '
      (.inbounds[] | select((.tag // "") == $from)) as $src
      | .inbounds += [$src + {tag: $name, port: ($ports | tonumber? // $ports)}]
    ' --arg from "$from" --arg name "$name" --arg ports "$ports"
  rc=$?
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "forward '$from' copied to '$name' on $ports"
  commit_changes || return 1
}

cmd_list() {
  local format="table"
  while (($#)); do
    case "$1" in
      --json) format="json"; shift ;;
      *) err "list: unknown option $1"; return 2 ;;
    esac
  done
  need_jq
  [[ -f $CONFIG_PATH ]] || { warn "no config at $CONFIG_PATH"; return 0; }

  if [[ $format == "json" ]]; then
    jq '.inbounds // [] | map(select(.protocol == "dokodemo-door" or .protocol == "tunnel"))' "$CONFIG_PATH"
    return
  fi

  local rows total_ports count
  rows=$(jq -r '
      .inbounds[]?
      | select(.protocol == "dokodemo-door" or .protocol == "tunnel")
      | [ (.tag // "-"), (.listen // "*"), (.port | tostring), (.settings.network // "tcp"),
          ((.settings.address // "-") + ":" + ((.settings.port // 0) | tostring)) ]
      | @tsv
    ' "$CONFIG_PATH")

  if [[ -z $rows ]]; then
    warn "no forwards configured"
  else
    printf '%s%-16s %-14s %-14s %-8s %s%s\n' "$C_BOLD" "NAME" "LISTEN" "PORT(S)" "NETWORK" "DESTINATION" "$C_RESET"
    hr
    while IFS=$'\t' read -r t l p n d; do
      printf '%-16.16s %-14.14s %-14.14s %-8.8s %s\n' "$t" "$l" "$p" "$n" "$d"
    done <<< "$rows"
    hr
  fi

  count=$(jq '[.inbounds[]? | select(.protocol == "dokodemo-door" or .protocol == "tunnel")] | length' "$CONFIG_PATH")
  total_ports=$(jq -r '.inbounds[]? | select(.protocol == "dokodemo-door" or .protocol == "tunnel") | (.port | tostring)' "$CONFIG_PATH" \
    | while IFS= read -r s; do parse_portspec "$s" 2>/dev/null || true; done \
    | count_ports "$(cat)")
  printf 'forwards: %s  |  listening ports: %s  |  service: %s\n' \
    "$count" "$total_ports" "$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo inactive)"
}

cmd_remove_all() {
  need_jq; need_root
  ensure_config || return 1
  local n
  n=$(jq '[.inbounds[]? | select(.protocol == "dokodemo-door" or .protocol == "tunnel")] | length' "$CONFIG_PATH")
  (( n > 0 )) || { warn "no forwards to remove"; return 0; }
  confirm "Remove all $n forwards? (other inbounds are kept)" || return 0

  local rc
  apply_filter 'del(.inbounds[] | select(.protocol == "dokodemo-door" or .protocol == "tunnel"))'
  rc=$?
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "all forwards removed"
  commit_changes || return 1
}

cmd_range() {
  local ports="" dest="" dport="" net="" listen="" prefix="$DEFAULT_TAG_PREFIX"
  while (($#)); do
    case "$1" in
      --ports|--port) ports="${2:-}"; shift 2 ;;
      --dest|--address) dest="${2:-}"; shift 2 ;;
      --dport) dport="${2:-}"; shift 2 ;;
      --network) net="${2:-}"; shift 2 ;;
      --listen) listen="${2:-}"; shift 2 ;;
      --tag-prefix) prefix="${2:-}"; shift 2 ;;
      *) err "range: unknown option $1"; return 2 ;;
    esac
  done

  need_jq; need_root
  [[ -n $ports ]] || { read -rp "Ports to forward (e.g. 1000-1010 or 80,443,8000-8010): " ports || return 1; }
  [[ -n $dest ]]  || { read -rp "Destination host/IP: " dest || return 1; }
  if [[ -z $dport ]]; then
    read -rp "Destination port (empty = same as local port): " dport || true
  fi
  if [[ -z $net ]]; then
    local nchoice
    read -rp "Network type - 1) TCP  2) UDP  3) Both [3]: " nchoice || true
    case "${nchoice:-3}" in 1) net="tcp" ;; 2) net="udp" ;; *) net="tcp,udp" ;; esac
  fi

  valid_host "$dest" || { err "invalid destination: '$dest'"; return 1; }
  valid_network "$net" || { err "invalid network: '$net'"; return 1; }
  [[ -z $dport ]] || valid_port_num "$dport" || { err "invalid destination port: '$dport'"; return 1; }
  valid_tag "$prefix" || { err "invalid tag prefix: '$prefix'"; return 1; }

  local iv count
  iv=$(parse_portspec "$ports") || { err "invalid port spec: '$ports'"; return 1; }
  count=$(count_ports "$iv")

  ensure_config || return 1
  check_port_conflicts "$iv" || return 1
  check_os_port_use "$iv" "$net" || return 1

  if (( count > 1000 )); then
    warn "$count ports requested - Xray warns that listening on close to a thousand ports can make it unstable."
    warn "Consider forwarding fewer ports or using iptables/nftables DNAT redirection for big ranges."
    confirm "Continue anyway with $count ports?" || return 0
  elif (( count > 100 )); then
    confirm "This will create $count forwards. Continue?" || return 0
  fi

  local rc
  if [[ -n $dport ]]; then
    # one inbound listening on the whole range, all mapped to a fixed dest port
    tag_exists "$prefix" && { err "a forward named '$prefix' already exists - use --tag-prefix"; return 1; }
    local inbound
    inbound=$(build_inbound "$prefix" "$dest" "$dport" "$net" "$ports" "$listen") || return 1
    apply_filter '.inbounds = ((.inbounds // []) + [$inbound])' --argjson inbound "$inbound"
    rc=$?
  else
    # identity mapping: one inbound per port, dest port = local port
    local iv_json collision
    iv_json=$(printf '%s\n' "$iv" | jq -Rsc 'split("\n") | map(select(length>0) | split(" ") | map(tonumber))')
    collision=$(jq -r --arg prefix "$prefix" --argjson iv "$iv_json" '
        [ $iv[] | range(.[0]; .[1] + 1) | $prefix + "-" + tostring ] as $new
        | [ .inbounds[]? | (.tag // "") | select(. as $t | $new | index($t)) ] | first // empty
      ' "$CONFIG_PATH" 2>/dev/null)
    [[ -z $collision ]] || { err "tag '$collision' already exists - use --tag-prefix or remove it first"; return 1; }

    apply_filter '
        (.inbounds // []) as $old
        | [ $iv[] | range(.[0]; .[1] + 1) ] | unique
        | map({
            listen: (if $listen == "" then null else $listen end),
            port: .,
            protocol: "dokodemo-door",
            settings: { address: $dest, port: ., network: $net, followRedirect: false },
            tag: ($prefix + "-" + tostring)
          })
        | . as $new
        | {inbounds: ($old + $new)}
      ' --argjson iv "$iv_json" --arg dest "$dest" --arg net "$net" \
        --arg prefix "$prefix" --arg listen "$listen"
    rc=$?
  fi
  (( rc == 2 )) && { warn "nothing changed"; return 0; }
  (( rc == 0 )) || return 1
  ok "forwarded $count ports ($ports) to $dest${dport:+:$dport} ($net)"
  commit_changes || return 1
}

# ---------------------------------------------------------------------------
# Backups / export / import / status
# ---------------------------------------------------------------------------

cmd_backup() {
  need_jq; need_root
  ensure_config || return 1
  backup_config
  [[ -n $LAST_BACKUP ]] && ok "backup saved: $LAST_BACKUP"
  return 0
}

cmd_backups() {
  [[ -d $BACKUP_DIR ]] || { warn "no backups yet ($BACKUP_DIR)"; return 0; }
  ls -1t "$BACKUP_DIR"/config-*.json 2>/dev/null | head -n 20 || warn "no backups yet"
}

cmd_restore() {
  local file=""
  while (($#)); do
    case "$1" in
      --file) file="${2:-}"; shift 2 ;;
      *) file="$1"; shift ;;
    esac
  done
  need_jq; need_root
  ensure_config || return 1
  if [[ -z $file ]]; then
    file=$(ls -1t "$BACKUP_DIR"/config-*.json 2>/dev/null | head -n1)
    [[ -n $file ]] || { err "no backups available"; return 1; }
  fi
  [[ -f $file ]] || { err "file not found: $file"; return 1; }
  jq -e . "$file" >/dev/null 2>&1 || { err "not valid JSON: $file"; return 1; }
  validate_config "$file" || return 1
  confirm "Replace the current config with $(basename "$file")?" || return 0
  backup_config
  cp -p "$file" "$CONFIG_PATH" || { err "restore failed"; return 1; }
  CHANGED=1
  ok "config restored from $(basename "$file")"
  commit_changes || return 1
}

cmd_export() {
  local file=""
  while (($#)); do
    case "$1" in
      --file) file="${2:-}"; shift 2 ;;
      *) file="$1"; shift ;;
    esac
  done
  need_jq
  [[ -f $CONFIG_PATH ]] || { err "no config at $CONFIG_PATH"; return 1; }
  if [[ -n $file ]]; then
    jq . "$CONFIG_PATH" > "$file" && ok "exported to $file"
  else
    jq . "$CONFIG_PATH"
  fi
}

cmd_import() {
  local file="${1:-}"
  [[ -n $file ]] || { err "import: give a JSON file"; return 1; }
  need_jq; need_root
  [[ -f $file ]] || { err "file not found: $file"; return 1; }
  jq -e . "$file" >/dev/null 2>&1 || { err "not valid JSON: $file"; return 1; }
  validate_config "$file" || return 1
  ensure_config || return 1
  confirm "Replace the current config with $file?" || return 0
  backup_config
  local tmp
  # xray detects the config format from the extension, so the temp name ends in .json
  tmp=$(mktemp "$(dirname "$CONFIG_PATH")/.config.tmp.XXXXXX.json") || return 1
  jq . "$file" > "$tmp" || { rm -f "$tmp"; return 1; }
  fix_config_perms "$tmp"
  mv "$tmp" "$CONFIG_PATH" || { rm -f "$tmp"; err "import failed"; return 1; }
  CHANGED=1
  ok "config imported from $file"
  commit_changes || return 1
}

cmd_status() {
  need_jq
  echo "config:  $CONFIG_PATH"
  echo "service: $SERVICE_NAME"
  if [[ -x $XRAY_BIN ]]; then
    echo "xray:    $("$XRAY_BIN" version 2>/dev/null | head -n1)"
  else
    echo "xray:    not installed"
  fi
  echo "backups: $(ls -1 "$BACKUP_DIR"/config-*.json 2>/dev/null | wc -l) in $BACKUP_DIR"
  echo
  systemctl status --no-pager --lines=5 "$SERVICE_NAME" 2>/dev/null || warn "service '$SERVICE_NAME' not found"
}

cmd_restart() {
  need_root
  service_exists || { err "service '$SERVICE_NAME' not found"; return 1; }
  validate_config "$CONFIG_PATH" || return 1
  if systemctl restart "$SERVICE_NAME" && sleep 1 && systemctl is-active --quiet "$SERVICE_NAME"; then
    ok "service restarted"
  else
    err "restart failed"
    return 1
  fi
}

cmd_test() {
  need_jq
  [[ -f $CONFIG_PATH ]] || { err "no config at $CONFIG_PATH"; return 1; }
  jq -e . "$CONFIG_PATH" >/dev/null || { err "config is not valid JSON"; return 1; }
  validate_config "$CONFIG_PATH" && ok "config is valid"
}

# ---------------------------------------------------------------------------
# Menu
# ---------------------------------------------------------------------------

show_menu() {
  printf '\n%s' "$C_BOLD$C_CYAN"
  cat <<'BANNER'
 ____            _     _____ _
|  _ \ ___  _ __| |_  |  ___| | _____      _____ _ __
| |_) / _ \| '__| __| | |_  | |/ _ \ \ /\ / / _ \ '__|
|  __/ (_) | |  | |_  |  _| | | (_) \ V  V /  __/ |
|_|   \___/|_|   \__| |_|   |_|\___/ \_/\_/ \___|_|
BANNER
  printf '%s v%s  -  Xray tunnel (dokodemo-door) manager%s\n\n' "$C_BOLD" "$VERSION" "$C_RESET"
  echo   "  1) Install / update Xray core"
  echo   "  2) Uninstall Xray core"
  echo   "  3) Add a forward"
  echo   "  4) Edit a forward"
  echo   "  5) Remove a forward"
  echo   "  6) List forwards"
  echo   "  7) Remove all forwards"
  echo   "  8) Forward a port range"
  echo   "  9) Copy a forward"
  echo   " 10) Backups: list / restore"
  echo   " 11) Export config"
  echo   " 12) Service status / restart"
  echo   "  0) Exit"
  hr
}

menu_backups() {
  cmd_backups
  local file
  read -rp "Restore which file (empty = cancel): " file || return 1
  [[ -n ${file:-} ]] && cmd_restore "$file"
  return 0
}

menu_edit() {
  local name dest dport net
  read -rp "Name of the forward to edit: " name || return 1
  [[ -n ${name:-} ]] || return 1
  read -rp "New destination host (empty = keep): " dest || true
  read -rp "New destination port (empty = keep): " dport || true
  read -rp "New network tcp/udp/tcp,udp (empty = keep): " net || true
  cmd_edit --name "$name" ${dest:+--dest "$dest"} ${dport:+--dport "$dport"} ${net:+--network "$net"}
}

menu_copy() {
  local from name ports
  read -rp "Copy which forward: " from || return 1
  read -rp "New name: " name || return 1
  read -rp "New listen port(s): " ports || return 1
  cmd_copy --from "$from" --name "$name" --port "$ports"
}

menu() {
  local choice
  while true; do
    show_menu
    if ! read -rp "Choose an option: " choice; then break; fi
    echo
    case "${choice:-}" in
      1)  cmd_install_core ;;
      2)  cmd_uninstall_core ;;
      3)  cmd_add ;;
      4)  menu_edit ;;
      5)  cmd_remove ;;
      6)  cmd_list ;;
      7)  cmd_remove_all ;;
      8)  cmd_range ;;
      9)  menu_copy ;;
      10) menu_backups ;;
      11) cmd_export ;;
      12)
          cmd_status
          confirm "Restart $SERVICE_NAME now?" && cmd_restart ;;
      0|q|Q|exit) break ;;
      *) warn "invalid choice" ;;
    esac
    echo
    local pause
    read -rp "Press Enter to continue (q to quit)... " pause || break
    [[ ${pause:-} == q ]] && break
  done
}

# ---------------------------------------------------------------------------
# Usage / main
# ---------------------------------------------------------------------------

usage() {
  cat <<EOF
Port Forwarder v$VERSION - manage Xray tunnel (dokodemo-door) inbounds

Usage: $(basename "$0") [global options] [command] [command options]

Runs the interactive menu when no command is given.

Global options:
  --config PATH      config file (default: \$XRAY_CONFIG or $CONFIG_PATH)
  --dry-run          show the resulting config, change nothing
  --yes              don't ask for confirmations
  -V, --version      print version
  -h, --help         this help

Commands:
  install-core                     install / update the Xray core
  uninstall-core                   uninstall the Xray core (config is kept)
  add --name N --dest HOST --dport P --port SPEC
        [--network tcp|udp|tcp,udp] [--listen ADDR]
  edit --name N [--dest HOST] [--dport P] [--port SPEC]
        [--network NET] [--listen ADDR]
  copy --from NAME --name NEW --port SPEC
  remove --name N
  range --ports SPEC --dest HOST [--dport P] [--network NET]
        [--listen ADDR] [--tag-prefix P]
  list [--json]
  remove-all
  backup | backups | restore [FILE]
  export [FILE] | import FILE
  status | restart | test
  menu

Examples:
  $(basename "$0") add --name ssh --dest 10.0.0.5 --dport 22 --port 2222 --network tcp
  $(basename "$0") range --ports 1000-1010 --dest 10.0.0.5 --network tcp
  $(basename "$0") range --ports 8000-8010 --dest 10.0.0.5 --dport 80
  $(basename "$0") list
  $(basename "$0") --config /tmp/test.json --dry-run add --name t --dest 1.2.3.4 --dport 80 --port 8080
EOF
}

main() {
  while [[ ${1:-} == -* ]]; do
    case "$1" in
      --config) CONFIG_PATH="${2:?--config needs a path}"; shift 2 ;;
      --dry-run) DRY_RUN=1; shift ;;
      --yes|-y) ASSUME_YES=1; shift ;;
      -V|--version) echo "port-forwarder $VERSION"; return 0 ;;
      -h|--help) usage; return 0 ;;
      *) err "unknown global option: $1"; usage; return 2 ;;
    esac
  done

  local cmd="${1:-}"
  shift || true
  # flags may also follow the command name
  local -a rest=()
  while (($#)); do
    case "$1" in
      --yes|-y) ASSUME_YES=1 ;;
      --dry-run) DRY_RUN=1 ;;
      *) rest+=("$1") ;;
    esac
    shift
  done
  set -- ${rest[@]+"${rest[@]}"}
  case "$cmd" in
    ""|menu) menu ;;
    install-core|install) cmd_install_core ;;
    uninstall-core|uninstall) cmd_uninstall_core ;;
    add) cmd_add "$@" ;;
    edit) cmd_edit "$@" ;;
    copy) cmd_copy "$@" ;;
    remove|rm) cmd_remove "$@" ;;
    range|forward) cmd_range "$@" ;;
    list|ls) cmd_list "$@" ;;
    remove-all) cmd_remove_all "$@" ;;
    backup) cmd_backup ;;
    backups) cmd_backups ;;
    restore) cmd_restore "$@" ;;
    export) cmd_export "$@" ;;
    import) cmd_import "$@" ;;
    status) cmd_status ;;
    restart) cmd_restart ;;
    test|check) cmd_test ;;
    help) usage ;;
    *) err "unknown command: $cmd"; usage; return 2 ;;
  esac
}

main "$@"
