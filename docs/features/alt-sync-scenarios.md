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
| Apply **talents** to an alt | **not done** — talents are captured only |
| Create / rename / delete **loadouts** on an alt | **not done** — no such command exists |
| Re-apply on level-up | **not done** |

So scenarios A1, A2 and L1 below are the specification for work that has not been
built. They are written as behaviour, not as implementation.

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
- **Then** `Other` is deleted.
- **Then** `Raid` is the active loadout when the run ends.
- **Then** the chat lists every one of those actions by name, and says which layout
  ended up active.

### A2 — Alt with no matching loadouts at all

```text
Class: Priest, spec: Shadow
Alt loadouts: Other
Template: Raid, M+
```

- **Then** `Raid` and `M+` are created, `Other` is deleted, and exactly one of the
  created layouts is activated: the first the template defines (see **Decisions
  needed** for what "first" means).
- **Then** the chat says so explicitly — which layouts were added, which removed,
  and which one is now active. This run changes the character's talents; a silent
  version of it would be indistinguishable from a bug.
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

- **Then** what can be applied is applied: skills above the character's level are
  skipped, the layout is otherwise the template's, and the chat names what was
  skipped.
- **Open** whether the client prunes an imported layout by level itself or refuses
  it; this decides whether A4 needs its own planning step.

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

## Decisions needed

These gate A1/A2/L1. Each is a choice about the player's data, not about code.

1. **Deleting `Other` is destructive.** An alt's own layout is that player's work:
   A1/A2 as written delete it without asking. Options: delete (as specified), keep
   and report, or delete only when the name is one the template also defines.
2. **What "first valid layout" means** in A2: template order by config ID, by name,
   or "the first whose talents fit the alt's level". It decides what an alt is left
   running after a mirror.
3. **Where the import `entries` come from.** `C_ClassTalents.ImportLoadout` needs a
   decoded entries list, not the import string. Either (a) store the entries in the
   record at capture time, built from `C_Traits.GetTreeNodes` + `C_Traits.GetNodeInfo`
   on the template character (no decoder needed, and the shape is known:
   `{ nodeID, ranksGranted, ranksPurchased, selectionEntryID }`, one row per entry
   for tiered nodes), or (b) load `Blizzard_PlayerSpells` to reuse Blizzard's
   decoder, which the project avoids. (a) is the recommendation, pending a live
   check that the stored list imports to the same layout it was read from.
4. **Whether a mirror writes bars per layout.** A layout that keeps its own bars can
   only be written while it is active, so a full mirror has to activate each layout
   in turn. That is the pattern the removed sweep used and the reason it was
   removed; the difference is that here every target is a saved loadout, and the run
   can end by activating a known one. Accept it, or restrict mirroring to talents
   plus the alt's currently active layout?
5. **Whether the alt's loadout names must match the template's**, or the addon
   creates `Raid (2)` when a name is taken by an unrelated layout.
6. **Command shape.** `/mq sync set-template` (as written in the request) vs the
   existing `/mq sync template`; and one `/mq sync mirror` for A1/A2, or
   `mirror loadouts` and `mirror bars` separately.

## Test map

Scenarios that are pure planning are testable offline: a function that takes the
template's sets and the alt's loadouts and returns the plan
(`{ update = {}, create = {}, delete = {}, activate = }`), with the frame-free
decision printed by the command. The tests should assert the *plan*, not the frames,
the same way `diff` already does for bars.

| Scenario | Offline test | Live check |
| --- | --- | --- |
| T1 | owner set and one-per-class | `/mq sync template`, then `show` names the owner |
| T2 | one capture per switch; capture follows the switch | switch `M+`→`Raid`→`M+`, one capture each |
| T3 | rename relabels, edit replaces, one revision kept | rename and re-save a loadout |
| T4 | deleting a loadout removes its set, live config's set stays | delete a loadout on the template char |
| A1 | plan: update 1, create 1, delete 1, activate the matching one | run on a priest alt |
| A2 | plan: create 2, delete 1, activate 1; refusal when the cap is reached | run on a clean priest alt |
| A3 | plan is empty and says why | `/mq sync diff` on a Discipline alt |
| A4 | level filter on the entries list | low-level alt |
| L1 | `PLAYER_LEVEL_UP` schedules one re-apply, combat refuses | level an alt once |
| R1 | each refusal returns its reason and writes nothing | run each in game |
