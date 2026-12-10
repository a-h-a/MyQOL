# Architecture

Decisions behind MyQol and the reasoning for them. Update this file when a
decision changes; it is the record of *why*, while `AGENTS.md` holds the rules
and the code holds the *what*.

## 1. Constraints that drive everything

| Constraint | Consequence |
|---|---|
| Repository root is symlinked into `Interface/AddOns/MyQol` | `MyQol.toc` lives at the root; everything shipped must be TOC-listed, everything else (dev, docs) must not be |
| Personal addon, single maintainer + AI agent | Optimise for reviewability and fast iteration, not for a public API |
| Purpose is replacing single-feature mega-addons | Features must stay small and independently toggleable; no shared "framework" creep |
| Retail 12.1.7, interface `120107` | Blizzard source in `wow-ui-source` is the API reference; secret-value rules apply |
| No build step | Ship plain `.lua` files; no transpiler, no bundler |

## 2. Layout and load order

```
Util.lua -> Core.lua -> Commands.lua -> features/*.lua
```

`Util.lua` is dependency-free. `Core.lua` owns saved variables, dispatch, and
the feature registry. Features load last and only *register*; they never touch
saved variables directly and never handle `PLAYER_LOGIN` themselves.

Why not one file per concern at the top level (as in `MyFirst`)? The feature
count is expected to grow; a `features/` directory keeps the root stable and
makes each feature reviewable in isolation. Why not a `Core/` subdirectory? Two
files do not need a directory, and flat files keep TOC ordering obvious.

## 3. Bootstrap

`Core.lua` registers exactly two lifecycle events on one frame:

- `ADDON_LOADED` (filtered by addon name) → create/repair saved variables.
- `PLAYER_LOGIN` → reconcile every feature with its saved state.

Features must not assume a DB before `ADDON_LOADED`. Anything user-triggered
(commands, settings) runs after login by construction.

## 4. Saved variables

One global table, `MyQolDB`, with an explicit `version` and a migration table:

```lua
{ version = 1, enabled = true, debug = false, features = { ... } }
```

- `Util.FillDefaults` fills missing keys recursively without overwriting, so a
  new option never needs a migration — only a default.
- `migrations[n]` runs once for each skipped version; `version` is bumped in
  the same commit as the schema change.
- Per-feature overrides live in `features[name]`; a missing key means "use the
  feature's declared default", so default changes reach users who never touched
  the setting.

Rejected: per-character profiles (AceDB-style). None of the planned QoL
features are character-specific; if one appears, add a `char` subtree keyed by
`UnitName("player").."-"..GetRealmName()` — the migration hook already exists.

## 5. Event dispatch

One frame, one registration per event, handlers keyed by a token (usually the
owning feature table):

```lua
ns:RegisterEvent("PLAYER_ENTERING_WORLD", self, handler)
ns:UnregisterAllEvents(self)   -- on disable
```

- Reference-counted registration: registering the same event twice is cheap,
  and unregistering one listener does not starve the others.
- Handlers run inside `pcall`, so a broken feature cannot abort the frame for
  everyone else; failures surface in chat instead of the error log only.

Rejected: Blizzard's `EventRegistry:RegisterFrameEventAndCallback`. It is a
real 12.x API and tempting, but it is Blizzard-internal; a private frame keeps
our event ordering and teardown under our control and is trivially mockable.

Rejected: `CallbackHandler-1.0`/AceEvent. A dependency for ~40 lines.

## 6. Feature registry

A feature is a table declared at load time:

```lua
ns:NewFeature({ name, title, description, defaultEnabled, OnEnable, OnDisable })
```

Core owns all state transitions (`SetFeatureEnabled`, `SetEnabled`,
`ApplyAllFeatures`, `ResetDB`) and calls the hooks only on a real change. Rules:

- `OnEnable` may create frames, hooks, and timers; `OnDisable` must undo every
  one of them.
- Feature code reads its own state through `ns:IsFeatureEnabled(name)` rather
  than caching the flag.
- A feature that throws in a hook is reported and stays inert; the rest of the
  addon keeps working.

This is the smallest mechanism that satisfies "independently toggleable" and
"no login handling in features". There is deliberately no dependency ordering
between features and no message bus.

## 7. Secret values

Combat data may be `secret`; feeding it to comparisons or string/number
operations throws or taints the frame. Policy:

- All reads of health, power, and combat values pass through
  `Util.SafeValue`, which returns `nil, true` for secrets.
- Display transformations use `Curve`/`ColorCurve`, never arithmetic.
- A feature that cannot degrade gracefully must be disabled outside combat
  instead of erroring inside it.
- `Util.IsSecret` is a no-op on clients without `issecretvalue`, which keeps the
  offline harness usable.

## 8. UI and options

No options panel yet: with zero features there is nothing to configure, and a
settings tree invented up front is the classic addon-bloat failure.

When the first feature needs configuration, use the Blizzard Settings API
(`Settings.RegisterCanvasLayoutCategory` + `Settings.RegisterAddOnCategory`) and
register a per-feature section from the same metadata the registry already
holds. No AceConfig, no custom scroll frame.

Slash commands remain the debugging surface; settings are for players.

## 9. Dependencies

None at start. A library is accepted only when it deletes more code than it
adds and is vendored under `Libs/` with LibStub. Current candidates, if ever
needed:

| Need | Candidate | Status |
|---|---|---|
| Callbacks | `CallbackHandler-1.0` | not needed, `ns:RegisterEvent` covers it |
| Saved variables | `AceDB-3.0` | rejected, flat table + migrations is simpler |
| Options GUI | `AceConfig-3.0` | rejected, Blizzard Settings API is native |
| Glow effects | `LibCustomGlow-1.0` | only if a feature needs custom glows |
| Minimap icon | `LibDBIcon-1.0` | only if a compass button is requested |

## 10. Testing

`dev/check.sh` is the gate for every change:

1. `luac -p` on every TOC-listed file (Lua 5.1 parser, not 5.3).
2. A warning when a `.lua` file exists outside `dev/` but is missing from the
   TOC.
3. `dev/run.lua`: loads the real addon files in TOC order against
   `dev/mock/wow.lua`, drives login, features, commands, dispatch, migration,
   and the Util helpers. 65 checks today.

The mock only implements what the addon touches; a missing global fails loudly,
which is how the suite catches accidental new API dependencies. UI layout,
secure frames, and secret-value behaviour cannot be proven offline — those need
an in-game checklist.

Rejected: an in-game test addon. Two addons to maintain, and no CI-style gate.

## 11. Open decisions

- **First features.** Not chosen yet. Candidates come from the owner's
  installed addons used for a single capability; each candidate needs a
  behaviour spec and an interference check against that addon before coding.
- **Settings UI timing.** Build it with the first configurable feature, not
  before.
- **Interface version policy.** Stay on the installed client's value; revisit on
  each patch, checking `wow-ui-source/version.txt`.
