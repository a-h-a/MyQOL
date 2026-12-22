# Feature: Alt sync

Goal: set up action bars, macros and talents **once per class** and let the
other characters of that class pull the same setup, instead of repeating it on
every alt.

This is deliberately the union of two existing addons, minus their manual
workflow:

| Half | Solved by | What we reuse | What we replace |
| --- | --- | --- | --- |
| Talents | Talent Loadout Manager | per-spec loadouts, import/export strings | the string is stored in MyQolDB, not in a Blizzard loadout name the alt may not have |
| Bars and macros | MySlot | the mechanical slot-by-slot porting | no manual export/import: the template is keyed by class and found automatically |
| Keybinds | MySlot | — | dropped; keybinds are account-wide in retail, so there is nothing per-character to sync |

## Shape

```
MyQolDB.sync.templates[classFile][specIndex] = {
    capturedAt  = <time>,
    capturedBy  = "<Name>-<Realm>",
    source      = "logout" | "spec-change" | "manual",
    talents     = "<import string>",
    macros      = { [index] = { name, icon, body } },
    bars        = { [slot] = { type, id, subType } },
}
MyQolDB.sync.follow[charKey]  = true          -- alt opted in to login apply
MyQolDB.sync.template[classFile] = charKey    -- which character owns the template
```

One file per class, one template per spec, because both halves are spec-scoped:
action bars are per specialization in 12.x, and a talent loadout names its own
spec. "Per class" is the user-facing promise; per class **and** spec is the
storage layout.

**Only the first three bars are synced** (slots 1–36: main bar, the two beside
it). Bars 4–6 are where character-specific things live — consumables and flasks
that depend on level and stock, hearthstones, profession tools, quest items.
Copying those to an alt is wrong by design, not merely incomplete, so capture
never reads them, `filled` never counts them, and the signature ignores them
(rearranging a flask must not look like a template change). `SYNCED_BARS` in
`features/AltSync.lua` is the single place to widen this, and each bar past the
third would need a reason other than "it happened to be filled".

## Decisions

**Which character is the template.** Explicit, stored in
`sync.template[classFile]`, set with `/mq sync template`. Nothing is inferred
from level or recency: a template that silently moves is worse than one that is
a nuisance to set.

**Capture is automatic.** The template character's data is captured on
`PLAYER_LOGOUT` and on `PLAYER_SPECIALIZATION_CHANGED`. Logout alone is not
enough: bars are per spec, and only the active spec is readable, so a character
that never logs out in its off-spec would keep a stale template for it. A spec
whose `capturedAt` is older than the class's newest capture is reported as
stale by `/mq sync diff`.

The accepted trade-off: an experimental layout becomes the template. `undo` on
the template side is one revision deep (`MyQolDB.sync.previous`), and `diff`
exists to be looked at.

**Apply is explicit, plus an opt-in `follow` flag.** `/mq sync apply` always
works. A character marked with `/mq sync follow` re-applies at login instead.
Off by default, because stamping over a character the player was deliberately
arranging is the worst failure mode this feature has.

**Talents first, then macros, then bars.** Talent changes are free in retail,
and the import can learn spells that a bar slot needs, so running the import
first turns "skipped: spell not known" into "applied". `undo` is re-applying
the snapshot taken before the apply, and re-applying costs nothing.

**Spell availability is checked, not assumed.** A lower-level alt of the same
class cannot place spells it does not know. Two different questions are
involved, and only using the first one silently drops real slots:

```lua
C_SpellBook.IsSpellKnownOrInSpellBook(spellID)  -- in the spellbook
C_SpellBook.IsSpellKnown(spellID)               -- known, may be granted
```

The client's own documentation for `IsSpellKnown` says it "can also return true
for spells that aren't in the spellbook, such as temporarily-granted
abilities". On the live priest, slots 21/23 and 66/67 held `9484` (Shackle
Undead) and `205364`, both rejected by the spellbook check while the character
can obviously cast them. So "known by either" counts as placeable, and the
probe keeps the two answers separate: a granted ability is *known*, not
*rejected*. That check still removes racials, level-gated abilities and the
other spec's spells without any table of our own, and slots it rejects are
skipped and counted, never silently dropped.

**Macros are remapped, never rewritten.** Bars reference macros by index (1–120
account, 121+ character), so an import builds an index map and rewrites slots
through it. `DeleteMacro` is only ever called on a macro the addon created.

**A template carries only the macros its own bars use.** Copying every macro on
the character would push unrelated account macros (boss buttons, travel
scripts) onto every alt of the class. On apply, a template macro is matched to
an existing one by name and body before anything is created.

## What the client gives us (verified in `wow-ui-source`, 12.1.7)

- `GetActionInfo(slot)` → `type, id, subType`; `C_ActionBar.GetSpell(slot)`,
  `C_ActionBar.HasAction(slot)`. Globals, not documented API, which is why they
  are probed before being trusted.
- Bars are `NUM_ACTIONBAR_PAGES` (6) × `NUM_ACTIONBAR_BUTTONS` (12) slots, page
  `N` owning `N*12-11 .. N*12` (`Blizzard_ActionBar/Shared/ActionButtonUtil.lua`).
- Write path: `C_Spell.PickupSpell` / `PickupMacro` / `C_Item.PickupItem` then
  `PlaceAction(slot)` or `C_ActionBar.PutActionInSlot(slot)`, out of combat.
- Talents: `C_Traits.GenerateImportString(configID)` exports;
  `C_ClassTalents.ImportLoadout(configID, entries, name, importString)` imports
  and takes `(success, errorString)`. `entries` is **not** the string: it is a
  decoded `{ nodeID, ranksGranted, ranksPurchased, selectionEntryID }` list.
- `C_ClassTalents.CanEditTalents()` → `(canEdit, changeError)`;
  `CanChangeTalents()` → `(canChange, canAdd, changeError)`. Refusals are
  transient (combat, editing elsewhere), never a currency.
- The import string names its own spec and the client refuses a string whose
  spec is not the current one — so a spec template only applies while the
  character is in that spec.
- Macro caps are **not** globals any more: `MAX_ACCOUNT_MACROS` and
  `MAX_CHARACTER_MACROS` read `nil` in 12.1.7. The values live in
  `Constants.MacroConsts` (120 and 30), and character macros start at index
  `120 + 1` (`Blizzard_MacroUI/Blizzard_MacroUI.lua` sets `macroBase` to the
  account cap and indexes from there).

## The talent decoder

`ImportLoadout` needs decoded entries, and Blizzard's decoder lives in
`ClassTalentImportExportMixin`, part of the load-on-demand
`Blizzard_PlayerSpells`. Two options, both viable; pick one in phase 2:

1. **Reuse the mixin.** `C_AddOns.LoadAddOn("Blizzard_PlayerSpells")`, then a
   throwaway frame mixed with `ClassTalentImportExportMixin` supplying
   `GetConfigID`, `GetTreeInfo`, `IsInspecting`, `ShowImportError` and
   `OnTraitConfigCreateStarted`. ~30 lines, always matches the client's
   serialization version, but loads the talent UI and depends on internals.
2. **Port the decoder.** The bit stream helpers (`ExportUtil`,
   `ImportDataStreamMixin`) are in `Blizzard_SharedXMLBase`, always loaded; only
   the header read, per-node bit reads and node→entry conversion (~80 lines)
   need porting. Self-contained and offline-testable, but must be revisited if
   `C_Traits.GetLoadoutSerializationVersion()` changes — which we check anyway
   and refuse on mismatch.

## Commands

| Command | What it does |
| --- | --- |
| `/mq sync probe` | read-only report, described below |
| `/mq sync template` | make this character the template for its class, and capture immediately |
| `/mq sync save` | capture the active spec now (claims an unowned class, refuses an owned one) |
| `/mq sync show` | templates stored for this class: slots, signature, age, stale marker |
| `/mq sync diff` | what apply would change on this character, slot by slot, without doing it |
| `/mq sync roles` | where every stored template puts its interrupt, across classes (see [alt-sync-roles](alt-sync-roles.md)) |

## Positions are the product

Bars 1–3 are the combat bars, and the reason to sync them is muscle memory: the
same ability has to sit on the same button on every character of the class. That
makes the *position* the deliverable, and rules out the obvious conveniences:

- **Never compact or shift.** An ability that cannot be placed leaves its slot
  empty; the abilities after it stay where they are. A gap is not an error to
  tidy up, it is the layout.
- **A hole in the template is an instruction to clear.** If the template has
  nothing on slot 7, the alt's slot 7 is emptied, otherwise a leftover ability
  sits exactly where muscle memory expects nothing.
- **Macro identity is content, not index.** The same macro sits at different
  indices on different characters (account pool 1–120, character pool 121+), so
  a slot whose macro has the same name and body is left alone, and one whose
  body differs is replaced.

`Sync:PlanBars(template, current)` turns that into an ordered list of
`place`/`clear` operations keyed by the template's own slot numbers, which is
pure logic and therefore offline-tested (see `dev/run.lua`). `/mq sync diff`
prints it; apply will execute it.

Clearing uses the path Blizzard's own buttons use at drag start:

```lua
PickupAction(slot)   -- lifts the action onto the cursor
ClearCursor()        -- drops it nowhere
```

Both require being out of combat.

## Capture rules

Capture refuses rather than storing something wrong, and every refusal is a
message the player sees:

- in combat (bars can come back secret, and the sweep is not atomic);
- if **any** slot is secret — a partial template is worse than none;
- if no slot is filled, or the character cannot be identified;
- if the spec changes between the start and end of the sweep;
- if another character owns the class template (`save` refuses; `template`
  takes over on purpose).

An unchanged layout does not stack revisions: the record's `capturedAt` moves,
`previous` stays as it was. A changed layout pushes one revision into
`previous`, which is the whole undo story for the template side. Derived fields
are refreshed either way, so a record written before the signature existed, or
during a logout that could not name the spec, is repaired by the next capture
rather than staying wrong until the layout changes.

### Logout is a bad moment to ask who you are

Measured on the live client: during `PLAYER_LOGOUT`/`/reload` teardown,
`GetSpecializationInfo` answers **0** while `GetActionInfo` still reports every
slot correctly. A capture that trusted the live read filed the template under
spec ID `0`.

So the spec ID is remembered whenever it can be read (`PLAYER_ENTERING_WORLD`,
spec change, capture) in `db.sync.specIDs[classFile][specIndex]`, and a logout
capture falls back to it. `SpecInfo` treats any non-positive ID as "not
available now" rather than a value. `show` prints `sig -` for a record without a
signature instead of a bare `nil`.

## Phase 0: the probe

`/mq sync probe` reports, read-only:

- whether `GetActionInfo` hands addon code readable values or **secret** ones
  (if secret, bar capture is impossible as designed and the feature has to be
  rebuilt on another source);
- how many slots are filled, how many are spells, how many those spells are
  known to this character;
- macro counts, caps and whether bodies read;
- `CanEditTalents` / `CanChangeTalents` with the client's own refusal text,
  the active config, the import string length, decoder availability.

## In-game checklist

### Probe, verified on a live client (2026-12-10)

Priest template character, level 90, spec 3 (Shadow, spec ID `258`), 34 account
+ 16 character macros:

- `verdict: bars readable` — 55 filled slots across all six bars, **0 secret**,
  35 spell slots. The bar half is real; capture is possible as designed. Only
  the first three bars are templated, so that 55 includes consumables and tools
  that will never be copied.
- import string 105 chars, serialization version 2, `ExportUtil` and
  `ImportDataStreamMixin` present, `Blizzard_PlayerSpells` **not** loaded, so
  the decoder can be built without loading the talent UI.
- `MAX_ACCOUNT_MACROS` / `MAX_CHARACTER_MACROS` print `nil` as globals — see
  the constants note above. Character macros confirmed at index 121.
- 4 spell slots are rejected by the spellbook check: `9484` and `205364`, twice
  each. Both are abilities the character has without the spellbook listing
  them, which is what forced the two-question check above.

Correction, recorded because it shaped a decision: an earlier run printed
`spec 3 (ID 136207)` and `0 saved`. Both numbers were wrong — `136207` is the
spec **icon** fileID, read because `GetSpecializationInfo` returns `specId`
first and the code took the fourth value. Passing that to
`GetConfigIDsBySpecID` produced the `0 saved`. With the correct `258` the same
client reports **1 saved** loadout. The import-string storage does not depend on
that number: it stands on the fact that the alt never had the loadout, and that
loadout names are per character.

### Still to check in-game

Capture:

1. `/mq sync template` on the character you want as the template → it reports
   `captured spec N: stored, NN slots, N macro(s)`.
2. `/mq sync show` → one line per spec, `sig XXXXXXXX`, `talents NNN chars`,
   age `just now`.
3. Move one ability to a different slot, `/reload`, then `/mq sync show` → the
   slot count is unchanged but `sig` changed. (Slot count cannot prove a
   capture noticed a move; the signature can.)
4. `/mq sync save` from an alt of the same class → refused, naming the owner.
5. On an alt, `/mq sync diff` → one line per slot that would change, with the
   slot number and what is there now; changing nothing must report
   `the synced bars already match the template`.
6. Run `/mq sync probe` once to confirm the four previously rejected spell
   slots now report `granted outside the spellbook` instead of `rejected`.

Apply: not built yet.
