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
class cannot place spells it does not know:

```lua
C_SpellBook.IsSpellKnownOrInSpellBook(spellID)
```

That single check removes racials, level-gated abilities, talent-gated
abilities and the other spec's spells without any table of our own. Slots that
fail it are skipped and counted, never silently dropped.

**Macros are remapped, never rewritten.** Bars reference macros by index (1–120
account, 121+ character), so an import builds an index map and rewrites slots
through it. `DeleteMacro` is only ever called on a macro the addon created.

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

Probe (run once on a character with a full bar, then once in combat):

1. `/mq sync probe` out of combat → `verdict: bars readable`, sane slot count.
2. Enter combat, `/mq sync probe` → the report still prints (values may be
   secret; nothing should raise).
3. Open the talent UI, change a talent, `/mq sync probe` → the import string
   length changes.

Capture and apply, once built: seconds of testing are listed with that phase.
