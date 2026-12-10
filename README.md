# MyQol

A personal World of Warcraft retail addon: small, independently toggleable
quality-of-life features, so a single useful trick no longer requires installing
a large multi-purpose addon.

Status: scaffold. Core is in place; no features implemented yet.

- Client: Midnight, 12.1.7 (interface `120107`)
- Saved variables: `MyQolDB`
- Slash command: `/myqol` (alias `/mq`)

## Layout

```
MyQol.toc      metadata and load order
Util.lua       helpers, secret-value guards
Core.lua       saved variables, migrations, event dispatch, feature registry
Commands.lua   /myqol
features/      one file per feature (empty for now)
dev/           offline Lua 5.1 harness  -> dev/README.md
docs/          architecture decisions   -> docs/architecture.md
AGENTS.md      conventions for AI agents
```

The repository root is the addon folder: `Interface/AddOns/MyQol` is a symlink
to this directory, so edits are live after `/reload`.

## Development

```sh
dev/check.sh    # syntax + offline suite (mock client, no game needed)
```

Then `/reload` in game and run `/myqol list`. Anything touching UI, combat, or
secret values needs a real in-game check; see `AGENTS.md` for the rules and
`docs/architecture.md` for the reasoning behind the structure.

## Adding a feature

Register it with `ns:NewFeature{...}`, put the file under `features/`, list it in
the TOC, implement `OnEnable`/`OnDisable` symmetrically, and add offline checks
for the pure logic. The full checklist lives in `AGENTS.md`.
