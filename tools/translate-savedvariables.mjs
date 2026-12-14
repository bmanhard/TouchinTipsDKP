#!/usr/bin/env node
/**
 * Lossless SavedVariables translator: CommunityDKPForever.lua -> TouchinTipsDKP.lua
 * Zero external dependencies (Node ESM).
 *
 * Default mode performs a 1:1 copy of all CommDKP_* tables and appends a literal
 * `TouchinTipsDKP_PlusOne = {\r\n}` definition if absent (compatible with both WoW Lua
 * and touchintipz.com's SavedVariables literal reader).
 *
 * Optional `--fix-dec10-anomalies` repairs:
 *   1. Dec 10-11 CommDKP_Loot `"zone" = "The Barrow Deeps"` mis-stamps to
 *      `"Onyxia's Lair"` or `"Hyjal Summit"`.
 *   2. Oz Magus's `-50` `"DKP Adjust"` history reason to `"DKP Adjust (double)"`.
 */

import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

export const DEFAULT_WTF_ACCOUNT_DIR =
  "C:\\Program Files (x86)\\World of Warcraft\\_forever_\\WTF\\Account";
export const SOURCE_SV_FILENAME = "CommunityDKPForever.lua";
export const TARGET_SV_FILENAME = "TouchinTipsDKP.lua";

// Dec 10-11, 2026 UTC window (covers Dec 10 EST raids cleanly without touching future weeks)
const DEC10_MIN_EPOCH = 1796860800; // 2026-12-10T00:00:00Z
const DEC10_MAX_EPOCH = 1797033600; // 2026-12-12T00:00:00Z

const ONYXIA_ITEM_IDS = new Set(["18422", "279031", "279032", "228166"]);
const ONYXIA_ITEM_NAMES = [
  "head of onyxia",
  "corrupted helm of the sentinel",
  "corrupted helm of the warden",
  "key to the kingdom",
];

const HYJAL_BOSS_NAMES = new Set([
  "bandalar, summit guardian",
  "ancient of decay",
  "old gloomlurker",
  "gharalis the abyssal",
]);
const HYJAL_DEC10_ITEM_NAMES = new Set([
  "drape of the black thorn",
  "ironoak breastplate",
  "nordrassil's ward",
  "mask of festering madness",
  "spaulders of lost paths",
  "last seer's handwraps",
  "kaldorei resistance leggings",
  "grips of fading life",
]);

/** Minimal zero-dependency WoW SavedVariables parser with top-level & row spans. */
export function parseSavedVariables(text) {
  let pos = 0;
  const len = text.length;

  const isSpace = (c) =>
    c === 32 || c === 9 || c === 10 || c === 13 || c === 11 || c === 12;
  const isDigit = (c) => c >= 48 && c <= 57;
  const isNameStart = (c) =>
    (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c === 95;
  const isNameChar = (c) => isNameStart(c) || isDigit(c);
  const KEYWORDS = new Set([
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
    "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return",
    "then", "true", "until", "while",
  ]);

  function longBracketLevel() {
    if (text.charCodeAt(pos) !== 91) return -1;
    let i = pos + 1;
    while (i < len && text.charCodeAt(i) === 61) i++;
    if (i < len && text.charCodeAt(i) === 91) return i - pos - 1;
    return -1;
  }

  function readLongBracket(level, capture) {
    pos += 2 + level;
    if (text.charCodeAt(pos) === 13 && text.charCodeAt(pos + 1) === 10) pos += 2;
    else if (text.charCodeAt(pos) === 10) pos += 1;
    const start = pos;
    const close = "]" + "=".repeat(level) + "]";
    const endIdx = text.indexOf(close, pos);
    if (endIdx === -1) {
      throw new Error(`Unterminated long bracket starting at offset ${start}`);
    }
    const val = capture ? text.slice(start, endIdx) : "";
    pos = endIdx + close.length;
    return val;
  }

  function skip() {
    while (pos < len) {
      while (pos < len && isSpace(text.charCodeAt(pos))) pos++;
      if (text.charCodeAt(pos) === 45 && text.charCodeAt(pos + 1) === 45) {
        pos += 2;
        const level = longBracketLevel();
        if (level >= 0) {
          readLongBracket(level, false);
        } else {
          while (pos < len && text.charCodeAt(pos) !== 10) pos++;
        }
        continue;
      }
      break;
    }
  }

  function readName() {
    if (pos >= len || !isNameStart(text.charCodeAt(pos))) return null;
    const start = pos;
    while (pos < len && isNameChar(text.charCodeAt(pos))) pos++;
    return text.slice(start, pos);
  }

  function readQuoted() {
    const quote = text.charCodeAt(pos++);
    let out = "";
    while (pos < len) {
      const ch = text.charCodeAt(pos++);
      if (ch === quote) return out;
      if (ch === 92) {
        if (pos >= len) break;
        const esc = text.charCodeAt(pos++);
        if (esc === 110) out += "\n";
        else if (esc === 114) out += "\r";
        else if (esc === 116) out += "\t";
        else if (esc === 97) out += "\x07";
        else if (esc === 98) out += "\b";
        else if (esc === 102) out += "\f";
        else if (esc === 118) out += "\v";
        else if (esc === 10) out += "\n";
        else if (esc === 13) {
          if (text.charCodeAt(pos) === 10) pos++;
          out += "\n";
        } else if (isDigit(esc)) {
          let digits = String.fromCharCode(esc);
          for (let i = 0; i < 2 && pos < len && isDigit(text.charCodeAt(pos)); i++) {
            digits += String.fromCharCode(text.charCodeAt(pos++));
          }
          out += String.fromCharCode(Number(digits));
        } else {
          out += String.fromCharCode(esc);
        }
      } else {
        out += String.fromCharCode(ch);
      }
    }
    throw new Error(`Unterminated string ending near offset ${pos}`);
  }

  function readNumber() {
    const start = pos;
    if (text.charCodeAt(pos) === 45) pos++;
    if (
      text.charCodeAt(pos) === 48 &&
      (text.charCodeAt(pos + 1) === 120 || text.charCodeAt(pos + 1) === 88)
    ) {
      pos += 2;
      while (pos < len && /[0-9a-fA-F]/.test(text[pos])) pos++;
      const n = Number(text.slice(start, pos));
      if (!Number.isFinite(n)) throw new Error(`Invalid hex number at ${start}`);
      return n;
    }
    while (pos < len && isDigit(text.charCodeAt(pos))) pos++;
    if (text.charCodeAt(pos) === 46) {
      pos++;
      while (pos < len && isDigit(text.charCodeAt(pos))) pos++;
    }
    if (text.charCodeAt(pos) === 101 || text.charCodeAt(pos) === 69) {
      pos++;
      if (text.charCodeAt(pos) === 43 || text.charCodeAt(pos) === 45) pos++;
      while (pos < len && isDigit(text.charCodeAt(pos))) pos++;
    }
    const raw = text.slice(start, pos);
    const n = Number(raw);
    if (!raw || !Number.isFinite(n)) {
      throw new Error(`Invalid number "${raw}" at offset ${start}`);
    }
    return n;
  }

  function readValue(recordSpan) {
    const c = text.charCodeAt(pos);
    if (c === 123) return readTable(recordSpan);
    if (c === 34 || c === 39) return readQuoted();
    if (c === 91) {
      const level = longBracketLevel();
      if (level < 0) throw new Error(`Unexpected '[' at offset ${pos}`);
      return readLongBracket(level, true);
    }
    if (isDigit(c) || c === 45 || c === 46) return readNumber();
    const start = pos;
    const word = readName();
    if (word === "true") return true;
    if (word === "false") return false;
    if (word === "nil") return null;
    throw new Error(`Unexpected token "${word ?? text.slice(start, start + 12)}" at offset ${start}`);
  }

  function readTable(recordSpan) {
    const tableStart = pos;
    if (text.charCodeAt(pos) !== 123) {
      throw new Error(`Expected '{' at offset ${pos}`);
    }
    pos++;
    const map = new Map();
    let nextIndex = 1;
    while (true) {
      skip();
      if (pos >= len) throw new Error(`Unterminated table starting at ${tableStart}`);
      if (text.charCodeAt(pos) === 125) {
        pos++;
        const tableEnd = pos;
        if (recordSpan) recordSpan(map, tableStart, tableEnd);
        return map;
      }
      let key = null;
      if (text.charCodeAt(pos) === 91 && longBracketLevel() < 0) {
        pos++;
        skip();
        key = readValue(null);
        skip();
        if (text.charCodeAt(pos) !== 93) throw new Error(`Expected ']' at offset ${pos}`);
        pos++;
        skip();
        if (text.charCodeAt(pos) !== 61) throw new Error(`Expected '=' at offset ${pos}`);
        pos++;
        skip();
      } else if (isNameStart(text.charCodeAt(pos))) {
        const save = pos;
        const word = readName();
        skip();
        if (
          text.charCodeAt(pos) === 61 &&
          text.charCodeAt(pos + 1) !== 61 &&
          !KEYWORDS.has(word)
        ) {
          pos++;
          skip();
          key = word;
        } else {
          pos = save;
        }
      }
      const val = readValue(recordSpan);
      if (key === null) key = nextIndex++;
      if (val !== null) map.set(key, val);
      else map.delete(key);
      skip();
      const sep = text.charCodeAt(pos);
      if (sep === 44 || sep === 59) {
        pos++;
      } else if (sep !== 125) {
        throw new Error(`Expected ',' or '}' at offset ${pos}`);
      }
    }
  }

  const variables = new Map();
  const spans = new Map();
  const tableSpans = new WeakMap();

  const recordSpan = (map, start, end) => {
    tableSpans.set(map, { start, end });
  };

  skip();
  while (pos < len) {
    const startOffset = pos;
    const name = readName();
    if (!name || KEYWORDS.has(name)) {
      throw new Error(`Unexpected top-level identifier at offset ${startOffset}`);
    }
    skip();
    if (text.charCodeAt(pos) !== 61) {
      throw new Error(`Expected '=' after "${name}" at offset ${pos}`);
    }
    pos++;
    skip();
    const val = readValue(recordSpan);
    const endOffset = pos;
    variables.set(name, val);
    spans.set(name, { start: startOffset, end: endOffset });
    skip();
    if (text.charCodeAt(pos) === 59) {
      pos++;
      skip();
    }
  }

  return { variables, spans, tableSpans };
}

function iterateTeamRows(rootTable, onTeam) {
  if (!(rootTable instanceof Map)) return;
  for (const [realmKey, realmVal] of rootTable.entries()) {
    if (
      typeof realmKey !== "string" ||
      realmKey === "__default" ||
      realmKey === "dbinfo" ||
      !(realmVal instanceof Map)
    ) {
      continue;
    }
    for (const [guildKey, guildVal] of realmVal.entries()) {
      if (typeof guildKey !== "string" || !(guildVal instanceof Map)) continue;
      for (const [teamKey, teamVal] of guildVal.entries()) {
        if (typeof teamKey !== "string" || !(teamVal instanceof Map)) continue;
        onTeam(teamVal, { realm: realmKey, guild: guildKey, team: teamKey });
      }
    }
  }
}

export function collectStats(variables) {
  let players = 0;
  let historyRows = 0;
  let lootRows = 0;

  iterateTeamRows(variables.get("CommDKP_DKPTable"), (teamVal) => {
    for (const [k, v] of teamVal.entries()) {
      if (typeof k === "number" && v instanceof Map && typeof v.get("player") === "string") {
        players++;
      }
    }
  });

  iterateTeamRows(variables.get("CommDKP_DKPHistory"), (teamVal) => {
    for (const [k, v] of teamVal.entries()) {
      if (typeof k === "number" && v instanceof Map) historyRows++;
    }
  });

  iterateTeamRows(variables.get("CommDKP_Loot"), (teamVal) => {
    for (const [k, v] of teamVal.entries()) {
      if (typeof k === "number" && v instanceof Map) lootRows++;
    }
  });

  return { players, historyRows, lootRows, totalEntries: historyRows + lootRows };
}

function classifyDec10LootZone(row) {
  const zone = row.get("zone");
  const date = row.get("date");
  if (zone !== "The Barrow Deeps") return null;
  if (typeof date !== "number" || date < DEC10_MIN_EPOCH || date > DEC10_MAX_EPOCH) {
    return null;
  }

  const loot = String(row.get("loot") ?? "");
  const boss = String(row.get("boss") ?? "").trim().toLowerCase();
  const idMatch = loot.match(/Hitem:(\d+):/);
  const itemId = idMatch ? idMatch[1] : null;
  const nameMatch = loot.match(/\|h\[([^\]]+)\]\|h/);
  const itemName = (nameMatch ? nameMatch[1] : "").trim().toLowerCase();

  if (
    (itemId && ONYXIA_ITEM_IDS.has(itemId)) ||
    ONYXIA_ITEM_NAMES.some((n) => itemName === n || itemName.startsWith("corrupted helm"))
  ) {
    return "Onyxia's Lair";
  }

  if (HYJAL_BOSS_NAMES.has(boss) || HYJAL_DEC10_ITEM_NAMES.has(itemName)) {
    return "Hyjal Summit";
  }

  return null;
}

function applyEdits(source, edits) {
  if (edits.length === 0) return source;
  const sorted = [...edits].sort((a, b) => b.start - a.start);
  let result = source;
  for (const edit of sorted) {
    result = result.slice(0, edit.start) + edit.replacement + result.slice(edit.end);
  }
  return result;
}

function applyDec10AnomalyFixes(text, parsed) {
  const edits = [];
  let lootZoneFixes = 0;
  let historyReasonFixes = 0;

  iterateTeamRows(parsed.variables.get("CommDKP_Loot"), (teamVal) => {
    for (const [k, row] of teamVal.entries()) {
      if (typeof k !== "number" || !(row instanceof Map)) continue;
      const newZone = classifyDec10LootZone(row);
      if (!newZone) continue;
      const span = parsed.tableSpans.get(row);
      if (!span) continue;
      const snippet = text.slice(span.start, span.end);
      const zoneRegex = /(\["zone"\]\s*=\s*)"The Barrow Deeps"/;
      const m = zoneRegex.exec(snippet);
      if (!m) continue;
      edits.push({
        start: span.start + m.index,
        end: span.start + m.index + m[0].length,
        replacement: `${m[1]}"${newZone}"`,
      });
      lootZoneFixes++;
    }
  });

  iterateTeamRows(parsed.variables.get("CommDKP_DKPHistory"), (teamVal) => {
    for (const [k, row] of teamVal.entries()) {
      if (typeof k !== "number" || !(row instanceof Map)) continue;
      const players = String(row.get("players") ?? "").trim();
      const dkp = row.get("dkp");
      const reason = row.get("reason");
      const date = row.get("date");
      if (
        players === "Oz Magus," &&
        dkp === -50 &&
        reason === "DKP Adjust" &&
        typeof date === "number" &&
        date >= DEC10_MIN_EPOCH &&
        date <= DEC10_MAX_EPOCH
      ) {
        const span = parsed.tableSpans.get(row);
        if (!span) continue;
        const snippet = text.slice(span.start, span.end);
        const reasonRegex = /(\["reason"\]\s*=\s*)"DKP Adjust"/;
        const m = reasonRegex.exec(snippet);
        if (!m) continue;
        edits.push({
          start: span.start + m.index,
          end: span.start + m.index + m[0].length,
          replacement: `${m[1]}"DKP Adjust (double)"`,
        });
        historyReasonFixes++;
      }
    }
  });

  return {
    text: applyEdits(text, edits),
    lootZoneFixes,
    historyReasonFixes,
  };
}

export function discoverAccountInput(
  wtfAccountDir = DEFAULT_WTF_ACCOUNT_DIR,
  preferredAccount = "XAV4NDAR"
) {
  if (!fs.existsSync(wtfAccountDir)) {
    throw new Error(`WTF Account directory not found: ${wtfAccountDir}`);
  }
  const entries = fs.readdirSync(wtfAccountDir, { withFileTypes: true });
  const candidates = entries
    .filter((d) => d.isDirectory() && d.name !== "SavedVariables")
    .map((d) => ({
      account: d.name,
      svPath: path.join(wtfAccountDir, d.name, "SavedVariables", SOURCE_SV_FILENAME),
    }))
    .filter((c) => fs.existsSync(c.svPath));

  if (candidates.length === 0) {
    throw new Error(
      `No ${SOURCE_SV_FILENAME} found in any account under ${wtfAccountDir}`
    );
  }

  if (preferredAccount) {
    const exact = candidates.find(
      (c) => c.account.toLowerCase() === preferredAccount.toLowerCase()
    );
    if (exact) return exact;
    throw new Error(
      `Requested account "${preferredAccount}" does not have SavedVariables/${SOURCE_SV_FILENAME}`
    );
  }

  return candidates[0];
}

export function translateSavedVariables({
  inputPath,
  outputPath,
  account,
  wtfAccountDir = DEFAULT_WTF_ACCOUNT_DIR,
  fixDec10Anomalies = false,
} = {}) {
  let resolvedInput = inputPath;
  let resolvedAccount = account ?? null;
  if (!resolvedInput) {
    const found = discoverAccountInput(wtfAccountDir, account ?? "XAV4NDAR");
    resolvedInput = found.svPath;
    resolvedAccount = found.account;
  }

  const resolvedOutput =
    outputPath ?? path.join(path.dirname(resolvedInput), TARGET_SV_FILENAME);

  if (
    path.resolve(resolvedOutput).toLowerCase() ===
      path.resolve(resolvedInput).toLowerCase() ||
    path.basename(resolvedOutput).toLowerCase() === SOURCE_SV_FILENAME.toLowerCase()
  ) {
    throw new Error(
      `Refusing to overwrite source file "${resolvedOutput}". Write to ${TARGET_SV_FILENAME} instead.`
    );
  }

  const rawText = fs.readFileSync(resolvedInput, "utf8");
  const parsedInput = parseSavedVariables(rawText);

  let outText = rawText;
  let lootZoneFixes = 0;
  let historyReasonFixes = 0;

  if (fixDec10Anomalies) {
    const fixed = applyDec10AnomalyFixes(outText, parsedInput);
    outText = fixed.text;
    lootZoneFixes = fixed.lootZoneFixes;
    historyReasonFixes = fixed.historyReasonFixes;
  }

  const eol = outText.includes("\r\n") ? "\r\n" : "\n";
  if (!parsedInput.variables.has("TouchinTipsDKP_PlusOne")) {
    if (outText.length > 0 && !outText.endsWith("\n")) {
      outText += eol;
    }
    outText += `TouchinTipsDKP_PlusOne = {${eol}}${eol}`;
  }

  const parsedOutput = parseSavedVariables(outText);
  const stats = collectStats(parsedOutput.variables);

  fs.mkdirSync(path.dirname(resolvedOutput), { recursive: true });
  fs.writeFileSync(resolvedOutput, outText, "utf8");

  return {
    account: resolvedAccount,
    inputPath: resolvedInput,
    outputPath: resolvedOutput,
    fixDec10Anomalies,
    lootZoneFixes,
    historyReasonFixes,
    hasPlusOne: parsedOutput.variables.has("TouchinTipsDKP_PlusOne"),
    ...stats,
  };
}

function parseCliArgs(argv) {
  const opts = {
    inputPath: undefined,
    outputPath: undefined,
    account: undefined,
    wtfAccountDir: DEFAULT_WTF_ACCOUNT_DIR,
    fixDec10Anomalies: false,
    help: false,
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      opts.help = true;
    } else if (arg === "--fix-dec10-anomalies") {
      opts.fixDec10Anomalies = true;
    } else if (arg === "--input" && argv[i + 1]) {
      opts.inputPath = argv[++i];
    } else if (arg === "--output" && argv[i + 1]) {
      opts.outputPath = argv[++i];
    } else if (arg === "--account" && argv[i + 1]) {
      opts.account = argv[++i];
    } else if (arg === "--wow-wtf" && argv[i + 1]) {
      opts.wtfAccountDir = argv[++i];
    } else {
      throw new Error(`Unknown or incomplete argument: ${arg}`);
    }
  }
  return opts;
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href
) {
  const opts = parseCliArgs(process.argv.slice(2));
  if (opts.help) {
    console.log(
      [
        "Usage: node tools/translate-savedvariables.mjs [options]",
        "",
        "Options:",
        "  --input <path>          Source CommunityDKPForever.lua path",
        "  --output <path>         Target TouchinTipsDKP.lua path",
        "  --account <name>        WTF account folder (default: auto-discover XAV4NDAR)",
        "  --wow-wtf <dir>         WTF\\Account root directory",
        "  --fix-dec10-anomalies   Repair Dec 10-11 loot zone stamps & Oz Magus -50 double reason",
      ].join("\n")
    );
    process.exit(0);
  }

  const res = translateSavedVariables(opts);
  console.log(`Source: ${res.inputPath}`);
  console.log(`Output: ${res.outputPath}`);
  console.log(
    `Counts: players=${res.players}, history=${res.historyRows}, loot=${res.lootRows}, entries=${res.totalEntries}, plusOne=${res.hasPlusOne}`
  );
  if (res.fixDec10Anomalies) {
    console.log(
      `Dec 10 anomaly fixes: lootZoneFixes=${res.lootZoneFixes}, historyReasonFixes=${res.historyReasonFixes}`
    );
  }
}
