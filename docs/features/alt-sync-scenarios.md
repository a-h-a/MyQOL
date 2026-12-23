# Alt sync: the scenarios

Acceptance criteria for alt sync, written as scenarios so that each one can become
a test and so that technical decisions point at the scenario they serve. Background
and client facts live in [alt-sync](alt-sync.md); this file is the contract.

Reading order for anyone implementing: section **What exists today** says how far
the code goes, **Scenarios** says what it must do, **Decisions needed** lists what
is blocked on the owner, and **Test map** ties scenarios to tests.

## Vocabulary

- **Template character** — one character per class, chosen explicitly, whose
  layouts are the source of truth: `sync.owners[classFile] == "Name-Realm"`.
- **Layout** — what a player means by "a loadout": its talents *and* its bars.
- **Set** — one stored layout in `MyQolDB`, keyed per class + spec + name
  (`templates[classFile][specIndex][setKey]`), where the name is the loadout it was
  captured on, else `active`.
- **Loadout** — a Blizzard talent loadout (`configID`). It may own its bars
  (`usesSharedActionBars == false`) or share the spec's set.
- **Sync** — capture (template) or mirror (alt). Mirror is the target behaviour in
  the scenarios below.

## What exists today

| Piece | State |
| --- | --- |
| Assign a template character | done, `/mq sync template` |
| Capture every layout of the template character | partly: capture is automatic on loadout load, loadout save/rename, spec change and logout, and it waits for the client to settle. A layout that is **deleted** leaves its set behind. |
| Store one set per layout | done (`templates[classFile][specIndex][setKey]`) |
| Name a set after the loadout that is applied | done (selection first, talents as fallback) |
| One record per layout | done |
| Apply bars + macros to an alt | done, per set, with bar-set mismatch refusal |
| Apply **talents** to an alt | done, `/mq sync import <set>`: one set per command, built from node rows captured on the template character. **Never run in game yet.** |
| Plan a mirror on an alt | done, `/mq sync mirror`: read-only, prints what would be updated, created, left alone, and which layout it would end on |
| Move a set's bars onto an alt | done, `/mq sync apply <set>` (unchanged) |
| Create / rename / delete **loadouts** on an alt | **not done** — the plan exists, nothing is written yet |
| Re-apply on level-up | **not done** |

So scenario A1 and A2 have their plan built and their write path missing; A4 turned
out to need no work of its own; L1 is still open. They are written as behaviour, not
as implementation.

## Scenarios

### T1 — Choose the template character

```text
Class: Priest, spec: Shadow, loadouts: Raid, M+
/mq sync template
```

- **Then** this character is the class's template and the class's sets are captured
  from it. The command prints what it stored.
- **Then** any other character of the same class stops being the template (one per
  class), and `/mq sync show` names the owner.
- **Edge** the character may own only some specs' sets; that is not an error, it is
  the state of the account (see A3).

### T2 — Template character loads a loadout

- **When** the template character loads a layout in the talent UI, **then** that
  layout's set is captured under the layout's name, whole: bars, macros and talents.
- **Then** one capture, not two, even though a loadout switch announces itself twice
  (`PLAYER_TALENT_UPDATE` and `TRAIT_CONFIG_UPDATED`).
- **Then** the capture reads the layout that was switched *to*, never the one left
  behind (the wait polls until two reads agree).

### T3 — Template character modifies a loadout

- **When** a layout is changed and saved in the talent UI, **then** its set is
  replaced with the new layout, keeping one previous revision for `undo`/`diff`.
- **When** a layout is only renamed, **then** its set is relabelled, not duplicated
  and not treated as a new revision.

### T4 — Template character deletes a loadout

- **When** a saved loadout is deleted on the template character, **then** its set is
  removed from the store, and `/mq sync show` no longer lists it.
- **Refusal** never delete the set that is currently being captured; the live
  working config is not a loadout and keeps its set.

### A1 — Alt with a matching loadout, an extra one, and a missing one

```text
Class: Priest, spec: Shadow
Alt loadouts: Raid (active), Other
Template: Raid, M+
```

- **Then** `Raid` on the alt is updated to the template's `Raid` layout: talents and
  the bars that layout uses.
- **Then** `M+` is created on the alt with the template's `M+` layout.
- **Then** `Other` is reported and left alone. Deleting it is the one destructive
  step of a mirror and it is not part of the write path yet (decision 1).
- **Then** `Raid` is the active loadout when the run ends.
- **Then** the chat lists every one of those actions by name, and says which layout
  ended up active.

### A2 — Alt with no matching loadouts at all

```text
Class: Priest, spec: Shadow
Alt loadouts: Other
Template: Raid, M+
```

- **Then** `Raid` and `M+` are created, `Other` is reported and left alone, and
  exactly one of the created layouts is activated: the first set in template order,
  which is alphabetical by name and is printed (decision 2).
- **Then** the chat says so explicitly — which layouts were added, which was left
  alone, and which one is now active. This run changes the character's talents; a
  silent version of it would be indistinguishable from a bug.
- **Refusal** if the alt cannot hold another loadout (`C_ClassTalents.CanCreateNewConfig`
  says no), nothing is created and nothing is deleted: a partial mirror is worse
  than none.

### A3 — Alt in a spec the template has no sets for

```text
Class: Priest, spec: Discipline
Alt loadouts: Raid
Template: only Shadow sets
```

- **Then** nothing is created, changed or deleted, and the chat says there is
  nothing stored for `PRIEST` spec 2 (Discipline) and that it is filled by logging
  the template character in, switching to that spec, and loading the layouts there.
- **Then** the alt's own Discipline loadouts are untouched.

### A4 — Alt below the template's level

- **Then** what can be applied is applied: the client accepts the import string and
  prunes the talents the character has no points for, and the layout is otherwise the
  template's.
- **Settled** by the owner: the template character is always ahead or equal in level,
  and importing a max-level string on a low-level character "just imports whatever it
  can". So there is nothing to plan here and no level filter to write.

### L1 — Alt levels up

- **When** the alt gains a level (`PLAYER_LEVEL_UP`), **then** the layout it is
  running is re-applied so talents that just became available are spent, and the
  chat says what changed.
- **Refusal** never during combat, never while the client refuses
  `CanEditTalents`/`CanChangeTalents`; the next login or level-up tries again.

### R1 — Refusals that must never be silently ignored

- In combat (`InCombatLockdown`) — bars and talents are both locked.
- While another addon holds the bars (TalentLoadoutManager, MySlot, forks).
- While the main bar is showing a vehicle/override/form/bonus page.
- While on an unsaved working config and the operation needs a saved one: the
  client cannot load back an unsaved config (`LoadConfig` answered `Error` live), so
  any run that switches layouts must refuse unless the character is on a saved one.
- When the alt is on a spec the template has no sets for (A3).

## Decisions (settled)

Each of these was a choice about the player's data, not about code. Answered by the
owner; the plan function and `/mq sync mirror` encode them, and the offline suite
pins them down.

1. **The alt's own extra layout is not deleted — reported only.** An alt loadout the
   template does not define is, in practice, what is left of a former template set:
   the owner does not manage talents per alt. Deleting it is acceptable *as a later
   step*, after the plan has named it; the write path does not delete anything in its
   first increment. Deleting a loadout stays a talent-UI decision until then.
2. **"First" means alphabetical by set name** — the order `/mq sync show` and the
   plan's action list already use, so it is stable across characters and across runs.
   The plan prints the layout it would end on, and why: the talent UI selection when
   that selection is one of the template's sets, else this first set.
3. **Import entries come from `C_Traits` on the template character** (option a):
   `GetConfigInfo(configID).treeIDs` → `GetTreeNodes(treeID)` → `GetNodeInfo(configID,
   nodeID)`, laid out like Blizzard's own `CreateImportLoadoutEntryInfoFromTieredNode`
   (`{ nodeID, ranksGranted, ranksPurchased, selectionEntryID }`). No import-string
   decoder, no `Blizzard_PlayerSpells` download. Built as `/mq sync import <set>`;
   still to confirm live that rows read this way import to the layout they came from.
4. **No automatic switching through every layout.** The sweep that activated each
   loadout in turn was removed and is not coming back: an unsaved working config
   cannot be restored, and a run that leaves the character on the wrong layout is
   worse than a manual step. Instead the trigger is manual: the command lists the
   template's sets, the player picks one, and that one is written. One layout per
   command, and nothing applies on login (the owner's call).
5. **Names must match.** A set is matched to a loadout by name (a config ID belongs to
   one character). A name taken by an unrelated layout does not become
   `Raid (2)`: it is reported as an extra, and the set is created only when the name
   is free. A second loadout carrying a name a set already claimed is an extra too —
   one set, one home.
6. **Command shape.** `/mq sync template` stays (it is what the character already
   does); one `/mq sync mirror` covers A1/A2. A set argument is added when the write
   path lands, because a command that accepts and ignores an argument is worse than
   one that does not take it.

A character below the template's level needs no plan of its own (see A4): the client
imports what the character can hold.

## Test map

Scenarios that are pure planning are testable offline: `Sync:PlanMirror(sets, keys,
loadouts, selectedID)` takes the template's sets and this character's loadouts and
answers `(actions, extras, activate)`, where `actions` is one row per set in template
order (`kind = "update" | "create" | "skip"`, with the target `configID` when it
exists), `extras` are the loadouts no set claims, and `activate` is the row the run
would end on. The command prints it; the tests assert it. The tests should assert the *plan*, not the frames,
the same way `diff` already does for bars.

| Scenario | Offline test | Live check |
| --- | --- | --- |
| T1 | owner set and one-per-class | `/mq sync template`, then `show` names the owner |
| T2 | one capture per switch; capture follows the switch | switch `M+`→`Raid`→`M+`, one capture each |
| T3 | rename relabels, edit replaces, one revision kept | rename and re-save a loadout |
| T4 | deleting a loadout removes its set, live config's set stays | delete a loadout on the template char |
| A1 | plan: update 1, create 1, report 1 extra, end on the selected layout (`/mq sync mirror`) | run on a priest alt |
| A2 | plan: create 2, report 1 extra, name the layout it would end on | run on a clean priest alt |
| A3 | plan is empty and says why | `/mq sync diff` on a Discipline alt |
| A4 | nothing to test offline: the client prunes the import | low-level alt |
| L1 | `PLAYER_LEVEL_UP` schedules one re-apply, combat refuses | level an alt once |
| R1 | each refusal returns its reason and writes nothing | run each in game |
