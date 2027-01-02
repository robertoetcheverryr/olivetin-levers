#!/usr/bin/env python3
"""Report/add/remove svcctl folder labels across the compose files of a service root.

Discovery matches svcctl itself: <root>/*/docker-compose.yml. Label semantics match
svcctl's parser: labels as a map or a KEY=VALUE list, value compared lower-case, any
service's label marks the whole folder. Edits are line-based so operator comments and
formatting survive; the result must re-parse as YAML and must show the requested label
state before anything is written. Unparseable files are reported and skipped, never rewritten.

usage: svcctl-labels.py <root> menu        (interactive: mark folders by index, done to leave)
       svcctl-labels.py <root> report
       svcctl-labels.py <root> add LABEL [folder ...]      e.g. svcctl.include=true
       svcctl-labels.py <root> rm  LABEL [folder ...]
Without folders, every folder under <root> is affected. Run with sudo when the files are root-owned.
"""
import os
import re
import sys
import tempfile

try:
    import yaml
except ImportError:  # svcctl's parse path needs PyYAML too; if svcctl runs, it is installed
    sys.exit("FATAL: PyYAML is required (same dependency svcctl uses)")

KEY_RE = "svcctl\\.[a-z]+"


def as_map(v):  # mirrors svcctl: Compose may render labels as a map or a KEY=VALUE list
    if isinstance(v, dict):
        return {str(k): str(x) for k, x in v.items()}
    if isinstance(v, list):
        out = {}
        for item in v:
            k, _, val = str(item).partition("=")
            out[k] = val
        return out
    return {}


def label_state(path, key):
    """(parseable, present) — present means ANY service of the folder carries key=true."""
    try:
        doc = yaml.safe_load(open(path))
    except Exception:
        return False, False
    services = doc.get("services") if isinstance(doc, dict) else None
    if not isinstance(services, dict):
        return False, False
    for svc in services.values():
        labels = as_map(svc.get("labels") if isinstance(svc, dict) else None)
        if key in labels and labels[key].lower() == "true":
            return True, True
    return True, False


def _services_range(lines):
    """(first,last) line indices strictly inside the services: block, or None."""
    si = None
    for i, ln in enumerate(lines):
        if re.match(r"^services:\s*$", ln):
            si = i
            break
    if si is None:
        return None
    for j in range(si + 1, len(lines)):
        s = lines[j]
        if s.strip() and not s.lstrip().startswith("#") and len(s) - len(s.lstrip()) == 0:
            return (si, j)
    return (si, len(lines))


def service_blocks(lines):
    """[(service_name, name_idx, body_first_idx)] in file order, from the services: block."""
    rng = _services_range(lines)
    if not rng:
        return []
    si = rng[0]
    ci = None
    for j in range(si + 1, rng[1]):
        s = lines[j]
        if s.strip() and not s.lstrip().startswith("#"):
            ci = len(s) - len(s.lstrip())
            break
    if not ci or ci <= si:
        return []
    out = []
    for i in range(si + 1, rng[1]):
        ln = lines[i]
        if not ln.strip() or ln.lstrip().startswith("#"):
            continue
        if len(ln) - len(ln.lstrip()) != ci:
            continue
        m = re.match(r"^([^:#]+):\s*(#.*)?$", ln.strip())
        if not m:
            continue
        name = m.group(1).strip().strip("'\"")
        body = None
        for j in range(i + 1, rng[1]):
            s = lines[j]
            if not s.strip() or s.lstrip().startswith("#"):
                continue
            if len(s) - len(s.lstrip()) > ci:
                body = j
            break
        out.append((name, i, body))
    return out


def label_line_hits(lines, key):
    """(dict_hits, list_hits, labels_key_positions) — lines where key sits under a labels: mapping."""
    hits_d, hits_l, labels_keys, stack = [], [], [], []
    for i, ln in enumerate(lines):
        if not ln.strip() or ln.lstrip().startswith("#"):
            continue
        indent = len(ln) - len(ln.lstrip())
        while stack and indent <= stack[-1][0]:
            stack.pop()
        parent = stack[-1][1] if stack else None
        stripped = ln.strip()
        if re.match(r"^-\s+\S", stripped):
            if parent == "labels" and re.match(r"^-\s*" + key + r"=", stripped):
                hits_l.append(i)
            continue
        m = re.match(r"^([A-Za-z0-9_.\-]+)\s*:(.*)$", stripped)
        if m:
            k = m.group(1)
            if parent == "labels":
                if k == key:
                    hits_d.append(i)
            if k == "labels":
                labels_keys.append((i, indent))
            stack.append((indent, k))
            continue
        stack.append((indent, "value"))
    return hits_d, hits_l, labels_keys


def edit(lines, mode, key, val):
    """Apply the change to a newline-kept list of lines; returns (lines_or_None, description)."""
    hits_d, hits_l, labels_keys = label_line_hits(lines, key)
    hits = sorted(hits_d + hits_l)
    if hits:
        if mode == "add":  # present-but-not-true lands here too: normalize the existing line(s)
            for i in hits:
                orig = lines[i]
                stripped = orig.strip()
                ind = len(orig) - len(orig.lstrip())
                tail = "\n" if orig.endswith("\n") else ""
                parts = stripped.split(" # ", 1)  # keep a real trailing comment, re-attach after
                cm = (" # " + parts[1].rstrip("\n")) if len(parts) == 2 else ""
                if stripped.startswith("-"):
                    lines[i] = " " * ind + f"- {key}={val}" + cm + tail
                else:
                    lines[i] = " " * ind + f'{key}: "{val}"' + cm + tail
            return lines, f"set existing label line(s) to {val}"
        drop = set(hits)
        for li, lind in labels_keys:  # a labels: key left with no children must go too
            rest = []
            for j in range(li + 1, len(lines)):
                s = lines[j]
                if not s.strip() or s.lstrip().startswith("#"):
                    continue
                if (len(s) - len(s.lstrip())) <= lind:
                    break  # left the labels block entirely
                if j not in drop:
                    rest.append(j)
            if not rest:
                drop.add(li)
        return [ln for i, ln in enumerate(lines) if i not in drop], f"removed {len(hits)} label line(s)"
    if mode == "rm":
        return None, "label not on its own line (flow-style compose?) — edit manually"
    # add with no existing label: prefer a labels: block that belongs to a SERVICE
    rng = _services_range(lines)
    for li, lind in labels_keys:
        if rng and rng[0] < li < rng[1] and lind > rng[0]:
            child = lind + 2
            as_list = False
            for j in range(li + 1, len(lines)):
                s = lines[j]
                if not s.strip() or s.lstrip().startswith("#"):
                    continue
                ind = len(s) - len(s.lstrip())
                child = ind if ind > lind else lind + 2
                as_list = s.strip().startswith("-")  # match the block's existing form (dict vs KEY=VALUE list)
                break
            body = f"- {key}={val}" if as_list else f'{key}: "{val}"'
            lines.insert(li + 1, " " * child + body + "\n")
            return lines, f"added to the labels block at line {li + 1}"
    for name, ni, body in service_blocks(lines):
        base = len(lines[ni]) - len(lines[ni].lstrip())
        bi = (len(lines[body]) - len(lines[body].lstrip())) if body else base + 2
        ki = bi + max(bi - base, 2)
        lines.insert(ni + 1, " " * bi + "labels:" + "\n")
        lines.insert(ni + 2, " " * ki + f'{key}: "{val}"' + "\n")
        return lines, f"added a labels block to service '{name}'"
    return None, "no services found"


def main(argv):
    if len(argv) < 3:
        sys.exit(__doc__.strip())
    root, mode = os.path.abspath(argv[1]), argv[2]
    if mode == "menu":
        return menu(root)
    if mode not in ("report", "add", "rm"):
        sys.exit("FATAL: mode must be report|add|rm|menu")
    folders = argv[3:]
    if mode in ("add", "rm"):
        if not folders or not re.fullmatch(KEY_RE + r"=true", folders[0]):
            sys.exit("FATAL: expected LABEL=true (e.g. svcctl.include=true) then optional folders")
        key, val = folders[0].split("=", 1)
        folders = folders[1:] or None
    fail = 0
    names = sorted(d for d in os.listdir(root) if os.path.isfile(os.path.join(root, d, "docker-compose.yml")))
    if folders:
        unknown = [f for f in folders if f not in names]
        if unknown:
            sys.exit(f"FATAL: no docker-compose.yml under {root} for: {' '.join(unknown)}")
        names = [f for f in names if f in folders]
    for name in names:
        path = os.path.join(root, name, "docker-compose.yml")
        ok, present = label_state(path, key := (key if mode != "report" else "svcctl.include"))
        if mode == "report":
            ok2, prot = label_state(path, "svcctl.protected")
            tags = " ".join(t for t, p in (("include", present), ("protected", prot)) if p) or "no svcctl labels"
            print(f"{name:20s} {'ok' if ok else 'UNPARSEABLE'}  {tags}")
            fail |= 0 if ok else 1
            continue
        if not ok:
            print(f"{name:20s} SKIP: compose file does not parse — fix it first")
            fail = 1
            continue
        if mode == "add" and present:
            print(f"{name:20s} already has {key}")
            continue
        if mode == "rm" and not present:
            print(f"{name:20s} no {key} label")
            continue
        kind, msg = apply_labels(path, {key: (mode == "add")})
        if kind == "noop":
            continue
        if kind == "skip":
            print(f"{name:20s} SKIP: {msg}")
            fail = 1
        else:
            print(f"{name:20s} {msg}")
    return fail




def apply_labels(path, want):
    """Set each key in want (key -> bool) on path; verify + write ONCE.
    Returns (kind, message): kind is noop|skip|done."""
    todo = {}
    for key, w in want.items():
        ok, present = label_state(path, key)
        if not ok:
            return "skip", "compose file does not parse - fix it first"
        if present != w:
            todo[key] = w
    if not todo:
        return "noop", None
    lines = open(path).read().splitlines(keepends=True)
    done = []
    for key, w in todo.items():
        new, why = edit(lines, "add" if w else "rm", key, "true")
        if new is None:
            return "skip", why
        lines, done = new, done + [why]
    text = "".join(lines)
    try:
        doc = yaml.safe_load(text)
    except Exception as e:
        return "skip", f"edit did not parse ({e}) - file untouched"
    services = doc.get("services") or {}
    for key, w in todo.items():
        now = any(as_map(s.get("labels") if isinstance(s, dict) else None).get(key, "").lower() == "true"
                  for s in services.values() if isinstance(s, dict))
        if now != w:
            return "skip", "post-edit semantics do not match the request - file untouched"
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
    with os.fdopen(fd, "w") as fh:
        fh.write(text)
    os.chmod(tmp, st.st_mode)
    os.chown(tmp, st.st_uid, st.st_gid)
    os.replace(tmp, path)
    return "done", "; ".join(done)


def menu(root):
    """Interactive mark-by-index loop: '1P', '2I 3-', 'allI', names with '=', 'done' to leave."""
    while True:
        names = sorted(d for d in os.listdir(root) if os.path.isfile(os.path.join(root, d, "docker-compose.yml")))
        print(" idx  folder                now      parses")
        for i, name in enumerate(names, 1):
            path = os.path.join(root, name, "docker-compose.yml")
            ok, incl = label_state(path, "svcctl.include")
            _, prot = label_state(path, "svcctl.protected")
            mark = "P" if (incl and prot) else ("I" if incl else "-")
            print(f" {i:3d}  {name:20s} {mark:^7s}  {'ok' if ok else 'UNPARSEABLE'}")
        print(" cmd: idx+mark (1P) [spaces chain: 1P 2I 3-] | name=mark | allI | done): ", end="", flush=True)
        try:
            line = input().strip()
        except EOFError:
            print("(end of input)")
            return 0
        if line in ("",):
            continue
        if line in ("q", "done"):
            return 0
        bad = False
        for tok in line.replace(",", " ").split():
            m = re.fullmatch(r"(\d+)([IPip-])", tok) or re.fullmatch(r"(all)([IPip-])", tok, re.I)
            kind, target, val = (None, None, None)
            if m:
                target, val = m.group(1), m.group(2).upper()
                kind = "all" if target.lower() == "all" else "idx"
            else:
                m = re.fullmatch(r"([\w.\-]+)=([IPip-])", tok)
                if m:
                    kind, target, val = ("all" if m.group(1).lower() == "all" else "name"), m.group(1), m.group(2).upper()
            if kind is None:
                print(f"   not understood: {tok!r}")
                bad = True
                continue
            if kind == "all":
                targets = names
            elif kind == "idx":
                if not (1 <= int(target) <= len(names)):
                    print(f"   no such index: {target}")
                    bad = True
                    continue
                targets = [names[int(target) - 1]]
            else:
                if target not in names:
                    print(f"   no such folder: {target}")
                    bad = True
                    continue
                targets = [target]
            for name in targets:
                path = os.path.join(root, name, "docker-compose.yml")
                kind, msg = apply_labels(path, {"svcctl.include": val in "IP", "svcctl.protected": val == "P"})
                if kind == "skip":
                    print(f"{name:20s} SKIP: {msg}")
                    continue
                _, incl = label_state(path, "svcctl.include")
                _, prot = label_state(path, "svcctl.protected")
                now = "included + protected" if (incl and prot) else ("included" if incl else "unmarked")
                print(f"{name:20s} -> {now}" + ("  (no change)" if kind == "noop" else ""))
        if not bad:
            print()

if __name__ == "__main__":
    sys.exit(main(sys.argv))
