# Darwin WBS tracker

Live, shared work breakdown structure for Team D (MRSD 2026-27). It's meant to replace the plan YAML in `MRSD-DARWIN/dashboard`.

- One tab per subsystem, with columns for Not started, Working on it, and Done. Drag cards between columns.
- Join any WBS to show that you're working on it too. If you move someone else's WBS to Working on it, that joins you automatically.
- Comments and blockers on every WBS. An open blocker puts a red badge on the card and on its tab. A blocker can name the WBS it's waiting on.
- An activity feed shows who moved, joined, raised, or resolved what.
- Sign in with GitHub. Only usernames in the `members` table can see or change anything.

This repo is public, but the data isn't. All of the data lives in Supabase, behind row level security (`supabase/schema.sql`). The key in `config.js` is the publishable key, which is meant to be public.

## Files
| File | What it is |
|---|---|
| `index.html` | The whole app |
| `config.js` | Supabase project URL and publishable key |
| `supabase/schema.sql` | Tables, triggers, and access rules. Run once. |
| `tools/import_yaml.py` | One-time import of the old dashboard plan into `seed.sql` (gitignored, never commit it) |

## Adding a teammate
Run this in the Supabase SQL Editor:
```sql
insert into members (id, name, github, role) values ('sam', 'Sam Lee', 'samlee-gh', 'Perception');
```
