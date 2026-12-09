#!/usr/bin/env bash
# Shows the router view of each pool: priority, state, weekly use, 5-hour use and the
# age of the quota data. It prints a fix line for each seat whose login expired.
# It reads the status endpoint of the hub with the access key of the pool.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hub.env
[ -f "$HERE/hub.env" ] || { echo "Copy hub.env.example to hub.env and set your values." >&2; exit 2; }
. "$HERE/hub.env"

for entry in $HUB_POOLS; do
  pool="${entry%%:*}"
  if ! body="$(curl -sf -m 8 -H "X-Api-Key: $(<"$HUB_KEY_DIR/$pool.key")" "$(<"$HUB_KEY_DIR/$pool.status-url")")"; then
    echo "status: $pool FAIL. The status endpoint gave no answer. Run client-setup.sh, then deploy.sh."
    continue
  fi
  printf '%s' "$body" | jq -r '
    def pct: if . == null then "-" else "\(. * 100 | round)%" end;
    def hrs: if . == null then "-" else "\(.)h" end;
    def age($now): if . == null then "-"
      else (($now - .) / 3600 | floor) as $h
        | if $h < 1 then "now" elif $h < 48 then "\($h)h ago" else "\($h / 24 | floor)d ago" end end;
    .updated_epoch as $now
    | "\(.pool)  next seat: \(.next_seat // "-")  (updated \(.updated))",
    (["  seat", "priority", "state", "week used", "week reset", "5h used", "5h reset", "data"] | @tsv),
    (.seats[] | ["  " + .seat, .priority, .state + (if (.weight // 1) != 1 then " x\(.weight)" else "" end), (.week_used | pct), (.week_hours_left | hrs),
      (.five_hour_used | pct), (.five_hour_hours_left | hrs), (.quota_observed_epoch | age($now))] | @tsv)' | column -t -s $'\t'
  # The fix lines come after the table, so the table stays aligned.
  printf '%s' "$body" | jq -r --arg pool "$pool" \
    '(.login_expired // [])[] | "  \(.): login expired. Run: kliproxy login \($pool)"'
  echo
done
