#!/usr/bin/env bash
# =============================================================================
# soc-tests.sh — health & function tests for the SOC server
# Covers: Docker, OpenVPN, CrowdSec (+ bouncer), Web GUI, and base system
#
# Usage:   sudo ./soc-tests.sh            # all tests, incl. safe ban test
#          sudo ./soc-tests.sh --passive  # read-only, skip the ban test
#          sudo ./soc-tests.sh --only crowdsec   (docker|openvpn|crowdsec|gui|system)
#
# Exit code: 0 = no failures, 1 = at least one FAIL
# =============================================================================

# ----------------------------- CONFIG ---------------------------------------
# Edit these to match your setup.
GUI_CMD="/home/pi/soc-gui.py"          # command/script that launches your terminal GUI
GUI_USER=""                            # user who normally runs the GUI, e.g. "pi" (tests run as them,
                                       #   so missing permissions show up — root would hide them)
GUI_DEPS="python3"                     # space-separated commands the GUI needs, e.g. "python3 whiptail cscli docker"
GUI_RUN_SECONDS=5                      # how long the GUI must stay up without crashing
GUI_EXPECT_TEXT=""                     # optional text the GUI should print, e.g. "CrowdSec" or a menu title

OPENVPN_PORT=1194
OPENVPN_PROTO="udp"                    # udp or tcp
OPENVPN_IFACE="tun0"
OPENVPN_CONF_DIR="/etc/openvpn/server" # where server.conf lives (native install)
OPENVPN_CONTAINER="openvpn"            # container name if OpenVPN runs in Docker

CROWDSEC_CONTAINER="crowdsec"          # container name if CrowdSec runs in Docker
TEST_BAN_IP="203.0.113.77"             # TEST-NET-3 address: reserved, never a real host
TEST_BAN_DURATION="2m"

CERT_WARN_DAYS=30                      # warn if a certificate expires within N days
DISK_WARN_PCT=85
# ---------------------------------------------------------------------------

PASS=0; FAIL=0; WARN=0
ACTIVE=1
ONLY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --passive) ACTIVE=0 ;;
    --only) ONLY="$2"; shift ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then
  G=$'\e[32m'; R=$'\e[31m'; Y=$'\e[33m'; B=$'\e[1;34m'; N=$'\e[0m'
else
  G=""; R=""; Y=""; B=""; N=""
fi

pass()    { echo "  ${G}[PASS]${N} $*"; PASS=$((PASS+1)); }
fail()    { echo "  ${R}[FAIL]${N} $*"; FAIL=$((FAIL+1)); }
warn()    { echo "  ${Y}[WARN]${N} $*"; WARN=$((WARN+1)); }
info()    { echo "         $*"; }
section() { echo; echo "${B}== $* ==${N}"; }
have()    { command -v "$1" >/dev/null 2>&1; }
want()    { [[ -z "$ONLY" || "$ONLY" == "$1" ]]; }

container_running() {
  have docker && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$1"
}

# Days until a PEM cert expires (prints a number, or nothing on error)
cert_days_left() {
  local end
  end=$(openssl x509 -enddate -noout -in "$1" 2>/dev/null | cut -d= -f2) || return
  [[ -z "$end" ]] && return
  echo $(( ( $(date -d "$end" +%s) - $(date +%s) ) / 86400 ))
}

check_cert() { # $1 = file, $2 = label
  local d; d=$(cert_days_left "$1")
  if [[ -z "$d" ]]; then warn "$2: could not read certificate ($1)"
  elif (( d < 0 )); then fail "$2: certificate EXPIRED $(( -d )) days ago"
  elif (( d < CERT_WARN_DAYS )); then warn "$2: certificate expires in $d days"
  else pass "$2: certificate valid for $d more days"
  fi
}

if [[ $EUID -ne 0 ]]; then
  echo "${Y}Note:${N} not running as root — some checks will be skipped or fail. Use sudo."
fi

echo "SOC server tests — $(hostname) — $(date '+%Y-%m-%d %H:%M:%S')"
(( ACTIVE )) || echo "Passive mode: ban test skipped."

# =============================================================================
# SYSTEM
# =============================================================================
if want system; then
  section "System"

  # Time sync matters: log timestamps, cert validation, and CrowdSec decisions
  if have timedatectl && timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qi yes; then
    pass "Clock is NTP-synchronized"
  else
    warn "Clock not confirmed NTP-synchronized (affects log timelines and certs)"
  fi

  pct=$(df -P / | awk 'NR==2 {gsub("%","",$5); print $5}')
  if (( pct >= DISK_WARN_PCT )); then warn "Root disk ${pct}% full"; else pass "Root disk ${pct}% used"; fi

  # Firewall present and has rules
  if have ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
    pass "UFW firewall active"
  elif have nft && [[ $(nft list ruleset 2>/dev/null | wc -l) -gt 5 ]]; then
    pass "nftables ruleset loaded"
  elif have iptables && [[ $(iptables -S 2>/dev/null | wc -l) -gt 3 ]]; then
    pass "iptables rules loaded"
  else
    fail "No active firewall rules found"
  fi

  # Unexpected listening ports (informational)
  if have ss; then
    info "Listening ports:"
    ss -tulnH 2>/dev/null | awk '{print "           " $1 " " $5}' | sort -u
  fi
fi

# =============================================================================
# DOCKER
# =============================================================================
if want docker; then
  section "Docker"

  if ! have docker; then
    fail "docker command not found"
  else
    if systemctl is-active --quiet docker 2>/dev/null; then pass "Docker service running"; else fail "Docker service not running"; fi
    if systemctl is-enabled --quiet docker 2>/dev/null; then pass "Docker starts at boot"; else warn "Docker not enabled at boot"; fi
    if docker info >/dev/null 2>&1; then pass "Docker daemon responds"; else fail "Docker daemon not responding"; fi

    total=$(docker ps -a -q 2>/dev/null | wc -l)
    running=$(docker ps -q 2>/dev/null | wc -l)
    info "Containers: $running running / $total total"

    # Containers that are stopped, restarting, or unhealthy
    while IFS='|' read -r name state status; do
      [[ -z "$name" ]] && continue
      case "$state" in
        running)
          if [[ "$status" == *"(unhealthy)"* ]]; then fail "Container $name is UNHEALTHY"
          elif [[ "$status" == *"(healthy)"* ]]; then pass "Container $name running and healthy"
          else pass "Container $name running"
          fi ;;
        restarting) fail "Container $name is in a restart loop" ;;
        exited)     warn "Container $name has exited ($status)" ;;
        *)          warn "Container $name state: $state" ;;
      esac
    done < <(docker ps -a --format '{{.Names}}|{{.State}}|{{.Status}}' 2>/dev/null)

    # Restart policy: containers should come back after a reboot
    for c in $(docker ps -q 2>/dev/null); do
      n=$(docker inspect -f '{{.Name}}' "$c" | sed 's#^/##')
      p=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$c")
      if [[ "$p" == "no" || -z "$p" ]]; then warn "Container $n has no restart policy"; fi
      if [[ $(docker inspect -f '{{.HostConfig.Privileged}}' "$c") == "true" ]]; then
        warn "Container $n runs --privileged"
      fi
    done

    # Docker socket permissions (anyone in this group is effectively root)
    if [[ -S /var/run/docker.sock ]]; then
      members=$(getent group docker | cut -d: -f4)
      info "docker group members (root-equivalent): ${members:-none}"
    fi
  fi
fi

# =============================================================================
# OPENVPN
# =============================================================================
if want openvpn; then
  section "OpenVPN"

  OVPN_IN_DOCKER=0
  if container_running "$OPENVPN_CONTAINER"; then
    OVPN_IN_DOCKER=1
    pass "OpenVPN container '$OPENVPN_CONTAINER' running"
  else
    svc=$(systemctl list-units --type=service --state=running --no-legend 2>/dev/null \
          | awk '{print $1}' | grep -E '^openvpn' | head -n1)
    if [[ -n "$svc" ]]; then pass "OpenVPN service running ($svc)"
    else fail "No running OpenVPN service or container found"
    fi
  fi

  # Listening on the expected port
  if [[ "$OPENVPN_PROTO" == "udp" ]]; then flag="-uln"; else flag="-tln"; fi
  if ss $flag 2>/dev/null | grep -qE "[:.]${OPENVPN_PORT}\b"; then
    pass "Listening on ${OPENVPN_PROTO}/${OPENVPN_PORT}"
  else
    fail "Nothing listening on ${OPENVPN_PROTO}/${OPENVPN_PORT}"
  fi

  # Tunnel interface (on host; for Docker it lives inside the container)
  if (( OVPN_IN_DOCKER )); then
    if docker exec "$OPENVPN_CONTAINER" ip link show "$OPENVPN_IFACE" >/dev/null 2>&1; then
      pass "Tunnel interface $OPENVPN_IFACE exists in container"
    else fail "Tunnel interface $OPENVPN_IFACE missing in container"; fi
  else
    if ip link show "$OPENVPN_IFACE" >/dev/null 2>&1; then
      if ip link show "$OPENVPN_IFACE" | grep -q "UP"; then pass "Tunnel interface $OPENVPN_IFACE is up"
      else fail "Tunnel interface $OPENVPN_IFACE exists but is down"; fi
    else fail "Tunnel interface $OPENVPN_IFACE not found"; fi
  fi

  # Routing: VPN clients need forwarding + NAT to reach the LAN
  if [[ $(sysctl -n net.ipv4.ip_forward 2>/dev/null) == "1" ]]; then pass "IPv4 forwarding enabled"
  else fail "IPv4 forwarding disabled (clients won't reach the LAN)"; fi

  if iptables -t nat -S POSTROUTING 2>/dev/null | grep -q MASQUERADE \
     || nft list ruleset 2>/dev/null | grep -q masquerade; then
    pass "NAT/masquerade rule present"
  else
    warn "No masquerade rule found (needed unless you route the VPN subnet)"
  fi

  # Config & certificate checks (native install)
  conf=""
  for f in "$OPENVPN_CONF_DIR"/server.conf "$OPENVPN_CONF_DIR"/*.conf /etc/openvpn/server.conf; do
    [[ -f "$f" ]] && { conf="$f"; break; }
  done
  if (( OVPN_IN_DOCKER )) && [[ -z "$conf" ]]; then
    tmp=$(mktemp)
    docker exec "$OPENVPN_CONTAINER" sh -c 'cat /etc/openvpn/openvpn.conf 2>/dev/null || cat /etc/openvpn/server.conf 2>/dev/null' > "$tmp"
    [[ -s "$tmp" ]] && conf="$tmp"
  fi

  if [[ -n "$conf" ]]; then
    info "Config: $conf"
    if grep -qE '^\s*(tls-crypt|tls-auth|tls-crypt-v2)\b' "$conf"; then pass "TLS control-channel protection (tls-crypt/tls-auth) enabled"
    else warn "No tls-crypt/tls-auth — server responds to unauthenticated probes"; fi

    if grep -qiE '^\s*cipher\s+(BF-CBC|DES|RC2)' "$conf"; then fail "Weak cipher configured"
    else pass "No weak legacy cipher configured"; fi

    if grep -qE '^\s*(duplicate-cn)\b' "$conf"; then warn "duplicate-cn is on (one cert can be shared by many clients)"; fi
    if grep -qE '^\s*user\s+nobody|^\s*user\s+openvpn' "$conf"; then pass "Drops privileges after start"
    else warn "No 'user nobody' / privilege drop configured"; fi

    # Server certificate expiry (relative paths resolved against config dir)
    certpath=$(awk '/^\s*cert\s/ {print $2}' "$conf" | head -n1)
    if [[ -n "$certpath" ]]; then
      [[ "$certpath" != /* ]] && certpath="$(dirname "$conf")/$certpath"
      [[ -f "$certpath" ]] && check_cert "$certpath" "OpenVPN server cert"
    fi
    capath=$(awk '/^\s*ca\s/ {print $2}' "$conf" | head -n1)
    if [[ -n "$capath" ]]; then
      [[ "$capath" != /* ]] && capath="$(dirname "$conf")/$capath"
      [[ -f "$capath" ]] && check_cert "$capath" "OpenVPN CA cert"
    fi
    [[ -n "$tmp" ]] && rm -f "$tmp"
  else
    warn "OpenVPN config not found — set OPENVPN_CONF_DIR"
  fi

  # Is CrowdSec reading the OpenVPN log?
  info "Tip: connect a client from another machine to confirm end-to-end."
fi

# =============================================================================
# CROWDSEC
# =============================================================================
if want crowdsec; then
  section "CrowdSec"

  if container_running "$CROWDSEC_CONTAINER"; then
    CSCLI=(docker exec "$CROWDSEC_CONTAINER" cscli)
    pass "CrowdSec container '$CROWDSEC_CONTAINER' running"
  elif have cscli; then
    CSCLI=(cscli)
    if systemctl is-active --quiet crowdsec; then pass "CrowdSec service running"
    else fail "CrowdSec service not running"; fi
  else
    CSCLI=()
    fail "CrowdSec not found (no cscli, no '$CROWDSEC_CONTAINER' container)"
  fi

  if (( ${#CSCLI[@]} )); then
    # Local API — the engine and bouncers talk through this
    if "${CSCLI[@]}" lapi status >/dev/null 2>&1; then pass "Local API (LAPI) reachable"
    else fail "Local API (LAPI) not reachable"; fi

    # Central API — community blocklist (needs internet; school network may block)
    if "${CSCLI[@]}" capi status >/dev/null 2>&1; then pass "Central API (community blocklist) reachable"
    else warn "Central API not reachable (no community blocklist — may be blocked by the network)"; fi

    # Collections = parsers + scenarios. No collections = nothing gets detected.
    cols=$("${CSCLI[@]}" collections list -o raw 2>/dev/null | tail -n +2 | grep -ci enabled)
    if (( cols > 0 )); then
      pass "$cols collection(s) enabled"
      "${CSCLI[@]}" collections list -o raw 2>/dev/null | tail -n +2 | cut -d, -f1 | sed 's/^/           - /'
    else
      fail "No collections enabled — CrowdSec will not detect anything"
    fi

    # Acquisition: is it actually reading log lines?
    acq=$("${CSCLI[@]}" metrics 2>/dev/null | sed -n '/Acquisition/,/^$/p')
    if [[ -n "$acq" ]] && echo "$acq" | grep -qE '[0-9]+'; then
      pass "Acquisition is reading logs"
      echo "$acq" | grep -E 'file:|journalctl|docker' | awk '{print "           " $0}' | head -n 10
    else
      fail "No acquisition metrics — CrowdSec isn't reading any logs (check acquis.yaml)"
    fi

    # Bouncers: without one, decisions are made but nothing gets blocked
    bouncers=$("${CSCLI[@]}" bouncers list -o raw 2>/dev/null | tail -n +2)
    if [[ -n "$bouncers" ]]; then
      pass "$(echo "$bouncers" | wc -l) bouncer(s) registered"
      echo "$bouncers" | cut -d, -f1 | sed 's/^/           - /'
    else
      fail "No bouncers registered — CrowdSec detects but blocks nothing"
    fi

    if have systemctl && systemctl list-units --type=service --no-legend 2>/dev/null | grep -q crowdsec-firewall-bouncer; then
      if systemctl is-active --quiet crowdsec-firewall-bouncer; then pass "Firewall bouncer service running"
      else fail "Firewall bouncer service installed but not running"; fi
    fi

    info "Active decisions: $("${CSCLI[@]}" decisions list -o raw 2>/dev/null | tail -n +2 | wc -l)"
    info "Alerts (last 24h): $("${CSCLI[@]}" alerts list --since 24h -o raw 2>/dev/null | tail -n +2 | wc -l)"

    # ---------- ACTIVE TEST: ban a reserved test IP, confirm, then remove ----------
    if (( ACTIVE )); then
      cleanup_ban() { "${CSCLI[@]}" decisions delete --ip "$TEST_BAN_IP" >/dev/null 2>&1; }
      trap cleanup_ban EXIT

      if "${CSCLI[@]}" decisions add --ip "$TEST_BAN_IP" --duration "$TEST_BAN_DURATION" \
            --reason "soc-tests.sh self-test" >/dev/null 2>&1; then
        if "${CSCLI[@]}" decisions list --ip "$TEST_BAN_IP" -o raw 2>/dev/null | grep -q "$TEST_BAN_IP"; then
          pass "Test decision created for $TEST_BAN_IP"
        else
          fail "Decision add succeeded but $TEST_BAN_IP not in decision list"
        fi

        # Bouncers poll every ~10s
        info "Waiting 15s for bouncer to pull the decision..."
        sleep 15
        if nft list ruleset 2>/dev/null | grep -q "$TEST_BAN_IP" \
           || ipset list 2>/dev/null | grep -q "$TEST_BAN_IP" \
           || iptables-save 2>/dev/null | grep -q "$TEST_BAN_IP"; then
          pass "Bouncer enforced ban — $TEST_BAN_IP is in the firewall"
        else
          warn "Ban not seen in firewall (fine if your bouncer isn't a firewall bouncer, e.g. nginx)"
        fi

        cleanup_ban
        sleep 2
        if "${CSCLI[@]}" decisions list --ip "$TEST_BAN_IP" -o raw 2>/dev/null | grep -q "$TEST_BAN_IP"; then
          fail "Could not remove test decision — run: cscli decisions delete --ip $TEST_BAN_IP"
        else
          pass "Test decision removed cleanly"
        fi
        trap - EXIT
      else
        fail "Could not add a test decision (permissions? LAPI down?)"
      fi
    fi
  fi
fi

# =============================================================================
# TERMINAL GUI
# =============================================================================
if want gui; then
  section "Terminal GUI ($GUI_CMD)"

  # Run as the GUI's normal user when set, so permission problems aren't hidden by sudo
  if [[ -n "$GUI_USER" ]]; then
    if id "$GUI_USER" >/dev/null 2>&1; then AS=(sudo -u "$GUI_USER" -H); info "Testing as user: $GUI_USER"
    else fail "GUI_USER '$GUI_USER' does not exist"; AS=(); fi
  else
    AS=(); info "Testing as: $(whoami) (set GUI_USER to test as the real user)"
  fi

  gui_bin=${GUI_CMD%% *}
  # If launched like "python3 /path/app.py", check the script file itself
  for w in $GUI_CMD; do [[ "$w" == *.py || "$w" == *.sh ]] && { gui_bin="$w"; break; }; done

  # 1. Launcher exists and is runnable
  if [[ -f "$gui_bin" ]]; then
    pass "GUI file exists"
    if [[ -x "$gui_bin" ]]; then pass "GUI file is executable"
    else warn "GUI file not executable (chmod +x $gui_bin) — fine if you start it with 'python3 ...'"; fi
    if [[ -n "$GUI_USER" ]] && ! "${AS[@]}" test -r "$gui_bin"; then
      fail "$GUI_USER cannot read $gui_bin"
    fi

    # 2. Syntax check, based on file type
    case "$gui_bin" in
      *.py)
        if python3 -m py_compile "$gui_bin" 2>/tmp/gui_syntax.$$; then pass "Python syntax OK"
        else fail "Python syntax error:"; sed 's/^/           /' /tmp/gui_syntax.$$; fi
        rm -f /tmp/gui_syntax.$$ ;;
      *.sh)
        if bash -n "$gui_bin" 2>/tmp/gui_syntax.$$; then pass "Shell syntax OK"
        else fail "Shell syntax error:"; sed 's/^/           /' /tmp/gui_syntax.$$; fi
        rm -f /tmp/gui_syntax.$$ ;;
    esac
    if grep -q $'\r' "$gui_bin" 2>/dev/null; then
      fail "GUI file has Windows (CRLF) line endings — fix with: sed -i 's/\\r\$//' $gui_bin"
    fi
  elif command -v "$gui_bin" >/dev/null 2>&1; then
    pass "GUI command found in PATH ($(command -v "$gui_bin"))"
  else
    fail "GUI not found: $gui_bin (set GUI_CMD at the top of this script)"
  fi

  # 3. Dependencies
  for d in $GUI_DEPS; do
    if "${AS[@]}" bash -lc "command -v $d" >/dev/null 2>&1; then pass "Dependency '$d' available"
    else fail "Dependency '$d' missing for ${GUI_USER:-$(whoami)}"; fi
  done

  # 4. Can the GUI's user reach the data the GUI shows?
  if [[ -n "$GUI_USER" ]]; then
    if have docker; then
      if "${AS[@]}" docker ps >/dev/null 2>&1; then pass "$GUI_USER can query Docker"
      else warn "$GUI_USER cannot run 'docker ps' (needs docker group or sudo) — matters if the GUI shows containers"; fi
    fi
    if have cscli; then
      if "${AS[@]}" cscli decisions list >/dev/null 2>&1; then pass "$GUI_USER can query CrowdSec"
      else warn "$GUI_USER cannot run 'cscli' without sudo — matters if the GUI shows alerts/decisions"; fi
    fi
  fi

  # 5. Launch test: start it in a fake terminal and make sure it doesn't crash
  if [[ -f "$gui_bin" ]] || command -v "$gui_bin" >/dev/null 2>&1; then
    log=$(mktemp); chmod 644 "$log"
    export TERM=${TERM:-xterm-256color}
    if have script; then
      # 'script' gives the program a real pseudo-terminal, like an SSH session or console
      sleep $((GUI_RUN_SECONDS + 2)) | timeout "$GUI_RUN_SECONDS" "${AS[@]}" \
        env TERM="$TERM" COLUMNS=120 LINES=40 script -qfec "$GUI_CMD" /dev/null > "$log" 2>&1
    else
      sleep $((GUI_RUN_SECONDS + 2)) | timeout "$GUI_RUN_SECONDS" "${AS[@]}" bash -c "$GUI_CMD" > "$log" 2>&1
    fi
    rc=$?

    case $rc in
      124) pass "GUI started and stayed running for ${GUI_RUN_SECONDS}s" ;;
      0)   warn "GUI exited on its own (rc 0) within ${GUI_RUN_SECONDS}s — fine if it's a one-shot screen, odd if it should wait for input" ;;
      *)   fail "GUI exited with error code $rc" ;;
    esac

    # Look for crash signs in what it printed
    plain=$(sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$log" | tr -d '\r')
    if echo "$plain" | grep -qE 'Traceback|command not found|Permission denied|No such file|ModuleNotFoundError|_curses.error|Segmentation fault'; then
      fail "Errors in GUI output:"
      echo "$plain" | grep -E 'Traceback|Error|error|denied|not found|No such file|Segmentation' | head -n 8 | sed 's/^/           /'
    else
      pass "No errors in GUI output"
    fi

    if [[ -n "$GUI_EXPECT_TEXT" ]]; then
      if echo "$plain" | grep -qi "$GUI_EXPECT_TEXT"; then pass "GUI displayed \"$GUI_EXPECT_TEXT\""
      else fail "GUI did not display \"$GUI_EXPECT_TEXT\""; fi
    fi
    rm -f "$log"
  fi

  info "Tip: also check it handles a small window (resize the terminal) and quits cleanly with its exit key."
fi

# =============================================================================
# SUMMARY
# =============================================================================
echo
echo "${B}== Summary ==${N}"
echo "  ${G}PASS: $PASS${N}   ${Y}WARN: $WARN${N}   ${R}FAIL: $FAIL${N}"
(( FAIL == 0 )) && exit 0 || exit 1
