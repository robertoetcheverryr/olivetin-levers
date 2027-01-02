#!/usr/bin/env bash
# Installs the pinned OliveTin and svcctl from this checkout. Run: sudo ./install.sh [--regen-secrets] [--regen-config]
# Existing /etc/OliveTin/olivetin.env is kept unless --regen-secrets; existing /etc/OliveTin/config.yaml unless --regen-config.
set -euo pipefail
VER=3000.24.1
SHA=6bb029bd0402fce7cc503b36563bfea0c4da96a025f5813f72f2eadfcffb40e3
cd "$(dirname "$0")"
[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
regen_secrets=false; regen_config=false
for flag in "$@"; do
  case "$flag" in
    --regen-secrets) regen_secrets=true ;;
    --regen-config) regen_config=true ;;
    *) echo "unknown flag: $flag" >&2; exit 1 ;;
  esac
done
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT

# Fail before touching anything (host00 lesson: a legacy hand-mangled /etc/svcctl.conf sourced under
# set -e killed the installer mid-run, after dpkg and before the service was enabled).
conf="${SVCCTL_CONF:-/etc/svcctl.conf}"   # the same knob svcctl reads: validate exactly what gets sourced
if [[ -f "$conf" ]]; then
  bad_conf="$(grep -nvE '^[[:space:]]*(#|[A-Za-z_][A-Za-z0-9_]*=|$)' "$conf" || true)"
  [[ -z "$bad_conf" ]] || { echo "FATAL: $conf is not a comments-and-KEY=VALUE file; bad lines (number:content):" >&2; printf '%s\n' "$bad_conf" >&2; echo "       fix them or move the file aside - the installer recreates a clean one" >&2; exit 1; }
fi

curl -fsSL -o "$tmp/ot.deb" "https://github.com/OliveTin/OliveTin/releases/download/$VER/OliveTin_linux_amd64.deb"
echo "$SHA  $tmp/ot.deb" | sha256sum -c - >/dev/null
# confold: a conffile prompt answered Y once replaced /etc/OliveTin/config.yaml with the stock package
# config mid-install. Never let dpkg touch the operator's config; the authLocalUsers guard below stays as backstop.
DEBIAN_FRONTEND=noninteractive dpkg -i --force-confdef --force-confold "$tmp/ot.deb"   # does not start the service

id svcapi >/dev/null 2>&1 || useradd --system --shell /usr/sbin/nologin svcapi
install -D -o root -g root -m 755 svcctl /srv/tools/svcctl
ln -sfn /srv/tools/svcctl /usr/local/bin/svcctl   # the runbook's "sudo svcctl ..." works off sudo's default PATH
visudo -cf sudoers/svcapi
install -o root -g root -m 440 sudoers/svcapi /etc/sudoers.d/svcapi
# Operator-edited config.yaml survives re-runs; --regen-config (or a fresh install) overwrites.
if [[ "$regen_config" == true || ! -f /etc/OliveTin/config.yaml ]]; then
  install -o root -g root -m 644 olivetin/config.yaml /etc/OliveTin/config.yaml
else
  echo "note: keeping existing /etc/OliveTin/config.yaml (use --regen-config to overwrite)" >&2
fi
install -D -o root -g root -m 644 systemd/OliveTin.service.d/override.conf /etc/systemd/system/OliveTin.service.d/override.conf
install -d -o root -g svcapi -m 750 /etc/OliveTin/entities

# Operator-selectable service root (svcctl sources this; edit it to relocate /srv/ai). Never clobber operator edits.
[[ -f "$conf" ]] || install -o root -g root -m 644 /dev/null "$conf"
grep -q '^SVCCTL_ROOT=' "$conf" || echo 'SVCCTL_ROOT=/srv/ai' >>"$conf"
# shellcheck source=/dev/null   # operator config file, not a shippable input (validated above)
. "$conf"
install -d -o root -g root -m 755 "${SVCCTL_ROOT:-/srv/ai}"

env_ok=false
if [[ "$regen_secrets" != true && -f /etc/OliveTin/olivetin.env ]]; then
  env_ok=true
  for v in OLIVETIN_AGENT_KEY OLIVETIN_OPERATOR_KEY OLIVETIN_OPERATOR_PASSWORD_HASH; do
    grep -q "^$v=" /etc/OliveTin/olivetin.env || env_ok=false
  done
  [[ "$env_ok" == true ]] || echo "warning: existing /etc/OliveTin/olivetin.env is missing a required key; regenerating" >&2
fi
if [[ "$env_ok" != true ]]; then
  command -v argon2 >/dev/null || apt-get install -y argon2
  # No confirmation used to exist: a mistyped single blind read was unrecoverable confusion (0.1.2 install reports).
  while :; do
    read -r -s -p "Operator password: " pw; echo
    read -r -s -p "Repeat it:         " pw2; echo
    [[ -n "$pw" && "$pw" == "$pw2" ]] && break
    echo "passwords differ or empty; try again" >&2
  done
  unset pw2
  hash="$(printf %s "$pw" | argon2 "$(openssl rand -base64 16)" -id -t 4 -m 16 -p 6 -l 32 -e)"
  # systemd EnvironmentFile keeps single quotes LITERAL and never expands $: values must be written UNQUOTED.
  # 0.1.2 shipped them quoted - the hash reached OliveTin wrapped in quotes and operator login never worked.
  ( umask 077; printf "OLIVETIN_AGENT_KEY=%s\nOLIVETIN_OPERATOR_KEY=%s\nOLIVETIN_OPERATOR_PASSWORD_HASH=%s\n" \
      "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" "$hash" >/etc/OliveTin/olivetin.env )
  chown root:svcapi /etc/OliveTin/olivetin.env; chmod 640 /etc/OliveTin/olivetin.env
  # Self-check: whatever the future writes here, a quote character in the file means a literal-quote login bug.
  grep -q "'" /etc/OliveTin/olivetin.env && { rm -f /etc/OliveTin/olivetin.env; echo "FATAL: secrets write produced a quoted value" >&2; exit 1; }
  unset pw hash
fi

# Never trust that the config on disk is ours after "keeping existing" (F8): a stale/demo config there
# yields a service with no authLocalUsers, where NO password can ever log in.
grep -q authLocalUsers /etc/OliveTin/config.yaml || { echo "FATAL: /etc/OliveTin/config.yaml is not this project's config (no authLocalUsers block)." >&2; echo "       If it is old or a demo config: sudo ./install.sh --regen-config   (review first if you edited it yourself)" >&2; exit 1; }
systemctl daemon-reload
systemctl enable OliveTin
systemctl restart OliveTin
sleep 2
systemctl is-active --quiet OliveTin || { echo "FATAL: OliveTin is not active after restart; recent log:" >&2; journalctl -u OliveTin --no-pager -n 12 2>/dev/null | sed 's/^/  /' >&2; exit 1; }
