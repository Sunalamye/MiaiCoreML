"""Import reviewed MutantKit 1.4.0 plans using the same isolation and evidence rules as hand-written probes."""
import argparse
from collections import Counter
import json
from pathlib import Path
import re
from engine import Mutation, digest


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def extract(root, raw, scope):
    require(raw["schemaVersion"] == 1 and raw["toolchain"]["toolVersion"] == "1.4.0" and not raw["skipped"],
            "Use the complete MutantKit 1.4.0 plan")
    sources = {name: (root/name).read_bytes() for name in scope}
    seen = set()
    items = []
    total = Counter()
    for m in raw["mutations"]:
        name, uid = m["file"], m["id"]
        require(re.fullmatch("mut_[0-9a-f]{16}", uid) and uid not in seen, "Unexpected mutant identifier")
        seen.add(uid)
        data = sources[name]
        total[name] += 1
        start, end = m["utf8Range"]["start"], m["utf8Range"]["end"]
        require(m["sourceFileHash"] == "sha256:"+digest(data) and 0 <= start < end <= len(data)
                and data[start:end].decode() == m["originalText"], "Plan source mismatch")
        prefix = data[:start].decode()
        line, column = prefix.count("\n")+1, len(prefix.rsplit("\n", 1)[-1])+1
        require(line == m["line"], "Incorrect byte range")
        tests = [test for lo, hi, test in scope[name] if lo <= line <= hi]
        if not tests:
            continue
        require(len(tests) == 1, "Overlapping scope")
        # IDs from the tool can depend on project paths. Fingerprint the exact edit instead.
        before, after = m["originalText"], m["replacementText"]
        change = data[:start]+after.encode()+data[end:]
        key = digest(change)[:16]
        items.append([name, line, column, before, after, tests[0], key])
    require(total.keys() == scope.keys() and items, "Missing plan inputs or empty scope")
    return dict(version="1.4.0", files={p: digest(d) for p, d in sources.items()},
                planned=dict(total), scope=scope, selected=sorted(items))


def supplement(root, path, primary):
    manifest = json.loads(path.read_bytes())
    require(manifest["version"] == "1.4.0", "Unexpected MutantKit version")
    source = {name: (root/name).read_text() for name in manifest["files"]}
    require({k: digest(v.encode()) for k, v in source.items()} == manifest["files"],
            "Regenerate the supplemental plan against the current sources")
    seen = set()
    for m in primary:
        changed = m.apply((root/m.file).read_text())
        key = m.file, digest(changed.encode())
        require(key not in seen, "Repeated edit "+m.id)
        seen.add(key)
        yield m
    for name, line, col, before, after, test, key in manifest["selected"]:
        m = Mutation("mk-"+key, "mutantkit", name, line, col, before, after, test)
        value = digest(m.apply(source[name]).encode())
        require(value[:16] == key, "Wrong source bytes")
        if (name, value) not in seen:
            seen.add((name, value))
            yield m


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("root", type=Path)
    ap.add_argument("plan", type=Path)
    ap.add_argument("manifest", type=Path)
    ap.add_argument("--scope", type=Path, help="Create a new manifest instead of checking the reviewed one")
    args = ap.parse_args()
    raw = json.loads(args.plan.read_bytes())
    if args.scope:
        scope = json.loads(args.scope.read_bytes())
        manifest = extract(args.root, raw, scope)
        with args.manifest.open("x") as f:
            json.dump(manifest, f, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
            f.write("\n")
    else:
        manifest = json.loads(args.manifest.read_bytes())
        require(manifest == extract(args.root, raw, manifest["scope"]), "Plan changed")
    print("MutantKit", sum(manifest["planned"].values()), "planned,", len(manifest["selected"]), "in scope before deduplication")
