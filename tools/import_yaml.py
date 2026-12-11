#!/usr/bin/env python3
"""One-time import of the old dashboard plan (plan/team.yaml, plan/wbs.yaml) into the tracker.

Usage:
    python3 tools/import_yaml.py ../dashboard > seed.sql
Then paste seed.sql into the Supabase SQL Editor and run it.

seed.sql holds project data, and this repo is public, so it is gitignored. Don't commit it.
Safe to re-run: members are updated, existing WBS rows are left alone (so live status isn't overwritten).
"""
import datetime
import json
import pathlib
import sys

import yaml

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "../dashboard")
team = yaml.safe_load((root / "plan/team.yaml").read_text())["members"]
elements = yaml.safe_load((root / "plan/wbs.yaml").read_text())["elements"]

# Fields that get their own column; everything else goes into wbs.details (jsonb).
CORE = {"id", "title", "description", "owner", "status", "progress", "milestone",
        "depends_on", "actual_start", "actual_finish"}


def q(v):
    """SQL literal, or null for missing/empty."""
    if v is None or v == "":
        return "null"
    if isinstance(v, (datetime.date, datetime.datetime)):
        v = v.isoformat()
    return "'" + str(v).replace("'", "''") + "'"


def arr(items):
    return "array[" + ",".join(q(str(x)) for x in items) + "]::text[]" if items else "'{}'::text[]"


member_ids = {m["id"] for m in team if m["id"] != "unassigned"}
out = ["begin;", ""]

for m in team:
    if m["id"] == "unassigned":
        continue
    out.append(
        "insert into members (id, name, github, role) values "
        f"({q(m['id'])}, {q(m['name'])}, {q(m.get('github'))}, {q(m.get('role'))}) "
        "on conflict (id) do update set name = excluded.name, github = excluded.github, role = excluded.role;"
    )
out.append("")

# Parents before children so the parent_id foreign key is satisfied; sort_order keeps the file order.
ordered = sorted(enumerate(elements), key=lambda p: (str(p[1]["id"]).count("."), p[0]))
warnings = []
for order, e in ordered:
    wid = str(e["id"])
    parts = wid.split(".")
    parent = ".".join(parts[:-1]) or None
    subsystem = ".".join(parts[:2]) if len(parts) >= 2 else None

    status = e.get("status") or "not_started"
    if status == "blocked":  # blocked is now a badge from an open blocker comment, not a status
        status = "in_progress"
        warnings.append(f"{wid} was 'blocked'; imported as in_progress. Add a blocker comment for it.")

    owner = e.get("owner")
    if owner in (None, "unassigned"):
        owner = None
    elif owner not in member_ids:
        warnings.append(f"{wid} owner '{owner}' is not in team.yaml; imported as unassigned.")
        owner = None

    details = {k: v for k, v in e.items() if k not in CORE}
    values = [
        q(wid), q(parent), q(subsystem), q(e["title"]), q(e.get("description")), q(owner), q(status),
        str(int(e.get("progress") or 0)), q(e.get("milestone")), arr(e.get("depends_on") or []),
        q(e.get("actual_start")), q(e.get("actual_finish")),
        q(json.dumps(details, default=str)) + "::jsonb", str(order),
    ]
    out.append(
        "insert into wbs (id, parent_id, subsystem_id, title, description, owner_id, status, progress, "
        "milestone, depends_on, actual_start, actual_finish, details, sort_order) values ("
        + ", ".join(values) + ") on conflict (id) do nothing;"
    )

out += ["", "commit;"]
print("\n".join(out))
for w in warnings:
    print("warning:", w, file=sys.stderr)
print(f"{len(member_ids)} members, {len(elements)} WBS elements", file=sys.stderr)
