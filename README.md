# olivetin-levers

[![CI](https://github.com/robertoetcheverryr/olivetin-levers/actions/workflows/ci.yml/badge.svg?branch=master)](https://github.com/robertoetcheverryr/olivetin-levers/actions/workflows/ci.yml?query=branch%3Amaster)
![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)

Start and stop Docker Compose services on a GPU box from a web UI or an API call, without two services fighting
over one GPU. `svcctl` (one bash script) does the work; [OliveTin](https://www.olivetin.app/) is the UI and API.

Every `<service-root>/<folder>/docker-compose.yml` is a service named after its folder. Adding a model means adding a folder.
The service root defaults to `/srv/ai`; relocate it with `SVCCTL_ROOT` in `/etc/svcctl.conf` (root-owned, read at every run).

## Requirements

Debian/Ubuntu amd64 with systemd and sudo, Docker Compose v2, python3, curl, openssl. OliveTin 3000.24.1 is installed
from its official release, pinned by sha256.

## Labels (service level, in docker-compose.yml)

- `svcctl.include: "true"`: opts the folder in — the only way to become a managed service. Folders without it are inert: not listed, no verb applies, no entity. Their *containers* are still asked which GPUs they actually hold before a GPU start (a real GPU inside an unmarked folder still blocks, flagged `not under the levers` in the refusal, and named in `svcctl list`'s footer while it runs); a GPU-less container, like a reverse proxy, never blocks. A folder whose compose file cannot be read can never prove its own opt-in, so it is invisible to the verbs as well — the daemon sweep is where its running containers surface.
- `svcctl.protected: "true"`: visible but operator-only — listed (annotated `protected`, `protected: true` in `list --json`) but never a dropdown choice, and `svc_up`, `svc_down`, `svc_renew` and `svc_release` all refuse: the operator runs it, ask the user. A running protected service blocks GPU rivals as `(protected — operator-managed; ask the user)`; the operator's `svc_force_down` still reaches it. Together with `svcctl.include`, protected wins.
- `svcctl.shared: "true"`: may run on the same GPU as other shared services.

If any service of a compose file has the label, the whole folder does. See [examples/compose](examples/compose).

**Upgrading from the `svcctl.exclude` label (installs before this release):** the polarity flipped. Add `svcctl.include: "true"` to every operational stack, mark running stacks a human owns with `svcctl.protected: "true"` instead of excluding them, then run `svc_refresh`. `svcctl-labels.py` does the label work across the whole root. Fastest path is the interactive menu: `sudo python3 svcctl-labels.py /srv/ai menu` prints one row per folder — answer with `idx` plus `I` (operational), `P` (operational + operator-only), or `-` (strip both); `allI` marks everything, spaces chain commands on one line (`2P 3-`), later commands win, and `done` leaves. Batch mode stays scriptable: `add svcctl.include=true`, `rm`, `report`, optional folder names at the end. Until a folder opts in it is invisible to `list` and every verb — and `list` and `refresh` warn loudly when the service root holds compose folders but nothing opted in, so a half-migrated host fails loud, not silent.

## GPU rules

svcctl runs `docker compose config --format json` in the folder and classifies each service's GPU situation from its GPU fields only:

- **Pinned**: UUIDs named in `deploy.resources.reservations.devices[].device_ids`, `NVIDIA_VISIBLE_DEVICES` (map or list form),
  `gpus:` entries carrying `device_ids`, or CDI `devices:` sources `nvidia.com/gpu=<UUID>`. All UUIDs normalize (trim, uppercase) on the way in, so case or stray padding never splits one GPU into two lock keys — including UUIDs reported by `nvidia-smi`, which prints lowercase hex. A service with
  `runtime: nvidia` plus UUIDs in any of these is a normal pinned service.
- **Unpinned request**: a shape that grants GPUs beyond what any UUID names — `gpus: all`, `count: 1/all`, `NVIDIA_VISIBLE_DEVICES=all`
  or an index/device-name, only `capabilities: [gpu]`, CDI `nvidia.com/gpu=all`, bare `runtime: nvidia`, or classic `/dev/nvidia*`
  passthrough under `devices:`. These outrank pins: Compose accepts `gpus: all` next to `device_ids` and the container then takes
  more than the pinned card, so the folder is refused.
- **No GPU**: no GPU fields at all, or `NVIDIA_VISIBLE_DEVICES` of `void`/`none` — the latter cancels `runtime: nvidia` but never a
  hard grant from another field.

A UUID string sitting only in labels, unrelated environment variables, or non-nvidia device sources is not a GPU request.

- Pin by UUID (`nvidia-smi --query-gpu=name,uuid --format=csv,noheader`). The token must be the full canonical form `GPU-<8-4-4-4-12 hex>`: any other `GPU-*` string (an index, a truncated id, a typo) is treated as an unpinned grant, not a pin — refused on multi-GPU hosts rather than trusted as a lock key.
- **Exception:** if the host has exactly one GPU, any unpinned request (including bare `runtime: nvidia` and `/dev/nvidia*`
  passthrough) resolves to that GPU.
- On a host with several GPUs such a service is **invalid**: `svcctl list` shows it with a warning, it is not written to the
  OliveTin entities file, and `up` refuses and says to pin `device_ids` by UUID. `down` and `status` still work.
- A service with no GPU request is never blocked and never blocks.

## Exclusivity

`svcctl up X` refuses (non-zero exit, naming the blockers) if a running service shares a GPU UUID with X and they are not
both shared. Running means compose state `running` or `restarting`. Nothing is stopped for you. `down` is
`docker compose stop`, never `down`. Every state decision is taken under a single system lock (`/run/lock/svcctl.lock`):
`up` holds it from the service's own state read through `up -d` (a second queued `up` re-reads the state under the lock,
so two simultaneous starts of one service can never both compose — the late one sees it running and only adds a hold),
and `down` holds it across its holds check through the stop — the same lock is what keeps an `up` from landing a hold
mid-stop; a `down` queued behind an image pull waits for it, which is the point of that ordering. Every `up` hands its caller a live hold: the reserved hold is renewed when the start finishes, and if the start outlived the hold's TTL the same id is re-acquired at handoff, so a slow pull cannot return a dead hold. When the target requests GPUs, folders the service model cannot vouch for — unreadable or opted-out folders, `INVALID`/flagged ones, and folders whose *name* svcctl would refuse to manage — are additionally asked for containers directly (`docker ps` filtered by Compose's `com.docker.compose.project.working_dir` label, so a `name:` override cannot hide a holder; every absolute path form of the service root is queried, so a symlinked or relative root does not blind the sweep; `running`, `restarting` and `paused` all count), and each container is then inspected (`docker inspect`) for the GPUs it ACTUALLY holds: no GPU means no block even in an unreadable or oddly-named folder, while a real overlap blocks as `<name>(gpu-conflict)` and a container holding a grant no UUID names blocks as `<name>(unspecified-gpu)`. If a query itself fails, `up` refuses rather than reading "no output" as "nothing running"; a container whose GPU truth cannot be read blocks as `<name>(unverifiable)` — unprovable still fails closed. Every blocker in that refusal is annotated so the next move is unambiguous, in API verbs and with its reason: `(managed — <hold state> — svc_down <name>)` when the levers can stop it — `<hold state>` reads `no live holds`, `1 live hold, expires in ~30 min`, or `N live holds, earliest expires in ~M min` (`holds unknown` when the ledger cannot be read) — or `[not under the levers — ask the user; do not investigate or stop it yourself; folder <path>]` when they cannot (opted-out, unreadable, junk-named, or compose-less folders); and a running opted-in service marked `svcctl.protected` blocks as `(protected — operator-managed; ask the user)`. The classes exist so the agent learns *why* it may not touch the holder — a bare block would send it hunting on the host. Message text never names the shell tool: agents act through the API verbs alone, and every refusal carries its reason so nobody has to go hunting on the host. When one folder's containers give several reasons, the token shown is the most actionable one — `(gpu-conflict)` beats `(unspecified-gpu)` beats `(unverifiable)` — and all of them still block (every container is scanned even after one fails). `svcctl list` prints the same holders before any refusal: a trailing `GPU holders not under the levers` line with one entry per folder — `name(holds <uuid list>)`, `name(holds a GPU no UUID names)`, `name(GPU truth unreadable)`, or `name(docker query failed: <daemon line>)`, each followed by `at <folder>` — where `GPU truth unreadable` is the inspect-failure case and a failed docker query never fails `list`.

One documented limit: the exclusivity check reads compose *files*, so a running service whose GPU fields you have just removed from its file is believed. Run `svcctl down <name>` before editing a service's GPU settings. And dropping the `svcctl.include` label from a RUNNING service's file hides it from every verb except `svc_force_down` — stop it with `docker compose stop` in its folder, then restore the label or leave the stop to the human who made the edit.

## Commands

`svcctl list` (bare `status` is the same), `status <name>`, `up <name>`, `down <name>`, `renew <name> <hold>`, `release <name> <hold>`, `force-down <name>`, `refresh`. `list --json` prints one JSON array (schema: `name`, `state`, `shared`, `gpu`, `valid`, `error`, `holds`, `holds_expires`, `protected`) for scripts and agents; plain `list` stays the human view (annotates `holds=N` when nonzero). `up`, `down`, `renew` and `release` refuse on `svcctl.protected` folders — the operator's `svc_force_down` is the only lever that reaches them. In the JSON: `holds` is the live-hold count, `-1` when the holds file is unreadable — treat `-1` as *unknown and probably blocking*, never as zero; `holds_expires` is the epoch of the earliest expiry, `null` when there are no holds or they cannot be read.
`renew`/`release` also require a hold id matching `^[0-9a-f]{16}$`; like the name gate it runs before anything touches docker.
Name commands take exactly one name matching `^[A-Za-z0-9][A-Za-z0-9-]*$` that is a discovered, opted-in folder; anything else is rejected.
A folder whose compose file `docker compose config` cannot read (broken YAML, and docker's own error is shown) is listed `INVALID`
with its error and refused by `up`; every other folder keeps working.

`refresh` rewrites `/etc/OliveTin/entities/services.json` (JSON lines with `name`, `state`, `gpu`, `shared`; atomic rename; `INVALID` folders are
kept out; a failure mid-write leaves no temp file behind). A GPU-less service has `gpu: ""` in the file, shown as `gpu=-` by `list`/`status`. It runs
only when OliveTin starts and when you press **Refresh services** (or call `svc_refresh`), so after adding a folder, refresh;
the state shown in OliveTin is as of the last refresh.

## Install

### Option A: clone and run

```bash
git clone --branch v0.1.5 https://github.com/robertoetcheverryr/olivetin-levers.git
cd olivetin-levers && printf '%s\n' "45070d0644e67eeff11274009dc668d01458d26f345b63258696d588f90758b3  svcctl" "4b6d9cf162e000e4dfc148cc49b6278207c35a59f9b9c0e3d6a7dbd849026ca8  sudoers/svcapi" "f53054c9ea43473f19789c10e9b58268bc0a0237b05a61c7a0915345df483b02  olivetin/config.yaml" "d3f5e679937a585e1c2d45c1aa7fc7b1ea9ac98a6fa3f6a94386cfd8babe40e8  systemd/OliveTin.service.d/override.conf" | sha256sum -c - && sudo ./install.sh
```

Read `install.sh` first (about 40 lines). It asks for the operator password (not echoed) and generates the API keys on the host.
Re-running keeps the existing secrets (`--regen-secrets` replaces them) and the existing `/etc/OliveTin/config.yaml` (`--regen-config` overwrites an operator-edited copy). OliveTin listens on its default `0.0.0.0:1337`;
edit `listenAddressSingleHTTPFrontend` in `/etc/OliveTin/config.yaml` to change that.

### Option B: manual, one block per step

Each file is downloaded from the pinned tag and checked against its sha256 before it is installed.

1. OliveTin (checksum verified; the package does not start the service):

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://github.com/OliveTin/OliveTin/releases/download/3000.24.1/OliveTin_linux_amd64.deb && echo "6bb029bd0402fce7cc503b36563bfea0c4da96a025f5813f72f2eadfcffb40e3  OliveTin_linux_amd64.deb" | sha256sum -c - && sudo dpkg -i OliveTin_linux_amd64.deb )
```

2. User with no login shell:

```bash
id svcapi >/dev/null 2>&1 || sudo useradd --system --shell /usr/sbin/nologin svcapi
```

3. svcctl:

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.5/svcctl && echo "45070d0644e67eeff11274009dc668d01458d26f345b63258696d588f90758b3  svcctl" | sha256sum -c - && bash -n svcctl && sudo install -D -o root -g root -m 755 svcctl /srv/tools/svcctl )
```

4. sudoers (syntax-checked first):

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.5/sudoers/svcapi && echo "4b6d9cf162e000e4dfc148cc49b6278207c35a59f9b9c0e3d6a7dbd849026ca8  svcapi" | sha256sum -c - && sudo visudo -cf svcapi && sudo install -o root -g root -m 440 svcapi /etc/sudoers.d/svcapi )
```

5. OliveTin config:

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.5/olivetin/config.yaml && echo "f53054c9ea43473f19789c10e9b58268bc0a0237b05a61c7a0915345df483b02  config.yaml" | sha256sum -c - && sudo install -o root -g root -m 644 config.yaml /etc/OliveTin/config.yaml )
```

6. systemd drop-in (runs OliveTin as `svcapi`), the entities directory, and the service-root config (edit `/etc/svcctl.conf` to relocate):

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.5/systemd/OliveTin.service.d/override.conf && echo "d3f5e679937a585e1c2d45c1aa7fc7b1ea9ac98a6fa3f6a94386cfd8babe40e8  override.conf" | sha256sum -c - && sudo install -D -o root -g root -m 644 override.conf /etc/systemd/system/OliveTin.service.d/override.conf )
sudo install -d -o root -g svcapi -m 750 /etc/OliveTin/entities
sudo test -f /etc/svcctl.conf || echo 'SVCCTL_ROOT=/srv/ai' | sudo tee /etc/svcctl.conf
sudo mkdir -p "$(sudo sh -c '. /etc/svcctl.conf; printf %s "${SVCCTL_ROOT:-/srv/ai}"')"
```

7. Secrets. Unlock sudo first, so no sudo prompt appears while typing the password:

```bash
sudo -v
```

The interactive part, alone in its own subshell (writes both API keys and the argon2id hash of the password; prints nothing):

```bash
( read -r -s -p "Operator password: " p; echo; read -r -s -p "Repeat it:         " p2; echo; [ -n "$p" ] && [ "$p" = "$p2" ] || { echo "passwords differ or empty" >&2; exit 1; }; h="$(printf %s "$p" | argon2 "$(openssl rand -base64 16)" -id -t 4 -m 16 -p 6 -l 32 -e)"; printf "OLIVETIN_AGENT_KEY=%s\nOLIVETIN_OPERATOR_KEY=%s\nOLIVETIN_OPERATOR_PASSWORD_HASH=%s\n" "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" "$h" | sudo sh -c 'umask 077; cat > /etc/OliveTin/olivetin.env' )
sudo chown root:svcapi /etc/OliveTin/olivetin.env && sudo chmod 640 /etc/OliveTin/olivetin.env
```

(`sudo apt-get install -y argon2` first if the `argon2` command is missing.)

8. Start:

```bash
sudo systemctl daemon-reload
sudo systemctl enable OliveTin
sudo systemctl restart OliveTin
```

## API

Log in as `operator` in the browser, or call the API with an API key (`agent` has a key only, `operator` has both):

```bash
curl -sS -X POST "http://HOST:1337/api/StartActionAndWait" \
  -H "Authorization: Bearer *** agent key value from /etc/OliveTin/olivetin.env>" -H "Content-Type: application/json" \
  -d '{"actionId":"svc_up","arguments":[{"name":"service","value":"my-llm"}]}'
```

Action ids: `list`, `svc_status`, `svc_up`, `svc_down` (the last three take `service`), `svc_renew`/`svc_release` (take `service` and `hold`), plus `svc_refresh`. Success is `logEntry.exitCode == 0` (verified live against 3000.24.1: Bearer key runs as the apiKey user; a missing key gets `permission_denied`). The `OLIVETIN_AGENT_KEY` value lives in `/etc/OliveTin/olivetin.env` (`root:svcapi` 640). To hand an agent its key: `sudo cat /etc/OliveTin/olivetin.env > agent_key.txt` — the file then also holds the operator key and the password hash, so pass on only the `OLIVETIN_AGENT_KEY=` line, keep the operator key and hash to yourself, and delete the file when done. For a machine-readable inventory without OliveTin, `sudo svcctl list --json` over SSH is one call. An agent skill is in [skills/agent/SKILL.md](skills/agent/SKILL.md).

The web UI exists only as the login for the operator's force-stop: action **results do not render usefully there**. Read state through the API or `svcctl list --json` on the host; this repo's OliveTin is an API surface, not a dashboard.

## Holds (agent coordination)

Every `up` returns a hold — a lease that protects a service from *other agents*, never from humans. The loop:

1. `svcctl up NAME` (or `svc_up`): if stopped, starts it and reserves the hold **before** the compose call (a failed start removes that hold again); if running, adds the hold and runs `docker compose up -d --no-recreate` — that revives a half-dead stack (an exited model container beside a still-running sidecar) and never recreates a running container, so a config edit cannot cut off current holders mid-request; applying a config edit to a live stack is a deliberate `down` + `up`. The hold's clock is stamped at handoff: it is re-read under the lock and the hold is re-stamped after compose returns, so a long pull or a queue behind another start never eats the TTL you are handed (max age still caps total life from acquisition). The hold line prints right after the reserve, before compose starts: `hold <16hex>` is the first stdout line (in the API response, the first line of `logEntry.output`), and even a start OliveTin kills mid-pull shows its id in the action log.
2. **Renew before every round of calls** to the service (`svc_renew NAME HOLD`): renewal is triggered by usage, never by watching a clock. TTL (default 1800s) is crash insurance, not a schedule.
3. `svc_renew` past `SVCCTL_HOLD_MAX_AGE` (default 6h since acquisition) refuses: long work releases and re-acquires, so continued residency is a decision, not an accident. A hold can never *outlive* the max age — renewals stop being able to push the expiry past it — so around the 6h mark an idle hold simply expires first and its `renew` fails with "unknown or expired": either way the answer is re-acquire, never extend.
4. Done: `svc_release NAME HOLD`. Releasing stops nothing — the service stays up warm; nothing should ever be brought down except to free its GPU for something else. Releasing an id that is not in the ledger (typo, expired) fails visibly; it never reports a silent success.
5. `down NAME` refuses while ANY unexpired hold exists, naming the count and when the earliest one expires (later holders can renew past that; the waiting agent retries after it). `svcctl force-down NAME` / the `svc_force_down` action pierces holds, clears them (replacing even an unreadable holds file), and is restricted to the operators usergroup by ACL — the agents key cannot force past another agent's work. Multiple holds per service coexist (one per conversation); one holder releasing never disturbs the others.

Holds are coordination for well-behaved clients, nothing more: humans with shell access, and anything using docker directly, bypass them by design; the GPU exclusivity sweep (which reads daemon truth) remains the hard boundary, so a human container started outside svcctl still refuses agent starts. The ledger says nothing about the container either: a human `docker stop` of a held service leaves the holds file untouched, so `renew` keeps succeeding against a stopped service — when the service itself stops answering, treat your hold as spent (release it if the id still lives) and re-acquire after the next `up`. Holds live in `/run/svcctl/holds/` and die with a reboot while restart-policy containers come back unheld — a failed `renew` therefore means "acquire again", never "assume it is still mine"; `svcctl refresh` also prunes hold files of folders that no longer exist, so a deleted service never haunts its name successor. Agents that sequence several services should do it with as few GPU swaps as possible, and when free to choose, end on the one most likely to be reused.

## Security notes

OliveTin runs as `svcapi` and can only run `/srv/tools/svcctl` through sudo. Per-user action reach is enforced by ACLs: `authRequireGuestsToLogin: true` forces OliveTin's default permissions to deny, so an action runs only for usergroups named in an ACL listed on that action; `svc_force_down` lists only the operators ACL, which is what keeps the agents key from forcing past holds. The sudoers wildcards are safe because:
svcctl accepts exactly one validated name that must be a discovered folder and rejects everything else before docker is touched;
OliveTin runs it from an argv list (no shell) with the name taken from an entity dropdown it validates; and `/srv/tools` is
root-owned, so `svcapi` cannot replace the script. The service root (default `/srv/ai`) must stay root-writable only, since compose runs as root there.
Secrets live only in `/etc/OliveTin/olivetin.env` (`root:svcapi` 640). OliveTin's API has no TLS: keep it on a trusted network.

## Test

`bash tests/check.sh` is the offline self-check: a fake docker and nvidia-smi, no root, Docker or GPU needed.
CI (badge above) runs on every push and pull request: `shellcheck`, `bash -n`, and a `visudo -cf` check of the
sudoers file, the self-check in Debian 13 and Ubuntu 24.04 containers as root and as an unprivileged user, an
end-to-end pass against real Docker Compose v2 on a GPU-less runner (start, state, refresh, stop; every pinned and unpinned GPU
shape parsed from real `compose config` output; two services pinned to one UUID proven unable to both start; the fail-closed
docker query proven to refuse; a broken compose folder surfacing as `INVALID` without touching the others), and a gate that pairs each of the four installed files' current sha256 with
the name it is pinned under in the commands above (the OliveTin package sha256 is pinned in the README but only
its release URL is checked to exist). All actions and images CI uses are pinned to commit SHAs and digests.

Tested locally with real hardware, and with the GPU faked on GitHub CI: `tests/ci_battery.sh` is the battery that runs
the whole CI gate set against a real Docker daemon on a local GPU test server — with a `nvidia-smi` shim so the
CI-parity gate reproduces the runner's GPU-less view byte for byte, plus one gate with the shim off that asserts
the real-GPU truth only a GPU host can give: real `nvidia-smi` UUID resolution, the single-GPU `gpus: all`
exception resolving to the actual UUID, a started container's injected-device claim read back from `docker
inspect`, and two services proven unable to both hold that same real GPU. The corresponding GitHub CI step is an
explicit skip (the runner has no GPU); the fake in CI is visible, never silent.

## Known unverified

Not covered anywhere yet: `install.sh` end to end (needs systemd, which GitHub runners do
not provide); the live OliveTin items listed at the top of `config.yaml`. Covered only by the local GPU battery,
not by GitHub CI (runners carry no GPU): the real `nvidia-smi` and the NVIDIA container runtime.

MIT licensed.
