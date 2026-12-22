# Skills

A skill is a directory with a `SKILL.md` in it: a name, a one-line description, and whatever
instructions and scripts the task needs. Nothing here is loaded into the model's prompt — the
host indexes this directory once per run to `<session>/skills/index.json`, and the model
decides whether a task matches one and reads it itself.

```
skills/
  deploy/
    SKILL.md          # frontmatter: name, description; then the instructions
    scripts/rollout.sh
  jj/
    SKILL.md          # local Jujutsu history: jj is present, git is not, no remote
```

`jj/` tells the model that in the toolbox image (the shipped runtime plus jj) `jj` is
present, `git` is not, and there is no remote — local history only, with publishing left
outside the sandbox ([ADR 0007](../docs/adr/0007-tools-and-verification.md)).
`create-tool/` describes the optional builder path: write a `.mbtx` tool, test/build it with
`limes-forge`, then propose it (or have the person add the verified artifact as an MCP server).
The skill does not grant the tool or publish it ([ADR 0017](../docs/adr/0017-tool-artifacts-and-toolhost.md)).

This directory is the **shipped reference catalog**. Since v0.21.0 ([ADR
0035](../docs/adr/0035-person-console-registries-and-toolhost.md)) the person can also import
skills from a Git repository in the console's **Skills** view (`POST /api/skills/import`);
those bytes are copied under host-owned `<home>/skills/<name>/` (the same layout, with the
same `SKILL.md` frontmatter rules) and local/socket sessions mount `<home>/skills` read-only
at `/skills` instead of a host-mounted catalog. Import validates safe names, size/count limits
and no symlinks; a re-import replaces the same name; delete removes row and directory. The
Console docs are in [docs/local-first.md](../docs/local-first.md#person-managed-registries-and-secrets) and
[docs/operations.md](../docs/operations.md).

`SKILL.md` frontmatter is plain lines, not full YAML:

```
---
name: deploy
description: Roll a service out to staging and verify the health endpoint
---
```

A skill catalog is mounted **read-only** into the agent container (`SKILLS_DIR` in
`deploy/compose.yaml` for console-less Compose; `<home>/skills` at `/skills` with
`LIMES_SKILLS=/skills` for local/socket console sessions). A skill is data the model reads,
never something it edits — an editable skill would be a write surface with no owner; the
host indexes it once per run into `<session>/skills/index.json`.

Skills cost nothing until used: the index is one small JSON file, and the prompt mentions it
in a single line. That is deliberate — a catalog injected into every request is the one
efficiency mistake this project measured other harnesses making (see `bench/COMPARE.md`).
