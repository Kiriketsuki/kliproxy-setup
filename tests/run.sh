#!/usr/bin/env bash
# Tests doctor.sh and logout.sh against a mock hub on this machine. No call reaches the
# real hub. Each case builds a fresh hub directory, starts one mock per pool and checks
# the output and the exit code.
#
# Usage: tests/run.sh
set -uo pipefail

TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIT="$(dirname "$TESTS")"
FIXTURE="$KIT/remote/router/fixtures/auth-files.json"
WORK="$(mktemp -d)"
pids=()
trap 'kill "${pids[@]}" 2>/dev/null; rm -rf "$WORK"' EXIT

passed=0 failed=0
check() {  # check <name> <condition result 0/1> [detail]
  if [ "$2" = 0 ]; then passed=$((passed + 1)); echo "ok   $1"
  else failed=$((failed + 1)); echo "FAIL $1"; [ -n "${3:-}" ] && printf '%s\n' "$3" | sed 's/^/     /'; fi
}

free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }

# Builds a hub with two pools. Arguments: a jq filter for the work files, and a jq
# filter for the work status. Sets T, P_PERSONAL and P_WORK.
setup() {
  local work_files="${1:-.}" work_status="${2:-.}"
  kill "${pids[@]}" 2>/dev/null; pids=()
  T="$WORK/case$RANDOM"
  mkdir -p "$T/kit/remote/router" "$T/hub/keys" "$T/hub/router" "$T/client" "$T/backups"
  cp "$KIT/doctor.sh" "$KIT/logout.sh" "$T/kit/"
  cp "$KIT/remote/router/router.py" "$T/kit/remote/router/"
  cp "$KIT/remote/router/router.py" "$T/hub/router/"
  P_PERSONAL="$(free_port)" P_WORK="$(free_port)"
  cat > "$T/kit/hub.env" <<EOF
HUB_SSH="mock-hub"
HUB_DIR="$T/hub"
HUB_POOLS="personal:$P_PERSONAL work:$P_WORK"
HUB_DOCKER="$TESTS/fake-docker"
HUB_KEY_DIR="$T/client"
HUB_BACKUP_DIR="$T/backups"
EOF
  touch "$T/backups/claude-hub-test.tar.gz.gpg"
  printf 'claude-hub-personal Up 2 hours\nclaude-hub-work Up 2 hours\nclaude-hub-router Up 2 hours\n' > "$T/ps"
  : > "$T/logs"
  # A healthy host: half the memory free, 10% of the swap in use, low pressure.
  mkdir -p "$T/proc/pressure"
  printf 'MemTotal: 8000000 kB\nMemAvailable: 4000000 kB\nSwapTotal: 2000000 kB\nSwapFree: 1800000 kB\n' > "$T/proc/meminfo"
  printf 'some avg10=1.00 avg60=2.00 avg300=1.00 total=1\nfull avg10=0.50 avg60=1.00 avg300=0.50 total=1\n' \
    > "$T/proc/pressure/memory"
  printf 'claude-hub-personal 24MiB / 1.5GiB\nclaude-hub-work 900MiB / 1.5GiB\n' > "$T/stats"
  printf '/claude-hub-personal 0\n/claude-hub-work 0\n' > "$T/inspect"
  local pool port
  for pool in personal work; do
    port="$P_PERSONAL"; [ "$pool" = work ] && port="$P_WORK"
    echo "mgmt-$pool" > "$T/hub/keys/$pool.mgmt"
    echo "access-$pool" > "$T/hub/keys/$pool.access"
    echo "access-$pool" > "$T/client/$pool.key"
    echo "http://127.0.0.1:$port" > "$T/client/$pool.url"
    echo "http://127.0.0.1:$port/status/$pool" > "$T/client/$pool.status-url"
    local files='[.files[] | select(.email | startswith("healthy@"))]' status='{pool: $p, next_seat: "healthy"}'
    if [ "$pool" = work ]; then
      files="[.files[] | $work_files]"
      status="{pool: \$p, next_seat: \"healthy\", standby: [], spend_guard_blocked: []} | $work_status"
    fi
    jq --arg p "$pool" "{files: $files, status: ($status), models: 3}" "$FIXTURE" > "$T/hub/$pool.json"
    python3 "$TESTS/mock_hub.py" "$port" "$pool" "$T/hub/$pool.json" & pids+=($!)
  done
  for port in "$P_PERSONAL" "$P_WORK"; do
    for _ in $(seq 50); do curl -s -o /dev/null "http://127.0.0.1:$port/" && break; sleep 0.1; done
  done
}

run() {  # run <script> [args]. Sets OUT and CODE.
  local script="$1"; shift
  OUT="$(KLIPROXY_SSH="$TESTS/fake-ssh" FAKE_DOCKER_PS="$T/ps" FAKE_DOCKER_LOGS="$T/logs" \
    FAKE_DOCKER_STATS="$T/stats" FAKE_DOCKER_INSPECT="$T/inspect" DOCTOR_PROC="$T/proc" \
    "$T/kit/$script" "$@" 2>&1 < "${STDIN:-/dev/null}")"
  CODE=$?
}

has() { grep -qF -- "$1" <<< "$OUT"; }
not_has() { ! grep -qF -- "$1" <<< "$OUT"; }

# --- doctor ---

setup 'select(.email | test("^(healthy|idle)@"))'
run doctor.sh
check "doctor: healthy hub exits 0" "$([ "$CODE" = 0 ] && echo 0 || echo 1)" "$OUT"
check "doctor: healthy hub has no FAIL" "$(not_has FAIL && echo 0 || echo 1)" "$OUT"
check "doctor: hub router matches" "$(has 'the hub runs the router of this kit' && echo 0 || echo 1)" "$OUT"

setup '.'
run doctor.sh
check "doctor: expired login exits 1" "$([ "$CODE" = 1 ] && echo 0 || echo 1)" "$OUT"
check "doctor: expired login names the seat and the fix" \
  "$(has 'FAIL  expired@example.com: login expired' && has 'fix: kliproxy login work' && echo 0 || echo 1)" "$OUT"
check "doctor: rate-limited seat is information only" \
  "$(has 'rate-limited@example.com: rate limited until' && not_has 'FAIL  rate-limited' && echo 0 || echo 1)" "$OUT"
check "doctor: seat turned off by hand gets the enable hint" \
  "$(has 'disabled@example.com: turned off by hand' && echo 0 || echo 1)" "$OUT"
check "doctor: exactly one FAIL" "$([ "$(grep -c '^FAIL' <<< "$OUT")" = 1 ] && echo 0 || echo 1)" "$OUT"

setup '.' '.standby = ["disabled"]'
run doctor.sh
check "doctor: router standby is not called a manual off" \
  "$(has 'disabled@example.com: on standby' && not_has 'turned off by hand' && echo 0 || echo 1)" "$OUT"

setup '.' '.spend_guard_blocked = ["claude-0000-disabled@example.com.json"]'
run doctor.sh
check "doctor: spend guard block is not called a manual off" \
  "$(has 'disabled@example.com: blocked by the spend guard' && not_has 'turned off by hand' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
echo "http://127.0.0.1:1" > "$T/client/work.url"
run doctor.sh
check "doctor: wrong pool port fails" \
  "$([ "$CODE" = 1 ] && has 'the proxy gives no answer through the tailnet' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
rm "$T/client/personal.key"
run doctor.sh
check "doctor: missing key file fails with client-setup" \
  "$([ "$CODE" = 1 ] && has 'personal.key' && has 'kliproxy client-setup' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))' '.age = 900'
run doctor.sh
check "doctor: old router status fails" \
  "$([ "$CODE" = 1 ] && has 'the router status is 900 s old' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))' '.next_seat = null'
run doctor.sh
check "doctor: no next seat fails" "$(has 'no seat can take a new session' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
echo "# changed" >> "$T/hub/router/router.py"
run doctor.sh
check "doctor: router drift warns" \
  "$([ "$CODE" = 0 ] && has 'WARN  the hub runs a router.py that differs' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
grep -v claude-hub-work "$T/ps" > "$T/ps.new" && mv "$T/ps.new" "$T/ps"
run doctor.sh
check "doctor: stopped container fails" "$(has 'container claude-hub-work is not running' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
echo "router: work: cycle failed: timed out" > "$T/logs"
run doctor.sh
check "doctor: failed router cycle warns" "$(has 'the router log has 1 failed cycles' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
rm "$T/backups/"*.gpg
run doctor.sh
check "doctor: missing backup warns" "$(has 'WARN  no backup in' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
echo "mgmt-other" > "$T/hub/keys/work.mgmt.server"
run doctor.sh
check "doctor: management API refusal fails" \
  "$(has 'the management API of pool work gives no account list' && echo 0 || echo 1)" "$OUT"

# --- doctor: memory ---

setup 'select(.email | startswith("healthy@"))'
run doctor.sh
check "doctor: healthy memory is OK" \
  "$([ "$CODE" = 0 ] && has 'OK    the hub waits for memory 1.00% of the time' \
    && has 'OK    the hub has 3906 of 7812 MiB of memory free' && has 'OK    the hub uses 10% of its swap' \
    && has 'OK    claude-hub-work uses 900 of 1536 MiB' && not_has 'restarted' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
sed -i 's/^full avg10=0.50 avg60=1.00/full avg10=60.00 avg60=65.00/' "$T/proc/pressure/memory"
run doctor.sh
check "doctor: high memory pressure fails" \
  "$([ "$CODE" = 1 ] && has 'FAIL  the hub waits for memory 65.00% of the time' \
    && has 'kliproxy reroute <pool>' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
sed -i 's/^full avg10=0.50 avg60=1.00/full avg10=20.00 avg60=20.00/' "$T/proc/pressure/memory"
printf 'MemTotal: 8000000 kB\nMemAvailable: 600000 kB\nSwapTotal: 2000000 kB\nSwapFree: 700000 kB\n' > "$T/proc/meminfo"
run doctor.sh
check "doctor: a host in swap warns on pressure, free memory and swap" \
  "$([ "$CODE" = 0 ] && has 'WARN  the hub waits for memory 20.00% of the time' \
    && has 'WARN  the hub has 585 of 7812 MiB of memory free (7%)' && has 'WARN  the hub uses 65% of its swap' \
    && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
rm "$T/proc/pressure/memory"
run doctor.sh
check "doctor: no pressure file is information only" \
  "$([ "$CODE" = 0 ] && has 'the kernel gives no memory pressure figure' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
rm "$T/proc/meminfo"
run doctor.sh
check "doctor: unknown host memory warns" "$(has 'WARN  the memory of the host is unknown' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
printf 'claude-hub-personal 24MiB / 1.5GiB\nclaude-hub-work 1.4GiB / 1.5GiB\n' > "$T/stats"
run doctor.sh
check "doctor: a proxy near its limit warns with reroute" \
  "$([ "$CODE" = 0 ] && has 'WARN  claude-hub-work uses 1433 of 1536 MiB' && has 'kliproxy reroute work at a quiet time' \
    && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
printf 'claude-hub-personal 24MiB / 7.709GiB\nclaude-hub-work 1.036GiB / 7.709GiB\n' > "$T/stats"
run doctor.sh
check "doctor: a proxy with no memory limit warns" \
  "$(has 'WARN  claude-hub-work has no memory limit and uses 1060 MiB' && has 'HUB_PROXY_MEM_LIMIT' \
    && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
printf '/claude-hub-personal 0\n/claude-hub-work 3\n' > "$T/inspect"
run doctor.sh
check "doctor: Docker restarts are information only" \
  "$([ "$CODE" = 0 ] && has 'claude-hub-work: Docker restarted it 3 times' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
jq '.management_delay = 3' "$T/hub/work.json" > "$T/w.json" && mv "$T/w.json" "$T/hub/work.json"
DOCTOR_API_TIMEOUT=1 run doctor.sh
check "doctor: a management API timeout fails with reroute" \
  "$([ "$CODE" = 1 ] && has 'FAIL  the management API of pool work gives no answer in 1 s' \
    && has 'kliproxy reroute work' && echo 0 || echo 1)" "$OUT"

setup 'select(.email | startswith("healthy@"))'
jq '.management_delay = 2' "$T/hub/work.json" > "$T/w.json" && mv "$T/w.json" "$T/hub/work.json"
DOCTOR_API_SLOW=1 run doctor.sh
check "doctor: a slow management API warns" \
  "$([ "$CODE" = 0 ] && has 'WARN  the management API of pool work took' && echo 0 || echo 1)" "$OUT"

# --- logout ---

names() { jq -r '[.files[].email] | sort | join(",")' "$T/hub/work.json"; }

setup '.'
run logout.sh work expired --yes
check "logout: --yes removes the matched seat" \
  "$([ "$CODE" = 0 ] && ! names | grep -q expired@ && echo 0 || echo 1)" "$OUT"
check "logout: says the token stays valid" "$(has 'stays valid at Anthropic' && echo 0 || echo 1)" "$OUT"
check "logout: keeps the other seats" "$([ "$(jq '.files | length' "$T/hub/work.json")" = 4 ] && echo 0 || echo 1)"

setup '.'
echo no > "$T/answer"; STDIN="$T/answer" run logout.sh work idle
check "logout: an answer other than yes removes nothing" \
  "$(names | grep -q idle@ && has 'Nothing removed.' && echo 0 || echo 1)" "$OUT"

setup '.'
run logout.sh work healthy --disable
check "logout: --disable turns the seat off" \
  "$(jq -e '.files[] | select(.email | startswith("healthy@")) | .disabled' "$T/hub/work.json" >/dev/null && echo 0 || echo 1)" "$OUT"
run logout.sh work healthy --enable
check "logout: --enable turns it on again" \
  "$(jq -e '.files[] | select(.email | startswith("healthy@")) | .disabled | not' "$T/hub/work.json" >/dev/null && echo 0 || echo 1)" "$OUT"

setup '.'
run logout.sh work example.com --yes
check "logout: a match of several seats removes nothing" \
  "$([ "$CODE" = 2 ] && [ "$(jq '.files | length' "$T/hub/work.json")" = 5 ] && echo 0 || echo 1)" "$OUT"

setup '.'
echo 0 > "$T/answer"; STDIN="$T/answer" run logout.sh work
check "logout: the list shows an expired login" "$(has 'login expired' && has 'rate limited' && echo 0 || echo 1)" "$OUT"

setup '(select(.email | startswith("expired@")) | .status_message = "credential_quota") // .'
echo 0 > "$T/answer"; STDIN="$T/answer" run logout.sh work
check "logout: a full quota shows as rate limited, not as an error" \
  "$(has 'rate limited until 2026-12-11 07:00' && not_has 'error: credential_quota' && echo 0 || echo 1)" "$OUT"
run doctor.sh
check "doctor: a full quota is information only" \
  "$(has 'expired@example.com: rate limited until' && not_has 'FAIL  expired' && echo 0 || echo 1)" "$OUT"

setup '.'
run logout.sh nopool x --yes
check "logout: an unknown pool exits 2" "$([ "$CODE" = 2 ] && echo 0 || echo 1)" "$OUT"

echo
echo "$passed passed, $failed failed"
[ "$failed" = 0 ]
