# Feature: Profession concentration

Goal: see, without logging into each alt, how much concentration its crafting
professions have — and which are sitting at the cap.

The original intent also included "did I do the weekly profession quests". That
part is not built, for a concrete API reason documented below.

## What the client gives us

Concentration is a **currency** attached to a profession:

```lua
local slots = { GetProfessions() }                    -- this character's slots
local _, _, _, _, _, _, skillLine = GetProfessionInfo(slots[1])
local info  = C_TradeSkillUI.GetProfessionInfoBySkillLineID(skillLine)
local cid   = C_TradeSkillUI.GetConcentrationCurrencyID(info.professionID)
local money = C_CurrencyInfo.GetCurrencyInfo(cid)
-- quantity, maxQuantity, rechargingAmountPerCycle, rechargingCycleDurationMS
```

**Do not enumerate with `C_TradeSkillUI.GetAllProfessionTradeSkillLines()` alone.**
It returns every profession variant in the game — Dragon Isles Alchemy, Khaz
Algar Alchemy, Midnight Alchemy — so a character with two professions produced
ten rows, most of them showing a capped 1000/1000 currency from an old expansion.

`GetProfessions()` + `GetProfessionInfo(index)` return only what this character
has; it is what Blizzard's own Midnight profession frame uses. But 12.x marks an
increasing amount of client data **secret**, and a secret `skillLine` cannot be
handed back to `C_TradeSkillUI.GetProfessionInfoBySkillLineID` from addon code:
the call fails and the snapshot comes out empty. So the scan reads three sources
in order and keeps the first that yields professions:

| Order | Source | What it yields |
| --- | --- | --- |
| 1 | `GetProfessionInfo(1..14)` with literal slot indices, plus the values `GetProfessions()` returns | the character's own skill lines. 12.x returns the *base* line here (Alchemy `171`, `expansionName` "Unknown"), which has **no concentration currency** |
| 2 | `GetAllProfessionTradeSkillLines()`, kept where `info.expansionName == GetExpansionName(GetExpansionLevel())` and `info.skillLevel > 0` | the current-expansion variants (Midnight Alchemy `2906`), which are the ones that carry a currency — this is what feeds the panel today |
| 3 | the same list, one variant per profession, highest skill line ID | last resort when the expansion name is unreadable |

`skillLevel > 0` is what removes variants the character never trained. A source
that yields skill lines but no readable currency (base lines, gathering
professions, currency data not loaded yet) makes the scan fall through to the
next source, and an empty read never overwrites a snapshot the character
already had: only a real answer replaces a real answer.

Two facts worth keeping when this API changes again, both observed on 12.1.7
via `/myqol profs debug`:

- the profession slots are numbered from **7** (`GetProfessions()` returns
  `7, 8, ...` for the two primaries), not from 1, so a literal sweep has to run
  past the classic five slots or the second profession is lost;
- `GetProfessionInfoBySkillLineID(171)` reports `expansion Unknown` and
  `GetConcentrationCurrencyID(171) == 0`, while the Midnight variant resolves to
  a real concentration currency.

`/myqol profs debug` prints the whole chain (slot values, `GetProfessionInfo`
returns, `GetProfessionInfoBySkillLineID` result, concentration currency and
its quantity, the trained-variant list, which source produced the last snapshot,
and every character the saved variables hold) without tripping over secret
values. Use it when the window is empty: it separates "nothing was stored" from
"stored but not drawn".

## When a snapshot is taken

`OnEnable` runs once per session — for the first character logged in — so every
later login is reached through `PLAYER_ENTERING_WORLD`. The client can fire that
event before it answers for professions, which used to leave the alt
unrecorded and the panel showing only that first character. A login that reads
nothing now retries once after three seconds.

Opening the panel rescans the current character before drawing, so the panel
always reflects the character the player is on. `SKILL_LINES_CHANGED` and
`CURRENCY_DISPLAY_UPDATE` keep that character fresh while playing.

`ProfessionInfo.professionName` carries the expansion prefix ("Midnight
Alchemy"); the snapshot strips it using the `expansionName` field that comes back
with it.

Gathering professions return `0` for the concentration currency, so they never
appear in the view — which is correct, they have none.

Weekly profession quests and knowledge points are **not** reachable this way:

- quests carry no profession association (`QuestInfo` has `frequency`, but you
  still need candidate IDs), and `C_QuestLog.IsQuestFlaggedCompleted(id)` only
  answers for IDs you already know;
- there is no knowledge API at all — the knowledge trackers ship hardcoded
  per-profession currency tables, which change every expansion.

Since the concentration cap is the trigger for a manual check anyway, shipping a
table that rots was judged worse than the missing signal. If knowledge is wanted
later, add a `knowledge = { currencyID }` table per profession and read
`quantityEarnedThisWeek` / `maxWeeklyQuantity`; the snapshot shape already has a
place for it.

## Data model

```lua
MyQolDB.professions = {
    window = { point = "CENTER", relativePoint = "CENTER", x = 0, y = 0 },
    chars = {
        ["Name-Realm"] = {
            name = "Name", realm = "Realm", class = "HUNTER",
            lastSeen = 1717912345,
            professions = {
                {
                    professionID = 171, name = "Alchemy", skill = 100, maxSkill = 100,
                    currencyID = 3167,
                    current = 500, max = 1000,     -- as captured
                    rechargeAmount = 10,           -- per cycle
                    rechargeCycleSeconds = 3600,
                    capturedAt = 1717912345,       -- when the numbers were read
                },
            },
        },
    },
}
```

## Projection

Concentration regenerates while offline, so showing the captured number would be
wrong hours later. The view projects forward:

```
current + floor((now - capturedAt) / cycle) * amount, capped at max
```

`secondsToFull` is the remaining cycles times the cycle length, and is `nil` once
capped. This is an estimate from the client's own recharge fields — it assumes
the recharge is steady with no fractional carry-over, which the offline suite
pins down but only the client can confirm.

## Display

`/myqol profs` toggles a movable frame with **one line per character**, both
professions on that line, ordered by the fullest profession first:

```
Professions
Urtarg  Alchemy 1000/1000 | Inscription 743/1000
Alt2    Alchemy 785/1000 | Herbalism 412/1000
```

A capped value is green (`1000/1000`), which is the trigger to log that alt over.
Profession order is the character's slot order, so the two columns stay put
between logins.

Time-to-cap is not shown: it was dropped when the row went from two lines to one
so the numbers stay readable at 470px. Projection still applies, so the numbers
already account for regeneration while the alt was offline.

At most 14 rows are drawn; the rest are counted in the footer. Twelve alts would
otherwise be taller than a 1080p screen. A character that recorded no
concentration at all is named in the footer too, so an alt that the client
refused to answer for does not simply vanish from the list.

Captured secrets are dropped rather than formatted; a profession with secret
data simply does not appear.

## Verification

Offline (`dev/check.sh`) covers snapshot mapping, gathering-profession skipping,
percentage and time-to-cap maths, projection over elapsed time, capping, secret
degradation, both fallback sources, keeping the previous snapshot, ordering,
command lifecycle, and a window build+refresh.

Still needs a client:

1. `/reload`, `/myqol profs` — one row per crafting profession per alt, gathering
   professions absent.
2. If it is empty, `/myqol profs debug` says which source failed; the last line
   names the source the snapshot came from.
3. Compare a row against the concentration shown in Blizzard's profession UI.
4. Spend concentration on something, confirm the row updates without a reload
   (`CURRENCY_DISPLAY_UPDATE` triggers a rescan).
5. Log out for an hour, come back and check the projected number against the
   profession UI; if it drifts, the recharge assumption is wrong and only the
   captured value should be trusted.
6. Log into a second alt with a different profession pair and confirm both are
   listed and ordered by fill — including the alt logged in second, which is the
   case the login-retry exists for.
7. Log into an alt and open the panel immediately; the character that is
   currently logged in must be listed.

`/dump MyQolDB.professions` shows the captured snapshots.

## Schema note

v1 of the saved variables contains profession snapshots built from the game-wide
list, so alts that were offline keep the bogus rows. The v2 migration deletes
`MyQolDB.professions` once; each alt repopulates its own entry on its next
login.
