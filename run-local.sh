#!/usr/bin/env bash
# Run a ComfyUI project's image on this machine's NVIDIA GPU (needs the NVIDIA Container
# Toolkit). One script for every project: copy it unchanged into the project folder; the
# differences live in project.conf. Master copy: comfyui-runpod's run-local.sh
# (github.com/dannen/comfyui-runpod); change it there and copy it to the projects.
#
#   ./run-local.sh [start]       start (or restart)
#   ./run-local.sh stop          stop and remove the container(s)
#   ./run-local.sh logs          follow ComfyUI's log
#   ./run-local.sh check         show the ports, user and (locked mode) the lock-down
# Options (any command): --config FILE   --port N   --app-port N (--gui-port N)   --cpu
#
# Two modes (LOCAL_MODE):
#   pod     (default) the comfyui-runpod image as on a pod: starts as root and hands the files
#           it writes to you (PUID/PGID), downloads missing models, optional app port.
#           LOCAL_BIND (default 127.0.0.1) can open it to the LAN; LOCAL_AUTH_FILE (a file
#           holding user:password, mode 600) then puts a password in front of it.
#   locked  an image built to run as you (USER uid:gid) with /opt/relay-nginx.conf:
#           ComfyUI sits on an INTERNAL Docker network (no internet, no LAN); a second
#           container (same image, only nginx) publishes it on 127.0.0.1 and adds a
#           Content-Security-Policy (LOCAL_BIND and LOCAL_AUTH_FILE work here too: the relay
#           then also answers to this machine's LAN addresses and asks for the password).
#           Read-only root filesystem, every capability dropped,
#           no-new-privileges, a process limit, models mounted read-only.
#
# Settings, highest first: the command line, the environment, your local config file,
# project.local.conf, project.conf, the default. The local config file is --config FILE, else
# LOCAL_CONFIG, else ~/.config/run-local/<PROJECT>.conf (read when it exists): one place,
# outside the repos, for your ports and folders, e.g.
#   COMFY_PORT=8190    APP_PORT=8771    BIND=0.0.0.0    AUTH_FILE=~/.api/me.auth
#   INPUT=~/Pictures/x/input    OUTPUT=~/Pictures/x    MODELS=...    STATE=...
# All files are KEY=value lines, parsed, never run; # comments; ~ and $HOME are expanded;
# relative paths are relative to the file that sets them. In a --config file the LOCAL_
# prefix may be left out (INPUT=..., GUI_PORT = APP_PORT).
#   PROJECT, IMAGE        image = LOCAL_IMAGE, default IMAGE:latest + LOCAL_IMAGE_SUFFIX
#   LOCAL_NAME            container name (default PROJECT-local; the relay is NAME-relay)
#   LOCAL_COMFY_PORT      host port for ComfyUI (default 8188)
#   LOCAL_APP_PORT        host port for the image's app on APP_PORT (default 8770); empty: none
#   LOCAL_TZ              time zone inside (default this machine's)
#   COMFY_ARGS            extra ComfyUI arguments (--cpu adds --cpu)
#   AUTH_ENV              env name(s) the image reads user:password from (default POD_AUTH);
#                         the first one gets "off" when there is no password
#   Folders: LOCAL_STATE -> /workspace, LOCAL_MODELS -> /workspace/models (locked: /models,
#   read-only), LOCAL_INPUT -> /workspace/input, LOCAL_OUTPUT -> /workspace/output.
#   MOUNT_<KEY>=/container/path changes where folder LOCAL_<KEY> goes; LOCAL_MOUNTS="KEY ..."
#   adds folders (each needs LOCAL_<KEY> and MOUNT_<KEY>).
set -euo pipefail
cd "$(dirname "$0")"
here=$PWD

die() { echo "ERROR: $*" >&2; exit 1; }
# This machine's IPv4 addresses on real interfaces (not Docker's bridges).
lan_ips() { ip -4 -o addr show scope global | awk '$2 !~ /^(docker|br-|veth|virbr)/ { sub(/\/.*/, "", $4); print $4 }'; }
usage() { echo "usage: $0 [start|stop|logs|check] [--config FILE] [--port N] [--app-port N] [--cpu]" >&2; exit 2; }

# ------------------------------------------------------------------------------ settings
declare -A CONF=()
from_env=()   # keys the environment set (they beat every file)
for k in $(compgen -v); do [[ "$k" == LOCAL_* || "$k" == MOUNT_* ]] && from_env+=("$k"); done
for k in PROJECT IMAGE COMFY_ARGS AUTH_ENV APP_PORT; do [[ -n "${!k:-}" ]] && from_env+=("$k"); done

# read_conf FILE SHORT: KEY=value lines into CONF (later files win). SHORT=1: keys may drop LOCAL_.
read_conf() {
  local file=$1 short=$2 dir line key val n=0
  dir=$(cd "$(dirname "$file")" && pwd)
  while IFS= read -r line || [[ -n "$line" ]]; do
    n=$((n + 1))
    line="${line%%#*}"; line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    [[ "$line" == *=* ]] || die "$file:$n: not KEY=value: $line"
    key="${line%%=*}" val="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"; val="${val#"${val%%[![:space:]]*}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$file:$n: bad key $key"
    if [[ ${#val} -ge 2 && ( "$val" == \"*\" || "$val" == \'*\' ) ]]; then val="${val:1:-1}"; fi
    val="${val/#\~/$HOME}"; val="${val//\$\{HOME\}/$HOME}"; val="${val//\$HOME/$HOME}"
    if [[ "$short" == 1 ]]; then
      [[ "$key" == GUI_PORT ]] && key=APP_PORT
      [[ "$key" == LOCAL_* || "$key" == MOUNT_* || "$key" =~ ^(PROJECT|IMAGE|COMFY_ARGS|AUTH_ENV)$ ]] || key="LOCAL_$key"
    fi
    # Folder settings that are relative: relative to this file.
    if [[ "$key" =~ ^LOCAL_(STATE|MODELS|INPUT|OUTPUT)$ || ( "$key" == LOCAL_* && -n "${CONF[MOUNT_${key#LOCAL_}]:-}" ) ]] \
       && [[ -n "$val" && "$val" != /* ]]; then
      val="$dir/${val#./}"
    fi
    CONF[$key]=$val
  done < "$file"
}

cmd=start config="" cli_port="" cli_app="" cpu=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    start|stop|logs|check) cmd=$1 ;;
    --config) config=${2:?--config needs a file}; [[ -f "$config" ]] || die "no config file $config"; shift ;;
    --port) cli_port=${2:?--port needs a number}; shift ;;
    --app-port|--gui-port) cli_app=${2:?$1 needs a number}; shift ;;
    --cpu) cpu=true ;;
    -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
    *) usage ;;
  esac
  shift
done

[[ -f project.conf ]] || die "no project.conf in $here"
read_conf project.conf 0
[[ -f project.local.conf ]] && read_conf project.local.conf 0
if [[ -z "$config" ]]; then
  config=${LOCAL_CONFIG:-${CONF[LOCAL_CONFIG]:-$HOME/.config/run-local/${PROJECT:-${CONF[PROJECT]:-$(basename "$here")}}.conf}}
  config=${config/#\~/$HOME}
  [[ -f "$config" ]] || config=""
fi
[[ -n "$config" ]] && read_conf "$config" 1
for k in "${from_env[@]}"; do CONF[$k]=${!k}; done
[[ -n "$cli_port" ]] && CONF[LOCAL_COMFY_PORT]=$cli_port
[[ -n "$cli_app" ]] && CONF[LOCAL_APP_PORT]=$cli_app

conf() { if [[ -v "CONF[$1]" && -n "${CONF[$1]}" ]]; then echo "${CONF[$1]}"; else echo "${2:-}"; fi; }
# A folder setting as an absolute path (relative ones left in the environment: to the project).
path() { local p; p=$(conf "$1" "${2:-}"); p=${p/#\~/$HOME}; [[ -z "$p" || "$p" == /* ]] && echo "$p" || echo "$here/${p#./}"; }

mode=$(conf LOCAL_MODE pod)
[[ "$mode" == pod || "$mode" == locked ]] || die "LOCAL_MODE must be pod or locked, not $mode"
name=$(conf LOCAL_NAME "$(conf PROJECT "$(basename "$here")")-local")
relay="$name-relay" net="$name-net"
comfy_port=$(conf LOCAL_COMFY_PORT 8188)
# An app port only when the project has one (LOCAL_APP_PORT set; "" in project.conf = none).
app_port=$(conf LOCAL_APP_PORT)
bind=$(conf LOCAL_BIND 127.0.0.1)
publisher=$name; [[ "$mode" == locked ]] && publisher=$relay

# ------------------------------------------------------------------------------ stop / logs / check
case "$cmd" in
  stop) docker rm -f "$relay" "$name" >/dev/null 2>&1 || true; echo "stopped $name"; exit ;;
  logs) exec docker logs -f "$name" ;;
  check)
    docker inspect "$name" >/dev/null 2>&1 || die "$name is not running"
    echo "== published ports"
    docker port "$publisher" || true
    [[ "$mode" == locked ]] && { docker port "$name" || true; }
    if [[ "$mode" == locked ]]; then
      echo "== user, root filesystem, capabilities"
      docker exec "$name" sh -c 'id; touch /opt/x 2>&1 | head -1; grep -E "^Cap(Eff|Bnd)" /proc/self/status'
    fi
    echo "== internet from the ComfyUI container (locked: should be blocked)"
    docker exec "$name" /opt/ComfyUI/venv/bin/python -c '
import socket
for host, port in (("1.1.1.1", 443), ("huggingface.co", 443), ("192.168.1.1", 80)):
    try:
        socket.create_connection((host, port), timeout=5).close(); print("  OPEN", host, port)
    except OSError as e:
        print("  blocked", host, port, "-", e)'
    if [[ "$mode" == locked ]]; then
      echo "== Content-Security-Policy sent to the browser"
      curl -sI "http://127.0.0.1:$comfy_port/" | grep -i '^content-security-policy' | cut -c1-120
    fi
    exit ;;
esac

# ------------------------------------------------------------------------------ start
image=$(conf LOCAL_IMAGE "$(conf IMAGE):latest$(conf LOCAL_IMAGE_SUFFIX)")
[[ "$image" != :* ]] || die "no IMAGE (or LOCAL_IMAGE) in project.conf"
docker image inspect "$image" >/dev/null 2>&1 || docker pull "$image" >/dev/null || die "no image $image (./build.sh)"
tz=$(conf LOCAL_TZ "$(cat /etc/timezone 2>/dev/null || echo UTC)")
comfy_args=$(conf COMFY_ARGS); $cpu && comfy_args="$comfy_args --cpu"
gpu=(--gpus all); $cpu && gpu=()

# Folders: host path <- LOCAL_<KEY>, container path <- MOUNT_<KEY>.
models_at=/workspace/models models_opt=""
[[ "$mode" == locked ]] && models_at=/models models_opt=":ro"
state=$(path LOCAL_STATE ./local/state)
keys=(MODELS INPUT OUTPUT $(conf LOCAL_MOUNTS))
declare -A host=() inside=()
for k in "${keys[@]}"; do
  case "$k" in
    MODELS) def_host=./models def_in=$models_at ;;
    INPUT|OUTPUT) def_host=./local/${k,,} def_in=/workspace/${k,,} ;;
    *) def_host="" def_in="" ;;
  esac
  host[$k]=$(path "LOCAL_$k" "$def_host"); inside[$k]=$(conf "MOUNT_$k" "$def_in")
  [[ -n "${host[$k]}" && "${inside[$k]}" == /* ]] || die "LOCAL_MOUNTS has $k: set LOCAL_$k and MOUNT_$k=/container/path"
done

# Create the folders as you, or Docker creates them owned by root (also the mount points
# inside the state folder).
mkdir -p "$state"
mounts=(-v "$state:/workspace")
for k in "${keys[@]}"; do
  mkdir -p "${host[$k]}"
  [[ "${inside[$k]}" == /workspace/* ]] && mkdir -p "$state/${inside[$k]#/workspace/}"
  opt=""; [[ "$k" == MODELS ]] && opt=$models_opt
  mounts+=(-v "${host[$k]}:${inside[$k]}$opt")
done

# Ports: free, or already ours (the container is restarted).
ours=$(docker port "$publisher" 2>/dev/null | sed 's/.*://' || true)
for port in $comfy_port $app_port; do
  if ss -ltn "sport = :$port" | grep -q LISTEN && ! grep -qx "$port" <<< "$ours"; then
    die "port $port is in use; use --port / --app-port or LOCAL_COMFY_PORT / LOCAL_APP_PORT"
  fi
done

auth=off auth_file=$(conf LOCAL_AUTH_FILE)
if [[ -n "$auth_file" ]]; then
  auth_file=${auth_file/#\~/$HOME}
  auth=$(tr -d '\r\n' < "$auth_file") || die "can't read LOCAL_AUTH_FILE $auth_file"
  [[ "$auth" == ?*:?* ]] || die "$auth_file must hold user:password"
fi

if [[ "$mode" == locked ]]; then
  [[ -z "$app_port" ]] || die "locked mode has no app port; unset LOCAL_APP_PORT"
  # The image's user must be you, or it can't write your folders.
  img_uid=$(docker image inspect -f '{{.Config.User}}' "$image")
  [[ "$img_uid" == "$(id -u):$(id -g)" ]] || die "$image runs as '$img_uid', you are $(id -u):$(id -g); rebuild (./build.sh)"
  docker run --rm --entrypoint test "$image" -f /opt/relay-nginx.conf || die "$image has no /opt/relay-nginx.conf (not a locked image?)"

  # The relay's config, from the image's: it answers only to the names it allows (DNS
  # rebinding). On the LAN that's this machine's addresses too; LOCAL_AUTH_FILE adds a password.
  # Kept outside the state folder, which the ComfyUI container can write.
  relay_dir=${XDG_CACHE_HOME:-$HOME/.cache}/run-local/$relay
  mkdir -p "$relay_dir"; chmod 700 "$relay_dir"
  hosts='127\.0\.0\.1|localhost'
  if [[ "$bind" != 127.0.0.1 ]]; then
    [[ "$bind" == 0.0.0.0 ]] && ips=$(lan_ips) || ips=$bind
    for ip in $ips; do hosts+="|${ip//./\\.}"; done
    hosts+="|$(hostname)|$(hostname)\\.local"
  fi
  relay_mounts=(-v "$relay_dir:/etc/run-local:ro")
  docker run --rm --entrypoint cat "$image" /opt/relay-nginx.conf > "$relay_dir/relay.conf.in"
  grep -q 'if ($host !~' "$relay_dir/relay.conf.in" || die "$image's relay-nginx.conf has no Host check to extend"
  HOSTS=$hosts awk '/if \(\$host !~/ { match($0, /^ */); $0 = substr($0, 1, RLENGTH) "if ($host !~ ^(" ENVIRON["HOSTS"] ")$) { return 403; }" } { print }' \
    "$relay_dir/relay.conf.in" > "$relay_dir/relay.conf"
  rm -f "$relay_dir/relay.conf.in"
  if [[ "$auth" != off ]]; then
    ( umask 077; printf '%s:%s\n' "${auth%%:*}" "$(printf '%s' "${auth#*:}" | openssl passwd -apr1 -stdin)" > "$relay_dir/htpasswd" )
    chmod 644 "$relay_dir/htpasswd"   # the relay runs as you, but the folder is yours only
    sed -i 's#^\( *\)location / {#&\n\1    auth_basic "ComfyUI";\n\1    auth_basic_user_file /etc/run-local/htpasswd;\n\1    proxy_set_header Authorization "";#' "$relay_dir/relay.conf"
    grep -q auth_basic_user_file "$relay_dir/relay.conf" || die "couldn't add the password to the relay config"
  else
    rm -f "$relay_dir/htpasswd"
    [[ "$bind" != 127.0.0.1 ]] && echo "WARNING: open on $bind with no password (set LOCAL_AUTH_FILE)" >&2
  fi

  docker network inspect "$net" >/dev/null 2>&1 || docker network create --internal "$net" >/dev/null
  [[ "$(docker network inspect -f '{{.Internal}}' "$net")" == true ]] || die "network $net exists but is not internal; remove it (docker network rm $net)"
  docker rm -f "$relay" "$name" >/dev/null 2>&1 || true

  lockdown=(--read-only --cap-drop ALL --security-opt no-new-privileges --pids-limit 4096)
  docker run -d --name "$name" --network "$net" --network-alias comfy "${gpu[@]}" \
    "${lockdown[@]}" --tmpfs /tmp:rw,nosuid,nodev,size=16g --shm-size 2g \
    "${mounts[@]}" -e TZ="$tz" -e COMFY_ARGS="$comfy_args" "$image" >/dev/null
  # The relay: on the default bridge (to publish 127.0.0.1 only), then joined to the internal net.
  docker create --name "$relay" "${lockdown[@]}" -p "$bind:$comfy_port:8188" \
    --tmpfs /tmp:rw,nosuid,nodev,size=64m "${relay_mounts[@]}" \
    --entrypoint nginx "$image" -c /etc/run-local/relay.conf -g 'daemon off;' >/dev/null
  docker network connect "$net" "$relay"
  docker start "$relay" >/dev/null
else
  [[ "$bind" != 127.0.0.1 && "$auth" == off ]] && echo "WARNING: open on $bind with no password (set LOCAL_AUTH_FILE)" >&2
  env=(-e PUID="$(id -u)" -e PGID="$(id -g)" -e COMFY_ARGS="$comfy_args" -e TZ="$tz")
  read -ra auth_env <<< "$(conf AUTH_ENV POD_AUTH)"
  if [[ "$auth" == off ]]; then env+=(-e "${auth_env[0]}=off")
  else for e in "${auth_env[@]}"; do env+=(-e "$e=$auth"); done; fi
  ports=(-p "$bind:$comfy_port:8188")
  [[ -n "$app_port" ]] && ports+=(-p "$bind:$app_port:$(conf APP_PORT 8770)")
  docker rm -f "$relay" "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" "${gpu[@]}" "${mounts[@]}" "${env[@]}" "${ports[@]}" "$image" >/dev/null
fi

echo "starting $name ($image, $mode mode)..."
up() {
  # The password goes to curl on stdin, not on its command line.
  if [[ "$auth" == off ]]; then curl -sf -o /dev/null "http://127.0.0.1:$comfy_port/system_stats"
  else printf 'user = "%s"\n' "$auth" | curl -sf -K - -o /dev/null "http://127.0.0.1:$comfy_port/system_stats"; fi
}
for _ in $(seq 1 600); do
  up && break
  if [[ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != true ]]; then
    docker logs "$name" 2>&1 | tail -40; die "$name stopped"
  fi
  sleep 3
done
up || die "no answer on port $comfy_port"
if docker logs "$name" 2>&1 | grep -q "IMPORT FAILED"; then
  echo "WARNING: a node pack failed to import:" >&2; docker logs "$name" 2>&1 | grep "IMPORT FAILED" >&2
fi

note=""; [[ "$mode" == locked ]] && note="   (no internet inside; ./run-local.sh check)"
echo "ComfyUI: http://127.0.0.1:$comfy_port$note"
if [[ "$bind" != 127.0.0.1 ]]; then
  lan=$([[ "$bind" == 0.0.0.0 ]] && lan_ips || echo "$bind")
  for ip in $lan; do echo "         http://$ip:$comfy_port"; done
fi
if [[ -n "$app_port" ]]; then
  echo "App:     http://127.0.0.1:$app_port"
  [[ "$bind" != 127.0.0.1 ]] && for ip in $lan; do echo "         http://$ip:$app_port"; done
fi
[[ "$auth" != off ]] && echo "Password: user $(cut -d: -f1 <<< "$auth") (from $auth_file)"
for k in "${keys[@]}"; do
  ro=""; [[ "$k" == MODELS && -n "$models_opt" ]] && ro=" (read-only)"
  lower=${k,,}; printf '%-8s %s%s\n' "${k:0:1}${lower:1}:" "${host[$k]}" "$ro"
done
echo "State:   $state"
[[ -n "$config" ]] && echo "Config:  $config"
exit 0
