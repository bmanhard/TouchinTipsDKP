# Changelog

All notable changes to TouchinTips DKP (forked from CommunityDKP Forever) are listed here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and version numbers follow [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [v1.0.0] - 2026-12-14

Initial guild fork of **CommunityDKP Forever v1.2.4** for **Touchin Tips** (`WoW: Forever`, Interface `16001`) with locked Touchin Tips guild baselines and a read-only rules UI.

### Added

- **MigrationGuard (`Modules/MigrationGuard.lua`):** Detects if `CommunityDKPForever` is still enabled on startup, safely halts duplicate loading (`AbortLoadForMigration`), disables `CommunityDKPForever`, and prompts the user to reload their UI.
- **Locked Baseline Engine (`Core.lua`, `init.lua`, `Modules/comm.lua`, `Modules/GuildSync/Adapter.lua`):** Added `CommDKP.LOCKED_BASELINES` and idempotent `CommDKP:EnforceLockedBaselines()`, enforcing Touchin Tips' guild rules at login/reload, on `/dkp preset`, and after every incoming mode, bid-rule, price, or raid-timer sync from legacy clients (`Minimum Bid Values`, `First Bidder`, `/raid` only, `30s` bid timer, `15s` anti-snipe, `+10` Boss Kill DKP, `100%` Standby with `IncStandby`/`AutoIncStandby`, `20%` weekly decay, `35/25/20/15/10` slot minimums, `0` max bids, and wiping per-item `CommDKP_MinBids`/`CommDKP_MaxBids`).
- **PlusOneRoll (`Modules/PlusOneRoll.lua`):** Self-contained non-DKP **2x Soft-Reserve + MS > OS (+1) + Tank/Healer Guardrail** roll manager (`/ttroll`, `/dkp roll`, minimap menu **`SR / MS>OS (+1)`**, or roster footer **`SR / MS>OS (+1)`** button), backed strictly by `TouchinTipsDKP_PlusOne` with zero pollution to `CommDKP_*` tables.
  - Locked `PlusOne.EnsureDB()` and `PlusOne.SetSRUsesPlusOne()` to `20s` roll duration, `2x SR` max per player, and `srUsesPlusOne = false` (`MS +1`, `SR & OS +0`), displaying a read-only rule summary bar in the roll window.
  - Supports **2x Soft-Reserve (`2x SR`)** (2 items or `2x` on one item granting 2 `/roll 100` rolls keeping highest), `Award SR` (consumes 1 SR on win, `+1` untouched), uncontested SR callouts, and `!sr` / `!softres` whisper lookups.
  - Built-in Soft-Reserve Manager window (`/ttroll sr`) with quick add (`Target` + Shift-click item link) and multi-format bulk importer (`softres.it` Gargul strings, CSV/TSV exports, and Discord lines).
  - Captures `/roll` (1–100, `SR` / `MS`) and `/roll 99` / `/roll 50` (`OS`) via `CHAT_MSG_SYSTEM`, rejects excess/duplicate rolls, ranks `SR > MS (+0 before +1) > OS`, and supports ML corpse auto-population + `GiveMasterLoot`.
- **Cross-Addon Sync Compatibility (`Modules/comm.lua`):** Retains wire parity across all 32 `CommDKP*` prefixes, `CDKPF-GSync`, `CDKPF-Loot`, and `CDKPF-PRM` (`BuildNumber = 1020400`) and suppresses false out-of-date nags from upstream 1.x `CommunityDKPForever` builds so guildmates can transition seamlessly.
- **Officer Commands (`init.lua`):** Added `/dkp preset [raid]` (re-enforces and broadcasts locked baselines to legacy `CommunityDKPForever` clients), `/dkp promote <Player Name> [pct]` (60% median floor rounded to nearest 5), read-only `/dkp modes` / `/dkp lootmodes` / `/dkp standbypct` rule summaries, and `/ttdkp` slash alias.
- **Packaging & SavedVariables Tooling:** Added `tools/translate-savedvariables.mjs` (1:1 migration from `CommunityDKPForever.lua` + optional `--fix-dec10-anomalies`), `tools/build-release.mjs`, `.pkgmeta`, and `.github/workflows/release.yml`.

### Changed

- **Read-Only Rules & UI Lockdown (`CommunityDKP.lua`, `ConfigMenuTabs.lua`, `Modules/Options.lua`, `Modules/DKPModes.lua`, `Modules/AdjustDKP.lua`, `Modules/Bidding.lua`, `Modules/Award.lua`, `Modules/UI/LootStrip.lua`, `Modules/UI/MinimapButton.lua`, `Modules/PRM/*`):**
  - Replaced `Options` (`ConfigTab4`) shared rule editors and `SettingsStaging` footer with a read-only **Touchin Tips Locked Rules** card and a **Personal Display & Sync** card.
  - Removed editable `Looting Modes` window (`ToggleDKPModesWindow` prints read-only rules), made `LootStrip` a non-clickable read-only badge, removed `modes`/`invites` from the minimap menu (added `SR / MS>OS (+1)`), hid `Pricing` (`SideTabs[7]`), `Manage Team` (`SideTabs[8]`), and `TeamViewChangerDropDown` (fixing footer button overlap), and suppressed Community Teams (PRM) join/switch/invite popups.
  - Locked `AdjustDKP` (`ConfigTab2`) weekly decay to `20%` (hid `AddNegative`) and replaced the 5 Raid Timer rule controls with a read-only Main 20-Man guidance caption while keeping Initialize/Pause/End Raid functional.
  - Locked `Bidding.lua` slot minimum (`minBid`) and `30s` bid timer (`bidTimer`) read-only, hid `CustomMinBid` / `maxBid` / `CustomMaxBid`, kept final `Item Cost` editable in Award, and disabled all per-item `CommDKP_MinBids` / `CommDKP_MaxBids` / `CommDKPSetPrice` writes.
- Renamed addon package, `.toc`, `.xml`, and all 5 virtual XML templates to `TouchinTipsDKP*` to prevent frame/template collisions, while retaining `BuildNumber = 1020400` for seamless in-game sync with `CommunityDKPForever` v1.2.4 guildmates.
- Updated `LICENSE` to preserve Pete Navarra's MIT copyright alongside Touchin Tips's fork notice.

### Fixed

- Mapped `Bandalar, Summit Guardian` to `Hyjal Summit` in `Core.lua` / `Localization.en.lua`.
- Auto-synced `CurrentRaidZone` on `ZONE_CHANGED_NEW_AREA` and `PLAYER_ENTERING_WORLD` when inside `Hyjal Summit`, `Onyxia's Lair`, or `The Barrow Deeps`.

---

## [v1.2.4] - 2026-12-12 (Upstream: CommunityDKP Forever)

Version 1.2.4 fixes two problems. Guild Mode loot with **Log Bids** turned on now reaches other officers and guild members reliably, and returning from v2.0.0 no longer locks every Community Team. Only the teams that need it stay read-only. Your saved data carries over as it is.

### Fixed

- **Guild loot syncs with Log Bids on.** In Guild Mode, when a Static or Zero-Sum mode is set with **Log Bids** turned on, awarding, deleting, or reassigning loot now syncs reliably to other officers and guild members. This includes the bid list shown in Loot History tooltips. The fix applies to new awards from this version on, so older rows are not re-sent.
- **Read-only protection is per team.** Returning from v2.0.0 to this version no longer locks all of your Community Teams. Only teams that v2.0.0 upgraded, or that contain data from a newer version this addon doesn't recognize, are read-only. Untouched teams in the same profile stay fully writable and keep syncing. Read-only teams remain browsable (roster, history, loot), show a banner explaining why, carry a `read-only` tag and tooltip in the team picker, and have their editing controls disabled. Their saved data is not changed. Guild Mode is unaffected.

### Upgrade and Mixed-Version Notes

- Guildmates on v1.2.1 through v1.2.3 still receive the loot entry and apply DKP costs normally, without errors.

---

## [v1.2.3] - 2026-12-11

Version 1.2.3 makes Community Team membership easy to read. Every roster row now shows whether the player has actually joined the team, so you can tell a roster-only player from a member. Officers can invite roster players to the team straight from the roster, and the raid invite options in the DKP table no longer error on this client. Your saved data carries over as it is.

### Added

- **Membership states on the roster.** Every row in a Community Team roster shows one of three states. Team members all see the same ones:
  - **On team.** The player has joined. Hover for "Has joined this team on their side."
  - **Not joined yet.** The player is on the roster but hasn't joined on their side. Hover for "On the roster, but has not joined the team on their side."
  - **!bid only.** The player isn't joined, and no addon has been seen on that character yet. They bid by chat.
- **Invite to team.** Officers can right-click a **Not joined yet** or **!bid only** player, or a selection of them, and choose **Invite to team**. The option doesn't appear for players who are already On team, for non-officers, or in Guild Mode.
- **Invite all not joined (N).** Invites every **Not joined yet** player on the roster in one click, up to 40 at a time. **!bid only** players are left out. Invite again for the rest.
- **Invite prompt for the player.** The invited player gets a prompt that names the team and the officer who sent it. Accepting joins them to the team, and their roster and DKP data arrive. Nothing changes if they click **Not Now**. Their state flips to **On team** on your roster once they join.
- **Invite not delivered.** If the invite can't reach the player (they're offline, they don't answer within a few seconds, or they don't run the addon), the officer gets a message and an **Invite not delivered** box:
  - The team code is in a box you can select and copy, for Discord or a whisper.
  - **Whisper invite** sends a plain-language whisper to that player. It explains how to install or update CommunityDKP Forever from CurseForge, then whisper back, or join the raid and accept the Join prompt. It doesn't include the team code. The button works for one player at a time and is disabled while they're offline.
- **Existing members are counted.** Players who already synced team data with an updated officer show **On team** once you update, without logging in again. Players you've only seen running the addon in a raid show **Not joined yet** until they join.

### Changed

- **The green Addon check is replaced by membership states.** A roster-only player no longer looks like a joined member, and roster-only players are no longer labelled **Offline** in roster tooltips or team status.
- **Joined status survives relogs.** A player who has joined stays **On team** when they log off or when officers `/reload`.

### Fixed

- **Raid invites from the DKP table no longer error.** **Invite <name> to Raid** and **Invite Selected to Raid** showed a Lua error on the Forever client. They now use the group invite that client supports. If a client can't send group invites at all, you get one chat line saying so.
- **Clearer error messages.** Window and sync setup errors now tell you to type `/reload`, and to report it to the addon author if it keeps happening, instead of pointing you at a command meant for the Guild Leader.

### Upgrade and Mixed-Version Notes

- **Officers: update first.** Rows added before this version show **Not joined yet** until an updated officer is online.
- If an officer on an older version re-adds a removed player, the row can still read **On team**. To fix it, remove and re-add the player from an updated client.
- Players on v1.2.2 don't see the invite prompt. Use **Whisper invite** to send them the plain-language message, or have them join the raid and accept the Join prompt.
- **Known limitation:** a player who leaves a team still shows **On team**, because leaving only happens on their side and nothing is sent to the team. If someone has left, remove them from the roster to clear it. A fix is planned for a later release.

---

## [v1.2.2] - 2026-12-10

Version 1.2.2 makes Community Teams sync reliable, even when you're not grouped with your officers. It adds a **Sync Now** button, clearer sync status, and a waiting panel for teams whose data hasn't arrived yet. It also fixes Options and Looting Modes text boxes that ignored typing, and guild settings broadcasts that reverted to old values. Your saved data carries over as it is.

### Added

- **Sync Now** button in the Community Team bar. It asks a reachable officer for anything you're missing. Results appear on the button and in chat within about 15 seconds, and the button waits 30 seconds before it works again. The possible results are:
  - **Team data is up to date.** Nothing was missing.
  - **No officer reachable.** Your saved data is unchanged. Group with an officer, or try again when one is online.
  - **Interrupted, try again.** The transfer was cut off. Your saved data is unchanged.
  - **Waits for encounter.** During a boss fight, the request runs when the encounter ends.
  - **No other officers.** You're the only officer on the team, so there's nobody to sync with.
- **Waiting for team data** panel on the roster. It shows when you've joined a team whose roster, DKP and history haven't arrived yet, and fills in when the transfer completes.
- **Waiting for settings** strip at the top of Looting Modes. It shows until your guild or team's settings arrive.
- **Automatic sync outside your group.** Team data now arrives without a group in these cases:
  - When you join a team.
  - At login or `/reload`, with a short random delay so a whole raid doesn't ask at once.
  - When you switch to a team.
  - When an officer you know is online in your guild or friends list comes online.

  Automatic requests go only to officers your addon can see are online. A request to officers who aren't known to be online happens only when you press **Sync Now**.
- **Group heartbeat.** Grouped officers and members check in with each other every few minutes. A missed update gets caught without anyone having to edit DKP or reload.

### Changed

- **Five-state sync indicator.** The dot in the Community Team bar and the roster footer now shows **Up to date**, **Syncing**, **Behind**, **Waiting for data**, or **No officer heard** / **No teammates heard**. Hover for what each one means. The old **Offline** label is gone, since it suggested players were offline when the addon simply hadn't heard from a teammate.
- **Team roster membership is checked live.** Players who join or leave the team show up in the roster without a reload.
- **Looting Modes and Options text boxes stage as you type.** Typed values light up **Save DKP Settings** or **Save** right away. You no longer need to press Enter or Tab.
- **Broadcast popups ask first.** Clicking **Broadcast Values (Min and Max)** or **Broadcast Settings** with unsaved edits opens a **Save and Broadcast** / **Cancel** popup. **Save and Broadcast** saves and sends in one step. **Cancel** or Escape sends nothing and leaves your edits unsaved. With nothing unsaved, you get the usual **Yes** / **No** popup.

### Fixed

- **Community Team data transfers no longer fail on out-of-order messages.** Team data now arrives in small framed pieces that can be put back together in any order. Grouped raid and party sync still works with v1.2.2-beta.2 players.
- **Stuck Community Team members recover.** Members who were left with an empty team after an earlier version now catch up once they group with an officer, or automatically once both of you run this version.
- **Guild settings propagate reliably.** Guild settings edits and **Broadcast Values** no longer revert to stale v1.2.0-era values. Old settings pushes from older officers no longer overwrite newer guild values, and Save and Broadcast tells you in chat when it can't send (unsaved edits, not an officer, not in a guild, or Guild Sync still catching up).
- **Deliberate broadcasts win conflicts by realm time.** Newer values aren't overwritten when someone catches up. This works with v1.2.1 guildmates too.

### Upgrade and Mixed-Version Notes

- **Officers: update before your members. Members already stuck on an empty team recover by grouping once with an officer, or automatically once both of you run this version.**
- If your guild was hit by the v1.2.1 settings problem, one officer should click **Broadcast Values (Min and Max)** in Options and **Broadcast Settings** in Looting Modes once after updating.
- Out-of-group sync needs the officers you're asking to be on v1.2.2. A v1.2.2-beta.2 officer won't answer those requests, and **Sync Now** will report **No officer reachable**.

---

## [v1.2.2-beta.2] - 2026-12-09

Beta build that fixes Options and Looting Modes text boxes ignoring what you typed unless you pressed Enter or Tab, and **Broadcast Values** sending your old saved values instead of the new ones.

### Fixed

- Typing in any Options box (Minimum Bid, Maximum Bid, Award Values, Bid Timer) or Looting Modes box now lights up **Save DKP Settings** / **Save** right away. No need to press Enter or Tab.
- Includes all the Guild Mode sync fixes from v1.2.2-beta.1. If your guild was hit by the v1.2.1 problem, one officer should still click **Broadcast Values (Min and Max)** and **Broadcast Settings** once.

### Changed

- Clicking **Broadcast Values (Min and Max)** or **Broadcast Settings** with unsaved edits now opens a **Save and Broadcast** / **Cancel** popup. **Save and Broadcast** does both in one step. **Cancel** or Escape sends nothing and leaves your edits unsaved. With nothing unsaved, you get the usual **Yes** / **No** popup.

## [v1.2.2-beta.1] - 2026-12-09

Beta build that fixes the Guild Mode **Broadcast Values** and settings sync problem in v1.2.1. After updating, one officer should click **Broadcast Values (Min and Max)** in Options and **Broadcast Settings** in Looting Modes once. Officers still on v1.2.1 should update.

### Fixed

- **Broadcast Values (Min/Max)** and **Broadcast Settings** now always re-send your saved values, even if they haven't changed on your end.
- Old settings pushes from v1.2.0 officers no longer overwrite newer guild values, and the addon quietly brings v1.2.0 and v1.2.1 guildmates back into sync.
- Save and Broadcast now tell you in chat when they can't send: unsaved edits, you're not an officer, you're not in a guild, or Guild Sync is still catching up. Before, they just did nothing.

### Changed

- Deliberate Save and Broadcast edits now settle conflicts by realm time, so newer values aren't overwritten when someone catches up. This works with v1.2.1 guildmates too.

## [v1.2.1] - 2026-12-09

Version 1.2.1 adds a live Loot Drops window, one menu on the minimap button, a clearer Looting Modes screen, guildmate-to-guildmate history catch-up for Guild Mode, and a few quality-of-life fixes for loot and Community Teams. Your saved data carries over as it is.

### Added

- **Loot Drops window.** When a boss drops loot, a window opens by itself with the items as clickable links.
  - It picks up the Guild or Community Team theme you're raiding under, shows a badge in the header, and shows a Master Looter bar.
  - Officers get **Open Bidding** and **Skip** buttons on each item. **DE** also works straight away, even if you never clicked Start Bid.
  - Live bid countdowns run on each item. Items nobody bid on show **No bids**.
  - Once every item is settled, the window closes itself after 10 seconds.
  - **It needs Master Loot.** The window opens on its own only when your group is on Master Loot and you are the Master Looter. A 5-man on Group Loot won't pop it open.
  - Officers can still start bidding the usual ways with `/dkp bid`, **Alt+Shift** on an item, or **Open Bidding**, whether or not they are the Master Looter. `/dkp loottest` still works for a practice run.
- **Reopen the last drops.** Missed the window, or closed it too early? Right-click the minimap button and pick **Loot Drops**, or type `/dkp loot` (`/dkp lootdrops` works too). You'll see your last boss's drops for the Guild or Community Team you're in, until the next boss drops something. With nothing to show, the menu entry is greyed out and says "No loot drops yet".
- **Raid/Party Loot Announcements (optional).** A new setting in Looting Modes posts the boss drops to raid or party chat so players without the addon can see them.
  - It is off by default and is a shared setting.
  - Like the window, it only posts when the group is on Master Loot and you are the Master Looter.
  - Raid members who run the addon don't see the duplicate chat lines. The addon hides them for you.
- **Bid confirmation in `Submit Bid` and `Loot Drops`.** Once your bid or roll is accepted, both windows show it, so you know it went through.
  - You'll see `Bid accepted: N DKP` or `Roll accepted: N (lo-hi)`. Only your own bid or roll is shown, never anyone else's.
  - It works in every mode, including sealed and blind bids and roll auctions. Officers who bid on their own auction get it too.
  - It clears when you Cancel, Pass, an officer denies the bid, or you see `Bidding closed`.
- **Dungeons and raids record themselves.** Kill a boss in a 5-man dungeon or raid the addon hasn't seen before, and the instance and its bosses are saved to your boss lists on their own. Regular mobs stay in `Recent Kills`.
- **One right-click menu on the minimap button.** It holds **Open DKP Window**, **General Options**, **Looting Modes**, **Loot Drops**, and **Pending Invites** when you have invites waiting.
- **Clearer Options.**
  - A short **Shared rules vs Only-you** explainer at the top of Options.
  - **Open Looting Modes** in the Actions section.
  - **Shared with Guild** or **Shared with Team** badges on settings everyone in the group uses. Settings with no badge only affect you.
  - Community Teams options are hidden while you're looking at Guild Mode.
- **Looting Modes header strip.** The top of Looting Modes shows the rules that are active right now, plus a marker when you have unsaved changes. Click it to jump to the right place.
- **Guild Mode history catch-up between players.** If you were offline, your DKP history now fills in from other online guildmates. No Discord bot or outside server is needed. Officer changes to Looting Modes sync the same way in Guild Mode, even when two officers edit at once. A five-state sync indicator shows whether you're up to date or still catching up.
- **Team Rank in Community Teams.** The roster `Rank` column and the bidder lists in `Bidding` and `Submit Bid` now show `Leader`, `Officer` or `Member` instead of a guild rank. Hover a rank to see the exact role, such as `Co-Leader` or `Master Looter`.
- **Spec, Role and Version sync in Community Teams.** Team members who are grouped together now share their `Spec`, `Role` and addon `Version` with each other automatically. These survive a reload and a roster rebuild.

### Changed

- **Modes is now Looting Modes.** `Modes` and `DKP Modes` were renamed everywhere. `/dkp modes` still works, and `/dkp lootmodes` opens the same screen.
- **Officer changes to Looting Modes are saved on purpose.** Edits wait behind **Save** and **Discard** buttons. After you click Save, a popup tells you it was **Shared with Guild** or **Shared with Team**, so you know it went out.

### Fixed

- **Real mob names on Master Looter loot.** Loot now shows the name of the corpse that was actually looted instead of an old boss from earlier. You'll see it in `Loot Drops` (with `Name (+N more)` when several corpses dropped loot), in `Bidding` and `Submit Bid`, and in `Loot History`.

### Upgrade and Mixed-Version Notes

- **Everyone should be on v1.2.1.** Guild history catch-up works between players on v1.2.1. A change made by an officer on an older version only spreads if an officer on v1.2.1 was online to pick it up.
- **Loot Drops, the new menu, bid confirmation, Team Rank, and shared Spec, Role and Version are per player.** Each person needs v1.2.1 to see them on their own screen.

---

## [v1.2.1-beta.2] - 2026-12-08

This is a Beta. It builds on Beta 1 with a bid confirmation line, real mob names on loot, automatic dungeon boss recording, and clearer Community Team rosters. Your saved data carries over as it is. If you hit anything odd, please report it.

### Added

- **Bid confirmation in `Submit Bid` and `Loot Drops`.** Once your bid or roll is accepted, both windows show it, so you know it went through.
  - You'll see `Bid accepted: N DKP` or `Roll accepted: N (lo-hi)`. Only your own bid or roll is shown, never anyone else's.
  - It works in every mode, including sealed and blind bids and roll auctions. Officers who bid on their own auction get it too.
  - It clears when you Cancel, Pass, an officer denies the bid, or you see `Bidding closed`.
- **Dungeons and raids record themselves.** Kill a boss in a 5-man dungeon or raid the addon hasn't seen before, and the instance and its bosses are saved to your boss lists on their own. Regular mobs stay in `Recent Kills`.
- **Team Rank in Community Teams.** The roster `Rank` column and the bidder lists in `Bidding` and `Submit Bid` now show `Leader`, `Officer` or `Member` instead of a guild rank. Hover a rank to see the exact role, such as `Co-Leader` or `Master Looter`.
- **Spec, Role and Version sync in Community Teams.** Team members who are grouped together now share their `Spec`, `Role` and addon `Version` with each other automatically. These survive a reload and a roster rebuild.

### Fixed

- **Real mob names on Master Looter loot.** Loot now shows the name of the corpse that was actually looted instead of an old boss from earlier. You'll see it in `Loot Drops` (with `Name (+N more)` when several corpses dropped loot), in `Bidding` and `Submit Bid`, and in `Loot History`.

### Upgrade and Mixed-Version Notes

- **Everyone needs v1.2.1-beta.2 or newer** to see the bid confirmation, Team Rank, and shared Spec, Role and Version in their own windows.

---

## [v1.2.1-beta.1] - 2026-12-07

This is a Beta. It adds a live Loot Drops window, a single right-click menu on the minimap button, a clearer Looting Modes screen, and guildmate-to-guildmate history catch-up for Guild Mode. Your saved data carries over as it is. If you hit anything odd, please report it.

### Added

- **Loot Drops window.** When a boss drops loot, a window opens by itself with the items as clickable links.
  - It picks up the Guild or Community Team theme you're raiding under, shows a badge in the header, and shows a Master Looter bar.
  - Officers get **Open Bidding** and **Skip** buttons on each item. **DE** also works straight away, even if you never clicked Start Bid.
  - Live bid countdowns run on each item. Items nobody bid on show **No bids**.
  - Once every item is settled, the window closes itself after 10 seconds.
- **Reopen the last drops.** Missed the window, or closed it too early? Right-click the minimap button and pick **Loot Drops**, or type `/dkp loot` (`/dkp lootdrops` works too). You'll see your last boss's drops for the Guild or Community Team you're in, until the next boss drops something. With nothing to show, the menu entry is greyed out and says "No loot drops yet".
- **Raid/Party Loot Announcements (optional).** A new setting in Looting Modes posts the boss drops to raid or party chat so players without the addon can see them.
  - It is off by default and is a Shared setting (see below).
  - Raid members who run the addon don't see the duplicate chat lines. The addon hides them for you.
- **One right-click menu on the minimap button.** It holds **Open DKP Window**, **General Options**, **Looting Modes**, **Loot Drops**, and **Pending Invites** when you have invites waiting.
- **Clearer Options.**
  - A short **Shared rules vs Only-you** explainer at the top of Options.
  - **Open Looting Modes** in the Actions section.
  - **Shared with Guild** or **Shared with Team** badges on settings everyone in the group uses. Settings with no badge only affect you.
  - Community Teams options are hidden while you're looking at Guild Mode.
- **Looting Modes header strip.** The top of Looting Modes shows the rules that are active right now, plus a marker when you have unsaved changes. Click it to jump to the right place.
- **Guild Mode history catch-up between players.** If you were offline, your DKP history now fills in from other online guildmates. No Discord bot or outside server is needed. Officer changes to Looting Modes sync the same way in Guild Mode, even when two officers edit at once.

### Changed

- **Modes is now Looting Modes.** `Modes` and `DKP Modes` were renamed everywhere. `/dkp modes` still works, and `/dkp lootmodes` opens the same screen.
- **Officer changes to Looting Modes are saved on purpose.** Edits wait behind **Save** and **Discard** buttons, so nothing goes out to your guild or team until you click Save.

### Upgrade and Mixed-Version Notes

- **Guild history catch-up works between players on v1.2.1 or newer.** A change made by an officer on an older version only spreads if an officer on v1.2.1 or newer was online to pick it up.
- **Loot Drops and the new menu are per player.** Each person needs v1.2.1 or newer to get the window on their own screen.

---

## [1.2.0] - 2026-12-06

Version 1.2.0 adds a roll-based option to Zero Sum, makes ties easier to see, and fixes a few errors when switching modes. Your saved data carries over as it is.

### Added

- **Zero Sum Roll bid method.** Zero Sum now has a third Bid Method, **Roll**, next to Static and Minimum Bid. It works in Guild Mode and in Community Teams.
  - Players roll using the Roll Settings you already have: `Minimum Roll`, `Maximum Roll = 0` to roll against balance, `%` of DKP, and `Add to Max Roll` so players at zero or below still get a fair range.
  - The highest eligible roll wins. Only the winner pays, and the cost is the item's preset flat DKP value. That payment goes into the Zero Sum bank to be paid back out.
  - Losing rolls cost nothing.
  - If you set a fixed Maximum Roll, DKP Modes shows a short caption reminding you that a fixed maximum ignores DKP balance.
- **Tied rolls are easy to spot.** When the top roll is tied, the Officer Bidding window and the Raider bid window both highlight it in gold. The auctioneer also gets a one-time chat line about the tie. Only the auctioneer sees that line.
- **Better `!bid` replies during a roll auction.**
  - Whispering `!bid` during a roll auction gets a reply telling the player to use `/random`.
  - Whispering `!bid cancel` gets a reply explaining that rolls cannot be cancelled.

### Fixed

- **Switching modes without a `/reload`.** Moving between Guild Mode and Community Teams, or between Static, Roll and Minimum Bid, now refreshes the Officer Bid Window cleanly. That covers the `Min Bid`, `Max Bid` and `Custom` checkboxes and the `%` label. The Raider Bid Window headers and `Max Bid` controls update too, and so does the roster `Roll` header. None of these throw Lua errors anymore.
- **Roll Sub Mode tooltip.** The tooltip on the Roll Sub Mode dropdown in DKP Modes now describes what the choices actually do. It used to show the Item Cost Types text by mistake.
  - **Default** uses the Roll Settings you set below it: Minimum Roll, Maximum Roll, Use Percentage for Rolls and Add to Max Roll.
  - **Ni Karma** is a legacy preset carried over from classic CommunityDKP. Its `Max Karma to add` value is still saved so older setups keep working, but it does not change how rolls are resolved in this version.

### Upgrade and Mixed-Version Notes

- **Every officer who runs auctions needs v1.2.0.** An officer still on v1.1.x will run Zero Sum Roll as plain Static Zero Sum, which does not do what you expect.
- **Guild officers: click Broadcast Settings after you change Roll or Zero Sum Roll settings.** That sends the new settings to everyone online in the guild.
- **Raiders on v1.1.x can still join in** by typing `/random`. They won't see the new windows, but nothing will throw an error.

---

## [1.1.1] - 2026-12-06

Version 1.1.1 is a bug-fix update for Roll Based Bidding. There are no new features and no changes to your saved data. Your existing settings and history carry over as they are.

### Fixed

- **Roll numbers sort correctly.** Rolls are now compared as numbers, not text. Before, a `9` could sort above a `45` or a `100`. The Officer Bidding window, the Raider Bid window, the "new highest roll" chat message and the Loot History roll tooltip all use the right order now.
- **Only a real new high roll gets announced.** The "new highest roll" message fires only when a roll beats the current top roll.
- **No errors for players who aren't on the roster.** If someone who isn't on the active DKP roster uses `/random` or clicks **Roll** under percentage-based or balance-based settings (`Max Roll = 0`), they get a clean "name not found" notice. The Lua error is gone.
- **One roll range everywhere.** The `!dkp` reply, the roll range shown on the roster, the bid windows and the range enforced on `/random` now all come from the same calculation. What the addon tells a player is the range they actually roll in.
- **Roll range shows up when you switch modes.** Switching into or out of Roll Based Bidding no longer throws a Lua error on the roster roll-range column. You don't need a `/reload` anymore.
- **Roll Settings validation works.** A fixed range where the minimum is higher than the maximum is now rejected when you Save or Broadcast. A maximum of `0` still means "roll against balance" and stays valid.

> **Heads up for officers:** If you saved a fixed roll range with a minimum above the maximum in 1.1.0, the addon will ask you to fix it the next time you close DKP Modes or click Broadcast Settings. Your saved range keeps working until then, but the addon will not save or broadcast it in its invalid form.

---

## [1.1.0] - 2026-12-05

Version 1.1.0 adds **Community Teams**, a way to run DKP for any group you put together yourself. Guild Mode works the same as before.

### Highlights

- **Community Teams.** Run DKP for a group that doesn't need to be a guild, such as PUGs, cross-guild alliances or a few friends. Create a team, or join one with a Team Code.
- **Guild and Community Teams side by side.** Folder-style tabs and a Context Bar let you switch between the two. Each keeps its own roster, DKP and history.
- **Zero Sum payouts outside raids.** A Community Team can pay its Zero Sum bank out to active roster players when nobody is in a raid.

### What's Included

#### Community Teams
- Guild Mode and Community Teams folder tabs on the main window, so it's always clear which one you're looking at.
- A Context Bar with a switcher to move between modes and teams.
- Create a team, or join one by pasting a Team Code. Team Codes start with `CDKP:`, followed by a string of characters, then `@` and a character name.
- Team roles: Leader, Co-Leader and Master Looter. The Leader appoints Co-Leaders and Master Looters. If one of your own characters is on the roster, the addon offers to promote it.
- Leadership transfer from the Leader to a Co-Leader.
- Rename, leave or dissolve a team. Teams you leave, are removed from, or see dissolved stay on your computer as read-only archives.
- Changes from an officer whose role was removed, and that arrive after the removal, are held for the Leader to approve or discard.
- Per-player accent colors. Pick a color for your team windows on the Options tab. It's your own setting and isn't sent to teammates.
- Team messages use raid, party and whisper channels. Guild and Officer chat are never used.

#### Roster, Bidding and Zero Sum
- Add Player: type a character's full First Last name to add them to a team's roster, either active or on Standby.
- Players added by name may show as Unknown class at first. The addon fills in the class automatically once it sees the character.
- Right-click roster actions: Promote to active, Move to standby and Remove from roster.
- On a new team with no saved cost setting, Second Bidder cost auto-fill now uses the Second Bidder rule by default. With only one bid, it uses that bid.
- Zero Sum payouts outside raids go to active roster players. Tick **Include Standby** to include Standby players. The addon refuses to pay out to an empty roster, and if you join or leave a raid while the payout window is open, nothing is paid until you click **Distribute DKP** again.

### Important Notes for 1.1.0

- **Find My Team and offline relay are not in 1.1.** Team discovery (Find My Team) and offline peer relay are not included in v1.1 and are planned for a future update.
- **Leadership transfer.** Hand over leadership only while the new Leader and all officers are online. New Leaders: immediately afterwards, remove officer roles from any of the previous Leader's other characters. Until every officer has synced these changes, a previous Leader using a modified addon could take the team back.
- **Sync recovery.** Members who fall out of sync can recover by deleting their local archive of the team and rejoining.
- **Zero Sum Bank payouts.** Pay out a Community Team's Zero Sum bank from one officer. Two officers paying out the same bank can leave duplicate DKP on the roster.

---

## [1.0.0] - Initial Release for World of Warcraft: Forever

This is the first release of CommunityDKP Forever, built for **World of Warcraft: Forever** (client `1.60.1`, Interface `16001`).

It works for small guilds running one 10-, 20- or 40-player raid, and for large guilds running several raid teams under the same guild tag.

### Highlights

- **Roster management for one team or many.** Run a single raid team, or set up several separate raid teams in the same guild, each with its own DKP table. Player specs and roles are picked up automatically, you can keep a standby bench, and DKP balances sync between officers and raiders.
- **A new dark-and-gold interface.** The main window has 7 tabs: Roster, Adjust DKP, Manage, Options, Loot History, DKP History, and Item Prices. The tabs sit along the side of the window, the Roster shows a class distribution bar graph, and both the Officer and Player bidding windows have been redone.
- **Raids, zones and world bosses for Forever.** Boss and zone support for the Forever launch raids: The Barrow Deeps (10-player), Hyjal Summit (20-player) and Onyxia's Lair (40-player), plus the world bosses: Azuregos, Lord Kazzak, Prince Thunderaan, and the four Dragons of Nightmare (Emeriss, Lethon, Ysondre and Taerar).
- **Several loot and bidding modes, including whisper bidding for PUGs.** Choose Minimum Bid Values, Static Item Values, Roll-Based Bidding, or Zero-Sum DKP. Guild members with the addon get a bidding window that pops up on its own. Players without the addon, including PUGs, can still take part by whispering `!bid`, `!dkp` and `!standby`.

### What's Included

#### New UI
- 7-tab main window with side tabs and a collapsible right-hand panel.
- Roster columns you can switch between class, spec, role, lifetime gained/spent and addon version.
- Class distribution graph under the filters.
- Officer Bidding window with min/max bid, bid timer, live bid list, Award Item and Disenchant buttons.
- Player Bidding window with quick +1 / +5 / Half / Max buttons, Cancel Bid and Pass.
- Options are also available from the game's **Options -> AddOns** menu (`/dkp settings`).

#### Raids and World Bosses
- The Barrow Deeps (8 bosses): Deepscar Matriarch, Elder Tangleclaw, Khalith the Dreadspinner, Well of Sorrow, Amethrax, Del'lynar Songwood, Ravus and Darlissa, Sonya Darkhallow.
- Hyjal Summit (13 bosses): Bandalar, Ancient of Decay, Time-Lost Battalion, Sylvestris Dusksong, Old Gloomlurker, Gharalis the Abyssal, Kathris the Haunted, Anara Chillwind, Elder Minderel, Tracker Stillwind, Council of Thorns, Nythus the Dreambound, The Wild King.
- Onyxia's Lair: Onyxia.
- World Bosses (7): Azuregos, Lord Kazzak, Emeriss, Lethon, Ysondre, Taerar, Prince Thunderaan.
- Optional automatic DKP awards on boss kills.

#### Multiple Teams and Syncing
- Create and rename raid teams (Guild Leader only).
- When an officer starts the Raid Timer, everyone in the raid switches to that raid's team.
- On login, a player who belongs to only one team is put on that team automatically.
- Officer whitelist to control who can edit and broadcast DKP.
- "Merge Last 2 Weeks" and "Full Broadcast" options to get everyone caught up.

#### Bidding and Loot
- Minimum Bid, Static Item Values, Roll-Based and Zero-Sum modes.
- Default minimum and maximum bid values per gear slot.
- Whisper commands for players without the addon: `!bid`, `!bid cancel`, `!dkp`, `!standby`.
- Loot History and DKP History with search, plus right-click edit and delete for officers.
- Item Prices list showing each item's price and disenchant count.

#### Combat-Safe Syncing
- Addon messages that would be blocked during a boss encounter are held and sent once the fight ends, so boss kill awards and raid timer ticks aren't lost.
- Bidding is paused during an active boss encounter and can be run once combat ends.

---

CommunityDKP Forever continues CommunityDKP, which was itself forked from [MonolithDKP](https://www.curseforge.com/wow/addons/monolith-dkp). It has been rebuilt for World of Warcraft: Forever.
