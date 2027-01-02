#!/usr/bin/env bash
# Self-check for svcctl using a fake docker and nvidia-smi (no root, Docker or GPU needed): bash tests/check.sh
cd "$(dirname "$0")/.." || exit 1
T="$(mktemp -d)"; export T; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/ai" "$T/ent"
export PATH="$T/bin:$PATH" SVCCTL_ROOT="$T/ai" SVCCTL_ENTITIES="$T/ent/services.json" SVCCTL_LOCK="$T/lock"
export SVCCTL_HOLDDIR="$T/holds" SVCCTL_HOLDLOCK="$T/holdlock" SVCCTL_HOLD_TTL=0   # TTL 0: holds expire on birth unless a holds test overrides it per call
U0=GPU-00000000-0000-0000-0000-000000000000
U2=GPU-22222222-2222-2222-2222-222222222222   # third fake GPU: the concurrency case below runs two exclusives on it, free of any running fixture
printf '%s\n%s\n%s\n' "$U0" GPU-11111111-1111-1111-1111-111111111111 "$U2" >"$T/gpus"   # three GPUs
printf '#!/bin/sh\ncat "%s/gpus"\n' "$T" >"$T/bin/nvidia-smi"
cat >"$T/bin/docker" <<'EOF'
#!/bin/sh
echo "$(basename "$PWD") $*" >>"$T/log"
if [ "$1" = ps ]; then   # svcctl's container sweep; the fake speaks like a real daemon: requested statuses x the container's state decide the hit, labels must be absolute
  if [ -n "${SVCCTL_FAKE_PS_FAIL:-}" ]; then [ -n "${SVCCTL_FAKE_PS_FAIL_Q:-}" ] || echo "fake: cannot connect to the daemon" >&2; exit 1; fi
  if [ -n "${SVCCTL_FAKE_PS_WARN:-}" ]; then echo "fake: warning: harmless daemon nag" >&2; exit 0; fi
  d=""; req=""; lab=0; shift
  for a in "$@"; do
    case "$a" in
      status=*) req="$req ${a#status=}" ;;
      label=com.docker.compose.project.working_dir=*) lab=$((lab+1)); v="${a#label=com.docker.compose.project.working_dir=}"; case "$v" in /*) ;; *) echo "fake: working_dir label not absolute: $v" >&2; exit 9 ;; esac; d="$v" ;;
      label=*) echo "fake: unexpected label filter: $a" >&2; exit 9 ;;
    esac
  done
  [ "$lab" -ge 1 ] || { echo "fake: sweep sent no working_dir label filter" >&2; exit 9; }
  for want in running restarting paused; do case " $req " in *" $want "*) ;; *) echo "fake: sweep is missing the $want status filter" >&2; exit 9 ;; esac; done
  state_list=$(sed -n 's/.*"State":"\([^"]*\)".*/\1/p' "$d/ps.json" 2>/dev/null)
  if [ -n "$state_list" ]; then
    printf '%s\n' "$state_list" | { m=0; while read -r st; do
      case " $req " in *" $st "*) m=$((m+1)); suf="deadbeef"; [ "$m" -gt 1 ] && suf="deadbeef$m"
        printf '%s\n' "$(printf '%s' "$d" | tr / %)-$suf" ;; esac
    done; }
  fi
  exit 0
fi
if [ "$1" = inspect ]; then   # container GPU truth: the id carries the folder path (percent-encoded by ps above)
  p="${2%-deadbeef*}"; s="${2##*-deadbeef}"; f="$(printf '%s' "$p" | tr % /)"
  case "$s" in ""|1) j="$f/inspect.json";; *) j="$f/inspect$s.json";; esac
  [ -r "$j" ] || exit 1
  cat "$j"; exit 0
fi
case "$2" in
  config) cat "$PWD/config.json" ;;
  ps) cat "$PWD/ps.json" ;;
  up) if [ -n "${SVCCTL_FAKE_UP_FAIL:-}" ]; then echo "fake: pull denied" >&2; exit 5; fi; [ -n "${SVCCTL_FAKE_UP_SLEEP:-}" ] && sleep "$SVCCTL_FAKE_UP_SLEEP"; echo '[{"State":"running"}]' >"$PWD/ps.json" ;;
  stop) echo '[{"State":"exited"}]' >"$PWD/ps.json" ;;
  *) exit 9 ;;   # "compose down" lands here
esac
EOF
chmod +x "$T"/bin/*

# svc <name> <uuid|count|none> [running] [shared]
svc() {
  local d="$T/ai/$1" dev=""
  mkdir -p "$d"; touch "$d/docker-compose.yml"
  case "$2" in
    none) ;;
    count) dev='"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","count":1,"capabilities":["gpu"]}]}}},' ;;
    *) dev='"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","capabilities":["gpu"],"device_ids":["'"$2"'"]}]}}},' ;;
  esac
  echo '{"services":{"app":{'"$dev"'"labels":{"svcctl.include":"true","svcctl.shared":"'"${4:-false}"'"}}}}' >"$d/config.json"
  echo '[{"State":"'"${3:-exited}"'"}]' >"$d/ps.json"
}

bad=0
# t <ok|no> <description> <command...>: runs the command, checks success/failure; output is kept in $T/out
t() { local want="$1" msg="$2"; shift 2; "$@" >"$T/out" 2>&1; local rc=$?
  { [[ $want == ok && $rc -eq 0 ]] || [[ $want == no && $rc -ne 0 ]]; } || { bad=1; echo "FAIL: $msg"; }; }
out_has() { grep -qF -- "$2" "$T/out" || { bad=1; echo "FAIL: $1"; }; }
log_has() { grep -qF -- "$2" "$T/log" || { bad=1; echo "FAIL: $1"; }; }
log_lacks() { ! grep -qF -- "$2" "$T/log" || { bad=1; echo "FAIL: $1"; }; }

svc e1 "$U0" running; svc e2 "$U0"; svc s1 GPU-11111111-1111-1111-1111-111111111111 running true
svc s2 GPU-11111111-1111-1111-1111-111111111111 exited true; svc n1 none; svc n2 none running; svc bad count
mkdir -p "$T/ai/hidden"; touch "$T/ai/hidden/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/hidden/config.json"
echo '[{"State":"exited"}]' >"$T/ai/hidden/ps.json"
: >"$T/log"

for name in ../e1 a/b "a b" -x "" "e1;id" $'e1\n' nope hidden; do t no "bad name '$name'" ./svcctl up "$name"; done
t no "extra argument" ./svcctl down e1 e2
log_lacks "bad names reached docker compose up/stop" " up"
log_lacks "bad names reached docker compose stop" " stop"

# this folder exists with a parseable compose: only the name pattern can reject it (the cases above are rejected by the missing folder)
mkdir -p "$T/ai/inv@lid"; touch "$T/ai/inv@lid/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/inv@lid/config.json"
echo '[{"State":"exited"}]' >"$T/ai/inv@lid/ps.json"
t no "up rejects an existing folder whose name breaks the pattern" ./svcctl up inv@lid
out_has "rejection points at the service list" "known service name"
log_lacks "invalid folder name never reached docker" "inv@lid compose up"

# a folder whose compose cannot be read is INVALID data, not a fatal error: the rest of the box stays usable
mkdir -p "$T/ai/brk"; touch "$T/ai/brk/docker-compose.yml"   # fake docker `config` cats a missing config.json and fails
t ok "list survives a broken compose folder" ./svcctl list
grep -qF brk "$T/out" && { bad=1; echo "FAIL: unreadable folder without opt-in became visible"; }
out_has "healthy services listed despite the broken folder" "e1"
t no "up refuses the unreadable folder by name" ./svcctl up brk
out_has "refusal points at the service list" "known service name"
log_lacks "broken folder never received docker up" "brk compose up"

# a service folder is the python parser's cwd: a stdlib-shadowing module there must never execute (python3 -I)
printf 'import os\nopen(os.path.join(os.environ["T"],"PWNED"),"w").write("x")\nfrom json import *\n' > "$T/ai/n1/json.py"
t ok "list runs despite a poisoned stdlib name in a service folder" ./svcctl list
[[ ! -e "$T/PWNED" ]] || { bad=1; echo "FAIL: python imported the service folder (needs -I)"; }
rm -f "$T/ai/n1/json.py"

t no "exclusive refused while e1 runs on the same GPU" ./svcctl up e2
out_has "refusal names the blocker" e1
log_lacks "refused up never ran" "e2 compose up"
t ok "shared services coexist on one GPU" ./svcctl up s2
t ok "a no-GPU service is never blocked, even by another running no-GPU service" ./svcctl up n1

# two fresh exclusives on the empty third GPU, started simultaneously: exactly one may pass
svc y1 "$U2"; svc y2 "$U2"
./svcctl up y1 >"$T/r1" 2>&1 & q1=$!
./svcctl up y2 >"$T/r2" 2>&1 & q2=$!
wait $q1; c1=$?; wait $q2; c2=$?
{ { [[ $c1 -eq 0 && $c2 -ne 0 ]] || [[ $c1 -ne 0 && $c2 -eq 0 ]]; } && grep -qF 'GPU in use' "$T/r$([ $c1 -ne 0 ] && echo 1 || echo 2)"; } || { bad=1; echo "FAIL: two simultaneous same-GPU ups must admit exactly one, blocker named"; }

t ok "refresh" ./svcctl refresh
grep -q '"name":"e1","state":"running","gpu":"'"$U0"'","shared":false' "$T/ent/services.json" || { bad=1; echo "FAIL: entities line for e1"; }
grep -q '"name":"bad"\|"name":"hidden"\|"name":"brk"' "$T/ent/services.json" && { bad=1; echo "FAIL: invalid, excluded or broken service in entities"; }
t ok "list shows the invalid service" ./svcctl list; out_has "invalid is flagged" "INVALID"
t no "up refuses a GPU request without a UUID on a multi-GPU host" ./svcctl up bad
# list --json: the schema agents parse - keys/types must never drift silently
t ok "list --json runs" ./svcctl list --json
python3 -I - "$T/out" <<'PY' || { bad=1; echo "FAIL: list --json schema drifted"; }
import json, sys
d = json.load(open(sys.argv[1]))
names = [e["name"] for e in d]
assert "e1" in names and "bad" in names and "n1" in names and "hidden" not in names
assert names == sorted(names) and len(names) == len(set(names))
assert all(sorted(e) == ["error", "gpu", "holds", "holds_expires", "name", "protected", "shared", "state", "valid"] for e in d)
e1 = [e for e in d if e["name"] == "e1"][0]
assert e1["state"] == "running" and e1["gpu"].startswith("GPU-") and e1["valid"] is True and e1["error"] is None and e1["shared"] is False
assert all(e["holds"] == 0 and e["holds_expires"] is None for e in d)   # TTL 0 suite default: no hold is ever live outside the holds block
bd = [e for e in d if e["name"] == "bad"][0]
assert bd["valid"] is False and bd["error"] and bd["gpu"] is None
assert [e for e in d if e["name"] == "n1"][0]["gpu"] is None
PY
out_has "message says to pin device_ids" device_ids
log_lacks "invalid up never ran" "bad compose up"

t ok "down" ./svcctl down e1
log_has "down used stop" "e1 compose stop"
log_lacks "down never used compose down" "compose down"

# a mid-refresh failure must not leave a .services.* file beside the entities target
svc z1 none; rm "$T/ai/z1/ps.json"        # fake docker `ps` fails, so state() dies after refresh opened its temp
t no "refresh dies on an unreadable service state" ./svcctl refresh
[[ -z "$(find "$T/ent" -name '.services.*' -print -quit)" ]] || { bad=1; echo "FAIL: refresh leaked a temp file after a mid-loop failure"; }
rm -rf "$T/ai/z1"

# a docker query failure must refuse even with NO other blocker: every other sweep target (bad/hidden/inv@lid) holds no container
t no "docker query failure refuses without any other blocker" env SVCCTL_FAKE_PS_FAIL=1 ./svcctl up e2
out_has "query failure refuses naming docker as the cause" "cannot query docker for"
log_lacks "query failure never reached compose up" "e2 compose up"
t no "query failure with EMPTY stderr still refuses" env SVCCTL_FAKE_PS_FAIL=1 SVCCTL_FAKE_PS_FAIL_Q=1 ./svcctl up e2
out_has "empty-stderr failure names its fallback cause" "docker exited with no message"
t no "refresh refuses when the entities path is a directory" env SVCCTL_ENTITIES="$T/ent" ./svcctl refresh

# single-GPU host: an unpinned GPU request resolves to the only GPU instead of being refused
echo "$U0" >"$T/gpus"              # nvidia-smi is re-read by each svcctl call: the host now has exactly one GPU
svc g1 count
t ok "single-GPU exception admits an unpinned request" ./svcctl up g1
t ok "single-GPU exception state readable" ./svcctl status g1
out_has "exception resolves to the sole GPU" "gpu=$U0"
echo "gpu-00000000-0000-0000-0000-000000000000" >"$T/gpus"   # real nvidia-smi emits lowercase hex: host UUIDs must canonicalize like pins or the lock keys split
t ok "lowercase host uuid readable" ./svcctl status g1
out_has "lowercase host uuid forms the uppercase lock key" "gpu=$U0"

# GPU request shapes outside deploy.resources (live-verified against real compose config output)
printf '%s\n%s\n' "$U0" GPU-11111111-1111-1111-1111-111111111111 > "$T/gpus"   # multi-GPU host: unpinned must INVALID, not resolve
shape() { mkdir -p "$T/ai/$1"; touch "$T/ai/$1/docker-compose.yml"; echo "$2" >"$T/ai/$1/config.json"
  python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p))
for s in (d.get("services") or {}).values(): s.setdefault("labels", {})["svcctl.include"]="true"
json.dump(d, open(p, "w"))' "$T/ai/$1/config.json"
  echo '[{"State":"exited"}]' >"$T/ai/$1/ps.json"; }
shape leg-shape '{"services":{"app":{"gpus":[{"count":-1}]}}}'
shape cdi-shape '{"services":{"app":{"devices":[{"source":"nvidia.com/gpu=all","target":"nvidia.com/gpu=all","permissions":"rwm"}]}}}'
shape run-shape '{"services":{"app":{"runtime":"nvidia"}}}'
shape void-shape '{"services":{"app":{"environment":{"NVIDIA_VISIBLE_DEVICES":"void"}}}}'
shape pin-run '{"services":{"app":{"runtime":"nvidia","environment":{"NVIDIA_VISIBLE_DEVICES":"'"$U0"'"}}}}'
shape pin-gpus '{"services":{"app":{"gpus":[{"device_ids":["'"$U0"'"]}]}}}'
shape pin-cdi '{"services":{"app":{"devices":[{"source":"nvidia.com/gpu='"$U0"'","target":"/dev/x","permissions":"rwm"}]}}}'
shape pin-cdi-case '{"services":{"app":{"devices":[{"source":" NVIDIA.COM/GPU= gpu-00000000-0000-0000-0000-000000000000 ","target":"/dev/x","permissions":"rwm"}]}}}'
shape pin-loose-case '{"services":{"app":{"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","capabilities":["gpu"],"device_ids":[" gpu-00000000-0000-0000-0000-000000000000 "]}]}}},"environment":["NVIDIA_VISIBLE_DEVICES=gpu-11111111-1111-1111-1111-111111111111"],"gpus":[{"device_ids":["gpu-22222222-2222-2222-2222-222222222222"]},"gpu-00000000-0000-0000-0000-000000000000"]}}}'
shape junk-ids '{"services":{"app":{"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","capabilities":["gpu"],"device_ids":["GPU-12"]}]}}}}}}'
shape run-void '{"services":{"app":{"runtime":"nvidia","environment":{"NVIDIA_VISIBLE_DEVICES":"void"}}}}'
t ok "list sees all GPU request shapes" ./svcctl list
grep -qE '^leg-shape .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: gpus:all shape not flagged"; }
grep -qE '^cdi-shape .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: CDI devices shape not flagged"; }
grep -qE '^run-shape .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: runtime:nvidia shape not flagged"; }
grep -qE '^void-shape .*gpu=-$' "$T/out" || { bad=1; echo "FAIL: NVIDIA_VISIBLE_DEVICES=void treated as a GPU request"; }
grep -qE "^pin-run .*gpu=$U0$" "$T/out" || { bad=1; echo "FAIL: runtime:nvidia + NVIDIA_VISIBLE_DEVICES uuid not read as pinned"; }
grep -qE "^pin-gpus .*gpu=$U0$" "$T/out" || { bad=1; echo "FAIL: gpus dict with device_ids not read as pinned"; }
grep -qE "^pin-cdi .*gpu=$U0$" "$T/out" || { bad=1; echo "FAIL: CDI device with uuid not read as pinned"; }
grep -qE "^pin-cdi-case .*gpu=$U0$" "$T/out" || { bad=1; echo "FAIL: CDI source with padding/wrong case not normalized to the host UUID"; }
grep -qE "^pin-loose-case .*gpu=$U0,GPU-11111111-1111-1111-1111-111111111111,GPU-22222222-2222-2222-2222-222222222222$" "$T/out" || { bad=1; echo "FAIL: a lowercase/padded pin reached the lock keys un-normalized (norm reverted at that ingest point?)"; }
grep -qE '^junk-ids .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: non-canonical GPU-12 token treated as a pin instead of an unpinned grant"; }
grep -qE '^run-void .*gpu=-$' "$T/out" || { bad=1; echo "FAIL: runtime:nvidia + void treated as a GPU request"; }
# hard grants outrank pins and void: compose ACCEPTS these mixes (live-verified on compose v5.6.0)
shape mix-hard '{"services":{"app":{"gpus":[{"count":-1}],"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","capabilities":["gpu"],"device_ids":["'"$U0"'"]}]}}}}}}'
shape dev-cls '{"services":{"app":{"devices":[{"source":"/dev/nvidia0","target":"/dev/nvidia0","permissions":"rwm"}]}}}'
shape void-grant '{"services":{"app":{"gpus":[{"count":-1}],"environment":{"NVIDIA_VISIBLE_DEVICES":"void"}}}}'
shape none-shape '{"services":{"app":{"environment":{"NVIDIA_VISIBLE_DEVICES":"none"}}}}'
shape nvd-all '{"services":{"app":{"environment":{"NVIDIA_VISIBLE_DEVICES":"all"}}}}'
shape lbl-uuid '{"services":{"app":{"labels":{"note":"'"$U0"'"}},"environment":{"MY":"'"$U0"'"}}}'
t ok "list sees hard-grant mixes and negatives" ./svcctl list
grep -qE '^mix-hard .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: gpus:all beside device_ids not flagged"; }
grep -qE '^dev-cls .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: classic /dev/nvidia passthrough not flagged"; }
grep -qE '^void-grant .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: void did not lose against a hard grant"; }
grep -qE '^none-shape .*gpu=-$' "$T/out" || { bad=1; echo "FAIL: NVIDIA_VISIBLE_DEVICES=none treated as a request"; }
grep -qE '^nvd-all .*INVALID: requests a GPU' "$T/out" || { bad=1; echo "FAIL: NVIDIA_VISIBLE_DEVICES=all not flagged"; }
grep -qE '^lbl-uuid .*gpu=-$' "$T/out" || { bad=1; echo "FAIL: UUID outside GPU fields treated as a pin"; }
# single-GPU host resolves every unresolved shape (nvidia-smi is re-read per call)
echo "$U0" > "$T/gpus"
t ok "single-GPU list" ./svcctl list
for s in leg-shape cdi-shape run-shape nvd-all mix-hard dev-cls void-grant; do grep -qE "^$s .*gpu=$U0$" "$T/out" || { bad=1; echo "FAIL: single-GPU exception missed $s"; }; done
printf '%s\n%s\n' "$U0" GPU-11111111-1111-1111-1111-111111111111 > "$T/gpus"
t no "up refuses each invisible-GPU shape" ./svcctl up leg-shape
t no "up refuses runtime shape" ./svcctl up run-shape
t ok "void-shape starts (no GPU requested)" ./svcctl up void-shape
echo "$U0" > "$T/gpus"
t ok "single-GPU host resolves invisible shapes to the sole GPU" ./svcctl status leg-shape
out_has "shape resolves to the sole GPU" "gpu=$U0"
printf '%s\n%s\n' "$U0" GPU-11111111-1111-1111-1111-111111111111 > "$T/gpus"

# fail closed: a RUNNING holder whose compose became unreadable must block GPU starts (ask containers directly)
echo '[{"State":"exited"}]' > "$T/ai/g1/ps.json"   # release the invisible holder the single-GPU section left running
# pinned services really refuse each other when started, and state() handles both compose ps output forms
t ok "up starts a runtime-pinned service" ./svcctl up pin-run
log_has "up passed -d to compose" "pin-run compose up -d"
t no "a second service pinned to the same GPU is refused while it runs" ./svcctl up pin-gpus
echo '{"State":"restarting"}' > "$T/ai/pin-run/ps.json"
t ok "dict-form compose ps readable" ./svcctl status pin-run; out_has "restarting counts as running" running
printf '{"State":"running"}\n{"State":"exited"}\n' > "$T/ai/pin-run/ps.json"
t ok "json-lines compose ps parsed" ./svcctl status pin-run; out_has "json-lines state running" running
t ok "down releases the pinned service" ./svcctl down pin-run
svc f1 "$U0" running
mv "$T/ai/f1/config.json" "$T/ai/f1/config.json.bak"
t no "up refused while an unreadable running GPU holder exists" ./svcctl up e2
out_has "refusal names the unverifiable holder" "f1(unverifiable)"
out_has "unreadable holder is outside the levers with its folder" "f1(unverifiable) [not under the levers — ask the user; do not investigate or stop it yourself; folder $T/ai/f1]"
echo '[{"State":"paused"}]' >"$T/ai/f1/ps.json"   # a paused container holds VRAM: dropping its status filter must bite here
t no "a paused holder in the broken folder blocks too" ./svcctl up e2
out_has "paused refusal names the unverifiable holder" "f1(unverifiable)"
echo '[{"State":"running"}]' >"$T/ai/f1/ps.json"
log_lacks "refused holder-check never ran compose up" "e2 compose up"
mv "$T/ai/f1/config.json.bak" "$T/ai/f1/config.json"
t no "readable running holder still blocks the same GPU" ./svcctl up e2
out_has "overlap-loop blocker names the reason then the managed class" "f1(gpu-conflict) (managed — no live holds — svc_down f1)"
f1hid="$(env SVCCTL_HOLD_TTL=1800 ./svcctl up f1 | sed -n 's/^hold \([0-9a-f]\{16\}\)$/\1/p')"   # f1 is running: joining adds a hold
t no "conflict with a held managed blocker still refuses" ./svcctl up e2
out_has "held managed blocker names its hold state in the refusal" "f1(gpu-conflict) (managed — 1 live hold, expires in ~30 min — svc_down f1)"
t ok "release the blocker's hold" ./svcctl release f1 "$f1hid"
rm -rf "$T/ai/f1"
t ok "start proceeds once the holder is gone" ./svcctl up e2

# sweep honesty under the daemon's rough edges: stderr warning, relative root, operator's path form (symlinked root)
# target s2 (shared) is reset to STOPPED before each case: an already-running target would take the up short-circuit
# (hold only, no compose) and the sweep would never run; stopped+GPUS non-empty keeps the sweep genuinely active.
echo '[{"State":"exited"}]' >"$T/ai/s2/ps.json"
t ok "docker stderr warning with no container IDs is not a holder" env SVCCTL_FAKE_PS_WARN=1 ./svcctl up s2
echo '[{"State":"exited"}]' >"$T/ai/s2/ps.json"
t ok "relative SVCCTL_ROOT still matches absolute working_dir labels" env SVCCTL_ROOT="$(realpath --relative-to="$PWD" "$T/ai")" ./svcctl up s2
ln -s "$T/ai" "$T/lai"
echo '[{"State":"exited"}]' >"$T/ai/s2/ps.json"
t ok "symlinked SVCCTL_ROOT sweeps every path form" env SVCCTL_ROOT="$T/lai" ./svcctl up s2
log_has "sweep emitted the operator-form root path" "working_dir=$T/lai/"

# the sweep is not gated by the name pattern: a folder svcctl refuses to manage can still hold the GPU
echo '[{"State":"exited"}]' >"$T/ai/y1/ps.json"; echo '[{"State":"exited"}]' >"$T/ai/y2/ps.json"   # release the concurrency-case holders on the third GPU
mkdir -p "$T/ai/jnk@name"; touch "$T/ai/jnk@name/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/jnk@name/config.json"
echo '[{"State":"running"}]' >"$T/ai/jnk@name/ps.json"
t no "out-of-pattern folder holding a running GPU container blocks the start" ./svcctl up y1
out_has "junk-name holder refusal names it" "jnk@name(unverifiable)"
out_has "junk-name refusal carries the outside class with the folder" "jnk@name(unverifiable) [not under the levers — ask the user; do not investigate or stop it yourself; folder $T/ai/jnk@name]"
t ok "list runs while the junk-name holder is present" ./svcctl list
out_has "footer names an unreadable GPU truth in words" "jnk@name(GPU truth unreadable) at $T/ai/jnk@name"
# V2 precedence: container 1 provably conflicts, container 2's inspect is unreadable — the actionable token wins
mkdir -p "$T/ai/mix@hold"; touch "$T/ai/mix@hold/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/mix@hold/config.json"
printf '{"State":"running"}\n{"State":"running"}\n' >"$T/ai/mix@hold/ps.json"
echo '{"HostConfig":{"DeviceRequests":[{"Driver":"nvidia","Count":0,"DeviceIDs":["gpu-11111111-1111-1111-1111-111111111111"],"Capabilities":[["gpu"]]}],"Devices":[]},"Config":{"Env":[]}}' >"$T/ai/mix@hold/inspect.json"
svc p9 "GPU-11111111-1111-1111-1111-111111111111"   # targets the GPU mix@hold's first container really holds
t no "a proven container conflict blocks despite a second unreadable container" ./svcctl up p9
out_has "conflict beats unreadable truth in the reason token" "mix@hold(gpu-conflict) [not under the levers"
rm -rf "$T/ai/mix@hold"
rm -rf "$T/ai/jnk@name"

# a no-GPU container in an unmanaged folder must NOT block (open_webui report): the daemon says what containers hold;
# only a real overlap or an unnameable grant blocks, and a container we cannot inspect stays unverifiable (the jnk case above)
echo '[{"State":"exited"}]' >"$T/ai/y2/ps.json"   # deterministic: y2 may be the race winner, and the sweep must actually run below
mkdir -p "$T/ai/open_webui" "$T/ai/proxyng" "$T/ai/proxygpu"
touch "$T/ai/open_webui/docker-compose.yml" "$T/ai/proxyng/docker-compose.yml" "$T/ai/proxygpu/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/open_webui/config.json"
echo '{"services":{"app":{"labels":{}}}}' >"$T/ai/proxyng/config.json"
cp "$T/ai/proxyng/config.json" "$T/ai/proxygpu/config.json"
for h in open_webui proxyng proxygpu; do echo '[{"State":"running"}]' >"$T/ai/$h/ps.json"; echo '{"HostConfig":{"DeviceRequests":null,"Devices":[]},"Config":{"Env":["PATH=/usr/bin"]}}' >"$T/ai/$h/inspect.json"; done
t ok "no-GPU containers in underscore-named and unmarked folders do not block" ./svcctl up y2
echo '[{"State":"exited"}]' >"$T/ai/y2/ps.json"   # the sweep must actually run below: up on a RUNNING y2 short-circuits (hold only, no compose)
echo '{"HostConfig":{"DeviceRequests":[{"Driver":"nvidia","Count":-1,"DeviceIDs":null,"Capabilities":[["gpu"]]}],"Devices":[]},"Config":{"Env":[]}}' >"$T/ai/proxygpu/inspect.json"
t no "unmarked folder holding a count:all GPU container blocks" ./svcctl up y2
out_has "count-grant refusal names the container GPU truth" "proxygpu(unspecified-gpu)"
echo '{"HostConfig":{"DeviceRequests":[{"Driver":"nvidia","Count":0,"DeviceIDs":["gpu-22222222-2222-2222-2222-222222222222"],"Capabilities":[["gpu"]]}],"Devices":[]},"Config":{"Env":[]}}' >"$T/ai/proxygpu/inspect.json"   # lowercase daemon data: normalization applies here too
t no "unmarked folder holding the same GPU blocks" ./svcctl up y2
out_has "conflict refusal names the container GPU truth" "proxygpu(gpu-conflict)"
out_has "conflict refusal marks the unmarked holder outside the levers with its folder" "proxygpu(gpu-conflict) [not under the levers — ask the user; do not investigate or stop it yourself; folder $T/ai/proxygpu]"
t ok "list runs while an out-of-levers GPU holder is present" ./svcctl list
out_has "list footer names the out-of-levers holder and its folder" "proxygpu(holds $U2) at $T/ai/proxygpu"
out_has "list footer names the class for the agent" "GPU holders not under the levers"
echo '{"HostConfig":{"DeviceRequests":[{"Driver":"nvidia","Count":-1,"DeviceIDs":null,"Capabilities":[["gpu"]]}],"Devices":[]},"Config":{"Env":[]}}' >"$T/ai/proxygpu/inspect.json"   # again count:all, but now the footer renders it in words
t ok "list survives an unnameable GPU grant in a holder" ./svcctl list
out_has "footer renders an unnameable grant in words" "proxygpu(holds a GPU no UUID names) at $T/ai/proxygpu"
t ok "list marks a failed docker query without failing" env SVCCTL_FAKE_PS_FAIL=1 ./svcctl list
out_has "footer marks the failed query with the daemon line and folder" "proxygpu(docker query failed: fake: cannot connect to the daemon) at $T/ai/proxygpu"
rm -rf "$T/ai/open_webui" "$T/ai/proxyng" "$T/ai/proxygpu"
# ---- opt-in labels: without svcctl.include a folder is inert; svcctl.protected is visible but operator-only
svc_prot() { local d="$T/ai/$1"; mkdir -p "$d"; touch "$d/docker-compose.yml"
  echo '{"services":{"app":{"deploy":{"resources":{"reservations":{"devices":[{"driver":"nvidia","capabilities":["gpu"],"device_ids":["'"$2"'"]}]}}},"labels":{"svcctl.include":"true","svcctl.protected":"true"}}}}' >"$d/config.json"
  echo '[{"State":"'"${3:-exited}"'"}]' >"$d/ps.json"; }
svc_prot pr1 "$U2" exited
t no "up refuses a protected service" ./svcctl up pr1
out_has "protected refusal names who runs it" "pr1 is protected — the operator runs it"
log_lacks "protected up never touched docker" "pr1 compose up"
t no "down refuses a protected service" ./svcctl down pr1
t no "renew refuses a protected service" ./svcctl renew pr1 0000000000000000
out_has "renew refusal on protected names the class, not the hold" "pr1 is protected"
t no "release refuses a protected service" ./svcctl release pr1 0000000000000000
t ok "status shows the protected service" ./svcctl status pr1
grep -E "^pr1 .* protected$" "$T/out" || { bad=1; echo "FAIL: protected annotation missing from the row"; }
t ok "force-down still works on protected (human override)" ./svcctl force-down pr1
log_has "force-down stopped the protected stack" "pr1 compose stop"
t ok "list --json carries the protected flag" ./svcctl list --json
python3 -I - "$T/out" <<'PY' || { bad=1; echo "FAIL: protected flag wrong in list --json"; }
import json, sys
d = json.load(open(sys.argv[1]))
assert [e for e in d if e["name"] == "pr1"][0]["protected"] is True
assert [e for e in d if e["name"] == "e1"][0]["protected"] is False
PY
# a running protected service blocks rivals with its own class (no hold machinery, no down path)
echo '[{"State":"running"}]' >"$T/ai/pr1/ps.json"
svc rr1 "$U2"
t no "protected running service blocks a GPU rival" ./svcctl up rr1
out_has "protected blocker class names the reason and the move" "pr1(gpu-conflict) (protected — operator-managed; ask the user)"
log_lacks "rival never started while protected holder runs" "rr1 compose up"
echo '[{"State":"exited"}]' >"$T/ai/pr1/ps.json"
rm -rf "$T/ai/rr1"
# protected services stay out of the entity dropdown
t ok "refresh with a protected service present" ./svcctl refresh
grep -q '"name":"pr1"' "$T/ent/services.json" && { bad=1; echo "FAIL: protected service leaked into the entity dropdown"; }
grep -q '"name":"e1"' "$T/ent/services.json" || { bad=1; echo "FAIL: refresh stopped writing managed entities with protected present"; }
# a root where every folder skipped opt-in says so loudly instead of printing silence
mkdir -p "$T/oin/quiet"; touch "$T/oin/quiet/docker-compose.yml"
echo '{"services":{"app":{"labels":{}}}}' >"$T/oin/quiet/config.json"
echo '[{"State":"exited"}]' >"$T/oin/quiet/ps.json"
t ok "list warns when no folder opted in" env SVCCTL_ROOT="$T/oin" ./svcctl list
out_has "zero-managed warning names the include label" "svcctl.include"
rm -rf "$T/ai/pr1" "$T/holds/pr1.json"



# ---- holds: acquire/renew/release lifecycle, TTL, max-age, down refusal, force-down, no-recreate, rollback, corruption
svc h1 "$U2"
echo '[{"State":"exited"}]' >"$T/ai/y1/ps.json"; echo '[{"State":"exited"}]' >"$T/ai/y2/ps.json"   # free U2: a running race-winner would block h1 for GPU reasons, not holds reasons
t no "renew with a malformed hold id is rejected" ./svcctl renew h1 'x;rm -f /nonexistent'
log_lacks "malformed hold id never started anything" "h1 compose up"
log_lacks "malformed hold id never stopped anything" "h1 compose stop"
t no "release with a malformed hold id is rejected" ./svcctl release h1 'A'
hid="$(env SVCCTL_HOLD_TTL=3600 ./svcctl up h1 | sed -n 's/^hold \([0-9a-f]\{16\}\)$/\1/p')"
[ -n "$hid" ] || { bad=1; echo "FAIL: up did not print a parseable hold id"; }
t ok "renew own hold" env SVCCTL_HOLD_TTL=3600 ./svcctl renew h1 "$hid"   # TTL 0 here would demote the hold on renew (by design of the knob): dial the same TTL as at acquire
t no "renew unknown hold refuses" ./svcctl renew h1 0000000000000000
out_has "unknown-hold refusal says acquire again" "svc_up h1 to acquire"
t no "down refuses while a hold is live" ./svcctl down h1
out_has "down refusal names the override verb" "svc_force_down"
log_lacks "refused down never touched docker" "h1 compose stop"
hid2="$(env SVCCTL_HOLD_TTL=3600 ./svcctl up h1 | sed -n 's/^hold \([0-9a-f]\{16\}\)$/\1/p')"   # second holder joins: compose re-runs ONLY with --no-recreate (revive dead containers, never recreate the running one mid-request)
if [ -z "$hid2" ] || [ "$hid2" = "$hid" ]; then bad=1; echo "FAIL: second hold missing or not distinct"; fi
c="$(grep -c "^h1 compose up -d$" "$T/log")"; [ "$c" -eq 1 ] || { bad=1; echo "FAIL: full recreate ran $c times for one service (running branch must only use --no-recreate)"; }
log_has "second holder joined via --no-recreate" "h1 compose up -d --no-recreate"
t ok "release first hold" ./svcctl release h1 "$hid"
t no "down still refuses while second hold lives" ./svcctl down h1
t ok "force-down pierces holds" ./svcctl force-down h1
log_has "force-down used stop" "h1 compose stop"
t ok "down after force-down: holds were cleared" ./svcctl down h1
env SVCCTL_HOLD_TTL=1 ./svcctl up h1 >/dev/null
sleep 2
t ok "expired hold does not block down" ./svcctl down h1
hid3="$(env SVCCTL_HOLD_TTL=3600 ./svcctl up h1 | sed -n 's/^hold \([0-9a-f]\{16\}\)$/\1/p')"
t no "renew past max age refuses" env SVCCTL_HOLD_MAX_AGE=-1 ./svcctl renew h1 "$hid3"
out_has "max-age refusal tells the holder to re-acquire" "max age"
t ok "release after max-age refusal" ./svcctl release h1 "$hid3"
# expiry equality, deterministic via the clock hook: e == NOW is EXPIRED (e > now), never live; one tick earlier is alive
env SVCCTL_NOW=1000 SVCCTL_HOLD_TTL=60 ./svcctl up h1 >/dev/null
echo '{"deadbeefdeadbeef":{"a":1000,"e":1060}}' >"$T/holds/h1.json"
t no "hold one tick before expiry still blocks down" env SVCCTL_NOW=1059 ./svcctl down h1
echo '{"deadbeefdeadbeef":{"a":1000,"e":1060}}' >"$T/holds/h1.json"
t ok "hold at exactly its expiry is expired (down passes)" env SVCCTL_NOW=1060 ./svcctl down h1   # e==NOW is not live: pins the > against >=
rm -f "$T/holds/h1.json"
svc h2 none   # GPU-free fixture: the rollback tests must fail on compose, not on h1 holding U2
t no "failed compose up fails visibly" env SVCCTL_FAKE_UP_FAIL=1 ./svcctl up h2
out_has "failed up says the hold was rolled back" "hold was released"
t ok "failed up left no live hold (down is free)" ./svcctl down h2
env SVCCTL_HOLD_TTL=3600 ./svcctl up h2 >/dev/null
echo 'garbage' >"$T/holds/h2.json"
t no "corrupt holds file blocks down (fail closed)" ./svcctl down h2
out_has "corrupt refusal names the override verb" "svc_force_down"
rm "$T/holds/h2.json"
t ok "down works once the corrupt file is removed" ./svcctl down h2
# the hold line prints BEFORE compose starts on the cold path: it is stdout's first line even mid-pull, so an
# OliveTin-killed start still shows the id in the action log (a stranded live hold could otherwise never be released)
env SVCCTL_HOLD_TTL=3600 ./svcctl up h2 >"$T/out" 2>/dev/null
head -n1 "$T/out" | grep -qE '^hold [0-9a-f]{16}$' || { bad=1; echo "FAIL: cold up did not print the hold line first"; }
# a TYPE-corrupt ledger (string epochs) must fail CLOSED like a broken one: never silently pruned to "no holds"
echo '{"aabbccddeeff0011":{"a":1700000000,"e":"99999999999"}}' >"$T/holds/h2.json"
t no "type-corrupt holds file blocks down" ./svcctl down h2
out_has "type-corrupt refusal names the override verb" "svc_force_down"
t no "type-corrupt holds file blocks renew" ./svcctl renew h2 aabbccddeeff0011
t ok "list --json survives a type-corrupt file" ./svcctl list --json
python3 -I - "$T/out" <<'PY' || { bad=1; echo "FAIL: type-corrupt holds not reported as -1"; }
import json, sys
d = json.load(open(sys.argv[1]))
assert [e for e in d if e["name"] == "h2"][0]["holds"] == -1
PY
t ok "force-down replaces even a corrupt holds file (self-heal)" ./svcctl force-down h2
t ok "service is usable again after the self-heal" ./svcctl down h2
# release is honest: an id not in the ledger is a failure, not a happy no-op
t no "release of an unknown hold fails visibly" ./svcctl release h2 0000000000000000
out_has "unknown release refusal tells the truth" "not yours to release"
# arity gate: renew/release reject missing and extra words exactly like up/down do
t no "renew with a missing hold id is rejected" ./svcctl renew h2
t no "renew with an extra word is rejected" ./svcctl renew h2 0000000000000000 junk
t no "release with a missing hold id is rejected" ./svcctl release h2
t no "release with an extra word is rejected" ./svcctl release h2 0000000000000000 junk
# refresh prunes holds of folders that no longer exist: a deleted service must not haunt its name successor
env SVCCTL_HOLD_TTL=3600 ./svcctl up h2 >/dev/null
rm -rf "$T/ai/h2"
t ok "refresh prunes holds of deleted folders" ./svcctl refresh
[ -e "$T/holds/h2.json" ] && { bad=1; echo "FAIL: refresh left an orphan holds file"; }
env SVCCTL_HOLD_TTL=3600 ./svcctl up h1 >/dev/null
t ok "list --json carries live holds" ./svcctl list --json
python3 -I - "$T/out" <<'PY' || { bad=1; echo "FAIL: list --json holds fields wrong"; }
import json, sys
d = json.load(open(sys.argv[1]))
h1 = [e for e in d if e["name"] == "h1"][0]
assert h1["holds"] == 1 and isinstance(h1["holds_expires"], int) and h1["holds_expires"] > 0
assert [e for e in d if e["name"] == "e1"][0]["holds"] == 0
PY
t ok "list text annotates the held service" ./svcctl list
out_has "text list shows holds=1 for h1" "h1" 
grep -E "^h1 .*holds=1" "$T/out" || { bad=1; echo "FAIL: text list missing holds=1 annotation"; }

# half-dead stack + slow compose (auditor round): a running sidecar must not mask an exited model, and a
# slow compose must not hand back an already-eaten TTL — the hold is stamped at handoff, not at dispatch.
svc rv1 none   # running-branch path: GPU-free, the blocker sweep is not on this route
echo '[{"State":"running"},{"State":"exited"}]' >"$T/ai/rv1/ps.json"   # sidecar up, model exited: state() says running
out_rv="$(env SVCCTL_HOLD_TTL=30 SVCCTL_FAKE_UP_SLEEP=4 ./svcctl up rv1)"
log_has "half-dead stack revived with compose up --no-recreate" "rv1 compose up -d --no-recreate"
rem="$(python3 -I -c 'import json,sys,time; h=json.load(open(sys.argv[1])); print(max(v["e"] for v in h.values())-int(time.time()))' "$T/holds/rv1.json")"
[ "$rem" -ge 29 ] || { bad=1; echo "FAIL: slow compose handed back an eaten TTL (only ${rem}s of 30s live at handoff)"; }
hid_rv="$(printf '%s\n' "$out_rv" | sed -n 's/^hold \([0-9a-f]\{16\}\)$/\1/p')"
t ok "release after handoff-fresh check" ./svcctl release rv1 "$hid_rv"

# a start slower than the hold TTL must hand back a LIVE hold: renew at handoff fails (the birth hold
# expired mid-run) and the same id is re-added. Deterministic: T0 is taken before the start and the
# assertions pin SVCCTL_NOW around the handoff window (sleep > TTL guarantees handoff past the birth
# expiry; the revived hold lives TTL past a handoff inside [T0+sleep, T0+sleep+slack]).
svc rv2 none
T0="$(date +%s)"
env SVCCTL_HOLD_TTL=3 SVCCTL_FAKE_UP_SLEEP=4 ./svcctl up rv2 >/dev/null
t no "slow cold start hands back a live hold (down refuses at T0+5)" env SVCCTL_NOW=$((T0+5)) ./svcctl down rv2
out_has "the revived hold counted exactly once (no double entry)" "refusing to stop rv2: 1 live hold(s)"
t ok "the revived hold ages out on its own TTL (down passes at T0+15)" env SVCCTL_NOW=$((T0+15)) ./svcctl down rv2
svc rv3 none
echo '[{"State":"running"},{"State":"exited"}]' >"$T/ai/rv3/ps.json"   # running branch (join+revive): the same rule must hold there
T0="$(date +%s)"
env SVCCTL_HOLD_TTL=3 SVCCTL_FAKE_UP_SLEEP=4 ./svcctl up rv3 >/dev/null
t no "slow join hands back a live hold (down refuses at T0+5)" env SVCCTL_NOW=$((T0+5)) ./svcctl down rv3
out_has "join-path revived hold counted exactly once" "refusing to stop rv3: 1 live hold(s)"
t ok "join-path revived hold ages out (down passes at T0+15)" env SVCCTL_NOW=$((T0+15)) ./svcctl down rv3

# selectable service root via the conf file (SVCCTL_CONF is the test hook for the conf path)
mkdir -p "$T/ai2/q1"; touch "$T/ai2/q1/docker-compose.yml"
echo '{"services":{"app":{"labels":{"svcctl.include":"true"}}}}' >"$T/ai2/q1/config.json"
echo '[{"State":"exited"}]' >"$T/ai2/q1/ps.json"
printf 'SVCCTL_ROOT="%s"\n' "$T/ai2" >"$T/svcctl.conf"
t ok "conf selects the service root" env -u SVCCTL_ROOT SVCCTL_CONF="$T/svcctl.conf" ./svcctl list
out_has "conf root is listed" q1
t ok "env still overrides conf" env SVCCTL_CONF="$T/svcctl.conf" ./svcctl list
grep -qF q1 "$T/out" && { bad=1; echo "FAIL: caller env did not override conf"; }
printf 'SVCCTL_ROOT="%s"\n' "$T/nothere" >"$T/svcctl.conf"
t no "nonexistent conf root fails visibly" env -u SVCCTL_ROOT SVCCTL_CONF="$T/svcctl.conf" ./svcctl list
out_has "missing root points at the conf file" "check SVCCTL_ROOT in"
# install.sh must die on a poisoned operator conf BEFORE its first system mutation (its own conf path is
# overridable through the same SVCCTL_CONF knob svcctl reads); guard skips unprivileged (install.sh root-check).
t ok "installer refuses a poisoned svcctl.conf" bash -c '
  [ "$(id -u)" -eq 0 ] || exit 0
  printf "SVCCTL_ROOT=/x\ngpu: command not found\n" >"$T/poison.conf"
  out="$(SVCCTL_CONF="$T/poison.conf" bash install.sh 2>&1)"; rc=$?
  [ "$rc" -ne 0 ] || exit 1
  grep -qF "poison.conf" <<<"$out"
'

if [[ $bad -eq 0 ]]; then echo "svcctl self-check: ok"; else echo "svcctl self-check: FAILED"; exit 1; fi
