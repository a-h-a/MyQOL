# MyQol

A personal World of Warcraft retail addon: small, independently toggleable
quality-of-life features, so a single useful trick no longer requires installing
a large multi-purpose addon.

- Client: Midnight, 12.1.7 (interface `120107`)
- Saved variables: `MyQolDB`
- Slash command: `/myqol` (alias `/mq`)

## Features

| Feature | What it does | Command |
|---|---|---|
| Great Vault tracker | Remembers each alt's vault progress; lists the alts that still have a reward waiting or a slot part-finished | `/myqol vault` |
| Profession concentration | Concentration per alt and profession, projected forward to now, capped professions first | `/myqol profs` |

Details and data models: [docs/features/](docs/features/).

## Layout

```
MyQol.toc      metadata and load order
Util.lua       helpers, secret-value guards
Core.lua       saved variables, migrations, event dispatch, feature registry
Commands.lua   /myqol dispatch
features/      one or two files per feature (data layer, optional window)
dev/           offline Lua 5.1 harness  -> dev/README.md
docs/          architecture and feature notes
AGENTS.md      conventions for AI agents
```

The repository root is the addon folder: `Interface/AddOns/MyQol` is a symlink
to this directory, so edits are live after `/reload`.

## Development

```sh
dev/check.sh    # syntax + offline suite (mock client, no game needed)
```

Then `/reload` in game and run `/myqol help`. Anything touching UI, combat, or
secret values needs a real in-game check; see `AGENTS.md` for the rules and
`docs/architecture.md` for the reasoning.
