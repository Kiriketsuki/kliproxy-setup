# kliproxy-setup

A setup kit for a [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) hub for
subscription accounts. One host holds the logins. Each client reaches the host through
Tailscale. The kit adds what the upstream proxy does not have: separate pools, a router
that spends first the quota that expires first, seat weights, a spend guard, and a status
endpoint for a statusline.

## Providers

| Part | Claude | Codex | Other account types |
|---|---|---|---|
| Router: quota view | Yes | Yes | No. The router ranks the seat by weight and cooldown only. |
| Router: seat weights | Yes | Yes | Yes |
| Spend guard | Yes | No | No |
| `login.sh` | Yes | Yes | No. Use the login flags of the proxy. |
| Shell function | Claude Code | No | No |

The Claude parts run on a live hub. The Codex parts follow the headers and the login flow
in the proxy source, and the router tests cover them. No live Codex hub has confirmed them
yet.

The idea comes from this guide:
<https://gist.github.com/t3dotgg/59a521d2ee8d70aaf90e280c175072af>.

## Read this first

- **Terms.** A proxy for subscription accounts can be against the terms of your plan. An
  account can get a ban. You carry that risk. Read the terms of your plan before you start.
- **Your own accounts only.** Do not put the account of a different person in a pool. Do not
  serve traffic for other people.
- **Official clients only.** Use a pooled account through the client of its provider, for
  example Claude Code for a Claude account, and through no other client.
- **No datacenter host.** Run the hub on a machine with a home or office connection. The
  guide above explains why.
- **Work accounts.** An employer owns its seats. Get approval before you pool them.

## What you get

| Part | Purpose |
|---|---|
| Two pools | `personal` and `work` run as two proxy processes. Their accounts never mix. |
| Router | Sets the priority of each seat from its 5-hour and weekly quota. |
| Seat weights | Puts a seat behind the other seats of its pool, for a spare account. |
| Spend guard | Takes a seat out of the pool before it can bill extra usage. |
| Status endpoint | `GET /status/<pool>` gives the state of each seat as JSON. |
| Login script | Adds accounts with no SSH tunnel. It stays open for several accounts. |
| Backup script | Writes one encrypted archive of the hub state to the client. |
| Shell function | Selects the pool from the current directory. |
| `kliproxy` command | Runs each script from any directory: `kliproxy status`, `kliproxy login`. |

## Requirements

- Hub host: Linux with Docker and Docker Compose, Tailscale with HTTPS enabled, SSH access,
  and `sudo` without a password for the SSH user.
- Client: `bash`, `ssh`, `curl`, `jq`, `gpg` and Tailscale on the same tailnet. The shell
  function needs `zsh` and Claude Code.

## Setup

1. Copy `hub.env.example` to `hub.env` and set your values. `hub.env` holds no secret, and
   git ignores it.
2. Run `./deploy.sh`. It copies `remote/` to the host, creates the keys on the host, starts
   three containers and opens the ports on the tailnet.
3. Run `./login.sh`. Select a pool, press `c` to copy the URL, and open it in the browser
   of the account. The browser then fails on a `localhost` page. Paste that address at the
   prompt. Press `a` for one more account. For a Codex account, run
   `./login.sh --provider codex`.
4. Run `./verify.sh`. The model count must be above zero for each pool.
5. Add `source /path/to/kliproxy-setup/client/claude-hub.zsh` to `~/.zshrc`, with the
   settings that the file describes.
6. Optional: add `source /path/to/kliproxy-setup/client/kliproxy.zsh` to `~/.zshrc`. You
   can then run each script from any directory, for example `kliproxy status`. Run
   `kliproxy help` for the list.
7. On each other client, set `hub.env` and run `./client-setup.sh`.
8. Limit the hub ports on your tailnet. See `docs/tailnet-policy.example.hujson`.

## How a session uses the hub

This section is for Claude Code. A different client needs only the pool URL and the pool
key from `~/.config/cliproxy`, set in the way that the client documents.

The shell function adds three variables to a session:

| Variable | Value |
|---|---|
| `ANTHROPIC_BASE_URL` | The pool URL. Only model requests go there. |
| `ANTHROPIC_CUSTOM_HEADERS` | `X-Api-Key: <pool access key>` |
| `CLAUDE_HUB_POOL` | The pool name, for a statusline |

The session keeps its normal config dir and its claude.ai login. Session history, memory,
Artifacts and connectors work as in a direct session. Do not put the key in
`ANTHROPIC_AUTH_TOKEN`. That variable replaces the claude.ai login, and then Artifacts and
connectors fail.

`CLAUDE_DIRECT=1 claude` skips the hub. `CLAUDE_POOL=work claude` forces a pool. If the hub
does not answer in 3 seconds, the function uses the direct login and says so.

## Router

The proxy sends each new session to the seat with the largest priority. Seats with the
same priority take new sessions in turn. The router sets the priority each 60 seconds.

| Seat state | Condition | Priority |
|---|---|---|
| `open` | 5-hour use under 95 percent | 100, 90, 80 by score |
| `warm` | 5-hour use from 95 percent | 40, 30 by score |
| `five_hour_full` | 5-hour use from 98 percent, or in cooldown | 5 |
| `week_full` | 7-day use from 97 percent | 0 |

The score is the weekly quota that is left, divided by the hours to the weekly reset.
Seats whose score is within 15 percent of the best one share a priority. A session that
already runs stays on its seat, so the prompt cache stays valid. The `ROUTER_*` values in
`remote/compose.yaml` set each limit.

Seats of one account type rank against each other. A pool with Claude and Codex seats
thus has one best seat for each type. `ROUTER_SEAT_TYPES` limits the router to the types
that you name, for example `claude codex`. Empty means each type.

### Seat weights

A weight multiplies the priority of a seat that has quota. Use it for a spare account that
must serve a pool only after the main seats. Set the weights in `hub.env`, then run
`./deploy.sh`:

```
HUB_SEAT_WEIGHTS="work=my-spare:0.5,my-last:0.05"
```

The format is `pool=seat:weight,seat:weight pool=seat:weight`. The seat name is the part
of the account email before the @ sign. A seat with no entry has the weight 1.

| Seat | Weight | Priority when `open` | Priority when `warm` |
|---|---|---|---|
| Main seat | 1 | 100, 90, 80 | 40, 30 |
| `my-spare` | 0.5 | 50 | 20 |
| `my-last` | 0.05 | 6 | 6 |

- Seats with the same weight rank against each other by score, as the main seats do.
- A seat with quota never goes below 6, so it stays above each full seat.
- A weight of 0.05 gives a last-resort seat. It serves only when each other seat is full.
- With a weight of 0.5, an `open` spare seat goes before a `warm` main seat. A pool with
  more than five main seats can also give a main seat a priority of 50 or less.
- A full seat keeps the priority of its state. The weight does not change it.
- While a seat with a larger weight is `open`, the router puts the spare seat on standby.
  It disables the seat in the proxy, so each session on it moves back to a main seat.
  The status shows the seat with the state `standby`.
- When no seat with a larger weight is `open`, the router enables the spare seat again.
  That happens when the main seats are `warm`, so the spare seat is ready before they are
  full. `ROUTER_STANDBY=0` turns standby off.
- The router never enables a seat that a person disabled.
- The router log names a weight entry that matches no seat.

A seat change is costly. The session sends its whole history again as a cache write. Keep
the context of a long session small.

If a seat has reset but sessions still get quota errors, run `./reroute.sh`. It restarts
the proxy of the `work` pool and the router to clear cached cooldowns and seat
assignments. `./reroute.sh personal work` names the pools. It briefly interrupts the
requests of those pools. In each paused session, press Esc if it is waiting for a reset,
then enter `continue`. This does not reset account quotas.

A proxy loses its quota data when it restarts. The router keeps the last known quota of
each seat in `router-state/<pool>.quota.json` and uses it until the proxy has new data.
A full seat thus stays full after a restart, and no session gets a limit message from it.

## Spend guard

The spend guard is for Claude accounts. An account with extra usage bills each request
after its included quota ends. The router reads the `Overage-Status` signal of each seat. If extra usage is open on a seat and a
window is at 97 percent, the router disables that seat until the reset of that window. It
never enables a seat that a person disabled. `ROUTER_SPEND_GUARD=0` turns the guard off.

## Expired logins

The proxy renews the token of each account. When the upstream refuses the refresh token,
the proxy reports `invalid grant`, and only a new login fixes the seat. The router then
gives the seat the state `login_expired` and the lowest priority. The status hides the
old quota of that seat. A window that reset since then reads as 0 percent.
`./status.sh` prints a fix line under the table for each such seat. The router log gets
one line when a seat enters or leaves the state.

`./login.sh` also works for an account that is in the pool already. It reports
`Signed in again` when the login file of that account changes.

## Proxy memory

Each proxy container has a memory limit and no swap, from `HUB_PROXY_MEM_LIMIT` in
`hub.env`. The default is `1536m`. At the limit, the kernel stops the proxy and Docker
starts it again. That drops the requests that are open at that moment. The Go runtime
frees memory more often before the proxy reaches the limit, because `GOMEMLIMIT` is set.
It comes from `HUB_PROXY_GOMEMLIMIT` (default `1200MiB`).

The limit exists because of an incident on 2026-12-17. After 23 days, the work proxy held
1.3 GiB in memory and 0.8 GiB in swap on a host with 7.7 GiB. The host waited for memory
about 65% of the time. Each management call took 15 to 49 s, so the router cycles timed out.
Six minutes after a restart, the same proxy held 914 MB under normal load. Set the limit
above the size that your busiest pool needs.

`./deploy.sh` always recreates the router. It recreates a proxy only when the proxy
settings change, such as the image or the memory limit. To restart a proxy, run
`./reroute.sh <pool>`.

## Doctor

`./doctor.sh` checks the hub from end to end and prints one line per check: `OK`,
`WARN` or `FAIL`, with the fix. It exits 1 when a check fails, so a cron job can run it.

| Check | Result |
|---|---|
| Key and URL files of each pool | FAIL when one is missing |
| SSH, the containers and docker access | FAIL when one does not work |
| The router on the hub against `remote/router/router.py` | WARN on a difference, which means drift |
| Memory pressure on the host | WARN at 10% of the last minute, FAIL at 40% |
| Free memory and swap use on the host | WARN below 10% free, or at 50% swap |
| Memory of each proxy against its limit | WARN at 85%, or when the proxy has no limit |
| `/v1/models` of each pool through the tailnet | FAIL when the proxy gives no answer or no model |
| Age of the router status, and the next seat | FAIL after 180 s, or when no seat can take a session |
| Each seat, from the management API | FAIL on an expired login. A rate limit, standby or a manual off is information only |
| Speed of the management API | WARN after 8 s, FAIL when it gives no answer in 15 s |
| Failed router cycles in the last hour | WARN |
| Age of the newest backup in `HUB_BACKUP_DIR` | WARN after 7 days |

The doctor does not warn on old quota data. On 2026-12-09 an age limit of 24 hours
flagged four work seats. Three of them were healthy. Two were only full for the week,
and one had no traffic after a new login. The error text of the proxy named the one
expired seat exactly.

## Remove an account

`./logout.sh` lists the accounts of a pool with their state, then removes the account
you select. It asks you to type `yes` first. You can also name the pool and a part of
the email: `./logout.sh work swdev06`. A state of `login expired` means that the
refresh token of the account ended. Sign that account in again with `./login.sh`, or
remove it.

`--disable` turns a seat off and keeps its login. The router never turns that seat on
again. `--enable` turns it on again.

The script removes the login from the hub only. The token stays valid at Anthropic until
the account signs out of its sessions on claude.ai. The archives of `backup.sh` also hold
a copy of each login.

## Status endpoint

```
curl -s -H "X-Api-Key: $(cat ~/.config/cliproxy/work.key)" "$(cat ~/.config/cliproxy/work.status-url)"
```

The answer lists each seat with `priority`, `state`, `week_used`, `week_hours_left`,
`week_reset_epoch`, `five_hour_used`, `five_hour_hours_left`, `five_hour_reset_epoch`,
`quota_observed_epoch`, `health`, `unavailable`, `type` and `weight`. It also gives
`next_seat`, `extra_usage_open`, `spend_guard_blocked`, `standby` and `login_expired`.
`./status.sh` prints the same data as a table. Its `data` column gives the age of the
quota data of each seat.

The pool configs set `passthrough-headers: true`. Claude Code then gets the rate-limit
numbers of the seat that served a request. A statusline can compare the reset times in
those numbers with the reset times from the status endpoint to find the seat of a session.
The [chrysaki-claude](https://github.com/Kiriketsuki/chrysaki-claude) statusline does this.

## Files

| File | Runs on | Purpose |
|---|---|---|
| `hub.env.example` | client | Template for the settings |
| `deploy.sh` | client | Copies `remote/` to the host, starts the containers, opens the ports |
| `client-setup.sh` | client | Fetches the keys and writes the URLs |
| `login.sh` | client | Signs accounts in. Takes `--provider`, `--host` and `--dir`. |
| `logout.sh` | client | Removes an account from a pool, or turns its seat off or on |
| `verify.sh` | client | Checks each pool through the tailnet |
| `status.sh` | client | Shows the state of each seat |
| `doctor.sh` | client | Checks the hub, each pool and each seat. Exits 1 on a failure |
| `reroute.sh` | client | Restarts the proxy of a pool and the router to clear cached routing state |
| `backup.sh` | client | Writes one encrypted archive of the hub state |
| `logs.sh` | client | Follows the log of a hub container. Default: the router |
| `client/claude-hub.zsh` | client | The shell function for Claude Code |
| `client/kliproxy.zsh` | client | The `kliproxy` command, one entry point for each script |
| `remote/` | host | Compose file, config template, first-run script, router |
| `tests/run.sh` | client | Tests `doctor.sh` and `logout.sh` against a mock hub |

Run the tests with `python3 -m unittest test_router.py` in `remote/router`, and with
`tests/run.sh`. Neither test calls the real hub.

## Move the hub to a new host

Never run two hosts with the same auth files. A token refresh on one host makes the other
copy invalid.

1. Install Docker and Tailscale on the new host.
2. On the old host, stop the containers: `docker compose -p claude-hub down`.
3. Copy the hub directory to the new host as root. Keep the file modes.
4. Change `HUB_SSH`, `HUB_DIR` and `HUB_FQDN` in `hub.env`.
5. Run `./deploy.sh`. It keeps the configs, keys and logins that it finds.
6. On each client, run `./client-setup.sh`.
7. On the old host, remove the serve entries and delete the hub directory.

## Limits

- The hub cannot tell a client which seat serves a session. The reset-time match gives it.
- Claude Desktop chat does not use the hub. It talks to claude.ai, not to the API endpoint.
- The router tests need Python 3.11 or later: `cd remote/router && python3 -m unittest test_router`.

## License

MIT. See `LICENSE`.
