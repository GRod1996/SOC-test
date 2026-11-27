#!/usr/bin/env bash
# soc-fix.sh - fixes the FAIL/WARN items reported by soc-tests.sh on MiniSOC.
# Put it next to soc-tests.sh and run:  sudo bash soc-fix.sh
# Anything that deletes or installs asks you first. Edited files get a .bak copy.
set -u

REAL_USER="${SUDO_USER:-socpi}"
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
TEST_SCRIPT="${TEST_SCRIPT:-$HERE/soc-tests.sh}"
STAMP="$(date +%Y%m%d-%H%M%S)"

done_(){ printf '  \e[32m[DONE]\e[0m %s\n' "$*"; }
skip(){  printf '  \e[33m[SKIP]\e[0m %s\n' "$*"; }
fail(){  printf '  \e[31m[FAIL]\e[0m %s\n' "$*"; }
hdr(){   printf '\n\e[34m== %s ==\e[0m\n' "$*"; }
ask(){   local a; read -r -p "  $1 [y/N] " a; [[ $a =~ ^[Yy] ]]; }

[[ $EUID -eq 0 ]] || { echo "Run with sudo:  sudo bash $0"; exit 1; }
command -v docker >/dev/null || { echo "docker not found"; exit 1; }

if [[ -f $TEST_SCRIPT ]]; then
  cp "$TEST_SCRIPT" "$TEST_SCRIPT.bak.$STAMP"
  echo "Backed up soc-tests.sh -> $(basename "$TEST_SCRIPT").bak.$STAMP"
else
  echo "Note: soc-tests.sh not found at $TEST_SCRIPT - settings in it won't be updated."
  echo "      (Run: sudo TEST_SCRIPT=/path/to/soc-tests.sh bash $0)"
fi

# set_var NAME VALUE : set a NAME=... setting in soc-tests.sh
set_var(){
  local name=$1 val=$2
  [[ -f $TEST_SCRIPT ]] || return 1
  if grep -qE "^[[:space:]]*(export[[:space:]]+)?$name=" "$TEST_SCRIPT"; then
    sed -i -E "s|^([[:space:]]*(export[[:space:]]+)?)$name=.*|\1$name=\"$val\"|" "$TEST_SCRIPT"
  else
    sed -i "2i $name=\"$val\"" "$TEST_SCRIPT"
  fi
}

compose(){ if docker compose version >/dev/null 2>&1; then docker compose "$@"; else docker-compose "$@"; fi; }

# ---------------------------------------------------------------- CrowdSec
hdr "CrowdSec (container name)"
CS="$(docker ps -a --format '{{.Names}}' | grep -i crowdsec | head -1)"
if [[ -z $CS ]]; then
  fail "No CrowdSec container exists at all - it needs to be set up first."
elif [[ $CS == crowdsec ]]; then
  done_ "Container is already named 'crowdsec'"
else
  FILE="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$CS" | cut -d, -f1)"
  DIR="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$CS")"
  SVC="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$CS")"
  ok=0
  if [[ -n $FILE && -f $FILE && -n $SVC ]]; then
    if ! grep -qE '^[[:space:]]*container_name:[[:space:]]*"?crowdsec"?[[:space:]]*$' "$FILE"; then
      BAK="$FILE.bak.$STAMP"; cp "$FILE" "$BAK"
      # insert "container_name: crowdsec" as the first key under the service
      awk -v svc="$SVC" '
        !done && $0 ~ "^[[:space:]]+" svc ":[[:space:]]*$" { print; want=1; next }
        want && $0 !~ /^[[:space:]]*$/ { match($0,/^[[:space:]]+/); print substr($0,1,RLENGTH) "container_name: crowdsec"; want=0; done=1 }
        { print }' "$BAK" > "$FILE"
      echo "  Added 'container_name: crowdsec' to $FILE (backup: $BAK)"
    fi
    if (cd "$DIR" && compose -f "$FILE" up -d "$SVC") && docker ps --format '{{.Names}}' | grep -qx crowdsec; then
      ok=1; done_ "CrowdSec recreated as 'crowdsec' (data volumes kept)"
    else
      [[ -n ${BAK:-} ]] && cp "$BAK" "$FILE" && echo "  Compose change failed - restored $FILE"
    fi
  fi
  if [[ $ok -eq 0 ]]; then
    docker rename "$CS" crowdsec && done_ "Renamed $CS -> crowdsec (rename only; compose file unchanged)"
  fi
  docker exec crowdsec cscli version >/dev/null 2>&1 && done_ "cscli works inside the container" \
    || fail "cscli did not respond yet - give it 30s and try: docker exec crowdsec cscli metrics"
fi

# ---------------------------------------------------------------- Containers
hdr "Stopped containers"
mapfile -t EXITED < <(docker ps -a --filter status=exited --filter status=created --format '{{.Names}}')
[[ ${#EXITED[@]} -eq 0 ]] && done_ "No stopped containers"
for c in "${EXITED[@]}"; do
  img="$(docker inspect -f '{{.Config.Image}}' "$c")"
  if [[ $c == web ]]; then
    read -r -p "  'web' (image $img) is stopped. [s]tart + keep running / [r]emove / [k]eep: " a
    case $a in
      s|S) docker start web >/dev/null && docker update --restart unless-stopped web >/dev/null && done_ "web started, restarts automatically" || fail "web failed to start - see: docker logs web";;
      r|R) docker rm web >/dev/null && done_ "Removed web";;
      *)   skip "Left web as is";;
    esac
  elif ask "Remove stopped container '$c' (image $img)? (image is kept)"; then
    docker rm "$c" >/dev/null && done_ "Removed $c"
  else
    skip "Kept $c"
  fi
done

# ---------------------------------------------------------------- GUI
hdr "Terminal GUI"
GUI_NAME="${GUI_NAME:-pi_tui.py}"
GUI="$(find / -xdev -name "$GUI_NAME" -not -path '*/.git/*' 2>/dev/null | head -1)"
if [[ -z $GUI ]]; then
  fail "$GUI_NAME is not on this Pi. git pull / clone your repo, then run this script again."
else
  echo "  Found: $GUI"
  chmod +x "$GUI"
  if [[ -f $TEST_SCRIPT ]]; then
    if grep -qF "$GUI" "$TEST_SCRIPT"; then
      :   # already points at the right file (re-run) - leave it alone
    elif grep -q '/home/pi/soc-gui.py' "$TEST_SCRIPT"; then
      sed -i "s|/home/pi/soc-gui.py|$GUI|g" "$TEST_SCRIPT"
    else
      set_var GUI_CMD "python3 $GUI"
    fi
    set_var GUI_USER "$REAL_USER"
    done_ "soc-tests.sh now uses $GUI as user $REAL_USER"
  fi
fi

# ---------------------------------------------------------------- OpenVPN
hdr "OpenVPN"
find_conf(){ ls /etc/openvpn/server/*.conf /etc/openvpn/*.conf 2>/dev/null | head -1; }
CONF="$(find_conf)"
if [[ -z $CONF ]]; then
  echo "  OpenVPN is not installed (no server .conf in /etc/openvpn)."
  if ask "Install it now with PiVPN? (interactive - pick OpenVPN, UDP, port 1194)"; then
    curl -fsSL https://install.pivpn.io -o /tmp/pivpn-install.sh && bash /tmp/pivpn-install.sh
    CONF="$(find_conf)"
  fi
fi
if [[ -z $CONF ]]; then
  skip "OpenVPN still not installed - those 3 FAILs will remain"
else
  NAME="$(basename "$CONF" .conf)"; CDIR="$(dirname "$CONF")"
  if [[ $CDIR == /etc/openvpn/server ]]; then UNIT="openvpn-server@$NAME"; else UNIT="openvpn@$NAME"; fi
  systemctl enable --now "$UNIT" && sleep 3
  if systemctl is-active --quiet "$UNIT"; then done_ "$UNIT running, starts at boot"
  else fail "$UNIT failed - see: journalctl -u $UNIT -n 30"; fi
  ip link show tun0 >/dev/null 2>&1 && done_ "tun0 is up" || fail "tun0 not up yet"
  PORT="$(awk '$1=="port"{print $2}' "$CONF")"; PORT="${PORT:-1194}"
  PROTO="$(awk '$1=="proto"{print $2}' "$CONF")"; PROTO="${PROTO:-udp}"; PROTO="${PROTO%%[46]*}"
  ufw allow "$PORT/$PROTO" >/dev/null && done_ "UFW allows $PORT/$PROTO"
  [[ $PORT != 1194 ]] && echo "  Note: server uses port $PORT; soc-tests.sh checks 1194."
  set_var OPENVPN_CONF_DIR "$CDIR" && done_ "soc-tests.sh OPENVPN_CONF_DIR=$CDIR"
  command -v pivpn >/dev/null && echo "  Make a client profile with:  pivpn add"
fi

# ---------------------------------------------------------------- Re-test
hdr "Finished"
if [[ -f $TEST_SCRIPT ]] && ask "Run soc-tests.sh again now?"; then
  bash "$TEST_SCRIPT"
fi
