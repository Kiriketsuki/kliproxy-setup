#!/usr/bin/env bash
# Removes a Claude account from a hub pool, or turns its seat off or on.
# It calls the management API of the pool on the hub host. The key stays on the host.
#
# Usage: logout.sh [pool] [account] [--disable | --enable] [--yes]
#   pool       personal or work. The script asks when you give none.
#   account    Part of the account email. It must match one account only.
#              The script asks when you give none.
#   --disable  Turns the seat off and keeps the login. The router never turns it on again.
#   --enable   Turns a seat on again after --disable.
#   --yes      Removes the account without a question.
#
# Setting from the environment:
#   KLIPROXY_SSH   SSH command. Default: ssh. The tests set a stand-in here.
#
# A removed login stays valid at Anthropic until the account signs out of its sessions.
# The archives of backup.sh also hold a copy of each login.
set -euo pipefail

case " $* " in *" -h "*|*" --help "*) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hub.env
[ -f "$HERE/hub.env" ] || { echo "Copy hub.env.example to hub.env and set your values." >&2; exit 2; }
. "$HERE/hub.env"

pool="" match="" action="remove" yes=""
while [ $# -gt 0 ]; do
  case "$1" in
    --disable) action="disable"; shift ;;
    --enable)  action="enable"; shift ;;
    --yes|-y)  yes=1; shift ;;
    -*) echo "Unknown option '$1'. Run logout.sh --help." >&2; exit 2 ;;
    *) if [ -z "$pool" ]; then pool="$1"; else match="$1"; fi; shift ;;
  esac
done

if [ -t 1 ]; then B=$'\033[1m'; D=$'\033[2m'; G=$'\033[32m'; R=$'\033[31m'; N=$'\033[0m'
else B=""; D=""; G=""; R=""; N=""; fi

pool_names=() pool_ports=()
for entry in $HUB_POOLS; do pool_names+=("${entry%%:*}"); pool_ports+=("${entry##*:}"); done

port_of() {
  local i
  for i in "${!pool_names[@]}"; do
    [ "${pool_names[$i]}" = "$1" ] && { echo "${pool_ports[$i]}"; return 0; }
  done
  return 1
}

# One shared connection serves each call. LogLevel hides the key exchange warning.
sock="${XDG_RUNTIME_DIR:-/tmp}/claude-hub-logout-$$.sock"
ssh_opts=(-o LogLevel=ERROR -o ControlPath="$sock")
# KLIPROXY_SSH replaces the ssh command. The tests set a stand-in here.
read -r -a SSH_CMD <<< "${KLIPROXY_SSH:-ssh}"
hssh() { "${SSH_CMD[@]}" "${ssh_opts[@]}" "$@"; }
trap 'hssh -O exit "$HUB_SSH" >/dev/null 2>&1 || true' EXIT

if ! hssh -o ControlMaster=yes -o ControlPersist=300 -fN "$HUB_SSH"; then
  echo "${R}SSH could not connect to '$HUB_SSH'.${N}" >&2
  exit 1
fi

# Calls the management API of the current pool. The body, if any, comes on stdin.
# Prints the response body, then the HTTP code on the last line.
mgmt() {
  local method="$1" path="$2" data=""
  [ "$method" != "GET" ] && [ "$method" != "DELETE" ] && data="--data-binary @-"
  hssh "$HUB_SSH" "k=\$(cat '$HUB_DIR/keys/$pool.mgmt' 2>/dev/null || sudo -n cat '$HUB_DIR/keys/$pool.mgmt') \
    && curl -s -m 15 -w '\n%{http_code}' -X $method $data \
       -H \"Authorization: Bearer \$k\" -H 'Content-Type: application/json' \
       'http://127.0.0.1:$port/v0/management$path'"
}

# Splits a mgmt reply into the globals body and code. Stops the script on a non-2xx code.
checked() {
  local reply="$1" what="$2"
  code="${reply##*$'\n'}"
  body="${reply%$'\n'*}"
  case "$code" in
    2??) return 0 ;;
    *) echo "${R}$what failed with HTTP $code: $body${N}" >&2; exit 1 ;;
  esac
}

# Prints one line per Claude account: file name, email, state.
list_accounts() {
  checked "$(mgmt GET /auth-files </dev/null)" "Reading the accounts of pool $pool"
  printf '%s' "$body" | jq -r '.files[] | select(.provider == "claude")
    | [.name, (.email // .account // .name),
       (.status_message // "") as $m
       | (if .disabled then "disabled"
          elif ($m | test("invalid.grant"; "i")) then "login expired"
          elif .unavailable and ($m | test("rate_limit|usage limit|quota"; "i"))
            then "rate limited until \((.next_retry_after // "-") | sub("\\.[0-9]+"; "") | sub("T"; " ") | .[0:16])"
          elif .unavailable then "error: \($m[0:40])"
          else (.status // "-") end)] | @tsv' | sort -t $'\t' -k2
}

if [ -z "$pool" ]; then
  printf 'Pools: '
  for i in "${!pool_names[@]}"; do printf '%s%d%s %s   ' "$B" $((i + 1)) "$N" "${pool_names[$i]}"; done
  printf '\nPool number: '
  read -r n
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#pool_names[@]}" ] \
    || { echo "No such pool." >&2; exit 2; }
  pool="${pool_names[$((n - 1))]}"
fi
port="$(port_of "$pool")" || { echo "Unknown pool '$pool'. Use one of: ${pool_names[*]}" >&2; exit 2; }

listing="$(list_accounts)"
rows=()
[ -n "$listing" ] && mapfile -t rows <<< "$listing"
[ ${#rows[@]} -gt 0 ] || { echo "Pool $pool has no Claude account."; exit 0; }

if [ -n "$match" ]; then
  hits=()
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r _ email _ <<< "$row"
    [[ "$email" == *"$match"* ]] && hits+=("$row")
  done
  if [ ${#hits[@]} -ne 1 ]; then
    echo "${R}'$match' matches ${#hits[@]} accounts in pool $pool. Give a longer part of the email.${N}" >&2
    for row in "${hits[@]}"; do IFS=$'\t' read -r _ email _ <<< "$row"; echo "  $email" >&2; done
    exit 2
  fi
  row="${hits[0]}"
else
  printf '%sPool %s%s\n' "$B" "$pool" "$N"
  for i in "${!rows[@]}"; do
    IFS=$'\t' read -r _ email state <<< "${rows[$i]}"
    printf '  %s%d%s  %-34s %s%s%s\n' "$B" $((i + 1)) "$N" "$email" "$D" "$state" "$N"
  done
  printf 'Account number: '
  read -r n
  [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#rows[@]}" ] \
    || { echo "No such account." >&2; exit 2; }
  row="${rows[$((n - 1))]}"
fi
IFS=$'\t' read -r file email state <<< "$row"

case "$action" in
  disable|enable)
    flag=false; [ "$action" = "disable" ] && flag=true
    jq -cn --arg n "$file" --argjson d "$flag" '{name: $n, disabled: $d}' \
      | { reply="$(mgmt PATCH /auth-files/status)"; checked "$reply" "Changing the seat state"; }
    echo "${G}$email in pool $pool: seat ${action}d.${N}"
    ;;
  remove)
    if [ -z "$yes" ]; then
      printf 'Remove %s%s%s (%s) from pool %s? Type yes: ' "$B" "$email" "$N" "$state" "$pool"
      read -r answer
      [ "$answer" = "yes" ] || { echo "Nothing removed."; exit 0; }
    fi
    checked "$(mgmt DELETE "/auth-files?name=$(jq -rn --arg n "$file" '$n | @uri')" </dev/null)" "Removing $email"
    # The listing goes to a variable first, so a failed call stops the script.
    after="$(list_accounts)"
    if cut -f1 <<< "$after" | grep -qxF "$file"; then
      echo "${R}The API answered, but $email is still in pool $pool.${N}" >&2
      exit 1
    fi
    echo "${G}$email removed from pool $pool.${N}"
    echo "${D}The login stays valid at Anthropic. Sign the account out of its sessions on claude.ai to end it.${N}"
    echo "${D}Older archives of backup.sh still hold a copy of this login.${N}"
    ;;
esac
