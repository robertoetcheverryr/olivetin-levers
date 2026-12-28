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

- `svcctl.exclude: "true"`: never managed — not listed, never started or stopped, no entity. Its *containers* are still asked which GPUs they actually hold before a GPU start (a real GPU inside an excluded folder still blocks); a GPU-less container, like a reverse proxy, never blocks.
- `svcctl.shared: "true"`: may run on the same GPU as other shared services.

If any service of a compose file has the label, the whole folder does. See [examples/compose](examples/compose).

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
`docker compose stop`, never `down`. Starts take a single system lock (`/run/lock/svcctl.lock`) from the exclusivity check
through `up -d`, so two simultaneous starts of one GPU can never both pass; `down` deliberately takes no lock so it is never
blocked behind a long image pull. When the target requests GPUs, folders the service model cannot vouch for — unreadable ones, `INVALID`/flagged ones, folders excluded after start, and folders whose *name* svcctl would refuse to manage — are additionally asked for containers directly (`docker ps` filtered by Compose's `com.docker.compose.project.working_dir` label, so a `name:` override cannot hide a holder; every absolute path form of the service root is queried, so a symlinked or relative root does not blind the sweep; `running`, `restarting` and `paused` all count), and each container is then inspected (`docker inspect`) for the GPUs it ACTUALLY holds: no GPU means no block even in an unreadable or oddly-named folder, while a real overlap blocks as `<name>(gpu-conflict)` and a container holding a grant no UUID names blocks as `<name>(unspecified-gpu)`. If a query itself fails, `up` refuses rather than reading "no output" as "nothing running"; a container whose GPU truth cannot be read blocks as `<name>(unverifiable)` — unprovable still fails closed.

One documented limit: the exclusivity check reads compose *files*, so a running service whose GPU fields you have just removed from its file is believed. Run `svcctl down <name>` before editing a service's GPU settings.

## Commands

`svcctl list` (bare `status` is the same), `status <name>`, `up <name>`, `down <name>`, `refresh`. `list --json` prints one JSON array (schema: `name`, `state`, `shared`, `gpu`, `valid`, `error`) for scripts and agents; plain `list` stays the human view.
Name commands take exactly one name matching `^[A-Za-z0-9][A-Za-z0-9-]*$` that is a discovered, non-excluded folder; anything else is rejected.
A folder whose compose file `docker compose config` cannot read (broken YAML, and docker's own error is shown) is listed `INVALID`
with its error and refused by `up`; every other folder keeps working.

`refresh` rewrites `/etc/OliveTin/entities/services.json` (JSON lines with `name`, `state`, `gpu`, `shared`; atomic rename; `INVALID` folders are
kept out; a failure mid-write leaves no temp file behind). A GPU-less service has `gpu: ""` in the file, shown as `gpu=-` by `list`/`status`. It runs
only when OliveTin starts and when you press **Refresh services** (or call `svc_refresh`), so after adding a folder, refresh;
the state shown in OliveTin is as of the last refresh.

## Install

### Option A: clone and run

```bash
git clone --branch v0.1.3 https://github.com/robertoetcheverryr/olivetin-levers.git
cd olivetin-levers && printf '%s\n' "16844336ae77ca4048d8c2fe128cc420bc8082b37278c7f7aed53f037136c073  svcctl" "1219929a8de49051a12c7fdb74dd37777700b7675c1758bf591fc91107df0cfc  sudoers/svcapi" "6b2b37c8721b29f2039623e856e13463ac7c4cd31f00f77ade45e054b9aeb54f  olivetin/config.yaml" "d3f5e679937a585e1c2d45c1aa7fc7b1ea9ac98a6fa3f6a94386cfd8babe40e8  systemd/OliveTin.service.d/override.conf" | sha256sum -c - && sudo ./install.sh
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
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.3/svcctl && echo "16844336ae77ca4048d8c2fe128cc420bc8082b37278c7f7aed53f037136c073  svcctl" | sha256sum -c - && bash -n svcctl && sudo install -D -o root -g root -m 755 svcctl /srv/tools/svcctl )
```

4. sudoers (syntax-checked first):

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.3/sudoers/svcapi && echo "1219929a8de49051a12c7fdb74dd37777700b7675c1758bf591fc91107df0cfc  svcapi" | sha256sum -c - && sudo visudo -cf svcapi && sudo install -o root -g root -m 440 svcapi /etc/sudoers.d/svcapi )
```

5. OliveTin config:

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.3/olivetin/config.yaml && echo "6b2b37c8721b29f2039623e856e13463ac7c4cd31f00f77ade45e054b9aeb54f  config.yaml" | sha256sum -c - && sudo install -o root -g root -m 644 config.yaml /etc/OliveTin/config.yaml )
```

6. systemd drop-in (runs OliveTin as `svcapi`), the entities directory, and the service-root config (edit `/etc/svcctl.conf` to relocate):

```bash
( cd "$(mktemp -d)" && curl -fsSLO https://raw.githubusercontent.com/robertoetcheverryr/olivetin-levers/v0.1.3/systemd/OliveTin.service.d/override.conf && echo "d3f5e679937a585e1c2d45c1aa7fc7b1ea9ac98a6fa3f6a94386cfd8babe40e8  override.conf" | sha256sum -c - && sudo install -D -o root -g root -m 644 override.conf /etc/systemd/system/OliveTin.service.d/override.conf )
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
( read -r -s -p "Operator password: " p; echo; read -r -s -p "Repeat it:         " p2; echo; [ -n "$p" ] && [ "$p" = "$p2" ] || { echo "passwords differ or empty" >&2; exit 1; }; h="$(printf %s "$p" | argon2 "$(openssl rand -base64 16)" -id -t 4 -m 16 -p 6 -l 32 -e)"; printf "OLIVETIN_HERMES_KEY=%s\nOLIVETIN_OPERATOR_KEY=%s\nOLIVETIN_OPERATOR_PASSWORD_HASH=%s\n" "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" "$h" | sudo sh -c 'umask 077; cat > /etc/OliveTin/olivetin.env' )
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

Log in as `operator` in the browser, or call the API with an API key (`hermes` has a key only, `operator` has both):

```bash
curl -sS -X POST "http://HOST:1337/api/StartActionAndWait" \
  -H "Authorization: Bearer YOUR_API_KEY" -H "Content-Type: application/json" \
  -d '{"actionId":"svc_up","arguments":[{"name":"service","value":"my-llm"}]}'
```

Action ids: `list`, `svc_status`, `svc_up`, `svc_down` (the last three take `service`), plus `svc_refresh`. Success is `logEntry.exitCode == 0` (verified live against 3000.24.1: Bearer key runs as `hermes`; a missing key gets `permission_denied`). The `hermes` key value lives in `/etc/OliveTin/olivetin.env` (`root:svcapi` 640). For a machine-readable inventory without OliveTin, `sudo svcctl list --json` over SSH is one call. An agent skill is in [skills/hermes/SKILL.md](skills/hermes/SKILL.md).

## Security notes

OliveTin runs as `svcapi` and can only run `/srv/tools/svcctl` through sudo. The sudoers wildcards are safe because:
svcctl accepts exactly one validated name that must be a discovered folder and rejects everything else before docker is touched;
OliveTin runs it from an argv list (no shell) with the name taken from an entity dropdown it validates; and `/srv/tools` is
root-owned, so `svcapi` cannot replace the script. The service root (default `/srv/ai`) must stay root-writable only, since compose runs as root there.
Secrets live only in `/etc/OliveTin/olivetin.env` (`root:svcapi` 640). OliveTin's API has no TLS: keep it on a trusted network.

## Test

`bash tests/check.sh` is the offline self-check: a fake docker and nvidia-smi, no root, Docker or GPU needed.
CI (badge above) runs on every push and pull request: `shellcheck`, `bash -n`, and a `visudo -cf` check of the
sudoers file, the self-check in Debian 13 and Ubuntu 24.04 containers as root and as an unprivileged user, an
end-to-end pass against real Docker Compose v2 (start, state, refresh, stop; every pinned and unpinned GPU
shape parsed from real `compose config` output; two services pinned to one UUID proven unable to both start; the fail-closed
docker query proven to refuse; a broken compose folder surfacing as `INVALID` without touching the others), and a gate that pairs each of the four installed files' current sha256 with
the name it is pinned under in the commands above (the OliveTin package sha256 is pinned in the README but only
its release URL is checked to exist). All actions and images CI uses are pinned to commit SHAs and digests.

## Known unverified

Not covered by CI: the real `nvidia-smi` and the NVIDIA container runtime (the self-check fakes them and the
end-to-end job never starts a GPU container); `install.sh` end to end (needs systemd, which GitHub runners do
not provide); the live OliveTin items listed at the top of `config.yaml`.

MIT licensed.
