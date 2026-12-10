# dev/ — offline harness

The addon has no runtime dependencies, and this harness has none either: it
runs the real Lua files against a small mock of the client API.

```sh
dev/check.sh
```

That script parses `MyQol.toc`, runs `luac -p` on every shipped file, warns
about `.lua` files that are not listed in the TOC, and then runs
`dev/run.lua` (123 checks) with the Lua 5.1 interpreter in
`dev/.toolchain/lua-5.1.5/src/lua`.

## One-time toolchain build

WoW uses Lua 5.1, and distro packages are usually 5.3/5.4 — the differences
(`unpack`, integer arithmetic) are enough to hide real bugs. Build 5.1 locally:

```sh
mkdir -p dev/.toolchain && cd dev/.toolchain
curl -sSLO https://www.lua.org/ftp/lua-5.1.5.tar.gz
tar xzf lua-5.1.5.tar.gz && cd lua-5.1.5
make posix MYCFLAGS="-O2 -fPIC"     # `make linux` needs readline headers
```

`dev/.toolchain/` is gitignored. `dev/check.sh` falls back to `lua5.1` or `lua`
on `PATH` and exits with status 2 when no interpreter is available.

## How the suite works

`dev/mock/wow.lua` installs the client globals the addon touches:
`CreateFrame` (event/script bookkeeping plus the widget methods the vault window
uses), `CreateFontString`, `DEFAULT_CHAT_FRAME`, `print`, `format`, `wipe`,
`CopyTable`, `strsplit`, `tinsert`, `UISpecialFrames`, `UIParent`,
`C_AddOns.GetAddOnMetadata`, `GetBuildInfo`, `UnitName`, `GetRealmName`,
`UnitClass`, `GetAverageItemLevel`, `RAID_CLASS_COLORS`, `Enum`,
`C_DateAndTime`, `C_WeeklyRewards`, `SlashCmdList`, and a fixed `time`.

Client state the vault tests drive lives on the mock itself: `Wow.now`,
`Wow.secondsUntilReset`, `Wow.weeklyRewards.{activities,hasRewards,currentPeriod}`.

`dev/run.lua` then:

1. reads the file list from `MyQol.toc` and loads each chunk with
   `chunk("MyQol", ns)`, exactly like the client;
2. fires `ADDON_LOADED` and `PLAYER_LOGIN` through `Wow.fire`;
3. exercises saved-variable creation, migration from an old schema, feature
   lifecycle (enable/disable/idempotence/master switch), event dispatch
   (isolation, token removal), the slash command, and the Util helpers.

Each test block calls `freshLoad()` (or `loadAddon()` when it needs to preset
`MyQolDB`), so a block never inherits state from the one before.

## Adding coverage

- New client API used by a feature? Add it to `dev/mock/wow.lua`. Keep the mock
  dumb: behaviour that matters should live in the addon, not in the mock.
- New feature? Add checks for its pure logic. UI construction, secure frames,
  and secret-value rendering still need an in-game register, because the mock
  cannot reproduce taint.
