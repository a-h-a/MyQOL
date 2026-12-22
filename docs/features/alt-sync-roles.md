# Feature: Cross-class action bar roles

Goal: the *same* button for the same job on every character — interrupt on one
key across all classes, rotational abilities on the buttons that are easiest to
reach — instead of per-class layouts that are internally consistent but not
consistent with each other.

This is a second layer on top of [alt-sync](alt-sync.md). The per-class template
stays the ground truth of what a character actually uses; roles add meaning to
those slots so a layout can be expressed once for the account.

## What the client can tell us

The classification problem ("is this ability an interrupt, a defensive, a
rotational button?") looks like it needs a hand-curated table. It mostly does
not, because the Cooldown Manager ships exactly that data per spec:

```lua
C_CooldownViewer.GetCooldownViewerCategorySet(category, allowUnlearned)
-- category: Enum.CooldownViewerCategory
--   Essential, Utility, TrackedBuff, TrackedBar, GroupBuff,
--   SpecAgnosticEssential, SpecAgnosticTracked, EquipSlotEssential, EquipSlotTracked

C_CooldownViewer.GetCooldownViewerCooldownInfo(cooldownID)
-- { cooldownID, spellID, category, isKnown, linkedSpellIDs, ... }
```

That is Blizzard-maintained, per specialization, and updated with the client —
strictly better than a table we would have to keep current. Whether it is
readable from addon code is the open question the probe answers; the cooldown
viewer documentation marks the arguments `AllowedWhenUntainted`, which is the
same annotation `C_ClassTalents.ImportLoadout` carries, and that one works.

Two static tables in `Blizzard_CooldownBroadcaster/TrackedCooldowns.lua` show the
shape Blizzard itself considers meaningful, and confirm the vocabulary:

| Table | Entries | Contents |
| --- | --- | --- |
| `namespace.TrackedCooldownsBySpec` | 40 specs | the notable cooldowns per spec (defensives, burst) |
| `namespace.InterruptSpellsBySpec` | 34 specs | the interrupt per spec, one line each |
| `namespace.RacialCooldowns` | — | racials, which we never sync anyway |

They are in that addon's private namespace, so they cannot be read at runtime.
The live Cooldown Manager reader is the way in; these files are the evidence
that the categories map onto the roles we care about.

## Where the role data lives

Roles are derived **at capture time**, on the template character, and stored
with the template:

```
record.slots[slot] = { type = "spell", id = 8092, role = "essential" }
record.roles = { interrupt = 12, essential = { 1, 2, 3 }, utility = { 11, 12 } }
```

Two consequences, both wanted:

- The reader only answers for the *current spec*, which is fine: the template
  character is the one being captured, and it is in that spec by definition.
- An alt never needs the classification, so applying a template does not depend
  on a client API that might be unreadable for it.

## Alignment rewrites the template, not the apply

`/mq sync align` permutes the stored template's slots so each role lands on its
preferred slot, and prints what moved. The template is then applied as usual.

Why not transform at apply time: apply would need role data, the alignment would
not be inspectable, and two alts could disagree about the same template. Doing
it once, on the template, means:

- one reviewable step (`align` shows the permutation before it happens);
- the owner's own bars are the reference, so their muscle memory is the one
  that wins;
- `previous` already gives one-step undo;
- apply stays what it is today: copy slots, no knowledge of meaning.

## Reachability

Keybinds are account-wide, so "which slot is easy to press" is a fact about the
account, not the character — it does not vary between alts, and it does not need
to be stored per template.

Two ways to model it, in increasing cost:

1. **Bands.** Hand-written preference order over slots 1–36, e.g. spam on 1–4,
   interrupt on 5–6, cooldowns further out. Predictable, no API, no surprises.
2. **Read the keybinds.** `GetBindingKey("ACTIONBUTTON1")` for each slot, then
   rank keys by an ergonomics table (1–5 easy, Q/E/R/F/T next, modifiers
   harder). Genuinely reflects the player, but is a heuristic about fingers and
   a maintenance surface of its own.

Start with bands, because they can be explained in one line and edited by hand.
Revisit only if the result feels wrong in play.

## What cannot be known

**Rotation priority.** No API exposes "what you press most", and the client's
`Essential` list is a set, not an order. Capture could record what is *on* the
bars but not how often it is pressed. So "main rotation abilities should be on
the easiest buttons" can be approximated, not solved:

- `Essential` marks the abilities that matter, which is usually the rotation plus
  its cooldowns;
- `SpellInfo.castTime` and `C_Spell.GetSpellCooldown` separate spammable fillers
  from long cooldowns, which is the ordering that actually matters for comfort;
- anything the player wants to override, they mark once, per spec, and the
  override is stored next to the template.

The honest framing: alignment guarantees *consistency* ("my interrupt is always
this key"), and only approximates *comfort*.

## Guardrails

- Alignment never drops an ability and never compacts: if two roles claim the
  same slot, or there are more role abilities than preferred slots, the extra
  ones stay where they are and the conflict is reported.
- Alignment is a preview first; nothing is written until apply.
- Roles are advisory metadata. Deleting `record.slots[].role` degrades the
  feature to today's behaviour, which is a good property for a heuristic layer.

## What is built now

Interrupt only, recorded, not enforced:

- `C_ActionBar.IsInterruptAction(slot)` — "whether the given action button
  contains a spell that can interrupt spellcasting", per slot, from the client.
  No table of our own, no cooldown-length guess, and Blizzard's own tutorial
  code uses the same call. If the API is missing the slot simply gets no role.
- Capture annotates a spell slot with `role = "interrupt"` when the client says
  so, and the annotation travels with the template because the bars are stored
  as they are read.
- `/mq sync roles` lists, for every stored template, which slot holds the
  interrupt and which spell it is — across classes, without logging into them,
  because the role was stored at capture time.

Nothing is moved. There is no `align` yet, and no assumed layout.

## Why no layout yet

The owner already has a consistent layout on most classes, and prefers to review
it once enough classes are in the database rather than have one imposed from
outside. That is the right order: `roles` turns the templates into the dataset
the decision needs, and the decision then becomes "does this match what I
already do, and where do I actually want the interrupt" instead of a guess.

Alignment, when it comes, will be a permutation of the stored template with a
preview, not a silent rewrite — which is also why nothing about it is built
before the layout is known.

## Open questions

1. The layout itself: which slot the interrupt should occupy account-wide,
   chosen from the `roles` report once most classes are captured.
2. Whether the vocabulary grows past `interrupt` — the Cooldown Manager
   categories above are the source for cooldowns and essential abilities, and
   the probe already reports what they contain.
3. Per spec or per class: a tank and a healing spec of one class have different
   essential sets, so per spec stays the default.

