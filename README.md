# TouchinTips DKP

**TouchinTips DKP** (`TouchinTipsDKP`) is the guild fork of [CommunityDKP Forever](https://github.com/Vapok/CommunityDKPForever) for **Touchin Tips** on **World of Warcraft: Forever** (`## Interface: 16001`).

It combines unified guild DKP & Silent Vickrey bidding with a built-in non-DKP **MS > OS (+1) + Soft-Reserve** roll manager (`/ttroll`), Forever-specific zone/boss fixes, officer configuration presets, and lossless SavedVariables compatibility with `touchintipz.com` and `CommunityDKPForever` v1.2.4 guildmates.

---

## Key Features

- **Lossless Migration & In-Game Sync Compatibility**
  - Uses the same `CommDKP_*` SavedVariables schema so your existing roster, DKP balances, history, loot log, and `touchintipz.com` uploads carry over 1:1.
  - Keeps `BuildNumber = 1020400` so guildmates running `CommunityDKPForever` v1.2.4 continue to sync without false version warnings.
  - `Modules/MigrationGuard.lua` detects if `CommunityDKPForever` is still enabled at load time, aborts duplicate loading cleanly, disables `CommunityDKPForever`, and prompts a `/reload`.
- **Non-DKP MS > OS (+1) & Soft-Reserve Manager (`/ttroll` or `/dkp roll`)**
  - Stored strictly in `TouchinTipsDKP_PlusOne` with zero pollution to `CommDKP_DKPTable`, `CommDKP_DKPHistory`, or `CommDKP_Loot`.
  - Supports 10-man (`The Barrow Deeps`), 20-man (`Hyjal Summit`), and 40-man (`Onyxia's Lair`) party/raid groups — including raiders not yet in the DKP table.
  - Automatic `CHAT_MSG_SYSTEM` roll capture: `/roll` (1–100) for `MS` (auto-promoted to `SR` if soft-reserved), `/roll 99` / `/roll 50` for `OS`, duplicate roll rejection, and deterministic `SR > MS (+0 before +1) > OS` ranking.
  - **Award MS (+1)** increments `+1`; **Award OS / Prio (No +1)** awards without incrementing `+1` (for Off-Spec or Tank/Healer Defense guardrails).
- **WoW Forever Zone & Boss Fixes**
  - Maps `Bandalar, Summit Guardian` to `Hyjal Summit`.
  - Automatically syncs `CurrentRaidZone` on zone entry (`ZONE_CHANGED_NEW_AREA` / `PLAYER_ENTERING_WORLD`) inside `Hyjal Summit`, `Onyxia's Lair`, and `The Barrow Deeps`.
- **Officer Presets, Standby % & Promotion Floor**
  - `/dkp standbypct <1-100>` — configurable standby award percentage (writes separate `(Standby)` history rows when `< 100%`).
  - `/dkp preset varsity` — applies Touchin Tips Varsity DKP settings & slot minimums and broadcasts via Sync.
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
