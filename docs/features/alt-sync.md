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

The behaviour this feature owes the owner is written as numbered scenarios in
[alt-sync-scenarios](alt-sync-scenarios.md): assign the template character, capture
every layout of it, mirror the class's layouts onto an alt (creating and updating
talent loadouts; the plan exists, the writes do not), and re-apply on level-up. That file also marks which of
those exist today and which are still specification; this file is the "why".

## Shape

```
MyQolDB.sync = {
    owners    = { [classFile] = charKey },                        -- who owns the template
    templates = { [classFile] = { [specIndex] = { [setKey] = record } } },
    specIDs   = { [classFile] = { [specIndex] = specID } },       -- survives logout teardown
    follow    = { [charKey] = true },                             -- opt-in login apply
    undo      = { [charKey] = { bars, macros, at } },             -- what the last apply replaced
}

record = {
    capturedAt = <time>, capturedBy = "<Name>-<Realm>", source = "logout"|"spec-change"|"loadout-change"|"manual",
    specIndex  = 1, specID = 253, pages = { 1, 6, 5 },
    setKey     = "dungeon", setName = "Dungeon",                -- the set this record belongs to
    loadout    = { configID, name, savedLoadout, sharedBars },  -- what the client said was live
    signature  = "6bb2fa99", filled = 22,
    bars       = { [slot] = { type, id, subType, role } },
    macros     = { { index, name, icon, body }, ... },          -- only macros these bars use
    talents    = { importString, serializationVersion, configID, specID, specIndex },
    previous   = { ...same shape, one revision deep... },
}
```

One file per class, one **set** per spec and talent loadout, because both halves
are spec-scoped: action bars are per specialization in 12.x, and a talent loadout
names its own spec. A spec that runs two loadouts — dungeon and raid — has two
bar layouts, and switching loadout is exactly what switches the bars, so the unit
worth storing is the loadout rather than the spec.

**A set is keyed by the name of the config that was live**, because a name is the
only thing an alt can match: config IDs are per character, and the alt's own
loadouts have their own. The ordinary working copy has a name too (the spec name,
live: `25754 "Shadow"`), so the same key is produced on both characters when both
are simply playing their spec; `active` is only used when the client refuses to
name the running config at all.

Which config that is comes from the **talents**, not from the config ID: the
client reports the character's base config as the running one even while a loadout
is applied, so `GenerateImportString` for each saved loadout is compared with the
live string and the match names the set (see the decisions section for the live
evidence). Renaming a saved loadout keeps its set: the config ID is the identity,
so a record that already describes that config is moved to the new name instead of
a second set appearing.

`/mq sync show` lists every set of every spec by name; `apply` and `diff` take an
optional set name (`/mq sync apply raid`). Without a name they resolve, in order:
the set named after the loadout this character is running, then the only stored
set. Two sets and no match is a refusal that lists them — never a guess.

**Only the combat bars are synced**, and which bars those are is explicit. They
are *not* slots 1–36: each bar frame in the client carries its own action page and
a button's slot is `(page - 1) * NUM_ACTIONBAR_BUTTONS + button`
(`SecureActionButtonMixin:CalculateAction`). `MultiActionBars.xml` gives the frames
these pages:

| Edit Mode name | Frame | Page | Slots |
| --- | --- | --- | --- |
| Action Bar 1 | `ActionButton` | 1 | 1–12 |
| Action Bar 2 | `MultiBarBottomLeft` | 6 | 61–72 |
| Action Bar 3 | `MultiBarBottomRight` | 5 | 49–60 |
| Action Bar 4 | `MultiBarLeft` | 4 | 37–48 |
| Action Bar 5 | `MultiBarRight` | 3 | 25–36 |
| Action Bar 6–8 | `MultiBar5/6/7` | 13/14/15 | 145–180 |

The default set is Action Bars 1, 2 and 3 — the three rows the owner fights on —
stored as pages `{1, 6, 5}`. `/mq sync bars` shows and changes it, in bar numbers.

**Which rows belong in a template is answered by contents, not by a checkbox.**
Edit Mode only says what is *shown*; a row of combat abilities and one of potions
look identical to that panel. So `/mq sync bars` classifies every bar from what the
client reports in it: `sync` for spells and macros, `consumables, leave per
character` for items and mounts, `empty` for nothing, `mixed, review` for a bit of
both — and prints the suggested command line. The counts are per bar and never
inferred from Edit Mode.

What is *not* in the default set is where character-specific things live —
consumables and flasks (level- and stock-dependent), hearthstones, profession
tools, quest items — so copying them to an alt would be wrong by design, not
merely incomplete. A record is stamped with the set it was captured over, and a
template captured over a different set is refused rather than planned against
slots it never read (those slots would read as "template empty" and be cleared).

## Decisions

**Which character is the template.** Explicit, stored in
`sync.owners[classFile]`, set with `/mq sync template`. Nothing is inferred
from level or recency: a template that silently moves is worse than one that is
a nuisance to set.

**Apply is opt-in per character.** `/mq sync apply` always works; logging in and
applying automatically needs `/mq sync follow` on that character. A feature that
rewrites bars unprompted on every alt is the kind of thing that gets an addon
deleted after one surprise, so the default is off and the opt-in is stored per
character. The template owner never follows its own template.

**The addon never switches talents, and that is now a rule with evidence.** The
first attempt did: `/mq sync sweep` called `C_ClassTalents.LoadConfig` to walk the
saved loadouts and capture each set. Two live runs killed it:

- The client reports the character's **base** config as the running one even
  after a loadout is applied. `GetActiveConfigID` answered `25754 "Shadow"` while
  the talent UI had `M+`, then `Raid`, applied — applying a loadout writes its
  talents *into* the base config.
- `LoadConfig` on that base config answers `Error`, because the client only loads
  configs from `GetConfigIDsBySpecID`. So the sweep had no way back: the first run
  left the priest on the last loadout it visited and committed that loadout's
  talents seconds later (`You have unlearned [Dominate Mind]`).

Switching talents to read a second set therefore costs the player their talents
when anything goes wrong, for a convenience that the normal play pattern already
provides. The command is gone.

**One deliberate exception: `/mq sync import <set>` ends on the loadout it wrote.**
Decided with the owner after review. The sweep switched *to read*; the import
switches *to deliver*, and the two differ in the way that mattered:

- the run ends on a **saved** loadout, the one the player named, never on the base
  config the client cannot load back — the no-way-back failure is what killed the
  sweep;
- a loadout that keeps its own bars only shows them while it is active, so its bars
  can only be written in that state, and `/mq sync loadouts` can only read
  `talents as now` for the config being run;
- the switch is reported in the same breath as the import, so it is never silent.

Everything else still never switches talents: capture, apply, diff, undo, follow.

**A set is named by the loadout the client has applied.** The config ID cannot
answer "which loadout am I running" (it always reports the spec's working config),
so two signals are asked, in this order:

- **the talent UI's selection** (`C_ClassTalents.GetLastSelectedSavedConfigID`)
  names the set, because it is what the client itself acts on: on login it loads
  that loadout, and it survives talent edits made after applying it. The stamp
  records `bySelection`, and the label reads `(own bars), via the talent UI
  selection` — provenance, because a stored record cannot claim which loadout the
  UI has selected now;
- **the talents** (`C_Traits.GenerateImportString`), because an applied loadout
  *should* serialize to the live string. This is the fallback, and the primary
  answer only when there is no selection;
- neither answers (no selection, a selection that is no longer a valid config, and
  no talent match) → the capture keeps the base config's name, the working set.

The order used to be the other way round. It was swapped after a live read
(2026-12-23, 12:11) showed a loadout that had been applied, selected, and
committed by the client still answering `talents differ` on both saved loadouts:
whatever a saved config serializes to, it is not reliably the live string, so the
talents cannot lead. Nothing in the store depends on it — the selection names the
set either way.

The selection is a persisted preference, not a proof, and Blizzard treats it the
same way: `ClassTalentsFrameMixin:CheckSetSelectedConfigID`
(`Blizzard_ClassTalentsFrame.lua:234`) reads it, discards it when it is no longer
a valid config ("this can happen due to loadout deletion, or base spec config
being saved as last selected"), and otherwise hands it to
`SetSelectedSavedConfigID`, which *loads* it on login (unless `skipLoad`). So it
is the loadout the client re-applies, which is why it answers "which bars are on
screen" better than the talent points do — the points stop matching the moment a
node is changed by hand.

The consequence for the player is the flow they already have: switch loadout the
way you normally play, and each switch captures that loadout's set. Nothing needs
to be scheduled, entered, or restored. A loadout whose talents are identical to
another's cannot be told apart by talents alone — those two share one set as far
as this data can say, and the selection is what separates them.

A set captured on a loadout that keeps its own bars is stamped as such, so
`/mq sync apply` only puts it on an alt that runs a matching own-bars loadout —
which is the loadout-mismatch guard doing its job.

**One set, one record.** A capture that cannot name its loadout (the client would
not list the loadouts, a logout, or a layout that matches none of them) used to be
filed under the spec's working config *in addition to* the set the same layout
already had. The live report showed the result: spec 3 held `set "Raid"` and
`set "Shadow"` with the same signature, the same 30 slots and the same 105-char
talents — one layout under two names, and an alt asked to choose between them. So
the store enforces the rule:

- a capture that **can** name its loadout drops any *unnamed* record holding the
  same layout (same pages, slots, macros **and** talents) — that copy says nothing
  the named one does not;
- a capture that **cannot** name its loadout joins a set that already holds exactly
  that layout, rather than inventing a second name — but only when exactly one set
  matches, because picking between two would be a guess;
- two **named** loadouts holding the same layout stay two sets. Saving a loadout
  copies the live talents, so this is normal, and the talent UI's selection is what
  separates them.

"Same layout" is deliberately strict: two loadouts can hold identical bars and
different talents, and a capture of the working config's bars next to a loadout's
own bars is two sets even when the slots look alike. The stamp of the *stored*
record decides "unnamed", never a live query, because a capture at logout cannot
ask the client anything.

**Capture is automatic, and the wait is measured.** The template character's data
is captured on `PLAYER_LOGOUT`, on `PLAYER_SPECIALIZATION_CHANGED`, and on
`PLAYER_TALENT_UPDATE` / `TRAIT_CONFIG_UPDATED` — loading a talent loadout changes
talents and bars together, so that is the moment a new set appears and the moment
an existing one can be relabelled. There is no "capture all layouts" command: the
sweep that switched loadouts by API was removed (see above), so a set is filled by
*playing* it. From a clean state that means activating each layout once, which is
the same gesture you use whenever you edit one, and that gesture is the hook.

The capture does not fire on a fixed delay. It polls what it would file — synced
slots, talents, spec, loadout answers — every 0.5 s and fires when two reads in a
row agree, capped at 10 s. A fixed 2 s wait was measured to be too short: a loadout
applied live had its talent commit land about four seconds after the call, and the
sweep that read at two seconds read the layout it was leaving. One wait is kept
pending at a time, because a single switch asks twice (`PLAYER_TALENT_UPDATE` and
`TRAIT_CONFIG_UPDATED`) and the wait polls the live state anyway. Logout alone is not enough: bars are per spec, and only the
active spec is readable, so a character that never logs out in its off-spec would
keep a stale template for it. Similarly only the active *loadout* is readable, so
a set is filled while it runs — on the template character, activate the loadout,
and the capture files it under that loadout's name. Age is printed per set and
nothing is called stale: only the live set's bars can be compared with what was
stored, so a set that has not been captured recently says nothing about whether it
is behind.

The accepted trade-off: an experimental layout becomes the template. `undo` on
the template side is one revision deep (`MyQolDB.sync.previous`), and `diff`
exists to be looked at.

**Apply is explicit, plus an opt-in `follow` flag.** `/mq sync apply` always
works. A character marked with `/mq sync follow` re-applies at login instead —
a real login only: `PLAYER_ENTERING_WORLD` also fires on zoning and on a UI
reload, and neither may overwrite bars the player is looking at. Off by default,
because stamping over a character the player was deliberately arranging is the
worst failure mode this feature has.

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
- **Some spells are reported as macro actions.** In 12.1.7 a slot can read
  `("macro", <spellID>, "spell")` — Blizzard's own `ActionButton.lua` compares
  exactly that pair. The `id` is a spell ID, not a macro index, so the addon
  normalises that shape to a plain spell at every read (capture, plan, read-back,
  apply). Without it, such a slot never matches, gets rewritten on every run, and
  apply tries `PickupMacro(121536)`, which cannot work. Seen live: Angelic
  Feather (121536) on slot 11.
- Bars are `NUM_ACTIONBAR_PAGES` (6) × `NUM_ACTIONBAR_BUTTONS` (12) slots, page
  `N` owning `N*12-11 .. N*12` (`Blizzard_ActionBar/Shared/ActionButtonUtil.lua`).
- **Loadouts can own their bars.** A character has several talent loadouts per
  spec, and each one carries `usesSharedActionBars` (`C_Traits.GetConfigInfo`),
  toggled by the "Use shared action bars" checkbox in the loadout edit dialog
  (`Blizzard_ClassTalentLoadoutEditDialog.lua`, `C_ClassTalents.SetUsesSharedActionBars`).
  Shared (the default) means the spec's one set; unticked means that loadout
  swaps in a set of its own when activated. So the bar sets per spec are one
  shared set plus one per loadout that opted out. The flag only *means* that for
  a saved loadout: the active config the client reports can be one that is not
  in `GetConfigIDsBySpecID` at all, and its flag reads `false` — the ordinary
  state. Reading that at face value marked every character as "own bars" and
  would have refused every apply (see the live note below), so the flag is
  stamped only when the active config is one of the spec's saved loadouts. The number of loadouts is
  server-side: `C_ClassTalents.CanCreateNewConfig()` gates the button.
  Consequences here: only the **active** config's bars are readable or writable
  (no API reaches another config's slots), while `GenerateImportString(configID)`
  takes any config, so talent strings could be captured for all loadouts in one
  pass where bars cannot.
- **One read answers a config's metadata.**
  `C_Traits.GetConfigInfo(configID)` returns the whole `TraitConfigInfo` —
  `ID`, `type`, `name`, `treeIDs`, `usesSharedActionBars` — for **any** config ID,
  applied or not. That is why a loadout can be named and classified while the
  character is running something else: the live read above is only needed for the
  *slots*. It is documented `MayReturnNothing` and its fields can be secret, so
  the addon reads it through one helper and treats a missing answer as "unknown",
  never as shared bars; `treeIDs` is not used, because two loadouts can share a
  tree set and still differ in points, which is what the import string compares.
- Write path: `C_Spell.PickupSpell` / `PickupMacro` / `C_Item.PickupItem` then
  `PlaceAction(slot)` or `C_ActionBar.PutActionInSlot(slot)`, out of combat.
- **Bars belong to a spec, not to the character.** The action bar code has no
  spec logic at all (no `GetSpecialization` anywhere in `Blizzard_ActionBar*`),
  so the swap is server-side: each character keeps a bar set per active spec and
  the client is simply handed the current one. Edit Mode agrees — it re-reads
  `C_EditMode.GetLayouts()` on `PLAYER_SPECIALIZATION_CHANGED` and announces the
  layout change (`Blizzard_EditMode/Shared/EditModeManager.lua`). That is why a
  template is keyed per class *and* spec index, and why capture after a spec
  change or a loadout load waits for the bars to stop changing (see "the wait is
  measured" below).
- **Slots 1-12 are page-driven, the multi-bars are not.** There is one set of
  `NUM_ACTIONBAR_PAGES * NUM_ACTIONBAR_BUTTONS` slots; a button reads slot
  `(page - 1) * 12 + button`. `ActionBarController_UpdateAll`
  (`Blizzard_ActionBarController/ActionBarController.lua`) only re-points the
  *main* bar's `actionpage` attribute: vehicle → `GetVehicleBarIndex()`, override
  → `GetOverrideBarIndex()`, temp shapeshift (druid forms) →
  `GetTempShapeshiftBarIndex()`, otherwise `GetActionBarPage()` (the bonus bar
  index while one is active). MultiBar pages 3, 4, 5, 6, 13, 14, 15 are fixed.
  So while a form, vehicle or bonus bar is up, slots 1-12 hold *that page*, not
  the character's row 1 — capture and apply both refuse
  (`HasVehicleActionBar` / `HasOverrideActionBar` / `HasTempShapeshiftActionBar`
  / `HasBonusActionBar` / `GetActionBarPage() ~= 1`). Without the guard a druid
  capturing in cat form would file the form bar as row 1 and stamp it onto every
  alt.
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
`Blizzard_PlayerSpells`. Talents are captured but **not applied yet**: apply
covers bars and macros. When they are, talents go first in the run (they are
free to change in retail and can unlock abilities the bars want), and one of
these two options gets picked:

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
| `/mq sync show` | sets stored for this class, by spec and set name: slots, signature, age, and the loadout each was captured on |
| `/mq sync diff [set]` | what apply would change on this character, slot by slot, without doing it |
| `/mq sync apply [set]` | put one of this class's sets on this character (bars 1–3, macros); no name = the set named after this character's live loadout |
| `/mq sync undo` | put back the bars the last apply replaced (one deep, per character). Refuses on a different spec than the apply ran on; a refused undo and a *partially* applied restore both keep the snapshot so they can be retried, and a snapshot of empty bars is restored as empty rather than refused |
| `/mq sync follow` | toggle applying the template automatically on a real login. Zoning, instance transitions and `/reload` never apply: those are moments the player is looking at their own bars |
| `/mq sync roles` | where every stored template puts its interrupt, across classes (see [alt-sync-roles](alt-sync-roles.md)) |
| `/mq sync slots` | every action slot, bar by bar, read-only — matches what you see in Edit Mode to slot numbers, and ends with a signature over the synced bars to compare after switching loadout or spec |
| `/mq sync bars` | which bars a template covers: shows the set with what each row holds, or sets it in bar numbers (`/mq sync bars 1 2 3`) |
| `/mq sync loadouts` | this spec's talent loadouts with their config IDs, which one is active, which one the talent UI has selected, whether each keeps its own action bars, whether its talents are the ones you are running right now, and which set a capture would file the bars under |
| `/mq sync mirror` | read-only plan for this character as an alt: per set whether it would update an existing loadout or create one, which of this character's loadouts the template does not define (reported, never deleted), and which layout the run would end on |
| `/mq sync import <set>` | write one stored set's **talents** into a talent loadout on this character (`/mq sync apply <set>` still does its bars), and report which of the three things the client did with it |

### The flow, with two sets

Switching talent loadout is what switches the bars, so the template character is
where the sets are made and the alt is where one is chosen:

1. **Template character: play the way you already do.** Switching talent loadout
   is what switches the bars, and it fires `PLAYER_TALENT_UPDATE`; a couple of
   seconds later the capture files the bars under the loadout whose talents are
   live. A set that is never loaded cannot be read, so it cannot be stored — and
   the addon does not switch loadouts itself (see the decisions above: the client
   reports the base config, and cannot be switched back to it).
2. **`/mq sync show`** lists them: `spec 3 (ID 258), set "Dungeon": 30 slots sig
   ...`, `spec 3 (ID 258), set "Raid": 28 slots sig ...`.
3. **Alt: load the loadout whose bars you want** (the same loadout the template's
   set was named after), then `/mq sync apply` — the live loadout name picks the
   set.
4. **Or name it:** `/mq sync apply raid`. With two sets stored and a live config
   that matches neither, a bare `/mq sync diff` or `/mq sync apply` refuses and
   lists the sets, so the wrong layout is never written over the right one.
5. `/mq sync undo` puts back what the apply replaced, per character, one deep.


## Positions are the product

Bars 1–3 are the combat bars, and the reason to sync them is muscle memory: the
same ability has to sit on the same button on every character of the class. That
makes the *position* the deliverable, and rules out the obvious conveniences:

- **Never compact or shift.** An ability that cannot be placed leaves its slot
  empty; the abilities after it stay where they are. A gap is not an error to
  tidy up, it is the layout.
- **A hole in the template is an instruction to clear.** If the template has
  nothing on slot 7, the alt's slot 7 is emptied, otherwise a leftover ability
  sits exactly where muscle memory expects nothing. The one exception is an item
  the template holds and the alt cannot: that slot is left exactly as it was,
  because the alt's own consumable is not the wrong thing to have there.
- **Macro identity is content, not index.** The same macro sits at different
  indices on different characters (account pool 1–120, character pool 121+), so
  a slot whose macro has the same name and body is left alone, and one whose
  body differs is replaced.

`Sync:PlanBars(template, current)` turns that into an ordered list of
`place`/`clear` operations keyed by the template's own slot numbers, which is
pure logic and therefore offline-tested (see `dev/run.lua`). `/mq sync diff`
prints it and `/mq sync apply` executes it.

Clearing uses the path Blizzard's own buttons use at drag start:

```lua
PickupAction(slot)   -- lifts the action onto the cursor
ClearCursor()        -- drops it nowhere
```

Both require being out of combat.

## Apply: how a run works

`/mq sync apply` executes the plan that `diff` printed, in this order:

1. **Refuse or nothing.** Combat, a vehicle, something already on the cursor, a
   non-normal main-bar page, another addon that owns bars
   (`TalentLoadoutManager`, `MySlot`), a secret slot, a stored record from a
   different bar set, or an empty record all refuse the *whole* run before the
   first write. There is no half-applied state to clean up afterwards.
   The loadout check compares the record's `usesSharedActionBars` with the live
   one: a template captured on a loadout with its own bars is not written into a
   shared-bar loadout, or the other way round. An unknown flag on either side is
   not a mismatch — a client that cannot answer must not block every apply.
2. **Snapshot.** The current bars and their macros are stored in
   `sync.undo[charKey]` so `undo` can put them back.
3. **Macros.** For every macro the plan actually places, an existing macro with
   the same name *and* body is reused (its index is remapped into the template's
   slot), otherwise one is created in the character pool and written with
   `EditMacro`. Reuse is not a nicety: the pools are 120 + 30 and a character
   macro that gets recreated on every apply is a leak the player has to clean up
   by hand.
4. **Bars.** Each operation lifts and drops through the cursor path above, then
   **reads the slot back** with `GetActionInfo` and compares. A placement that
   does not read back as written is reported as `landed wrong`, not as done.
5. **Report.** Per slot: what was placed, cleared or skipped, with the reason.
   Totals on the last line. `apply` is idempotent: a second run on a synced
   character reports `already match` and writes nothing.

Skip reasons are deliberate and separate from failures:

| Skipped | Why |
| --- | --- |
| `not in the bags` | the template's item is character-specific; the alt's slot is left exactly as it was, never cleared in the name of an item this character cannot have |
| `not in this character's spellbook` | the template holds an ability this character does not have — a racial of the template's race, or another class's spell. The spellbook is consulted only to word the failure, never to predict it (see the live note below) |
| `<type> actions are not synced yet` | companions and pet actions have no pickup path in addon code, so they cannot be reproduced; the slot is left empty rather than wrong |
| macro `not written` | no macro slot left, or the client refused the write |

The first two repeat on every run by design: a hole the template has and the alt
cannot fill stays a hole, and it is cheaper to re-report four lines than to carry
a per-character "ignore this slot" list that drifts from reality.

### "My bar 3 did not change"

Measured the hard way, on a live client: the row a player calls "bar 3" was empty
on the alt after an apply that had reported 20 placements, all verified. The cause
was this addon's own mapping, not the write path. The main bar, `MultiBarBottomLeft`
and `MultiBarBottomRight` are pages 1, 6 and 5, so a player's three stacked rows
are slots 1–12, 61–72 and 49–60 — while the addon was syncing 1–36, i.e. the main
bar's *pages 2 and 3*, which no visible bar shows.

`/mq sync slots` prints every bar with its page, its slot range and whether it is
in the configured set, so this is answered by a read instead of by comparing
icons. The same read also proves an apply: the row the addon wrote shows the
template's charges and gaps, the rows it did not write still show the alt's own.

A skipped slot is **cleared**, never left holding the alt's old ability: apply
empties the slot before it lifts anything, so a slot it cannot fill ends up empty,
and the report says so.

## Capture rules

Capture refuses rather than storing something wrong, and every refusal is a
message the player sees:

- in combat (bars can come back secret, and a read is not atomic);
- if **any** slot is secret — a partial template is worse than none;
- if no slot is filled, or the character cannot be identified;
- if the spec changes between the start and end of the read;
- while the main bar is pointed at another page: a vehicle, an override bar, a
  druid form (temp shapeshift) or a bonus bar makes slots 1-12 hold *that* page,
  so they would be filed as row 1;
- while another addon that owns these slots is loaded: a loadout manager with
  bars per loadout (`TalentLoadoutManager` and forks) or a bar backup tool
  (`MySlot` and friends), matched by name substring. It is a hard refusal, not a
  warning — those bars belong to the selected loadout or to a stored copy, not
  to the spec, and this feature exists to replace exactly that. Installed but
  disabled is fine;
- if another character owns the class template (`save` refuses; `template`
  takes over on purpose).

`apply` refuses for the same reasons it cannot write (combat, vehicle, cursor,
page, loadout manager) before its first write, plus a record whose bar set no
longer matches the configured one.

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

Measured twice, second time the hard way: **0 is truthy in Lua.** A cache entry
or a record field holding `0` was served as a spec ID, copied into every later
capture and printed as `ID 0` in `diff`. Both the cache write and the cache read
now reject non-positive IDs, an unchanged capture only repairs a *positive* ID,
a capture that cannot read the ID inherits the stored one, and saved data is
swept once at load. Unknown IDs print as `-`.

## Phase 0: the probe

`/mq sync probe` reports, read-only:

- whether `GetActionInfo` hands addon code readable values or **secret** ones
  (if secret, bar capture is impossible as designed and the feature has to be
  rebuilt on another source);
- how many slots are filled, how many are spells, how many those spells are
  known to this character;
- macro counts, caps and whether bodies read;
- which write-path functions exist (`PlaceAction`, `PickupAction`,
  `GetCursorInfo`, `CreateMacro`, `EditMacro`, the three pickups), since apply
  depends on all of them;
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

The spec ID now comes from the client's own helper, `PlayerUtil.GetCurrentSpecID()`
(`Blizzard_SharedXML/UnitUtil.lua:36`), which is
`C_SpecializationInfo.GetSpecializationInfo(C_SpecializationInfo.GetSpecialization())`
— the same number with no index to get wrong. `GetSpecializationInfo` stays as
the fallback for a client that does not expose `PlayerUtil`, and `/mq sync
loadouts` prints both numbers when they disagree. `C_ClassTalents.GetActiveSpecID`
is not an API in 12.1.7 (no hit anywhere in the source), and
`GetConfigIDsBySpecID(PlayerUtil.GetCurrentSpecID())` is exactly the pair the
loadout list uses.

### Verified in game, and not

Verified on a live client (12.1.7, priest template character and one alt of the
same class and spec), meaning a step ran in game and its result was read back:

| Path | Evidence |
| --- | --- |
| capture (manual, logout, spec change) | 30 slots, 1 macro, signature stable across runs |
| `diff` / plan | `19 to place, 3 to clear, 11 already match`, matching the record's 30 slots |
| spell placement | 23 spells placed across two runs, `0 landed wrong` |
| clearing a template hole | slots 68, 69, 71 emptied, the alt's old spells named in the report |
| `PickupMacro` + reuse by name and body | slot 53 `MixPet`: `0 created, 1 reused` |
| item skip | 4 items `not in the bags`, the alt's own actions left in place |
| the spellbook check being advisory | `17`, `205364`, `9484` placed although the checks reject them |
| the bars actually looking right | owner confirmed rows 1–3 match the template in game |

Never run in game, so treat as unproven:

- `CreateMacro` / `EditMacro` (`0 created` every time). The recipe is a
  **character** macro on the template: account macros are shared by every
  character (pool 1-120), so the alt already has them and reuse always wins.
  Never delete an account macro to force creation — it is shared, so it
  disappears from the template character too.
- `undo`, and the `follow` opt-in (apply on login).
- `/mq sync mirror`, which is read-only and offline-tested against fixtures. Running
  it on the priest alt is the check: the plan should name the same loadouts the
  talent UI shows, and `Other` (if it is still there) as not in the template.
- The **talent rows** and `/mq sync import`: no in-game run has written talents yet.
  The read half is cheap to check first — `/mq sync probe` prints
  `import string N chars, M node row(s)`, and `M` must be a real count (30-ish for
  one spec), not `0` and not "no readable".
- The refusal paths: combat, vehicle, cursor, main-bar page, another bar-holding
  addon, bar-set mismatch, pages mismatch. Each is offline-tested only.
- A class with no template (no apply) and a second class at all.
- Whether a loadout that keeps its own bars really swaps a different set in.
- **Sets themselves**: per-set storage, the capture on a loadout load
  (`PLAYER_TALENT_UPDATE`), a renamed loadout keeping its set, and the bare
  `apply` that resolves through the live loadout name. All offline-tested only.
  Everything verified above ran with a single set per spec.
- **Set attribution by talents**: that a loadout applied in the talent UI makes
  the next capture name that loadout. `/mq sync show` is the read: the set name
  should change from the base config's name to the loadout's when you switch, and
  the capture line says `filed under set "..."`. Offline-tested only.
- **Whether a loadout that keeps its own bars really swaps a different set in**:
  switch to it, run `/mq sync slots` and compare the `synced bars signature` with
  the working set's. Two different signatures means private sets are real.

### Not implemented yet

The scenarios in [alt-sync-scenarios](alt-sync-scenarios.md) are the target. These
parts of it do not exist yet, and none of them is claimed as working:

- mirroring talent **loadouts** onto an alt as one run (create, rename, delete,
  activate). `/mq sync mirror` prints the plan — which sets would be updated, which
  created, which of this character's loadouts the template does not define, and
  which layout it would end on — and `/mq sync import <set>` writes one set's
  talents, but nothing deletes or renames a loadout, and the plan never writes;
- re-applying a layout on `PLAYER_LEVEL_UP`;
- removing a set when its loadout is deleted on the template character.

### Writing talents onto an alt: what the client does

The import string cannot be fed to the client. `C_ClassTalents.ImportLoadout`
takes decoded rows (`{ nodeID, ranksGranted, ranksPurchased, selectionEntryID }`,
one per entry for a tiered node) and only *also* accepts the string. Blizzard's
decoder is Lua inside `Blizzard_PlayerSpells`
(`ClassTalentImportExportMixin:ConvertToImportLoadoutEntryInfo`), so instead of
copying it, the template character stores what the client's own export reads out of
each node (`TalentNodes`, from `C_Traits.GetTreeNodes` + `GetNodeInfo`):

| Stored | Read from the live node | Why |
| --- | --- | --- |
| `ranksGranted` | `activeRank - ranksPurchased > 0` | a rank the client gave away is not a rank paid for |
| `ranksPurchased` | `ranksPurchased` | the absolute count; the string only carries it when it is not the node's maximum |
| `selectionEntryID` | `activeEntry.entryID` | which option of a choice node was taken |
| `tiered` | `type == Enum.TraitNodeType.Tiered` | a tiered node spreads its ranks over its entries, and that split needs each entry's size — read on the character doing the import |

`/mq sync import <set>` imports into the config the client is editing and then reads
back what happened, because the API does not say. Three outcomes, three reports:

1. **A new loadout appeared.** The client allocates one (Blizzard gates its own
   import on `CanCreateNewConfig`). If the character already had a loadout with that
   name, the run says so — deleting the stale one is a talent-UI step, never a side
   effect of an import.
2. **The existing loadout was rewritten.** Nothing new in the list, and that
   loadout's own talents now equal the set's.
3. **The talents landed in the working config.** The config the import was handed is
   the config it edited, which is this character's base config, not a loadout. Then
   the report says to save it under the set's name in the talent UI — the talents are
   live, but nothing named it.

`/mq sync apply <set>` still does the bars, and the bar-set stamp decides whether they
land on that loadout's own set or on the spec's shared one.

Live checklist for the first run (an alt, one set):

1. `/mq sync probe` → `import string N chars, M node row(s)` with `M` a real count
   (30-ish for one spec), not `0` and not "no readable".
2. `/mq sync mirror` → the plan names the set and has no
   `no talent rows stored for` line.
3. `/mq sync import m+` — a set whose talents differ from what the alt runs now.
4. Read the report, then `/mq sync loadouts`: the new or rewritten loadout must be
   listed, read `talents as now`, and be the set a capture would file under.
5. `/mq sync apply m+` for the bars, and check the three rows in the UI.
6. `/reload`: the client re-applies the selected loadout on login, so the talents and
   the bars must both come back as steps 3–5 left them. That relog is also the check
   for a low-level alt, where the client imports what the character can hold.

### Still to check in-game

0. **Before any of this: remove or disable the other bar holders.**
   `TalentLoadoutManager` (its per-loadout bar swap at least) and `MySlot`
   (whole addon — restoring a stored copy is what it is for) both make the live
   bars say nothing about the spec. While either is loaded, capture and apply
   refuse it by name. Installed but disabled is fine — that is the state to test
   in. Both were removed on the owner's client, so an apply from now on should
   never see this refusal.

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

Apply (bars and macros; talents are still capture-only):
1. On an alt of a class that has a template, `/mq sync diff` first. Note the
   slots it lists — that is exactly what `apply` should touch.
2. `/mq sync apply`. Expect one line per slot, then
   `N placed, N cleared, N skipped, 0 landed wrong`.
3. Check the three bars in the UI, not just the chat lines: the abilities are on
   the template's buttons, and the slots the template leaves empty really are
   empty (no leftover ability sitting where nothing belongs).
4. Press a placement that involves a macro. It must fire what the template's
   macro fires, even though the macro's index differs. Then `/macro` (or the
   macro UI) and confirm the body and name match, and that a macro with the same
   body was *not* duplicated.
5. Bars 4–6 must be untouched.
6. `/mq sync undo` → the alt is back to the layout from step 1, followed by
   `nothing to undo` if run again.
7. `/mq sync follow`, then log out and back in (a `/reload` must *not* apply):
   within a few seconds the `alt sync: following the ... template` report appears
   and the bars match. Zone into an instance: no apply. `/mq sync follow` again,
   log out and in: no apply, no messages.
8. Try `/mq sync apply` during combat and with something held on the cursor: it
   must refuse and change nothing.
9. Log the template character in and apply there: `already match`, no writes.

### Apply, first live run (2026-12-22)

Priest alt of the template character, same spec (Shadow). The plan was 24 places and
1 clear; the run reported **`20 placed, 1 cleared, 4 skipped, 0 landed wrong`**
and every placement read back as written.

What that run settled:

- **The spellbook check is not a placement predicate.** Slots 21 (`9484`) and 23
  (`205364`) were placed, although `probe` calls both spells rejected by
  `IsSpellKnownOrInSpellBook` *and* `IsSpellKnown` on the same character. Had
  apply pre-filtered on those checks, two working buttons would have been left
  empty. Verify after writing; never predict.
- **Racials are skipped, not copied.** `7744` (Will of the Forsaken) and `20577`
  (Cannibalize) came back with an empty cursor: they are the templates' race, not
  this alt's. Slots left empty, run continued.
- **Items are character-specific.** `137663` and `224552` were `not in the bags`.
- **The bar mapping was wrong, and only the screenshots showed it.** `20 placed`
  went to slots 1–36, of which only 1–12 are a row the player can see. The three
  visible rows are pages 1, 6 and 5 (slots 1–12, 61–72, 49–60), so the synced set
  became Action Bars 1–3 as pages `{1, 6, 5}` and configurable. `0 landed wrong`
  was true and still not enough: a verified write into a bar nobody looks at is
  still the wrong bar.
- The macro half was **not** exercised: this spec's bars 1–3 hold no macro slots,
  so `CreateMacro` / `EditMacro` / `PickupMacro` have not run in-game yet. Putting
  one account macro on a bar-1 slot of the template character and applying is the
  test for that path.

### Apply, second live run: the macro path (2026-12-22, 12:39)

The template now holds one macro on slot 53 (`MixPet`, character pool index 17),
so the same apply exercises the half that had never run. Diff said
`19 to place, 3 to clear, 11 already match`; the run reported
**`15 placed, 3 cleared, 4 skipped, 0 landed wrong`** and
**`1 macro(s): 0 created, 1 reused`**.

- **`PickupMacro` works and reuse works.** `MixPet` is a *general* macro: the
  account pool is shared by every character, so the alt already had it under the
  same index and reuse found it by name and body. That is the branch that protects
  against the 120 + 30 pool leaking one macro per apply. It also means this run
  proves the general case only — a character macro (pool 121+) is the one that
  needs remapping, and the offline suite covers that path.
- **`CreateMacro` / `EditMacro` are still unverified**: `0 created` means the
  creation branch did not run. `MixPet` is a *general* macro, shared by every
  character, so the alt had it before the run and reuse was the only possible
  outcome — the same index even points at the same macro. The test needs a
  character macro on the template (pool 121+) that the alt does not have; then
  `PickupMacro` cannot find a match by name and body and creation runs. Deleting
  an account macro is not a way to force it: it is shared, so the template
  character loses it too.
- **The four item slots skip, as designed.** `258138`, `241305`, `44606`, `45057`
  are `not in the bags` on the alt, and its own actions stayed in 54, 55, 57, 58.
  Those four lines will therefore reappear on every diff for this character: the
  template's positions are unreachable there.
- **A template spell replaced the alt's mount.** Slot 60 held `summonmount
  268435455` and now holds spell `1706`: position wins, which is the point, but it
  means anything worth keeping must not live inside the synced rows. Bar 3 ends at
  slot 60, so a mount parked there is inside the set.
- Slots 63, 66 and 67 (`17`, `205364`, `9484`) placed again although the spellbook
  checks reject them, consistent with the first run: the checks word failures,
  they do not predict them.

### Loadouts, first live read (2026-12-22)

`/mq sync loadouts` on the priest template (spec 3, Shadow) answered:

```
spec 3 (258 Shadow): 1 loadout(s)
  1. TalentLoadoutManager - own bars
  1 of 1 loadout(s) keep their own bars; ...
```

That loadout is **TalentLoadoutManager's own leftover**: the addon created a
loadout named after itself with private bars so it could swap a set per loadout.
Removing the addon does not remove the loadout, so the character still has one
loadout that owns a bar set. Nothing is broken, but there are two lessons:

- The name of a loadout is the only handle a player has on it; a loadout whose
  name is another addon's is a leftover to clean up in the talent UI (tick "Use
  shared action bars", which asks to confirm, or delete it after capturing what
  it holds).
- The first version of the report could not say *which* loadout was active when
  the client's active config was not among the saved ones: the list showed no
  marker at all. The tail now names the running config as what it is — `running
  config: 25754 "Shadow" - the spec's own working config, not a loadout` — and
  `capture`/`show` name the loadout they stamped.
- **The second read killed the guard's premise.** The active config was
  `25754 "Shadow"`, not one of the saved loadouts, and `usesSharedActionBars`
  read `false` on it. Only a saved loadout has the checkbox, so that `false` is
  the client's default rather than a private bar set — but the first guard
  believed it, which means a template captured in the normal state would have
  refused every apply ("captured on own bars, this character is on shared bars").
  The flag is now stamped only when the active config is one of the spec's saved
  loadouts, the stamp carries `savedLoadout`, and `LoadoutMismatch` requires it
  on both sides — so old records (no field) and unsaved active configs never
  refuse. The bars on screen in this state are the spec's own set.
- **Loading an identical loadout is a no-op, so the swap test was inconclusive.**
  `C_ClassTalents.LoadConfig` answers `Enum.LoadConfigResult.NoChangesNecessary`
  (value 1) when the saved config matches the live talents, and the frame then
  only records the selection (`Blizzard_ClassTalentsFrame.lua:1142`). Two
  loadouts saved from the same bars, with the same talents, therefore cannot
  show a difference — the experiment has to make them differ first (one changed
  talent node, or one moved bar slot plus a real load). `/mq sync slots` now ends
  with `synced bars signature: XXXXXXXX`, so the comparison is two short strings
  rather than a memory of icons.
- Still to settle in game: whether activating the leftover
  `TalentLoadoutManager` loadout actually swaps a different set in. If it does,
  private sets are real and the remaining work is capturing per loadout; if the
  bars do not change, the leftover flag is inert and ticking "Use shared action
  bars" on it (or deleting it) is cosmetic cleanup.
- **"M+ is active" and the client disagreed.** The owner saved the live bars as
  a loadout (M+) and reported it as the active one, while `GetActiveConfigID`
  answered `25754 "Shadow"`, absent from `GetConfigIDsBySpecID`. That is two
  different questions: `GetActiveConfigID` is the config being *run*,
  `C_ClassTalents.GetLastSelectedSavedConfigID(specID)` is the saved loadout the
  talent UI had selected (`Blizzard_ClassTalentsFrame.lua:254`). Saving a loadout
  creates a copy; it does not make the copy the running config until it is
  loaded. The report prints every loadout's config ID, marks `(active)` and
  `(selected)` separately, and ends with both answers.
- **Confirmed live: the running config is nobody's loadout.** The read after a
  `/reload` was `1. M+ [66153726] (selected)`, `2. TalentLoadoutManager
  [51286126]`, `running config: 25754 "Shadow"`. Three different configs: saving a loadout makes a copy, the UI
  selects the copy, and the character keeps running the base working config. So
  `(selected)` and `(active)` must never be treated as the same thing, and the
  tail of the report no longer tells the player to "activate each loadout and
  save once per set" when none of them is running — that asks for a difference
  the client cannot show.
- **A loadout saved from the current bars reported "own bars" too.** The owner
  saved the live set as a new loadout ("M+") and both saved loadouts read
  `usesSharedActionBars = false`, which suggests private sets are the default in
  12.1.7 and "shared" is the opt-in. The guard therefore compares bar-set
  *identity* rather than the flag: `shared`, `own:<loadout name>` (same name on
  two characters compares equal) or `active` for the config the client reports
  without it being a saved loadout. Different identities refuse; an unknown one
  (`nil`, including every record written before this stamp) never does.

### Sweep, first live run (2026-12-22, 14:40) — it failed, and the failure is the specification

Priest template character, spec 3 (Shadow), after re-importing the talents that
were lost when TalentLoadoutManager was removed. Two saved loadouts, both
reported as keeping their own bars:

```
sweep: PRIEST spec 3, 2 loadout(s) to visit; the live bars are captured first and config 25754, "Shadow" is restored at the end
  live set "Shadow": 30 slots, sig 6ceca0d1
  config 66156039, "M+": same talents as the running config, so the client committed nothing and the bars did not change - this loadout has no set of its own to capture
  config 66156040, "Raid": the client did not switch to it, so there is nothing to read
  could not restore config 25754, "Shadow": the client refused the switch; switch back in the talent UI
You have unlearned [Dominate Mind].
You have learned a new spell: [Purify Disease].
```

Three findings, each of which changed the code:

1. **`M+` has no set of its own.** Saving a loadout copies the live talents, so
   loading it back answers `NoChangesNecessary` and commits nothing. Whatever its
   `usesSharedActionBars` flag says, there is no second layout in it to capture.
2. **A two-second wait is too short.** `Raid` was still switching when the sweep
   read the bars, and its talent commit landed around four seconds after the
   call. The sweep now polls instead of sleeping.
3. **An unsaved working config cannot be restored.** `LoadConfig(25754)` answered
   `Error` because `25754 "Shadow"` is not in `GetConfigIDsBySpecID` — the client
   only loads saved loadouts. The character was left on `Raid`: the two spell
   lines are that loadout's talents being committed after the sweep had given up.
   The sweep now refuses unless the running config is a saved loadout.

The fix for (3) was a refusal: the sweep would only run when the running config
was a saved loadout. The owner then changed loadout in the talent UI and got the
same refusal at 15:22: `this character is running config 25754, "Shadow", which is
not a saved loadout`. That settled it — `GetActiveConfigID` is the character's
**base** config and stays that way after a loadout is applied, because the loadout's
talents are written into it. There is no saved-start state to sweep from, so no
guard could make the sweep safe. It was removed, and the addon no longer switches
talents at all.

What replaced it: the capture works out *which* loadout is live from the talents
(`GenerateImportString` per config, compared with the live string). Switching a
loadout in the talent UI — normal play, nothing extra to run — is therefore enough
to file that loadout's set under its own name.

Lessons worth keeping:

- **A config ID is not a state.** Three IDs are in play at once (base config,
  selected loadout, each saved loadout) and only the talents say which one the
  player is running.
- **An API that reports an error is not a permission to ignore it.**
  `LoadConfig(25754)` answered `Error` and the sweep carried on to the restore
  anyway, which is what left the character on the wrong talents. A refusal that
  cannot be undone must be checked before anything is written, not after.
- **The player's own actions are the safest trigger.** Playing the loadout you
  want to sync is free, reversible, and needs no API the client restricts.

### Loadouts, third live read (2026-12-22, 16:14) — the list now says which loadout is live

```
spec 3 (258 Shadow): 2 loadout(s)
  1. M+ [66156039] - own bars
  2. Raid [66156040] (selected) - own bars
  running config: 25754 "Shadow" - the spec's own working config, not a loadout
  talent UI selection: config 66156040 "Raid"
  2 of 2 saved loadout(s) keep their own bars, so playing one swaps its own set in
  no set stored yet for: M+, Raid - play each one and its bars are captured
```

Read correctly: the spec ID is `258` (so the icon fileID problem stays fixed), the
two loadouts are named with their config IDs, and the client still runs its base
config `25754 "Shadow"` — as it always does, loadout or not.

What this read could **not** answer is the question that decides a capture's key:
is the character's live talent set one of these two? No marker on either line
means "the talents match neither saved loadout", but a failed comparison and a
genuine mismatch printed the same thing. Each line now ends with
`, talents as now` or `, talents differ` (from `GenerateImportString` of the live
config against each loadout's), and when the live string cannot be read at all the
list says so instead of calling every loadout different.

That is the difference between "you are on a layout you edited by hand, so this
capture files under `shadow`" and "the client would not tell me, so the capture
will guess" — two states that used to look identical.

The owner then read the line `active now: config 25754, "Shadow"` and said it
names the *spec*, not a loadout — which is exactly right, and a wording bug rather
than a data one. `"Shadow"` is the spec name because the running config **is** the
spec's working copy; calling it "active now" invited the reader to look for a
loadout that the client never reports. The tail now reads:

```
  running config: 25754 "Shadow" - the spec's own working config, not a loadout
  talent UI selection: config 66156040 "Raid"
  a capture now would file this under: set "shadow"
```

The third line is the answer the other two exist for: the set key `/mq sync save`
and the logout capture would use, decided by the same `SetKeyOf` they call, with
`(named by the talent UI selection, because the live talents differ)` appended
when the fallback is what named it. One line, so it cannot be assembled wrongly out
of three.

### Loadouts, fourth live read (2026-12-22, 16:22) — the tail now says what a capture does

```
spec 3 (258 Shadow): 2 loadout(s)
  1. M+ [66156039] - own bars, talents differ
  2. Raid [66156040] (active) - own bars, talents differ
  running config: 25754 "Shadow" - the spec's own working config, not a loadout
  talent UI selection: config 66156040 "Raid"
  a capture now would file this under: set "raid" (named by the talent UI selection, because the live talents differ)
  2 of 2 saved loadout(s) keep their own bars, so playing one swaps its own set in
  no set stored yet for: M+, Raid - play each one and its bars are captured
```

Owner's verdict: readable. The two signals are visible separately — the selection
names `Raid`, the talents match neither — and the set answer says which one it
used. `(active)` follows the set answer, so the marker and the last line cannot
disagree.

**Open question this read raises.** Both saved loadouts answer `talents differ`
while `Raid` is selected and was applied, and the base config's own name is
`"Shadow"`. Either the owner has edited talents since applying it (which the
session history says is likely: `You have unlearned [Dominate Mind]` at 14:40), or
`C_Traits.GenerateImportString()` of a **saved** config never equals the string of
the **live** config, in which case the talent match is dead code and the selection
carries every attribution. It is worth one experiment, because it decides whether
one signal or two are in play:

1. In the talent UI, apply `Raid` and change nothing afterwards.
2. `/mq sync loadouts`.

`2. Raid ... talents as now` means both signals work and the fallback is a fallback.
`talents differ` again means the comparison does not hold on this client, and the
`(named by the talent UI selection ...)` line is the normal path — which is still
correct, because a bar set follows the applied loadout, but the docs above should
then stop calling the talent match the primary answer.

### Save and show, fifth read (2026-12-22, 16:23) — the set landed, twice

`/mq sync save` said what it did:

```
spec 3: stored, 30 slots, 1 macro(s), talents 105 chars, loadout "Raid" (own bars), selected in the talent UI, filed under set "Raid"
```

and `/mq sync show` showed the flaw one line below it:

```
spec 1 (ID 256), set "Discipline": 29 slots sig 30fe8f55, ... captured 3h ago
spec 3 (ID 258), set "Raid":   30 slots sig 6ceca0d1, ... captured just now
spec 3 (ID 258), set "Shadow": 30 slots sig 6ceca0d1, loadout "Shadow" (bar set unknown), captured 1m ago (stale)
```

Two records, one signature, one layout. The `"Shadow"` copy was written a minute
earlier, when the capture could not name the loadout, and nothing would ever
overwrite it again. Hence the "one set, one record" rule above: on the next
capture, a named record drops the unnamed copy of the same layout, and an unnamed
capture joins the record that already holds it. The alternative — a
`/mq sync forget <set>` command — was offered and declined in favour of the store
keeping itself honest, so there is no delete command to learn.

Open question carried over from the fourth read: both loadouts answer
`talents differ` while one of them was applied, so it is still unknown whether a
saved config ever serializes to the live string. That experiment is the next
thing to run; nothing in the store depends on the answer, because the selection
names the set either way.

### Next day, sixth read (2026-12-23, 12:11) — one set, and the signals in their real order

After a reload on the new build, the duplicate is gone and the tail has narrowed:

```
spec 3: unchanged, 30 slots, 1 macro(s), talents 105 chars, loadout "Raid" (own bars), selected in the talent UI, filed under set "Raid"
spec 3 (ID 258), set "Raid": 30 slots sig 6ceca0d1, 1 macro(s), talents 105 chars, loadout "Raid" (own bars), selected in the talent UI, captured just now
```

Only `set "Raid"` is left for spec 3 (the `"Shadow"` copy is gone), the save says
`unchanged` because the layout was already stored, and
`no set stored yet for: M+` is down to the one set that really has no capture.

This read also settles the experiment from the fourth: the client had re-applied
`Raid` on login, `Raid` was the selection, the talents were committed — and both
loadouts still answered `talents differ`. So a saved config does not reliably
serialize to the live string on this client.

Consequences, all applied:

- the selection now **leads** in `ActiveLoadout`, with the talent match as the
  fallback (a selection that is not a valid config falls through to it);
- the loadout list prints one marker, `(active)`, on the loadout the set answer
  follows. A separate `(selected)` marker would always have landed on that same
  line, so it was removed rather than left as decoration;
- the capture line no longer explains the selection with "because the live talents
  differ" as if that were a defect; it names the signal and leaves the per-loadout
  `talents as now` / `talents differ` column to say what the talents think.

What is still unexplained, and now recorded as a client fact to re-check on a
patch: whether `GenerateImportString` of a saved config can ever equal the live
one. If it never can, the talent comparison is only useful for spotting that the
live talents match *no* saved loadout, which is what `talents differ` on every
line then means.

### Seventh read (2026-12-23, 12:14-12:16) — both sets, and two labels that lied

Loading `M+` in the talent UI swapped the talents for real (`You have unlearned
[Purify Disease]`, `You have learned a new spell: [Dominate Mind]`), the capture
followed the selection (`loadout "M+" (own bars), selected in the talent UI, filed
under set "M+"`), and `show` then held both sets:

```
spec 3 (ID 258), set "M+":   30 slots sig 6ceca0d1, 1 macro(s), talents 105 chars, loadout "M+" (own bars), selected in the talent UI, captured just now
spec 3 (ID 258), set "Raid": 30 slots sig 6ceca0d1, 1 macro(s), talents 105 chars, loadout "Raid" (own bars), selected in the talent UI, captured 1m ago (stale)
```

Two sets with the same signature is correct here: `M+` and `Raid` keep their own
bars and those bars hold the same actions — only the talents differ, which is why
the strict "same layout" rule (pages, slots, macros **and** talents) kept them
apart. Two labels in that output were wrong, though:

- `(stale)` was pure age — "older than the newest set of this spec". With one set
  per spec that marked a spec that had not been captured since the last change;
  with several sets it marks every set but the most recent one, which is normal
  play, not a fault. Only the live set's bars can be compared with what was
  stored, so the marker is gone and `captured 1m ago` carries the fact.
- `selected in the talent UI` read as present tense on a stored record: the `Raid`
  line claimed a selection that had moved to `M+` a minute later. It is now
  `via the talent UI selection`, which says how the set was named when it was
  captured — the one thing a stored stamp can honestly claim.
