# TouchinTips DKP

**TouchinTips DKP** (`TouchinTipsDKP`) is the guild fork of [CommunityDKP Forever](https://github.com/Vapok/CommunityDKPForever) tailored for **Touchin Tips** on **World of Warcraft: Forever** (`## Interface: 16001`).

It combines **Locked Open-Bid Raid Chat DKP** (`First Bidder`, `/raid` high-bid announcements, `30s` timer / `15s` anti-snipe, `+10` Boss Kill DKP, `100%` Bench/Standby, `20%` weekly decay, `35/25/20/15/10` slot minimums) with a built-in non-DKP **2x Soft-Reserve + MS > OS (+1) + Guardrail** roll manager (`/ttroll` + 1-click footer button), Forever-specific zone/boss fixes, a read-only rules & personal-display UI (multi-team/PRM/Pricing/Looting Modes clutter hidden), and lossless SavedVariables & live wire-sync compatibility with `touchintipz.com` and `CommunityDKPForever` v1.2.4.

---

## Key Features

- **Lossless Migration & Live In-Game Sync Compatibility (`CommunityDKPForever` v1.2.4)**
  - Uses the same `CommDKP_*` SavedVariables schema so your existing roster, DKP balances, history, loot log, and `touchintipz.com` uploads carry over 1:1.
  - Keeps all 32 `CommDKP*` AceComm prefixes, `CDKPF-GSync` (`SCHEMA = 1`), `CDKPF-Loot`, and `BuildNumber = 1020400` wire-compatible so guildmates still running `CommunityDKPForever` v1.2.4 continue syncing live without false version warnings.
  - `CommDKP:EnforceLockedBaselines()` re-applies Touchin Tips' locked DKP rules at login/reload and after any incoming mode, bid-rule, or price sync so legacy clients never overwrite guild rules.
  - `Modules/MigrationGuard.lua` detects if `CommunityDKPForever` is still enabled at load time, aborts duplicate loading cleanly, disables `CommunityDKPForever`, and prompts a `/reload`.
- **Non-DKP 2x Soft-Reserve & MS > OS (+1) Roll Manager (`/ttroll`, `/dkp roll`, footer `SR / MS>OS (+1)` button, or minimap menu)**
  - Stored strictly in `TouchinTipsDKP_PlusOne` with zero pollution to `CommDKP_DKPTable`, `CommDKP_DKPHistory`, or `CommDKP_Loot`.
  - Supports **2x Soft-Reserve (`2x SR`)** + **`MS > OS (+1)`** + **Tank/Healer Guardrail** across 40-man Onyxia's Lair, 20-man JV Hyjal Summit, and 10-man Barrow Deeps — including raiders not yet in the DKP table.
  - **Locked Roll Rules:** `20s` roll timer, `2x SR` max per player, and `MS +1` (`SR` and `OS` stay `+0`), displayed in a read-only rule bar with zero editable duration/SR+1 toggles.
  - **Double-SR (`2x SR`) & Bulk Importer (`/ttroll sr`):** Players can put 2 SRs on 2 different items or double-reserve (`x2`) 1 item (gets 2 `/roll 100` rolls keeping the highest). Supports `softres.it` Gargul Export strings, CSV/TSV exports, Discord text lines, and `!sr` whisper lookups.
  - Automatic `CHAT_MSG_SYSTEM` roll capture: `/roll` (1–100) for `SR` / `MS`, `/roll 99` / `/roll 50` for `OS`, duplicate roll rejection, uncontested SR callouts, and deterministic `SR > MS (+0 before +1) > OS` ranking.
  - **Award SR** consumes 1 SR on that item (leaves `+1` at `+0`); **Award MS (+1)** increments `+1`; **Award OS / Prio** awards without incrementing `+1` (for Off-Spec or Tank/Healer Defense guardrails).
- **Locked Touchin Tips Baselines & Read-Only Rules UI**
  - Removes `Gargul` conflicts, suppresses Community Teams (PRM) popups/toasts, and hides `Pricing`, `Manage Team`, legacy team switcher dropdown, and editable `Looting Modes` windows so everyone stays on single Guild Team `"0"`.
  - **Options (`ConfigTab4`):** Shows a read-only **Touchin Tips Locked Rules** summary card alongside **Personal Display & Sync** controls (UI/timer scales, history limits, chat output, whisper/notification toggles, and officer table broadcast/validate actions).
  - **Bidding & Adjust DKP:** Slot minimums (`35 / 25 / 20 / 15 / 10`), `30s` bid timer, `20%` weekly decay, and Raid Timer `+10` Boss Kill DKP (`100%` Standby) are locked read-only; per-item `CommDKP_MinBids` / `CommDKP_MaxBids` overrides are wiped and disabled while final `Item Cost` remains editable in the Award section.
- **WoW Forever Zone & Boss Fixes**
  - Maps `Bandalar, Summit Guardian` to `Hyjal Summit`.
  - Automatically syncs `CurrentRaidZone` on zone entry (`ZONE_CHANGED_NEW_AREA` / `PLAYER_ENTERING_WORLD`) inside `Hyjal Summit`, `Onyxia's Lair`, and `The Barrow Deeps`.
- **Officer Commands**
  - `/dkp checkin [Player]` (or `/dkp standby [Player]`) — snapshots the current raid or checks in a bench player onto tonight's persistent Standby list for `+10` DKP per boss kill across rotations until `End Raid`.
  - `/dkp preset [raid]` — re-enforces locked Touchin Tips Open-Bid Raid Chat baselines and broadcasts to sync legacy `CommunityDKPForever` clients.
  - `/dkp modes` / `/dkp lootmodes` / `/dkp standbypct` — prints a concise read-only summary of the locked DKP & `100%` Standby baselines.
  - `/dkp promote <Player> [pct]` — awards a `60%` (default, rounded to nearest 5) positive-team-median DKP promotion floor once per player.
  - `/ttroll` / `/dkp roll` — toggles the locked 2x SR + MS > OS (+1) roll manager.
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
