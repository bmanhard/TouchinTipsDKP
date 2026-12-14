# TouchinTips DKP

**TouchinTips DKP** (`TouchinTipsDKP`) is the guild fork of [CommunityDKP Forever](https://github.com/Vapok/CommunityDKPForever) tailored for **Touchin Tips** on **World of Warcraft: Forever** (`## Interface: 16001`).

It combines **Open-Bid Raid Chat DKP** (`First Bidder`, `/raid` high-bid announcements, boss-kill-only `+10` DKP) with a built-in non-DKP **MS > OS (+1)** roll manager (`/ttroll` + 1-click footer button), Forever-specific zone/boss fixes, streamlined English-only UI (multi-team/PRM/unused mode clutter hidden), and lossless SavedVariables compatibility with `touchintipz.com` and `CommunityDKPForever` v1.2.4.

---

## Key Features

- **Lossless Migration & In-Game Sync Compatibility**
  - Uses the same `CommDKP_*` SavedVariables schema so your existing roster, DKP balances, history, loot log, and `touchintipz.com` uploads carry over 1:1.
  - Keeps `BuildNumber = 1020400` so guildmates running `CommunityDKPForever` v1.2.4 continue to sync without false version warnings.
  - `Modules/MigrationGuard.lua` detects if `CommunityDKPForever` is still enabled at load time, aborts duplicate loading cleanly, disables `CommunityDKPForever`, and prompts a `/reload`.
- **Non-DKP MS > OS (+1) Roll Manager (`/ttroll`, `/dkp roll`, or footer `MS>OS (+1) Roll` button)**
  - Stored strictly in `TouchinTipsDKP_PlusOne` with zero pollution to `CommDKP_DKPTable`, `CommDKP_DKPHistory`, or `CommDKP_Loot`.
  - Supports 10-man (`The Barrow Deeps`), 20-man (`Hyjal Summit`), and 40-man (`Onyxia's Lair`) party/raid groups — including raiders not yet in the DKP table.
  - Automatic `CHAT_MSG_SYSTEM` roll capture: `/roll` (1–100) for `MS`, `/roll 99` / `/roll 50` for `OS`, duplicate roll rejection, and deterministic `MS (+0 before +1) > OS` ranking.
  - **Award MS (+1)** increments `+1`; **Award OS / Prio (No +1)** awards without incrementing `+1` (for Off-Spec or Tank/Healer Defense guardrails).
- **Streamlined Touchin Tips UI & Raid-Chat Defaults**
  - Removes `Gargul` conflicts and strips multi-team / Community Teams / foreign-locale clutter (single Guild Team `"0"`, Open-Bid `/raid` chat only).
  - Default & `/dkp preset [raid]` configuration: `Minimum Bid Values` (`First Bidder`), live `/raid` high-bid announcements, `!bid` in raid chat (whispers off), `35 / 25 / 20 / 15 / 10` slot minimums, and `+10` Boss Kill DKP only.
- **WoW Forever Zone & Boss Fixes**
  - Maps `Bandalar, Summit Guardian` to `Hyjal Summit`.
  - Automatically syncs `CurrentRaidZone` on zone entry (`ZONE_CHANGED_NEW_AREA` / `PLAYER_ENTERING_WORLD`) inside `Hyjal Summit`, `Onyxia's Lair`, and `The Barrow Deeps`.
- **Officer Commands**
  - `/dkp preset [raid]` — applies Touchin Tips Open-Bid Raid Chat settings & slot minimums and broadcasts via Sync.
  - `/dkp standbypct <1-100>` — configurable standby award percentage (writes separate `(Standby)` history rows when `< 100%`).
  - `/dkp promote <Player> [pct]` — awards a `60%` (default, rounded to nearest 5) positive-team-median DKP promotion floor once per player.
  - `/ttdkp` alias alongside `/dkp`.

---

## Local Tools (Node ESM, zero external dependencies)

- **Translate SavedVariables** from `CommunityDKPForever.lua` to `TouchinTipsDKP.lua`:
  ```powershell
  node tools/translate-savedvariables.mjs
  ```
  Optional flags: `--input <path>`, `--output <path>`, `--fix-dec10-anomalies` (repairs Dec 10–11 `The Barrow Deeps` zone mis-stamps on Onyxia/Hyjal loot rows and tags `Oz Magus`'s `-50` `"DKP Adjust"` as `"DKP Adjust (double)"`).
- **Build CurseForge Release Zip, Install to WoW, and Translate SavedVariables**:
  ```powershell
  node tools/build-release.mjs
  ```
  Outputs `dist/TouchinTipsDKP-v1.0.0.zip`, installs the clean addon into `Interface\AddOns\TouchinTipsDKP\`, and generates `WTF\Account\<ACCT>\SavedVariables\TouchinTipsDKP.lua`.

---

## Attribution & License

Forked from **CommunityDKP Forever** by **Pete Navarra (Vapok)** under the MIT License. See [LICENSE](LICENSE).
