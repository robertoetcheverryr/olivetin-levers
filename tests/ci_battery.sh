#!/usr/bin/env bash
# Battery for ai-sandbox00 (real docker daemon, unprivileged user).
# Mirrors .github/workflows/ci.yml jobs: self-check (unpriv + root-in-container),
# e2e-compose (real compose), lint (shellcheck container), sudoers (visudo),
# readme-pins logic (local recompute + README pin check).
# Usage: bash ci_battery.sh <repo_dir>   — exits 0 only if every gate is green.
set -uo pipefail
REPO="$1"
IM_DEBIAN="debian@sha256:faa19aad47c2bab02ff384beff2e98af8a452d6a089015a639b502e123d48979"   # trixie-slim (CI pin)
IM_UBUNTU="ubuntu@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09"   # 24.04 (CI pin)
IM_SHELLCHECK="koalaman/shellcheck-alpine@sha256:267bcb337f0fc1ff95b8670ee44fe9bfcb0306a922fadbdf5d54df094a0060ac"
IM_BUSYBOX="busybox@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5"
fail=0
gate() { local name="$1"; shift; if "$@"; then echo "GREEN: $name"; else echo "RED:   $name"; fail=$((fail+1)); fi; }

cd "$REPO" || exit 1
REPO="$(pwd)"
PARENT="$(dirname "$REPO")"
mkdir -p "$PARENT/bat_tmp"
export TMPDIR="$PARENT/bat_tmp"
echo "== tree HEAD =="; git log --oneline -1 2>/dev/null || echo "(no git in battery dir)"

# 0. pull every pinned image once (fail fast before the gates)
gate "images: pull pinned" docker pull -q "$IM_DEBIAN" && docker pull -q "$IM_UBUNTU" && docker pull -q "$IM_SHELLCHECK" && docker pull -q "$IM_BUSYBOX"

# 1. self-check, unprivileged (this user == CI's tester identity)
gate "self-check: unprivileged" bash -c 'bash tests/check.sh'

# 2. self-check, root, inside pinned debian container (repo read-only; all scratch container-local)
gate "self-check: root in debian" docker run --rm --entrypoint bash -v "$REPO":/src:ro -e HOME=/tmp -u root "$IM_DEBIAN" -c 'apt-get update -qq && apt-get install -y -qq python3 >/dev/null; getent group svcapi || groupadd svcapi; cp -a /src /tmp/repo && cd /tmp/repo && HOME=/tmp bash tests/check.sh'

# 3. lint: shellcheck in pinned container, read-only mount
gate "lint: shellcheck" docker run --rm --entrypoint sh -v "$REPO":/src:ro "$IM_SHELLCHECK" -c 'shellcheck /src/svcctl /src/install.sh /src/tests/check.sh'

# 4. bash syntax gate
gate "bash -n" bash -n svcctl install.sh tests/check.sh

# 5. sudoers syntax (visudo ships with the sudo package: install it inside the pinned ubuntu image)
gate "visudo -cf" docker run --rm --entrypoint bash -v "$REPO":/src:ro "$IM_UBUNTU" -c 'apt-get update -qq >/dev/null && apt-get install -y -qq sudo >/dev/null 2>&1; visudo -cf /src/sudoers/svcapi'

# 6. readme-pins: recompute hashes on THIS tree, grep README (logic of the CI job, minus network)
gate "readme-pins" bash -c 'for f in svcctl sudoers/svcapi olivetin/config.yaml systemd/OliveTin.service.d/override.conf; do h="$(sha256sum "$f" | cut -d" " -f1)"; grep -q "$h  ${f##*/}" README.md || { echo "README does not pin $f by name ($h)"; exit 1; }; grep -q "$h  $f" README.md || { echo "README Option A does not pin $f by path ($h)"; exit 1; }; done'

# 7. e2e against real compose (CI step, verbatim variables and checks)
gate "e2e: real compose" bash -c '
set -euo pipefail
getent group svcapi >/dev/null || echo "battery: no svcapi group and no sudo on this box"
BB="'"$IM_BUSYBOX"'"
G=GPU-00000000-0000-0000-0000-000000000000
T="'"$PARENT"'/bat_tmp/e2e"   # under bat_tmp so the labels-scoped cleanup below can see its containers (mktemp dirs escaped the filter in the 021 run); PARENT spliced from the outer shell (single-quoted body, set -u)
rm -rf "$T"
mkdir -p "$T/ent"
for d in nogpu shrd gpu-pin gpu-env gpu-legacy gpu-cdi gpu-runtime gpu-void gpu-pin-runtime gpu-pin-cdi gpu-runt-void gpu-count gpu-nvdall gpu-nvdidx gpu-none gpu-lbl gpu-devcls gpu-voidmix swd gpu-want brk hd2; do mkdir -p "$T/ai/$d" && touch "$T/ai/$d/docker-compose.yml"; done
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n" "$BB" >"$T/ai/nogpu/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    labels: {svcctl.shared: \"true\"}\n" "$BB" >"$T/ai/shrd/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    deploy: {resources: {reservations: {devices: [{driver: nvidia, capabilities: [gpu], device_ids: [\"%s\"]}]}}}\n" "$BB" "$G" >"$T/ai/gpu-pin/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"%s\"}\n" "$BB" "$G" >"$T/ai/gpu-env/docker-compose.yml"
printf "this: is: not: valid: yaml:\n" >"$T/ai/brk/docker-compose.yml"
printf "services:\n  a:\n    image: %s\n    command: sleep 3600\n  b:\n    image: %s\n    command: sleep 3600\n" "$BB" "$BB" >"$T/ai/hd2/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    gpus: all\n" "$BB" >"$T/ai/gpu-legacy/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    devices: [\"nvidia.com/gpu=all\"]\n" "$BB" >"$T/ai/gpu-cdi/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    runtime: nvidia\n" "$BB" >"$T/ai/gpu-runtime/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"void\"}\n" "$BB" >"$T/ai/gpu-void/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    runtime: nvidia\n    environment: {NVIDIA_VISIBLE_DEVICES: \"%s\"}\n" "$BB" "$G" >"$T/ai/gpu-pin-runtime/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    devices: [\"nvidia.com/gpu=%s\"]\n" "$BB" "$G" >"$T/ai/gpu-pin-cdi/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    runtime: nvidia\n    environment: {NVIDIA_VISIBLE_DEVICES: \"void\"}\n" "$BB" >"$T/ai/gpu-runt-void/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n" "$BB" >"$T/ai/swd/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    deploy: {resources: {reservations: {devices: [{driver: nvidia, capabilities: [gpu], device_ids: [\"%s\"]}]}}}\n" "$BB" "$G" >"$T/ai/gpu-want/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    deploy: {resources: {reservations: {devices: [{driver: nvidia, count: 1, capabilities: [gpu]}]}}}\n" "$BB" >"$T/ai/gpu-count/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"all\"}\n" "$BB" >"$T/ai/gpu-nvdall/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"0\"}\n" "$BB" >"$T/ai/gpu-nvdidx/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"none\"}\n" "$BB" >"$T/ai/gpu-none/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    labels: {note: \"%s\"}\n" "$BB" "$G" >"$T/ai/gpu-lbl/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    devices: [\"/dev/nvidia0:/dev/nvidia0\"]\n" "$BB" >"$T/ai/gpu-devcls/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    gpus: all\n    environment: {NVIDIA_VISIBLE_DEVICES: \"void\"}\n" "$BB" >"$T/ai/gpu-voidmix/docker-compose.yml"
export SVCCTL_ROOT="$T/ai" SVCCTL_ENTITIES="$T/ent/services.json" SVCCTL_LOCK="$T/lock" SVCCTL_HOLDDIR="$T/holds" SVCCTL_HOLDLOCK="$T/holdlock" SVCCTL_HOLD_TTL=0
# CI parity: the ubuntu-24.04 runner has no GPU -> nvidia-smi missing -> HOST_GPUS empty.
# On a GPU host an empty output must be simulated, or the single-GPU exception resolves
# hard shapes to the REAL UUID and the "requests a GPU" INVALID assertions diverge.
mkdir -p "$T/nvgpu"
printf "#!/bin/sh\\nexit 0\\n" >"$T/nvgpu/nvidia-smi"
chmod +x "$T/nvgpu/nvidia-smi"
export PATH="$T/nvgpu:$PATH"
out="$(./svcctl list)"; echo "$out"
grep -q "brk .*INVALID: cannot read the compose file" <<<"$out" || { echo "broken folder not flagged INVALID"; exit 1; }
grep -q "nogpu" <<<"$out" || { echo "healthy services hidden by the broken folder"; exit 1; }
if ./svcctl up brk; then echo "up accepted a broken folder"; exit 1; fi
[ "$(grep -c "gpu=$G" <<<"$out")" -eq 5 ] || { echo "pinned GPU shapes failed to resolve to the UUID (want 5 lines)"; exit 1; }
for s in gpu-legacy gpu-cdi gpu-runtime gpu-count gpu-nvdall gpu-nvdidx gpu-devcls gpu-voidmix; do grep -q "$s .*INVALID: requests a GPU" <<<"$out" || { echo "$s shape not detected"; exit 1; }; done
grep -q "gpu-void .*gpu=-" <<<"$out" || { echo "NVIDIA_VISIBLE_DEVICES=void misread as a GPU request"; exit 1; }
grep -q "gpu-runt-void .*gpu=-" <<<"$out" || { echo "runtime:nvidia + void misread as a GPU request"; exit 1; }
for s in gpu-none gpu-lbl; do grep -q "$s .*gpu=-" <<<"$out" || { echo "$s misread as a GPU request"; exit 1; }; done
if ./svcctl up gpu-cdi; then echo "up admitted an unpinned GPU shape"; exit 1; fi; true
./svcctl up nogpu
./svcctl up shrd
./svcctl status nogpu | grep -q running
./svcctl refresh
grep -q "\"name\":\"nogpu\",\"state\":\"running\"" "$T/ent/services.json"
if grep -q "\"name\":\"brk\"" "$T/ent/services.json"; then echo "broken folder leaked into entities"; exit 1; fi
./svcctl down nogpu
./svcctl down shrd
./svcctl status nogpu | grep -q stopped
./svcctl up swd
chmod 000 "$T/ai/swd"
if ! ./svcctl up gpu-env; then echo "sweep: refused although the daemon shows the hidden container holds no GPU"; exit 1; fi
chmod 755 "$T/ai/swd"
(cd "$T/ai/swd" && docker compose down -v)
mkdir -p "$T/failbin"
printf "#!/bin/sh\nif [ \"\$1\" = ps ]; then echo \"boom: cannot connect to the daemon\" >&2; exit 1; fi\nexec /usr/bin/docker \"\$@\"\n" >"$T/failbin/docker"
chmod +x "$T/failbin/docker"
if out5="$(PATH="$T/failbin:$PATH" ./svcctl up gpu-pin 2>&1)"; then echo "docker query failure was not refused"; exit 1; fi
grep -q "cannot query docker" <<<"$out5" || { echo "query-failure message missing:"; echo "$out5"; exit 1; }
./svcctl up gpu-env
if out6="$(./svcctl up gpu-want 2>&1)"; then echo "two services on one GPU UUID both started"; exit 1; fi
grep -q "gpu-env" <<<"$out6" || { echo "exclusivity refusal did not name the holder:"; echo "$out6"; exit 1; }
./svcctl down gpu-env
# half-dead stack (auditor round): state() says running if ANY container lives. Make the stack
# half-dead deterministically (plain compose stop of b), then up: it must revive b via --no-recreate
# and never recreate the running a - container-id stability is the mid-request cutoff guard.
(cd "$T/ai/hd2" && docker compose up -d)   # the gate owns the half-dead setup, so start the stack outside svcctl
id_a1="$(cd "$T/ai/hd2" && docker compose ps -a -q a)"
(cd "$T/ai/hd2" && docker compose stop b)   # deterministic half-dead: a running, b exited
if ! ./svcctl up hd2 >/dev/null; then echo "half-dead hd2 was refused"; exit 1; fi
id_a2="$(cd "$T/ai/hd2" && docker compose ps -a -q a)"
[ "$id_a2" = "$id_a1" ] || { echo "revive recreated the RUNNING container (mid-request cutoff)"; exit 1; }
st_b="$(docker inspect -f "{{.State.Status}}" "$(cd "$T/ai/hd2" && docker compose ps -a -q b)")"
[ "$st_b" = running ] || { echo "half-dead stack not revived: b is $st_b"; exit 1; }
./svcctl down hd2
'

# 8. e2e on a REAL GPU host, NO shim: the GitHub runner has no GPU, so the truth this gate asserts
#    (real nvidia-smi resolution, the single-GPU exception, injected-device claims read from docker inspect,
#    conflict on a real UUID) can only be made here. Gate pinned to a single-GPU host; never touches foreign containers.
gate "e2e: real GPU host (no shim)" bash -c '
set -euo pipefail
command -v nvidia-smi >/dev/null || { echo "no nvidia-smi: this gate needs the GPU test server"; exit 1; }
GPUS="$(nvidia-smi --query-gpu=uuid --format=csv,noheader | tr -d " " | tr a-z A-Z | grep -c "^GPU-")"
[ "$GPUS" -eq 1 ] || { echo "gate pinned to a single-GPU host; found $GPUS"; exit 1; }
REAL="$(nvidia-smi --query-gpu=uuid --format=csv,noheader | tr -d " " | tr a-z A-Z | head -1)"   # svcctl normalizes UUIDs to uppercase; nvidia-smi prints lowercase
T="'"$PARENT"'/bat_tmp/realgpu"
rm -rf "$T"; mkdir -p "$T/ent"
BB=busybox@sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5
for d in ge-real gw-real gall-real; do mkdir -p "$T/ai/$d"; done
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    environment: {NVIDIA_VISIBLE_DEVICES: \"%s\"}\n" "$BB" "$REAL" >"$T/ai/ge-real/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    deploy: {resources: {reservations: {devices: [{driver: nvidia, capabilities: [gpu], device_ids: [\"%s\"]}]}}}\n" "$BB" "$REAL" >"$T/ai/gw-real/docker-compose.yml"
printf "services:\n  app:\n    image: %s\n    command: sleep 3600\n    gpus: all\n" "$BB" >"$T/ai/gall-real/docker-compose.yml"
export SVCCTL_ROOT="$T/ai" SVCCTL_ENTITIES="$T/ent/services.json" SVCCTL_LOCK="$T/lock" SVCCTL_HOLDDIR="$T/holds" SVCCTL_HOLDLOCK="$T/holdlock" SVCCTL_HOLD_TTL=0
out="$(./svcctl list)"; echo "$out"
# real nvidia-smi: the single-GPU exception resolves gpus:all to the REAL UUID, and the pin is already canonical
grep -q "ge-real .*gpu=$REAL" <<<"$out" || { echo "real-UUID pin did not resolve"; exit 1; }
grep -q "gall-real .*gpu=$REAL" <<<"$out" || { echo "gpus:all did not resolve to the real host GPU via real nvidia-smi"; exit 1; }
./svcctl up ge-real
docker inspect "$(docker ps -q --filter "label=com.docker.compose.project.working_dir=$T/ai/ge-real" | head -1)" | grep -qi "NVIDIA_VISIBLE_DEVICES=$REAL" || { echo "started container carries no NVIDIA_VISIBLE_DEVICES claim"; exit 1; }
# real conflict on the real UUID: both the pinned rival and the unpinned gpus:all request are refused, naming the holder
if out7="$(./svcctl up gw-real 2>&1)"; then echo "pinned rival started on the busy real GPU"; exit 1; fi
grep -q "ge-real" <<<"$out7" || { echo "rival refusal did not name the holder:"; echo "$out7"; exit 1; }
if out8="$(./svcctl up gall-real 2>&1)"; then echo "gpus:all started on the busy real GPU"; exit 1; fi
grep -q "ge-real" <<<"$out8" || { echo "gpus:all refusal did not name the holder:"; echo "$out8"; exit 1; }
./svcctl down ge-real
(cd "$T/ai/ge-real" && docker compose down -v)
'

# cleanup: remove any compose leftovers belonging to this battery's scratch tree (no force, prefix on the
# working_dir label). Compose v2 writes project.working_dir; the v1-era project_directory key matched nothing in the 021 run.
docker ps -a --format '{{.Names}}|{{index .Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null | grep -F "|$PARENT/bat_tmp/" | cut -d'|' -f1 | while read -r n; do docker rm -f "$n" >/dev/null 2>&1 || true; done

echo "== RESULT: $fail gate(s) red =="
[ "$fail" -eq 0 ]
