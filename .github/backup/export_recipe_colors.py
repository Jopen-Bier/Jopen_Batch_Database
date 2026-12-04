#!/usr/bin/env python3
"""Export the recipe specs colour from every database dump in the backup repo.

One-off recovery for the specs colour (recipe_specs.color) that the recipe
editor wiped on save until #115. Reads every dumps/jopen_backup_<date>.dump
in the backup repo's git history (dumps older than 30 days are removed from
the folder but stay in the history), takes only the recipe tables out of it
with pg_restore and writes a small CSV. No database is restored and nothing
else (no people data) leaves the dump.

Usage: export_recipe_colors.py <backup repo dir> <out.csv> [--since YYYY-MM-DD]

CSV: recipe_id, recipe_group_id, name, version, status, color, color_tol,
first_dump, last_dump. One row per recipe and distinct (color, color_tol,
status), with the first and last dump date it was seen in.
"""
import csv
import os
import re
import subprocess
import sys
import tempfile

PG_RESTORE = os.path.join(os.environ.get("PG_BIN", ""), "pg_restore") if os.environ.get("PG_BIN") else "pg_restore"

# Before the English rename (16-10-2026) the tables had Dutch names.
TABLES = {"recipes": "recipes", "recepten": "recipes",
          "recipe_specs": "specs", "recipe_specificaties": "specs"}
COLUMNS = {"naam": "name", "versie_major": "version_major", "versie_minor": "version_minor",
           "kleur": "color", "kleur_tol": "color_tol", "recept_id": "recipe_id"}
DUMP_RE = re.compile(r"^dumps/jopen_backup_(\d{4}-\d{2}-\d{2})\.dump$")


def git(repo, *args, binary=False):
    out = subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True)
    return out.stdout if binary else out.stdout.decode()


def dump_versions(repo):
    """date -> commit that holds dumps/jopen_backup_<date>.dump (every one in the history)."""
    found = {}
    log = git(repo, "log", "--all", "--format=@%H", "--name-only", "--diff-filter=A", "--", "dumps/")
    commit = None
    for line in log.splitlines():
        if line.startswith("@"):
            commit = line[1:]
        else:
            m = DUMP_RE.match(line.strip())
            if m and m.group(1) not in found:
                found[m.group(1)] = (commit, line.strip())
    return found


def unescape(v):
    if v == r"\N":
        return None
    return re.sub(r"\\(.)", lambda m: {"t": "\t", "n": "\n", "r": "\r", "\\": "\\"}.get(m.group(1), m.group(1)), v)


def parse_copy(sql_text):
    """{'recipes': [row dicts], 'specs': [row dicts]} from pg_restore's plain-SQL COPY output."""
    out = {"recipes": [], "specs": []}
    current, cols = None, None
    for line in sql_text.splitlines():
        if current is None:
            m = re.match(r'^COPY (?:\w+\.)?"?(\w+)"? \((.*)\) FROM stdin;$', line)
            if m and m.group(1) in TABLES:
                current = TABLES[m.group(1)]
                cols = [COLUMNS.get(c.strip().strip('"'), c.strip().strip('"')) for c in m.group(2).split(",")]
            continue
        if line == r"\.":
            current = None
            continue
        out[current].append(dict(zip(cols, [unescape(v) for v in line.split("\t")])))
    return out


def read_dump(path):
    args = [PG_RESTORE, "--data-only", "-f", "-"]
    for t in TABLES:
        args += ["-t", t]
    res = subprocess.run(args + [path], capture_output=True)
    if res.returncode != 0:
        raise RuntimeError(res.stderr.decode()[:500])
    return parse_copy(res.stdout.decode("utf-8", "replace"))


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    repo, out_csv = sys.argv[1], sys.argv[2]
    since = sys.argv[sys.argv.index("--since") + 1] if "--since" in sys.argv else ""
    versions = {d: v for d, v in dump_versions(repo).items() if d >= since}
    if not versions:
        sys.exit("No dumps found in the backup repo history.")
    seen = {}   # (recipe_id, color, color_tol, status) -> row
    with tempfile.TemporaryDirectory() as tmp:
        for date in sorted(versions):
            commit, path = versions[date]
            local = os.path.join(tmp, "d.dump")
            with open(local, "wb") as f:
                f.write(git(repo, "show", f"{commit}:{path}", binary=True))
            try:
                data = read_dump(local)
            except RuntimeError as e:
                print(f"{date}: skipped ({e})")
                continue
            specs = {r.get("recipe_id"): r for r in data["specs"]}
            for r in data["recipes"]:
                s = specs.get(r.get("id"), {})
                key = (r.get("id"), s.get("color"), s.get("color_tol"), r.get("status"))
                row = seen.setdefault(key, {
                    "recipe_id": r.get("id"), "recipe_group_id": r.get("recipe_group_id"), "name": r.get("name"),
                    "version": f"{r.get('version_major')}.{r.get('version_minor')}", "status": r.get("status"),
                    "color": s.get("color"), "color_tol": s.get("color_tol"), "first_dump": date})
                row["last_dump"] = date
            print(f"{date}: {len(data['recipes'])} recipes, {sum(1 for s in specs.values() if s.get('color'))} with a colour")
    fields = ["recipe_id", "recipe_group_id", "name", "version", "status", "color", "color_tol", "first_dump", "last_dump"]
    with open(out_csv, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        for row in sorted(seen.values(), key=lambda r: (int(r["recipe_id"] or 0), r["first_dump"])):
            w.writerow(row)
    print(f"{len(seen)} rows written to {out_csv} from {len(versions)} dumps")


if __name__ == "__main__":
    main()
