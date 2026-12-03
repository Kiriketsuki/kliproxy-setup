#!/usr/bin/env bash
# Follows the log of one hub container on the hub host.
# Usage: ./logs.sh [router|<pool>] [lines]
#   The default container is the router. The default line count is 50.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=hub.env
[ -f "$HERE/hub.env" ] || { echo "Copy hub.env.example to hub.env and set your values." >&2; exit 2; }
. "$HERE/hub.env"

target="${1:-router}"
lines="${2:-50}"
[[ "$target" =~ ^[a-z0-9-]+$ ]] || { echo "logs: the container name '$target' is not valid." >&2; exit 2; }
[[ "$lines" =~ ^[0-9]+$ ]] || { echo "logs: the line count '$lines' is not a number." >&2; exit 2; }

# HUB_DOCKER can hold a full path with arguments, so the remote shell splits it.
exec ssh -t "$HUB_SSH" "sudo $HUB_DOCKER logs --tail $lines -f claude-hub-$target"
