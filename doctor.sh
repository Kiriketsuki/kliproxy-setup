#!/usr/bin/env bash
# Checks the hub from end to end and prints one line per check: OK, WARN or FAIL, with
# the fix. It exits 1 when a check fails, so a cron job or a script can use it.
#
# Usage: doctor.sh
#
# Checks: the client files, SSH, the containers, the router code on the hub, the memory
# of the host and of each proxy, each pool through the tailnet, the router status, the
# state of each seat and the speed of the management API, router errors in the last
# hour, and the age of the newest backup. It never prints a key.
#
# Settings from the environment:
#   KLIPROXY_SSH        SSH command. Default: ssh. The tests set a stand-in here.
#   DOCTOR_BACKUP_DAYS  Age of the newest backup that gives a warning. Default: 7.
#   DOCTOR_API_TIMEOUT  Seconds to wait for the management API. Default: 15.
#   DOCTOR_API_SLOW     Seconds of a management API answer that give a warning. Default: 8.
#   DOCTOR_PROC         Directory of the proc files on the host. Default: /proc. The
#                       tests set a stand-in here.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hub.env
[ -f "$HERE/hub.env" ] || { echo "Copy hub.env.example to hub.env and set your values." >&2; exit 2; }
. "$HERE/hub.env"

BACKUP_DIR="${HUB_BACKUP_DIR:-$HOME/.local/share/kliproxy-backups}"
BACKUP_DAYS="${DOCTOR_BACKUP_DAYS:-7}"
# The router writes its status each 60 s. Three missed cycles mean that it stopped.
STATUS_MAX_AGE=180
API_TIMEOUT="${DOCTOR_API_TIMEOUT:-15}"
API_SLOW="${DOCTOR_API_SLOW:-8}"
PROC="${DOCTOR_PROC:-/proc}"
# Memory limits. On 2026-12-17 the work proxy held 2 GiB with 0.8 GiB of it in swap.
# Memory pressure was 60 to 70 percent, available memory was 9 percent, and swap was
# 64 percent full. Each management call took 15 to 49 s.
PRESSURE_WARN=10    # Percent of the last minute that all tasks waited for memory.
PRESSURE_FAIL=40
MEM_FREE_WARN=10    # Percent of the host memory that is available.
SWAP_WARN=50        # Percent of the swap that is in use.
PROXY_MEM_WARN=85   # Percent of its memory limit that a proxy uses.
read -r -a SSH_CMD <<< "${KLIPROXY_SSH:-ssh}"

if [ -t 1 ]; then G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; D=$'\033[2m'; B=$'\033[1m'; N=$'\033[0m'
else G=""; Y=""; R=""; D=""; B=""; N=""; fi

fails=0 warns=0
ok()   { printf '%sOK  %s  %s\n' "$G" "$N" "$1"; }
info() { printf '%s--    %s%s\n' "$D" "$1" "$N"; }
warn() { warns=$((warns + 1)); printf '%sWARN%s  %s\n      %sfix: %s%s\n' "$Y" "$N" "$1" "$D" "$2" "$N"; }
fail() { fails=$((fails + 1)); printf '%sFAIL%s  %s\n      %sfix: %s%s\n' "$R" "$N" "$1" "$D" "$2" "$N"; }
section() { printf '\n%s%s%s\n' "$B" "$1" "$N"; }

remote() { "${SSH_CMD[@]}" -o LogLevel=ERROR -o ConnectTimeout=8 -n "$HUB_SSH" "$1"; }

pools=() ports=()
for entry in $HUB_POOLS; do pools+=("${entry%%:*}"); ports+=("${entry##*:}"); done

section "Client"
client_ok=1
for pool in "${pools[@]}"; do
  missing=""
  for kind in key url status-url; do
    [ -s "$HUB_KEY_DIR/$pool.$kind" ] || missing+=" $pool.$kind"
  done
  if [ -n "$missing" ]; then
    fail "pool $pool: missing in $HUB_KEY_DIR:$missing" "kliproxy client-setup"
    client_ok=0
  else
    ok "pool $pool: key and URLs in $HUB_KEY_DIR"
  fi
done

section "Hub host $HUB_SSH"
if ! remote true >/dev/null 2>&1; then
  fail "SSH to $HUB_SSH does not connect" "check Tailscale and the SSH config, then run kliproxy doctor again"
  hub_ok=0
else
  ok "SSH connects"
  hub_ok=1
fi

# Finds docker on the host and whether it needs sudo, the same way login.sh does.
docker_cmd=""
if [ "$hub_ok" = 1 ]; then
  docker_cmd="$(remote "for c in '$HUB_DOCKER' docker /usr/local/bin/docker; do
      if \$c ps >/dev/null 2>&1; then echo \"\$c\"; exit; fi
      if sudo -n \$c ps >/dev/null 2>&1; then echo \"sudo -n \$c\"; exit; fi
    done" 2>/dev/null)"
  if [ -z "$docker_cmd" ]; then
    fail "the SSH user cannot run docker on the host" "add the user to the docker group, or give it sudo without a password"
  else
    running="$(remote "$docker_cmd ps --format '{{.Names}} {{.Status}}'" 2>/dev/null)"
    for name in "${pools[@]/#/claude-hub-}" claude-hub-router; do
      line="$(grep -E "^$name " <<< "$running" || true)"
      case "$line" in
        *" Up"*) ok "container $name: ${line#"$name "}" ;;
        *) fail "container $name is not running" "kliproxy deploy, then kliproxy logs ${name#claude-hub-}" ;;
      esac
    done
  fi

  # The hub must run the router that this kit holds. A difference means drift.
  hub_sum="$(remote "sha256sum '$HUB_DIR/router/router.py' 2>/dev/null || sudo -n sha256sum '$HUB_DIR/router/router.py'" 2>/dev/null | cut -d' ' -f1)"
  local_sum="$(sha256sum "$HERE/remote/router/router.py" | cut -d' ' -f1)"
  if [ -z "$hub_sum" ]; then
    fail "no router.py in $HUB_DIR/router on the host" "kliproxy deploy"
  elif [ "$hub_sum" != "$local_sum" ]; then
    warn "the hub runs a router.py that differs from $HERE/remote/router/router.py" \
      "pull the kit to the commit you want, then kliproxy deploy"
  else
    ok "the hub runs the router of this kit"
  fi
fi

# The memory of the host and of each proxy. A host in swap makes each proxy call slow.
if [ "$hub_ok" = 1 ]; then
  section "Hub memory"
  meminfo="$(remote "cat '$PROC/meminfo'; cat '$PROC/pressure/memory' 2>/dev/null" 2>/dev/null)"
  # Values in MiB. The pressure is the "full" average of the last 60 s, or - when the
  # kernel does not give it.
  read -r mem_total mem_free swap_total swap_free pressure <<< "$(awk '
      /^MemTotal:/ {t = $2} /^MemAvailable:/ {a = $2} /^SwapTotal:/ {st = $2} /^SwapFree:/ {sf = $2}
      /^full / {for (i = 2; i <= NF; i++) if ($i ~ /^avg60=/) {sub(/avg60=/, "", $i); p = $i}}
      END {printf "%d %d %d %d %s\n", t / 1024, a / 1024, st / 1024, sf / 1024, (p == "" ? "-" : p)}' \
    <<< "$meminfo")"
  if [ "$mem_total" -le 0 ]; then
    warn "the memory of the host is unknown" "check that $PROC/meminfo exists on the host"
  else
    free_pct=$(( mem_free * 100 / mem_total ))
    swap_pct=0
    [ "$swap_total" -gt 0 ] && swap_pct=$(( (swap_total - swap_free) * 100 / swap_total ))
    big_fix="look at the proxy sizes below. kliproxy reroute <pool> restarts the largest one"
    if [ "$pressure" = "-" ]; then
      info "the kernel gives no memory pressure figure"
    elif [ "${pressure%%.*}" -ge "$PRESSURE_FAIL" ]; then
      fail "the hub waits for memory ${pressure}% of the time" "$big_fix"
    elif [ "${pressure%%.*}" -ge "$PRESSURE_WARN" ]; then
      warn "the hub waits for memory ${pressure}% of the time" "$big_fix"
    else
      ok "the hub waits for memory ${pressure}% of the time"
    fi
    if [ "$free_pct" -lt "$MEM_FREE_WARN" ]; then
      warn "the hub has $mem_free of $mem_total MiB of memory free (${free_pct}%)" "$big_fix"
    else
      ok "the hub has $mem_free of $mem_total MiB of memory free"
    fi
    if [ "$swap_pct" -ge "$SWAP_WARN" ]; then
      warn "the hub uses ${swap_pct}% of its swap" "$big_fix"
    else
      ok "the hub uses ${swap_pct}% of its swap"
    fi
  fi

  if [ -n "$docker_cmd" ]; then
    names="${pools[*]/#/claude-hub-}"
    stats="$(remote "$docker_cmd stats --no-stream --format '{{.Name}} {{.MemUsage}}' $names" 2>/dev/null)"
    restarts="$(remote "$docker_cmd inspect -f '{{.Name}} {{.RestartCount}}' $names" 2>/dev/null)"
    for pool in "${pools[@]}"; do
      name="claude-hub-$pool"
      # A line looks like "claude-hub-work 1.036GiB / 1.5GiB". Values in MiB.
      read -r used limit <<< "$(awk -v n="$name" '
          function mib(v,  x) {
            x = v + 0
            if (v ~ /GiB$/) return x * 1024
            if (v ~ /MiB$/) return x
            if (v ~ /KiB$/) return x / 1024
            return x / 1048576
          }
          $1 == n {printf "%d %d\n", mib($2), mib($4)}' <<< "$stats")"
      if [ -z "${limit:-}" ] || [ "$limit" -le 0 ]; then
        warn "$name: memory use is unknown" "kliproxy logs $pool"
      elif [ "$mem_total" -gt 0 ] && [ $(( limit * 100 )) -ge $(( mem_total * 95 )) ]; then
        warn "$name has no memory limit and uses $used MiB" \
          "kliproxy deploy sets the limit from HUB_PROXY_MEM_LIMIT in hub.env. That restarts each proxy once"
      elif [ $(( used * 100 )) -ge $(( limit * PROXY_MEM_WARN )) ]; then
        warn "$name uses $used of $limit MiB. At the limit it restarts and drops its open requests" \
          "kliproxy reroute $pool at a quiet time. If this repeats, raise HUB_PROXY_MEM_LIMIT in hub.env, then kliproxy deploy"
      else
        ok "$name uses $used of $limit MiB"
      fi
      count="$(awk -v n="/$name" '$1 == n {print $2}' <<< "$restarts")"
      if [ "${count:-0}" -gt 0 ]; then
        info "$name: Docker restarted it $count times. A stop at the memory limit counts here"
      fi
    done
  fi
fi

for i in "${!pools[@]}"; do
  pool="${pools[$i]}" port="${ports[$i]}" status=""
  section "Pool $pool"
  if [ "$client_ok" = 1 ]; then
    key="$(<"$HUB_KEY_DIR/$pool.key")"
    # Black-box check: the same call that a Claude Code session makes first.
    if models="$(curl -sf -m 8 -H "X-Api-Key: $key" "$(<"$HUB_KEY_DIR/$pool.url")/v1/models")"; then
      count="$(jq '.data | length' <<< "$models" 2>/dev/null || echo 0)"
      if [ "$count" -gt 0 ]; then ok "the proxy answers through the tailnet, $count models"
      else fail "the proxy answers but lists no model" "kliproxy login $pool"; fi
    else
      fail "the proxy gives no answer through the tailnet" \
        "check the hub memory above. kliproxy reroute $pool restarts a slow proxy. kliproxy deploy sets up the tailnet ports again"
    fi

    if status="$(curl -sf -m 8 -H "X-Api-Key: $key" "$(<"$HUB_KEY_DIR/$pool.status-url")")"; then
      age=$(( $(date +%s) - $(jq -r '.updated_epoch // 0' <<< "$status") ))
      if [ "$age" -gt "$STATUS_MAX_AGE" ]; then
        fail "the router status is ${age} s old" "kliproxy logs router, then kliproxy reroute $pool"
      else
        ok "the router status is ${age} s old"
      fi
      next="$(jq -r '.next_seat // empty' <<< "$status")"
      if [ -z "$next" ]; then fail "no seat can take a new session" "kliproxy status, then sign a seat in or wait for a reset"
      else ok "next seat: $next"; fi
    else
      fail "the router status endpoint gives no answer" "kliproxy logs router, then kliproxy deploy"
    fi
  fi

  [ "$hub_ok" = 1 ] || continue
  # White-box check: the management API knows why each seat is out. A slow answer
  # usually means that the proxy or the host is in swap.
  started=$(date +%s)
  reply="$(remote "k=\$(cat '$HUB_DIR/keys/$pool.mgmt' 2>/dev/null || sudo -n cat '$HUB_DIR/keys/$pool.mgmt') \
    && curl -sf -m $API_TIMEOUT -H \"Authorization: Bearer \$k\" 'http://127.0.0.1:$port/v0/management/auth-files'" 2>/dev/null)"
  rc=$? took=$(( $(date +%s) - started ))
  if [ "$rc" = 28 ]; then
    fail "the management API of pool $pool gives no answer in $API_TIMEOUT s" \
      "check the hub memory above, then kliproxy reroute $pool"
    continue
  fi
  if ! rows="$(jq -r '.files[]
      | (.status_message // "") as $m
      | [(.email // .account // .name),
         (if (.status_message // "") | test("invalid.grant"; "i") then "expired"
          elif .disabled then "disabled"
          elif .unavailable and ($m | test("rate_limit|usage limit|quota"; "i")) then "limited"
          elif .unavailable then "error"
          else "ready" end),
         (.next_retry_after // "-"),
         ($m | gsub("[\\n\\t]"; " ") | .[0:80])] | @tsv' <<< "$reply" 2>/dev/null)" || [ -z "$reply" ]; then
    fail "the management API of pool $pool gives no account list" "kliproxy logs $pool"
    continue
  fi
  if [ "$took" -ge "$API_SLOW" ]; then
    warn "the management API of pool $pool took $took s to answer" \
      "check the hub memory above. kliproxy reroute $pool at a quiet time"
  fi
  # The router turns some seats off by itself: standby and the spend guard.
  router_off="$(jq -r '((.standby // []) | map("standby " + .))[], ((.spend_guard_blocked // []) | map("guard " + .))[]' \
    <<< "${status:-{\}}" 2>/dev/null || true)"
  ready=0
  while IFS=$'\t' read -r account state retry message; do
    [ -n "$account" ] || continue
    case "$state" in
      ready)    ready=$((ready + 1)); ok "$account: ready" ;;
      expired)  fail "$account: login expired. The upstream refused the refresh token" "kliproxy login $pool" ;;
      limited)  info "$account: rate limited until ${retry%%.*}" ;;
      disabled)
        if grep -qxF "standby ${account%%@*}" <<< "$router_off"; then
          info "$account: on standby. The router turns it on when no larger seat is open"
        # The guard list holds auth file names, and each name holds the full email.
        elif grep '^guard ' <<< "$router_off" | grep -qF -- "$account"; then
          info "$account: blocked by the spend guard until its window resets"
        else
          info "$account: turned off by hand. kliproxy logout $pool ${account%%@*} --enable turns it on"
        fi ;;
      *)        warn "$account: unavailable: $message" "kliproxy logs $pool" ;;
    esac
  done <<< "$rows"
  [ "$ready" -gt 0 ] || fail "pool $pool has no ready seat" "kliproxy login $pool, or wait for a reset"
done

if [ "$hub_ok" = 1 ] && [ -n "$docker_cmd" ]; then
  section "Router log, last hour"
  errors="$(remote "$docker_cmd logs --since 1h claude-hub-router 2>&1" 2>/dev/null | grep -c 'cycle failed' || true)"
  if [ "${errors:-0}" -gt 0 ]; then
    warn "the router log has $errors failed cycles" "kliproxy logs router"
  else
    ok "no failed router cycle"
  fi
fi

section "Backups"
newest="$(ls -t "$BACKUP_DIR"/*.gpg 2>/dev/null | head -1 || true)"
if [ -z "$newest" ]; then
  warn "no backup in $BACKUP_DIR" "kliproxy backup. Set HUB_BACKUP_DIR in hub.env if the backups are elsewhere"
else
  days=$(( ($(date +%s) - $(stat -c %Y "$newest")) / 86400 ))
  if [ "$days" -ge "$BACKUP_DAYS" ]; then warn "the newest backup is $days days old" "kliproxy backup"
  else ok "the newest backup is $days days old"; fi
fi

echo
if [ "$fails" -gt 0 ]; then
  printf '%s%d failed, %d warnings.%s\n' "$R" "$fails" "$warns" "$N"
  exit 1
fi
printf '%sNo failure. %d warnings.%s\n' "$G" "$warns" "$N"
