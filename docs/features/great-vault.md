# Feature: Great Vault tracker

Goal: one glance to know which alt has a vault reward waiting, and which alt is
partway to the next slot.

## What the client actually gives us

`C_WeeklyRewards.GetActivities()` returns one entry per reward slot for the
**logged-in character only**. There is no API that reports an alt's vault. Every
addon in this space therefore does the same thing: when a character logs in, it
records that character's numbers into account-wide saved variables. "Alt X has a
reward" always means "as of the last time alt X logged in".

Relevant fields per activity: `type` (`Enum.WeeklyRewardChestThresholdType`:
Raid, Activities=dungeons, World=delves, RankedPvP), `index`, `threshold`,
`progress`, `level`. A slot is earned when `progress >= threshold`, which is the
same test Blizzard's own UI uses.

`C_WeeklyRewards.HasAvailableRewards()` says a reward is waiting;
`AreRewardsForCurrentRewardPeriod()` says it belongs to *this* reset, which is
what makes it claimable. Rewards from an older period are gone.

## Data model

```lua
MyQolDB.vault = {
    weekResetAt = 1717977600,          -- time() + C_DateAndTime.GetSecondsUntilWeeklyReset()
    window = { point = "CENTER", relativePoint = "CENTER", x = 0, y = 0 },
    chars = {
        ["Name-Realm"] = {
            name = "Name", realm = "Realm", class = "HUNTER", ilvl = 615,
            week = 1717977600,          -- the reset this snapshot belongs to
            lastSeen = 1717912345,
            claimable = false,
            hasRewards = false,
            slots = {
                { category = "raid", index = 1, progress = 2, threshold = 2 },
                -- ...
            },
        },
    },
}
```

`category` is a stable string (`raid`, `dungeon`, `delves`, `pvp`) rather than
the raw enum number, so a renumbered enum cannot mislabel old saved data. The
categories are mapped at read time; unknown types are ignored.

`week` is the end of the reset period, not a calendar week number: two snapshots
from different resets can never be compared as equal.

## What counts as "needs action"

The window lists only alts where something can still be done:

- **claimable** — a reward from the current period is waiting; shown first.
- **pending** — a category has an unfinished slot the character has already put
  points into (`progress > 0`). An untouched category is not shown, otherwise
  every alt would always be listed.

Everything else — untouched, fully completed this week, or rewards already
claimed — stays out of the list. Alts whose snapshot predates the current reset
are counted in the footer ("N alts not seen since the reset") instead of being
listed with numbers that are no longer true.

Progress is read through `Util.SafeValue`; a secret value is dropped rather than
formatted, so a hostile API change degrades the row instead of erroring.

## UI

`/myqol vault` (alias `/myqol` + `vault`) toggles one movable frame:

```
Great Vault
Name            615    reward ready
Raid 2/3 - Dungeons 1/2 - Delves 0/3
Old                       (stale count in the footer)
```

- Rows reuse a fixed pool; the frame height follows the row count, up to 14
  rows. Anything beyond that is counted in the footer rather than drawn off
  screen (12 alts can already exceed a 1080p screen).
- Position is saved on drag stop and restored on login.
- `Esc` closes it (`UISpecialFrames`).

No tooltips, no reward item previews, no per-difficulty breakdown. Those live in
Blizzard's vault UI and are not worth reimplementing.

## Verification

Offline (`dev/check.sh`) covers: slot mapping, reset boundary, claimable vs
older-period rewards, secret-value degradation, filtering/ordering, stale
counting, command registration/removal, and a window build+refresh smoke test.

Still needs a client:

1. `/reload`, then `/myqol vault` — the frame appears centered and is draggable;
   position survives a second `/reload`.
2. On a character with a completed vault category, confirm `x/y` matches the
   Blizzard vault UI.
3. After claiming, `/myqol vault` should stop marking that alt (the next
   `WEEKLY_REWARDS_UPDATE` rescans).
4. Log into two alts and confirm both entries appear with the right numbers.
   Only the first login of a session goes through the feature's `OnEnable`, so
   the second alt is recorded by `PLAYER_ENTERING_WORLD` or by opening the
   panel — which rescans the character the player is on before drawing.
5. Wait for (or force) a reset: the previous week's alts must move to the stale
   footer, never into the list.

Use `/eventtrace` to confirm when `WEEKLY_REWARDS_UPDATE` actually fires for the
character; `/dump MyQolDB.vault` to inspect the snapshot.
