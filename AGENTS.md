# AGENTS.md

Working agreement for AI agents on **MyQol**, a personal World of Warcraft
retail addon. Read this before changing code; it is the source of truth for how
the project is built, tested, and extended.

## What this project is

A collection of small, independently toggleable quality-of-life features for
WoW retail (Midnight, 12.1.7 / interface `120107`). The goal is to *avoid*
installing large multi-purpose addons for a single useful feature: each MyQol
feature should be small, self-contained, and cheap enough to keep enabled.

Consequences that shape every decision:

- **No bloat.** A feature earns its place or is deleted. No settings nobody
  asked for, no framework for a hypothetical future.
- **No interference.** Do not hook or reskin Blizzard UI that another addon is
  expected to touch unless the feature is explicitly about that.
- **Reversibility.** Anything fighting the client (CVars, action bars, secure
  frames) must restore its state on disable and on logout.

Feature selection is a joint decision with the owner. Before building a feature,
confirm the exact behaviour and the interaction it replaces.

## The agent's role

- Propose and defend the architecture; implement features end to end.
- Verify every change, in this order: offline suite (`dev/check.sh`), then a
  short in-game checklist for anything touching UI, events, or combat paths.
  Never claim a feature works in-game without a step that actually ran in-game.
- Read the local Blizzard source before guessing an API signature: the
  `wow-ui-source` symlink points at the 12.1.7 interface source.
- Keep the owner informed of design trade-offs and of anything that changes
  their game client state (CVars, saved variables, keybinds, layouts).
- Do not add third-party libraries, XML templates, or dependencies without the
  owner agreeing first.

## Layout

The repository root **is** the addon folder: `Interface/AddOns/MyQol` is a
symlink to this directory, so the TOC must stay at the root and every shipped
file must be listed in it.

```
MyQol.toc          addon metadata + load order (Interface 120107)
Util.lua           dependency-free helpers, secret-value guards
Core.lua           saved variables, migrations, event dispatch, feature registry
Commands.lua       /myqol slash command
features/          one or two files per feature: data layer + optional window
dev/               offline mock client, test suite, check script (never shipped)
docs/              architecture decisions and research notes
wow-ui-source      symlink to the Blizzard interface source (read-only)
.agents/skills     third-party WoW addon skill (read-only, not ours)
```

`dev/`, `docs/`, `wow-ui-source` and `.agents/` are outside the TOC on purpose;
never add them to it.

## Build and verify

```sh
dev/check.sh          # luac -p on shipped files + offline suite (123 checks)
```

`dev/check.sh` uses the locally built Lua 5.1 interpreter in
`dev/.toolchain/`. Rebuild it with the steps in `dev/README.md` if it is
missing. In-game verification still needs `/reload` and, for UI or combat
behaviour, a real fight; list those steps in the hand-off instead of claiming
success.

## Lua conventions

- Lua 5.1 syntax only (no `goto`, no bitwise operators, no `table.unpack`).
- Every shipped file starts with `local addonName, ns = ...` and reaches the
  addon through `ns`. The only allowed globals are Blizzard's and the
  documented ones in the TOC (`MyQolDB`, `SLASH_MYQOL1/2`, `SlashCmdList`).
- `local` everything else. Do not create per-file upvalue copies of `ns`
  members that change at runtime; read `ns.db` through the namespace.
- Guard nil aggressively in event handlers: events can arrive before login
  (saved variables not restored yet) and after logout.
- Prefer early returns over nested conditionals; keep functions under ~50 lines.
- Comments explain constraints (why a hook is safe, why an API is avoided), not
  what the code says.
- String formatting with `("..."):format(...)`; user-facing text is English.

## Adding a feature

1. Create `features/<name>.lua` and register it at load time:

   ```lua
   local addonName, ns = ...
   local Util = ns.Util

   local feature = ns:NewFeature({
       name = "short-slug",
       title = "Human readable name",
       description = "One line shown by /myqol list",
       defaultEnabled = false,
       OnEnable = function(self) ... end,
       OnDisable = function(self) ... end,
   })
   ```

2. Register events inside `OnEnable` with the feature table as the token, so
   `ns:UnregisterAllEvents(feature)` can clean up on disable:

   ```lua
   ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, function(event, ...) ... end)
   ```

3. Undo every change in `OnDisable`: frames hidden/destroyed, hooks removed,
   CVars restored, timers cancelled.
4. Expose UI or actions through `ns:RegisterCommand(verb, help, handler)` in
   `OnEnable` and `ns:UnregisterCommand(verb)` in `OnDisable`, so `/myqol help`
   never lists a dead command.
5. Add the file to `MyQol.toc` after `Commands.lua`.
6. Add offline checks in `dev/run.lua` for the parts that are pure logic, and a
   manual in-game checklist for the rest. Keep the view separate from the data:
   a pure `GetReport`-style function is testable, a frame is not.

Prefer snapshot-and-store over live queries when the client only reports the
current character, and treat any stored value as "as of when it was written" —
stamp it with the period it belongs to instead of assuming it is current.

## Client/API constraints (12.1.7, interface 120107)

- The TOC `## Interface:` must match the installed client. Check
  `wow-ui-source/version.txt` and the install; do not bump it blindly.
- **Secret values.** Combat data (health, power, aura counts, damage events) can
  be `secret`. Never compare, concatenate, or do arithmetic on such values
  without an allowed API. Use `Util.IsSecret` / `Util.SafeValue`; transform
  secret data only through `Curve`/`ColorCurve` objects.
- `COMBAT_LOG_EVENT_UNFILTERED` is gone. Use the replacement systems found in
  the Blizzard source instead of copying old addon patterns.
- `SendAddonMessage` is restricted inside instances; do not design a feature
  that needs it in combat.
- Verify every API against `wow-ui-source/Interface/AddOns/...`; the wiki is a
  hint, the shipped source is the contract.
- Avoid protected actions (action buttons, targeting, casting) unless the
  feature is explicitly about them; they need secure code paths and taint care.
- `hooksecurefunc` cannot be undone, so a hooked body must early-return on the
  feature flag; never rely on removing the hook in `OnDisable`.
- Protected writes (`SetPoint`, `Show`, `Hide`, `SetAttribute`, `SetParent`) on
  Blizzard frames must wait for `PLAYER_REGEN_ENABLED`. Never touch frames
  Blizzard marks forbidden.
- Prefer `EventUtil.ContinueOnAddOnLoaded`, `ContinueOnPlayerLogin`, and
  `RegisterOnceFrameEventAndCallback` over hand-rolled load queues.
- Namespace any custom event names: `EventRegistry` is global, so other addons
  can trigger an unnamespaced name.
- Built-in debugging: `/eventtrace` (events + callback traffic), `/dump`,
  `/api`, `/fstack`, `/console scriptErrors 1`.

## Git

- Work on a topic branch for anything larger than a typo. Commit messages
  describe the behaviour change, not the file touched.
- Never commit `dev/.toolchain/`, saved-variable dumps, or the `wow-ui-source`
  symlink.
- Do not push or publish without asking the owner.
