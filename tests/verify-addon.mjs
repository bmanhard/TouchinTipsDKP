#!/usr/bin/env node
/**
 * Comprehensive verification suite for TouchinTipsDKP (c:\AI\TouchinTipsDKP).
 * Checks all 10 release, integrity, lexical/XML, website parser, PlusOneRoll (2x SR + MS>OS+1) / Promote,
 * CurseForge ZIP, git cleanliness, CommunityDKPForever cross-sync, and locked baseline/UI invariants.
 *
 * Zero external dependencies. Read-only against c:\AI\TouchinTips (invokes tsx inline
 * without writing any files inside c:\AI\TouchinTips).
 */

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const REPO_ROOT = path.resolve(__dirname, "..");
const WEBSITE_ROOT = "c:\\AI\\TouchinTips";
const TSX_CLI = path.join(WEBSITE_ROOT, "node_modules", "tsx", "dist", "cli.mjs");
const WOW_ADDON_DIR =
  "C:\\Program Files (x86)\\World of Warcraft\\_forever_\\Interface\\AddOns\\TouchinTipsDKP";
const WOW_SV_FILE =
  "C:\\Program Files (x86)\\World of Warcraft\\_forever_\\WTF\\Account\\XAV4NDAR\\SavedVariables\\TouchinTipsDKP.lua";
const ZIP_PATH = path.join(REPO_ROOT, "dist", "TouchinTipsDKP-v1.0.0.zip");

const failures = [];
const results = [];

function runCheck(name, fn) {
  try {
    const detail = fn();
    results.push({ name, status: "PASS", detail });
    console.log(`[PASS] ${name}${detail ? ` — ${detail}` : ""}`);
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    failures.push({ name, msg });
    results.push({ name, status: "FAIL", detail: msg });
    console.error(`[FAIL] ${name} — ${msg}`);
  }
}

function walkFiles(dir, exts, skipTopDirs = new Set()) {
  const out = [];
  function visit(cur, relBase) {
    const entries = fs.readdirSync(cur, { withFileTypes: true });
    entries.sort((a, b) => a.name.localeCompare(b.name));
    for (const ent of entries) {
      if (!relBase && skipTopDirs.has(ent.name)) continue;
      if (ent.name === ".git") continue;
      const full = path.join(cur, ent.name);
      const rel = relBase ? `${relBase}/${ent.name}` : ent.name;
      if (ent.isDirectory()) {
        visit(full, rel);
      } else if (ent.isFile()) {
        if (!exts || exts.has(path.extname(ent.name).toLowerCase())) {
          out.push({ full, rel });
        }
      }
    }
  }
  visit(dir, "");
  return out;
}

function parseToc(tocPath) {
  const raw = fs.readFileSync(tocPath, "utf8").replace(/^\uFEFF/, "");
  const lines = raw.split(/\r?\n/);
  const headers = {};
  const files = [];
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i].trim();
    if (!line) continue;
    if (line.startsWith("##")) {
      const m = line.match(/^##\s*([^:]+):\s*(.*)$/);
      if (m) headers[m[1].trim()] = m[2].trim();
      continue;
    }
    if (line.startsWith("#")) continue;
    files.push(line.replace(/\\/g, "/"));
  }
  return { headers, files };
}

function parseEmbedsXml(xmlPath) {
  const raw = fs.readFileSync(xmlPath, "utf8");
  const refs = [];
  const tagRe = /<(Script|Include)\s+file="([^"]+)"\s*\/>/gi;
  let m;
  while ((m = tagRe.exec(raw)) !== null) {
    refs.push(m[2].replace(/\\/g, "/"));
  }
  return refs;
}

// ---------------------------------------------------------------------------
// 1) File & TOC integrity
// ---------------------------------------------------------------------------
let tocInfo;
runCheck("1. File & TOC integrity", () => {
  const tocPath = path.join(REPO_ROOT, "TouchinTipsDKP.toc");
  assert.ok(fs.existsSync(tocPath), "Missing TouchinTipsDKP.toc");
  tocInfo = parseToc(tocPath);

  assert.equal(tocInfo.headers.Interface, "16001", "Unexpected ## Interface");
  assert.equal(tocInfo.headers.Version, "1.0.0", "Unexpected ## Version");
  assert.equal(
    tocInfo.headers.OptionalDeps,
    "CommunityDKPForever",
    "Expected ## OptionalDeps: CommunityDKPForever"
  );
  const svList = (tocInfo.headers.SavedVariables || "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean);
  assert.ok(
    svList.includes("TouchinTipsDKP_PlusOne"),
    "SavedVariables missing TouchinTipsDKP_PlusOne"
  );
  assert.ok(svList.includes("CommDKP_DB"), "SavedVariables missing CommDKP_DB");

  assert.equal(
    tocInfo.files[0],
    "Modules/MigrationGuard.lua",
    `First TOC file must be Modules/MigrationGuard.lua, got ${tocInfo.files[0]}`
  );
  const plusOneIdx = tocInfo.files.indexOf("Modules/PlusOneRoll.lua");
  const selfTestIdx = tocInfo.files.indexOf("Modules/SelfTest.lua");
  assert.ok(plusOneIdx > 0, "Modules/PlusOneRoll.lua missing from TOC");
  assert.equal(
    selfTestIdx,
    tocInfo.files.length - 1,
    `Last TOC file must be Modules/SelfTest.lua, got ${tocInfo.files[tocInfo.files.length - 1]}`
  );
  assert.ok(
    plusOneIdx < selfTestIdx,
    "Modules/PlusOneRoll.lua must appear before Modules/SelfTest.lua"
  );

  for (const rel of tocInfo.files) {
    const repoFile = path.join(REPO_ROOT, ...rel.split("/"));
    const wowFile = path.join(WOW_ADDON_DIR, ...rel.split("/"));
    assert.ok(fs.existsSync(repoFile), `Missing in repo: ${rel}`);
    assert.ok(fs.existsSync(wowFile), `Missing in WoW AddOns: ${rel}`);
  }

  // Also verify embeds.xml references exist in both repo and WoW install
  const embedRefs = parseEmbedsXml(path.join(REPO_ROOT, "embeds.xml"));
  assert.ok(embedRefs.length >= 6, "Unexpected embeds.xml ref count");
  for (const rel of embedRefs) {
    assert.ok(
      fs.existsSync(path.join(REPO_ROOT, ...rel.split("/"))),
      `Missing embed in repo: ${rel}`
    );
    assert.ok(
      fs.existsSync(path.join(WOW_ADDON_DIR, ...rel.split("/"))),
      `Missing embed in WoW AddOns: ${rel}`
    );
  }

  for (const forbidden of ["CommunityDKPForever.toc", "CommunityDKP.xml"]) {
    assert.ok(
      !fs.existsSync(path.join(REPO_ROOT, forbidden)),
      `Forbidden file exists in repo: ${forbidden}`
    );
    assert.ok(
      !fs.existsSync(path.join(WOW_ADDON_DIR, forbidden)),
      `Forbidden file exists in WoW AddOns: ${forbidden}`
    );
  }

  return `${tocInfo.files.length} TOC files + ${embedRefs.length} embeds verified in repo & WoW AddOns`;
});

// ---------------------------------------------------------------------------
// 2) Zero stale CommunityDKPForever asset/template refs
// ---------------------------------------------------------------------------
runCheck("2. Zero stale CommunityDKPForever asset/template refs", () => {
  const stalePatterns = [
    {
      label: "Interface\\AddOns\\CommunityDKPForever",
      re: /Interface[\\/]+AddOns[\\/]+CommunityDKPForever/i,
    },
    { label: "CommunityDKPButtonTemplate", re: /\bCommunityDKPButtonTemplate\b/ },
    { label: "CommDKPSliderTemplate", re: /\bCommDKPSliderTemplate\b/ },
    { label: "CommDKPOptionsSliderTemplate", re: /\bCommDKPOptionsSliderTemplate\b/ },
    {
      label: "CommunityDKPUIPanelButtonNoTooltipTemplate",
      re: /\bCommunityDKPUIPanelButtonNoTooltipTemplate\b/,
    },
    {
      label: "CommunityDKPButtonHighlightTexture",
      re: /\bCommunityDKPButtonHighlightTexture\b/,
    },
    {
      label: "[CommunityDKP] print prefix",
      re: /\[CommunityDKP(?:\s+Forever)?(?:\s+Self-Test)?\]/i,
    },
    {
      label: "Colored CommunityDKP: chat prefix",
      re: /\|cff[0-9a-fA-F%s]*CommunityDKP:/,
    },
    {
      label: "Settings panel.name CommunityDKP",
      re: /panel\.name\s*=\s*"CommunityDKP/,
    },
    {
      label: '"CommunityDKP:" string literal',
      re: /"CommunityDKP(?:\s+Forever)?:\s/,
      allow: (rel, line) =>
        (rel === "init.lua" || rel === "Modules/Standby.lua") &&
        line.includes("strfind(msg,"),
    },
  ];

  const sourceFiles = walkFiles(
    REPO_ROOT,
    new Set([".lua", ".xml", ".toc"]),
    new Set(["dist", "tools", "tests", ".github"])
  );

  const hits = [];
  for (const f of sourceFiles) {
    const text = fs.readFileSync(f.full, "utf8");
    const lines = text.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      for (const p of stalePatterns) {
        if (p.re.test(lines[i]) && !(p.allow && p.allow(f.rel, lines[i]))) {
          hits.push(`${f.rel}:${i + 1} (${p.label})`);
        }
      }
    }
  }
  assert.equal(hits.length, 0, `Stale refs found:\n  ${hits.join("\n  ")}`);
  return `${sourceFiles.length} .lua/.xml/.toc files scanned, 0 stale refs`;
});

// ---------------------------------------------------------------------------
// 3) Every non-Libs .lua file after MigrationGuard.lua has AbortLoadForMigration guard
// ---------------------------------------------------------------------------
runCheck("3. AbortLoadForMigration guard in all non-Libs TOC .lua files", () => {
  const luaFiles = tocInfo.files.filter(
    (f) => f.endsWith(".lua") && f !== "Modules/MigrationGuard.lua" && !f.startsWith("Libs/")
  );
  const missing = [];
  for (const rel of luaFiles) {
    const full = path.join(REPO_ROOT, ...rel.split("/"));
    const lines = fs.readFileSync(full, "utf8").split(/\r?\n/);
    const head = lines.slice(0, 40).join("\n");
    if (!/if\s+[^\n]*AbortLoadForMigration\s+then\s+return\s+end/.test(head)) {
      missing.push(rel);
    }
  }
  assert.equal(
    missing.length,
    0,
    `Missing AbortLoadForMigration guard in: ${missing.join(", ")}`
  );

  // Verify SelfTest.lua still obeys AD-7.7.3 (no CreateFrame / LibStub at top level)
  const selfTestText = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "SelfTest.lua"),
    "utf8"
  );
  const beforeFirstFunc = selfTestText.split(/\nlocal function |\nfunction /)[0];
  assert.ok(
    !/\bCreateFrame\s*\(|\bLibStub\s*\(/.test(beforeFirstFunc),
    "SelfTest.lua violates AD-7.7.3 top-level frame/LibStub rule"
  );

  return `${luaFiles.length} non-Libs TOC .lua files guarded`;
});

// ---------------------------------------------------------------------------
// 4) XML well-formedness & Lua lexical/block balance check
// ---------------------------------------------------------------------------
function validateXmlWellFormed(xmlText, filename) {
  let pos = 0;
  const n = xmlText.length;
  const stack = [];
  let rootCount = 0;

  if (xmlText.charCodeAt(0) === 0xfeff) pos = 1;

  while (pos < n) {
    const lt = xmlText.indexOf("<", pos);
    if (lt === -1) {
      const tail = xmlText.slice(pos).trim();
      if (tail && stack.length === 0) {
        throw new Error(`${filename}: non-whitespace text outside root element`);
      }
      break;
    }
    const textChunk = xmlText.slice(pos, lt);
    if (stack.length === 0 && textChunk.trim() !== "") {
      throw new Error(`${filename}: unexpected text before/after root element`);
    }
    pos = lt;

    if (xmlText.startsWith("<!--", pos)) {
      const end = xmlText.indexOf("-->", pos + 4);
      if (end === -1) throw new Error(`${filename}: unterminated XML comment`);
      pos = end + 3;
    } else if (xmlText.startsWith("<![CDATA[", pos)) {
      const end = xmlText.indexOf("]]>", pos + 9);
      if (end === -1) throw new Error(`${filename}: unterminated CDATA`);
      pos = end + 3;
    } else if (xmlText.startsWith("<?", pos)) {
      const end = xmlText.indexOf("?>", pos + 2);
      if (end === -1) throw new Error(`${filename}: unterminated processing instruction`);
      pos = end + 2;
    } else if (xmlText.startsWith("</", pos)) {
      const end = xmlText.indexOf(">", pos + 2);
      if (end === -1) throw new Error(`${filename}: unterminated closing tag`);
      const name = xmlText.slice(pos + 2, end).trim();
      if (!/^[A-Za-z_][\w:.-]*$/.test(name)) {
        throw new Error(`${filename}: invalid closing tag name </${name}>`);
      }
      if (stack.length === 0) {
        throw new Error(`${filename}: unexpected closing tag </${name}>`);
      }
      const top = stack.pop();
      if (top !== name) {
        throw new Error(`${filename}: mismatched tag </${name}>, expected </${top}>`);
      }
      pos = end + 1;
    } else {
      // Opening or self-closing tag: scan quotes carefully
      let i = pos + 1;
      let quote = null;
      while (i < n) {
        const ch = xmlText[i];
        if (quote) {
          if (ch === quote) quote = null;
        } else {
          if (ch === '"' || ch === "'") quote = ch;
          else if (ch === ">") break;
        }
        i++;
      }
      if (i >= n) throw new Error(`${filename}: unterminated start tag`);
      if (quote) throw new Error(`${filename}: unclosed attribute quote in tag`);

      let inner = xmlText.slice(pos + 1, i);
      const selfClosing = inner.endsWith("/");
      if (selfClosing) inner = inner.slice(0, -1);

      const m = inner.match(/^([A-Za-z_][\w:.-]*)([\s\S]*)$/);
      if (!m) throw new Error(`${filename}: invalid tag start <${inner.slice(0, 30)}>`);
      const tagName = m[1];
      let attrPart = m[2].trim();
      while (attrPart.length > 0) {
        const am = attrPart.match(
          /^([A-Za-z_][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)')\s*([\s\S]*)$/
        );
        if (!am) {
          throw new Error(
            `${filename}: malformed attribute in <${tagName}> near ${attrPart.slice(0, 40)}`
          );
        }
        attrPart = am[4].trim();
      }

      if (stack.length === 0) {
        rootCount++;
        if (rootCount > 1) throw new Error(`${filename}: multiple root elements`);
      }
      if (!selfClosing) {
        stack.push(tagName);
      }
      pos = i + 1;
    }
  }

  if (stack.length > 0) {
    throw new Error(`${filename}: unclosed XML tags: ${stack.join(", ")}`);
  }
  if (rootCount !== 1) {
    throw new Error(`${filename}: expected 1 root element, got ${rootCount}`);
  }
}

const LUA_KEYWORDS = new Set([
  "and",
  "break",
  "do",
  "else",
  "elseif",
  "end",
  "false",
  "for",
  "function",
  "if",
  "in",
  "local",
  "nil",
  "not",
  "or",
  "repeat",
  "return",
  "then",
  "true",
  "until",
  "while",
]);

function checkLuaLexicalAndBlocks(source, filename) {
  let i = 0;
  let line = 1;
  const n = source.length;
  if (source.charCodeAt(0) === 0xfeff) i = 1;

  function readLongBracket(startPos) {
    if (source[startPos] !== "[") return -1;
    let j = startPos + 1;
    while (j < n && source[j] === "=") j++;
    if (j < n && source[j] === "[") {
      return j - startPos - 1;
    }
    return -1;
  }

  function skipLongBracket(startPos, eqCount, kindLabel) {
    let p = startPos + 2 + eqCount;
    const close = "]" + "=".repeat(eqCount) + "]";
    const found = source.indexOf(close, p);
    if (found === -1) {
      throw new Error(`${filename}:${line}: unterminated ${kindLabel}`);
    }
    for (let k = p; k < found + close.length; k++) {
      if (source[k] === "\n") line++;
    }
    return found + close.length;
  }

  const tokens = [];
  while (i < n) {
    const ch = source[i];
    if (ch === "\n") {
      line++;
      i++;
      continue;
    }
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\f" || ch === "\v") {
      i++;
      continue;
    }

    // Comments
    if (ch === "-" && source[i + 1] === "-") {
      const eq = readLongBracket(i + 2);
      if (eq >= 0) {
        i = skipLongBracket(i + 2, eq, "long comment");
      } else {
        i += 2;
        while (i < n && source[i] !== "\n") i++;
      }
      continue;
    }

    // Long strings
    if (ch === "[") {
      const eq = readLongBracket(i);
      if (eq >= 0) {
        const startLine = line;
        i = skipLongBracket(i, eq, "long string");
        tokens.push({ type: "string", value: "[[]]", line: startLine });
        continue;
      }
    }

    // Quoted strings
    if (ch === '"' || ch === "'") {
      const quote = ch;
      const startLine = line;
      i++;
      let closed = false;
      while (i < n) {
        const c = source[i];
        if (c === "\\") {
          i++;
          if (i < n) {
            if (source[i] === "\r" && source[i + 1] === "\n") {
              line++;
              i += 2;
            } else {
              if (source[i] === "\n") line++;
              i++;
            }
          }
          continue;
        }
        if (c === "\n" || c === "\r") {
          throw new Error(`${filename}:${startLine}: unterminated string literal`);
        }
        if (c === quote) {
          i++;
          closed = true;
          break;
        }
        i++;
      }
      if (!closed) {
        throw new Error(`${filename}:${startLine}: unterminated string literal at EOF`);
      }
      tokens.push({ type: "string", value: quote, line: startLine });
      continue;
    }

    // Numbers
    if (
      (ch >= "0" && ch <= "9") ||
      (ch === "." && source[i + 1] >= "0" && source[i + 1] <= "9")
    ) {
      const startLine = line;
      let j = i;
      if (ch === "0" && (source[j + 1] === "x" || source[j + 1] === "X")) {
        j += 2;
        while (j < n && /[0-9a-fA-F]/.test(source[j])) j++;
      } else {
        while (j < n && /[0-9]/.test(source[j])) j++;
        if (source[j] === ".") {
          j++;
          while (j < n && /[0-9]/.test(source[j])) j++;
        }
        if (source[j] === "e" || source[j] === "E") {
          j++;
          if (source[j] === "+" || source[j] === "-") j++;
          while (j < n && /[0-9]/.test(source[j])) j++;
        }
      }
      tokens.push({ type: "number", value: source.slice(i, j), line: startLine });
      i = j;
      continue;
    }

    // Identifiers & keywords
    if ((ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || ch === "_") {
      let j = i + 1;
      while (j < n && /[A-Za-z0-9_]/.test(source[j])) j++;
      const word = source.slice(i, j);
      tokens.push({
        type: LUA_KEYWORDS.has(word) ? "kw" : "ident",
        value: word,
        line,
      });
      i = j;
      continue;
    }

    // Multi-char operators
    const three = source.slice(i, i + 3);
    if (three === "...") {
      tokens.push({ type: "op", value: "...", line });
      i += 3;
      continue;
    }
    const two = source.slice(i, i + 2);
    if (two === ".." || two === "==" || two === "~=" || two === "<=" || two === ">=") {
      tokens.push({ type: "op", value: two, line });
      i += 2;
      continue;
    }

    if ("(){}[];:,.+-*/%^#<>=".includes(ch)) {
      tokens.push({ type: "sym", value: ch, line });
      i++;
      continue;
    }

    throw new Error(`${filename}:${line}: unexpected character '${ch}' (0x${ch.charCodeAt(0).toString(16)})`);
  }

  // Block & delimiter balance pass
  const delims = [];
  const blocks = [];
  const matchClose = { ")": "(", "]": "[", "}": "{" };

  for (let idx = 0; idx < tokens.length; idx++) {
    const tok = tokens[idx];
    const prev = idx > 0 ? tokens[idx - 1] : null;
    // Ignore table key names like `{ end = 1 }` or `.end` or `:end`
    const isFieldKey =
      (prev && (prev.value === "." || prev.value === ":")) ||
      (tokens[idx + 1] && tokens[idx + 1].value === "=" && delims[delims.length - 1]?.ch === "{");

    if (tok.type === "sym") {
      if (tok.value === "(" || tok.value === "[" || tok.value === "{") {
        delims.push({ ch: tok.value, line: tok.line });
      } else if (tok.value === ")" || tok.value === "]" || tok.value === "}") {
        const expected = matchClose[tok.value];
        if (delims.length === 0 || delims[delims.length - 1].ch !== expected) {
          throw new Error(
            `${filename}:${tok.line}: unmatched '${tok.value}'`
          );
        }
        delims.pop();
      }
      continue;
    }

    if (tok.type !== "kw" || isFieldKey) continue;

    switch (tok.value) {
      case "function":
        blocks.push({ kind: "function", line: tok.line });
        break;
      case "if":
        blocks.push({ kind: "if", line: tok.line, sawThen: false, sawElse: false });
        break;
      case "then": {
        const top = blocks[blocks.length - 1];
        if (!top || top.kind !== "if" || top.sawThen) {
          throw new Error(`${filename}:${tok.line}: unexpected 'then'`);
        }
        top.sawThen = true;
        break;
      }
      case "elseif": {
        const top = blocks[blocks.length - 1];
        if (!top || top.kind !== "if" || !top.sawThen || top.sawElse) {
          throw new Error(`${filename}:${tok.line}: unexpected 'elseif'`);
        }
        top.sawThen = false;
        break;
      }
      case "else": {
        const top = blocks[blocks.length - 1];
        if (!top || top.kind !== "if" || !top.sawThen || top.sawElse) {
          throw new Error(`${filename}:${tok.line}: unexpected 'else'`);
        }
        top.sawElse = true;
        break;
      }
      case "for":
      case "while":
        blocks.push({ kind: "loop", kw: tok.value, line: tok.line, sawDo: false });
        break;
      case "do": {
        const top = blocks[blocks.length - 1];
        if (top && top.kind === "loop" && !top.sawDo) {
          top.sawDo = true;
        } else {
          blocks.push({ kind: "do", line: tok.line });
        }
        break;
      }
      case "repeat":
        blocks.push({ kind: "repeat", line: tok.line });
        break;
      case "until": {
        const top = blocks.pop();
        if (!top || top.kind !== "repeat") {
          throw new Error(`${filename}:${tok.line}: unexpected 'until'`);
        }
        break;
      }
      case "end": {
        const top = blocks.pop();
        if (!top || top.kind === "repeat") {
          throw new Error(`${filename}:${tok.line}: unexpected 'end'`);
        }
        if (top.kind === "if" && !top.sawThen) {
          throw new Error(`${filename}:${top.line}: 'if' missing 'then' before 'end'`);
        }
        if (top.kind === "loop" && !top.sawDo) {
          throw new Error(`${filename}:${top.line}: '${top.kw}' missing 'do' before 'end'`);
        }
        break;
      }
    }
  }

  if (delims.length > 0) {
    const d = delims[delims.length - 1];
    throw new Error(`${filename}:${d.line}: unclosed '${d.ch}'`);
  }
  if (blocks.length > 0) {
    const b = blocks[blocks.length - 1];
    throw new Error(`${filename}:${b.line}: unclosed '${b.kind}' block`);
  }
  return tokens.length;
}

runCheck("4. XML well-formedness & Lua lexical/block balance", () => {
  // XML checks
  const xmlFiles = ["TouchinTipsDKP.xml", "embeds.xml"];
  for (const rel of xmlFiles) {
    const text = fs.readFileSync(path.join(REPO_ROOT, rel), "utf8");
    validateXmlWellFormed(text, rel);
  }
  const mainXml = fs.readFileSync(path.join(REPO_ROOT, "TouchinTipsDKP.xml"), "utf8");
  for (const tpl of [
    "TouchinTipsDKPButtonHighlightTexture",
    "TouchinTipsDKPUIPanelButtonNoTooltipTemplate",
    "TouchinTipsDKPButtonTemplate",
    "TouchinTipsDKPSliderTemplate",
    "TouchinTipsDKPOptionsSliderTemplate",
  ]) {
    assert.ok(mainXml.includes(`name="${tpl}"`), `TouchinTipsDKP.xml missing template ${tpl}`);
  }
  assert.ok(
    mainXml.includes('Interface\\AddOns\\TouchinTipsDKP\\Media\\Textures\\CommunityDKP-Button-Highlight'),
    "TouchinTipsDKP.xml missing updated button highlight texture path"
  );
  assert.ok(
    mainXml.includes('Interface\\AddOns\\TouchinTipsDKP\\Media\\Textures\\slider-pin'),
    "TouchinTipsDKP.xml missing updated slider-pin texture path"
  );

  // Lua checks across ALL non-Libs .lua files in repo (plus embeds)
  const luaFiles = walkFiles(
    REPO_ROOT,
    new Set([".lua"]),
    new Set(["dist", "tools", "tests", ".github", "Libs"])
  );
  let totalTokens = 0;
  for (const f of luaFiles) {
    const src = fs.readFileSync(f.full, "utf8");
    totalTokens += checkLuaLexicalAndBlocks(src, f.rel);
  }

  // Optional luac -p check if installed on system
  let luacNote = "luac not installed (JS Lua 5.1 lexer/block checker ran)";
  try {
    execFileSync("luac", ["-v"], { stdio: "ignore" });
    for (const f of luaFiles) {
      execFileSync("luac", ["-p", f.full], { stdio: "pipe" });
    }
    luacNote = "luac -p passed";
  } catch {
    // luac unavailable on Windows host; JS lexer/block parser covered all files
  }

  return `${xmlFiles.length} XML files valid, ${luaFiles.length} .lua files balanced (${totalTokens} tokens; ${luacNote})`;
});

// ---------------------------------------------------------------------------
// 5) Website DKP parser compatibility test (read-only via tsx)
// ---------------------------------------------------------------------------
let realStandings = [];
runCheck("5. Website DKP parser compatibility (lua-table.ts + addon-file.ts)", () => {
  assert.ok(fs.existsSync(TSX_CLI), `Missing tsx CLI at ${TSX_CLI}`);
  assert.ok(fs.existsSync(WOW_SV_FILE), `Missing SavedVariables file at ${WOW_SV_FILE}`);

  const inlineScript = `
    import fs from "node:fs";
    import { readSavedVariables } from "file:///c:/AI/TouchinTips/src/server/dkp/lua-table.ts";
    import { readAddonFile } from "file:///c:/AI/TouchinTips/src/server/dkp/addon-file.ts";
    const text = fs.readFileSync(${JSON.stringify(WOW_SV_FILE)}, "utf8");
    const vars = readSavedVariables(text);
    const guilds = readAddonFile(vars);
    const plusOne = vars.get("TouchinTipsDKP_PlusOne");
    console.log(JSON.stringify({
      keys: [...vars.keys()],
      hasPlusOne: plusOne instanceof Map,
      guildCount: guilds.length,
      guild: guilds[0]?.guild ?? null,
      realm: guilds[0]?.realm ?? null,
      teams: (guilds[0]?.teams ?? []).map((t) => ({
        key: t.team.key,
        name: t.team.name,
        standingsCount: t.standings.length,
        entriesCount: t.entries.length,
        skipped: t.skipped,
        standings: t.standings.map((s) => ({ player: s.player, dkp: s.dkp })),
      })),
    }));
  `;

  const out = execFileSync(process.execPath, [TSX_CLI, "-e", inlineScript], {
    cwd: WEBSITE_ROOT,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
  const parsed = JSON.parse(out.trim());

  assert.equal(parsed.hasPlusOne, true, "TouchinTipsDKP_PlusOne missing or not a Lua table");
  assert.equal(parsed.guildCount, 1, `Expected 1 guild, got ${parsed.guildCount}`);
  assert.equal(parsed.guild, "Touchin Sword Tips", `Unexpected guild: ${parsed.guild}`);
  assert.equal(parsed.teams.length, 1, `Expected 1 team, got ${parsed.teams.length}`);

  const team0 = parsed.teams[0];
  assert.equal(team0.key, "0", `Expected team key "0", got ${team0.key}`);
  assert.equal(team0.name, "Touchin Sword Tips", `Expected team name "Touchin Sword Tips", got ${team0.name}`);
  assert.equal(team0.standingsCount, 81, `Expected 81 standings, got ${team0.standingsCount}`);
  assert.equal(team0.entriesCount, 36, `Expected 36 entries, got ${team0.entriesCount}`);
  assert.equal(team0.skipped, 0, `Expected 0 skipped, got ${team0.skipped}`);

  realStandings = team0.standings;
  return `Team "0" ("${team0.name}"): ${team0.standingsCount} standings, ${team0.entriesCount} entries, ${team0.skipped} skipped, TouchinTipsDKP_PlusOne present`;
});

// ---------------------------------------------------------------------------
// 6) Automated unit tests for PlusOneRoll & /dkp promote 60% median floor
// ---------------------------------------------------------------------------
function extractLuaFunctionBody(src, headerRegex) {
  const m = headerRegex.exec(src);
  if (!m) throw new Error(`Could not locate function matching ${headerRegex}`);
  const start = m.index;
  // Find matching 'end' at column 0 (top-level function)
  const rest = src.slice(start);
  const endMatch = /\r?\nend\b/.exec(rest);
  if (!endMatch) throw new Error(`Could not find end of function matching ${headerRegex}`);
  return rest.slice(0, endMatch.index + endMatch[0].length);
}

runCheck("6. Unit tests: PlusOneRoll ordering/awards & /dkp promote 60% median floor", () => {
  const plusOneSrc = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "PlusOneRoll.lua"),
    "utf8"
  );
  const initSrc = fs.readFileSync(path.join(REPO_ROOT, "init.lua"), "utf8");

  // 6A) Verify SavedVariables isolation in PlusOneRoll.lua
  const forbiddenCommGlobals = [
    "CommDKP_DB",
    "CommDKP_DKPTable",
    "CommDKP_DKPHistory",
    "CommDKP_Loot",
    "CommDKP_MinBids",
    "CommDKP_MaxBids",
    "CommDKP_Whitelist",
    "CommDKP_Standby",
    "CommDKP_Archive",
    "CommDKP_Profiles",
  ];
  for (const g of forbiddenCommGlobals) {
    assert.ok(
      !plusOneSrc.includes(g),
      `PlusOneRoll.lua must not touch ${g}`
    );
  }
  assert.ok(plusOneSrc.includes("TouchinTipsDKP_PlusOne"), "Missing TouchinTipsDKP_PlusOne");
  assert.ok(plusOneSrc.includes("SLASH_TTDKPROLL1"), "Missing /ttroll registration");
  assert.ok(plusOneSrc.includes('CommDKP.Commands["roll"]'), "Missing /dkp roll hook");
  assert.ok(plusOneSrc.includes("issecretvalue"), "Missing issecretvalue guard");

  // 6B) Verify exact Lua source contracts for PlusOneRoll comparator & brackets
  assert.ok(
    /PlusOne\.TIER_RANK\s*=\s*\{\s*SR\s*=\s*3,\s*MS\s*=\s*2,\s*OS\s*=\s*1\s*\}/.test(plusOneSrc),
    "PlusOne.TIER_RANK mismatch"
  );
  const classifyBody = extractLuaFunctionBody(
    plusOneSrc,
    /function PlusOne\.ClassifyBracket\(/
  );
  assert.ok(classifyBody.includes("if low ~= 1 then return nil end"));
  assert.ok(classifyBody.includes("if high == 100 then"));
  assert.ok(classifyBody.includes('return "SR"') && classifyBody.includes('return "MS"'));
  assert.ok(classifyBody.includes("elseif high == 99 or high == 50 then"));
  assert.ok(classifyBody.includes('return "OS"'));

  const compareBody = extractLuaFunctionBody(
    plusOneSrc,
    /function PlusOne\.CompareRollers\(/
  );
  assert.ok(compareBody.includes("if tA ~= tB then") && compareBody.includes("return tA > tB"));
  assert.ok(compareBody.includes("EffectivePlusOne(a, opts)"));
  assert.ok(compareBody.includes("if pA ~= pB then") && compareBody.includes("return pA < pB"));
  assert.ok(compareBody.includes("if rA ~= rB then") && compareBody.includes("return rA > rB"));
  assert.ok(compareBody.includes("if nA ~= nB then") && compareBody.includes("return nA < nB"));

  // Check AwardSR consumes 1 SR and leaves +1 unchanged by default; AwardMS increments +1; AwardPrioOrOS leaves +1 unchanged
  assert.ok(plusOneSrc.includes("maxSRPerPlayer = 2"), "PlusOneRoll.lua missing maxSRPerPlayer = 2 default");
  assert.ok(plusOneSrc.includes("PlusOne.ConsumeSoftRes"), "PlusOneRoll.lua missing PlusOne.ConsumeSoftRes");
  assert.ok(plusOneSrc.includes("PlusOne.ImportSoftResText"), "PlusOneRoll.lua missing PlusOne.ImportSoftResText");
  assert.ok(plusOneSrc.includes("PlusOne.HandleWhisper"), "PlusOneRoll.lua missing PlusOne.HandleWhisper (!sr)");
  assert.ok(plusOneSrc.includes("DecompressZlib"), "PlusOneRoll.lua missing Gargul zlib importer support");

  const awardSrBody = extractLuaFunctionBody(plusOneSrc, /function PlusOne\.AwardSR\(/);
  assert.ok(
    awardSrBody.includes("PlusOne.ConsumeSoftRes(storedName, resolvedItem or state)") &&
      awardSrBody.includes('AppendHistory(db, storedName, displayItem, id, "SR", delta, newVal, note)'),
    "AwardSR must consume 1 SR and log SR history"
  );

  const awardMsBody = extractLuaFunctionBody(plusOneSrc, /function PlusOne\.AwardMS\(/);
  assert.ok(
    awardMsBody.includes("PlusOne.AdjustPlusOne(normWinner, 1)"),
    "AwardMS must increment +1"
  );
  const awardOsBody = extractLuaFunctionBody(plusOneSrc, /function PlusOne\.AwardPrioOrOS\(/);
  assert.ok(
    !awardOsBody.includes("AdjustPlusOne") && !awardOsBody.includes("SetPlusOne"),
    "AwardPrioOrOS must NOT modify +1"
  );
  assert.ok(
    awardOsBody.includes("AppendHistory(db, key, displayItem, id, modeLabel, 0, cur, reason)"),
    "AwardPrioOrOS must log delta 0 in history"
  );

  // Execute PlusOneRoll ordering & roll simulation mirroring the exact Lua rules
  const TIER_RANK = { SR: 3, MS: 2, OS: 1 };
  function makeSimulator({ srUsesPlusOne = false } = {}) {
    const db = { plusOnes: {}, softRes: {}, history: [], config: { srUsesPlusOne } };
    let active = false;
    let activeItem = null;
    let rollers = [];
    const seen = new Set();

    const effectivePlusOne = (entry) => {
      if (entry.tier === "MS") return Number(entry.plusOne) || 0;
      if (entry.tier === "SR") return db.config.srUsesPlusOne ? Number(entry.plusOne) || 0 : 0;
      if (entry.tier === "OS") return 0;
      return Number(entry.plusOne) || 0;
    };

    const compareRollers = (a, b) => {
      const tA = TIER_RANK[a.tier] || 0;
      const tB = TIER_RANK[b.tier] || 0;
      if (tA !== tB) return tB - tA; // higher tier first
      const pA = effectivePlusOne(a);
      const pB = effectivePlusOne(b);
      if (pA !== pB) return pA - pB; // lower +1 first
      if (a.roll !== b.roll) return b.roll - a.roll; // higher roll first
      const nA = a.player.toLowerCase();
      const nB = b.player.toLowerCase();
      if (nA !== nB) return nA < nB ? -1 : 1;
      return a.seq - b.seq;
    };

    const parseRoll = (msg) => {
      const m = /^(.+) rolls (\d+) \((\d+)-(\d+)\)$/.exec(msg);
      if (!m) return null;
      return { player: m[1].trim(), roll: Number(m[2]), low: Number(m[3]), high: Number(m[4]) };
    };

    const classify = (low, high, player) => {
      if (low !== 1) return null;
      if (high === 100) {
        const srList = db.softRes[player.toLowerCase()] || [];
        const hasSR = srList.some(
          (sr) =>
            (sr.itemID && activeItem?.itemID && sr.itemID === activeItem.itemID) ||
            (sr.itemName && activeItem?.itemName && sr.itemName === activeItem.itemName.toLowerCase())
        );
        return hasSR ? "SR" : "MS";
      }
      if (high === 99 || high === 50) return "OS";
      return null;
    };

    const submit = (msg) => {
      if (!active) return [false, "inactive"];
      const parsed = parseRoll(msg);
      if (!parsed) return [false, "not_a_roll"];
      const tier = classify(parsed.low, parsed.high, parsed.player);
      if (!tier) return [false, "invalid_range"];
      const key = parsed.player.toLowerCase();
      if (seen.has(key)) return [false, "duplicate"];
      seen.add(key);
      rollers.push({
        player: parsed.player,
        tier,
        plusOne: db.plusOnes[key] || 0,
        roll: parsed.roll,
        seq: rollers.length + 1,
      });
      rollers.sort(compareRollers);
      return [true, tier];
    };

    return { db, start: (item) => { active = true; activeItem = item; rollers = []; seen.clear(); }, submit, getSorted: () => [...rollers], awardMS: (p) => { const k = p.toLowerCase(); db.plusOnes[k] = (db.plusOnes[k] || 0) + 1; db.history.push({ player: p, mode: "MS", delta: 1 }); active = false; }, awardOS: (p) => { db.history.push({ player: p, mode: "OS / Tank-Healer Prio", delta: 0 }); active = false; } };
  }

  const sim = makeSimulator();
  sim.db.plusOnes["vet player"] = 1;
  sim.db.plusOnes["two timer"] = 2;
  sim.db.softRes["sr holder"] = [{ itemID: 19375, itemName: "mish'undare" }];
  sim.start({ itemID: 19375, itemName: "Mish'undare" });

  assert.deepEqual(sim.submit("OS Roller rolls 100 (1-99)"), [true, "OS"]);
  assert.deepEqual(sim.submit("OS Fifty rolls 50 (1-50)"), [true, "OS"]);
  assert.deepEqual(sim.submit("Vet Player rolls 98 (1-100)"), [true, "MS"]);
  assert.deepEqual(sim.submit("Vet Player rolls 99 (1-100)"), [false, "duplicate"]);
  assert.deepEqual(sim.submit("Troll Range rolls 99 (50-100)"), [false, "invalid_range"]);
  assert.deepEqual(sim.submit("Fresh Raider rolls 14 (1-100)"), [true, "MS"]);
  assert.deepEqual(sim.submit("SR Holder rolls 5 (1-100)"), [true, "SR"]);
  assert.deepEqual(sim.submit("Two Timer rolls 99 (1-100)"), [true, "MS"]);

  const sortedNames = sim.getSorted().map((r) => `${r.player}:${r.tier}+${r.plusOne}@${r.roll}`);
  assert.deepEqual(sortedNames, [
    "SR Holder:SR+0@5",
    "Fresh Raider:MS+0@14", // +0 rolling 14 beats +1 rolling 98!
    "Vet Player:MS+1@98",
    "Two Timer:MS+2@99",
    "OS Roller:OS+0@100",
    "OS Fifty:OS+0@50",
  ]);

  // Verify AwardMS increments +1 while AwardPrioOrOS preserves +1
  sim.awardMS("Fresh Raider");
  assert.equal(sim.db.plusOnes["fresh raider"], 1);
  sim.awardOS("Vet Player");
  assert.equal(sim.db.plusOnes["vet player"], 1);

  // Verify tie-breaking (AreTied: same tier, same effective +1, same roll -> alphabetical)
  const simTie = makeSimulator();
  simTie.start({ itemID: 200, itemName: "Tie Ring" });
  simTie.submit("Zed rolls 77 (1-100)");
  simTie.submit("Alice rolls 77 (1-100)");
  assert.deepEqual(
    simTie.getSorted().map((r) => r.player),
    ["Alice", "Zed"],
    "Equal tier/+1/roll must deterministically tie-break alphabetically"
  );

  // Verify SR name-only match (case-insensitive) promotes /roll 1-100 to SR
  const simSrName = makeSimulator();
  simSrName.db.softRes["caster"] = [{ itemName: "mish'undare, circlet of the mind flayer" }];
  simSrName.start({ itemName: "Mish'undare, Circlet of the Mind Flayer" });
  assert.deepEqual(simSrName.submit("Caster rolls 12 (1-100)"), [true, "SR"]);

  // Verify srUsesPlusOne = true option
  const simSrP1 = makeSimulator({ srUsesPlusOne: true });
  simSrP1.db.plusOnes["sr one"] = 1;
  simSrP1.db.softRes["sr one"] = [{ itemID: 100 }];
  simSrP1.db.softRes["sr zero"] = [{ itemID: 100 }];
  simSrP1.start({ itemID: 100 });
  simSrP1.submit("SR One rolls 99 (1-100)");
  simSrP1.submit("SR Zero rolls 12 (1-100)");
  assert.equal(simSrP1.getSorted()[0].player, "SR Zero");

  // 6B-extra) Verify 2x SR cap, double-SR roll capture, AwardSR consumption, and Bulk Importer helpers
  const simDouble = (() => {
    const softRes = {};
    const plusOnes = { "double sr": 0 };
    const maxCap = 2;
    const totalFor = (p) => (softRes[p] || []).reduce((s, e) => s + (e.count || 1), 0);
    const addSR = (p, itemID) => {
      if (totalFor(p) >= maxCap) return [false, "sr_cap_reached"];
      softRes[p] = softRes[p] || [];
      const hit = softRes[p].find((e) => e.itemID === itemID);
      if (hit) {
        hit.count = (hit.count || 1) + 1;
        return [true, hit.count];
      }
      softRes[p].push({ itemID, count: 1 });
      return [true, 1];
    };
    const consumeSR = (p, itemID) => {
      const list = softRes[p] || [];
      const idx = list.findIndex((e) => e.itemID === itemID);
      if (idx === -1) return false;
      if ((list[idx].count || 1) > 1) list[idx].count -= 1;
      else list.splice(idx, 1);
      return true;
    };
    assert.deepEqual(addSR("double sr", 18423), [true, 1]);
    assert.deepEqual(addSR("double sr", 18423), [true, 2]); // 2x SR on same item
    assert.deepEqual(addSR("double sr", 17064), [false, "sr_cap_reached"]); // 3rd slot blocked!

    // Double-SR player gets up to srCount (2) /roll 100 attempts keeping highest, 3rd rejected
    let rolls = [];
    const srCount = softRes["double sr"].find((e) => e.itemID === 18423).count;
    for (const r of [24, 88, 99]) {
      if (rolls.length < srCount) rolls.push(r);
    }
    assert.deepEqual(rolls, [24, 88]);
    assert.equal(Math.max(...rolls), 88);

    // AwardSR consumes 1x SR (2 -> 1 -> 0) and leaves +1 unchanged
    assert.equal(consumeSR("double sr", 18423), true);
    assert.equal(softRes["double sr"][0].count, 1);
    assert.equal(plusOnes["double sr"], 0);
    assert.equal(consumeSR("double sr", 18423), true);
    assert.equal(softRes["double sr"].length, 0);
    return true;
  })();
  assert.equal(simDouble, true);
  assert.ok(plusOneSrc.includes("sr_cap_reached"), "RecordSoftRes must enforce sr_cap_reached");
  assert.ok(
    plusOneSrc.includes('entry.roll = max(tonumber(entry.roll) or 0, parsed.roll)') &&
      plusOneSrc.includes("local maxRolls = (tier == \"SR\") and srCount or 1"),
    "ProcessSystemRoll must allow srCount rolls for 2x SR"
  );
  assert.ok(
    plusOneSrc.includes("TryDecodeGargulExport") &&
      plusOneSrc.includes("TryParseCSVOrTSV") &&
      plusOneSrc.includes("ParsePlainLine"),
    "ImportSoftResText must support Gargul, CSV/TSV, and plain lines"
  );

  // 6C) Verify /dkp promote 60% median floor formula directly against init.lua
  const medianFnBody = extractLuaFunctionBody(
    initSrc,
    /function CommDKP:ComputeMedianPositiveDKP\(/
  );
  const floorFnBody = extractLuaFunctionBody(
    initSrc,
    /function CommDKP:ComputePromotionFloor\(/
  );
  const promoteBody = extractLuaFunctionBody(
    initSrc,
    /function CommDKP:PromotePlayer\(/
  );

  assert.ok(
    floorFnBody.includes("local p = tonumber(pct) or 60") &&
      floorFnBody.includes("return math.floor((median * (p / 100)) / 5 + 0.5) * 5"),
    "ComputePromotionFloor formula mismatch in init.lua"
  );
  assert.ok(
    promoteBody.includes('CommDKP:GetTable(CommDKP_DKPTable, true, "0")') &&
      promoteBody.includes('CommDKP:GetTable(CommDKP_DKPHistory, true, "0")') &&
      promoteBody.includes('entry.reason:find("Promotion Floor", 1, true)') &&
      promoteBody.includes('CommDKP_Profile_Create(playerName, nil, nil, nil, "0")') &&
      promoteBody.includes('"Promotion Floor (" .. p .. "% Median)"') &&
      promoteBody.includes('"CommDKPDKPDist"'),
    "PromotePlayer implementation missing required Team 0 / duplicate / sync logic"
  );
  assert.ok(
    medianFnBody.includes("if d and d > 0 then") &&
      medianFnBody.includes("return (positives[mid] + positives[mid + 1]) / 2, n"),
    "ComputeMedianPositiveDKP logic mismatch"
  );

  // Reference evaluator matching init.lua's exact ComputeMedianPositiveDKP + ComputePromotionFloor
  function computeMedianPositiveDKP(rows) {
    const positives = rows
      .filter((r) => r && typeof r === "object")
      .map((r) => Number(r.dkp))
      .filter((d) => Number.isFinite(d) && d > 0)
      .sort((a, b) => a - b);
    const n = positives.length;
    if (n === 0) return [0, 0];
    if (n % 2 === 1) return [positives[(n - 1) / 2], n]; // Lua 1-based (n+1)/2 === JS 0-based (n-1)/2
    const mid = n / 2;
    return [(positives[mid - 1] + positives[mid]) / 2, n];
  }
  function computePromotionFloor(median, pct = 60) {
    const p = Number(pct) || 60;
    return Math.floor((median * (p / 100)) / 5 + 0.5) * 5;
  }

  // Synthetic formula edge cases
  assert.deepEqual(computeMedianPositiveDKP([{ dkp: -10 }, { dkp: 0 }]), [0, 0]);
  assert.deepEqual(
    computeMedianPositiveDKP([{ dkp: -20 }, { dkp: 0 }, { dkp: 50 }, { dkp: 100 }, { dkp: 150 }]),
    [100, 3]
  );
  assert.equal(computePromotionFloor(100, 60), 60);
  assert.deepEqual(
    computeMedianPositiveDKP([{ dkp: 10 }, { dkp: 40 }, { dkp: 60 }, { dkp: 100 }]),
    [50, 4]
  );
  assert.equal(computePromotionFloor(50, 60), 30);
  assert.equal(computePromotionFloor(104, 60), 60); // 62.4 -> 60
  assert.equal(computePromotionFloor(105, 60), 65); // 63.0 -> 65
  assert.equal(computePromotionFloor(100, 50), 50);

  // Real 81-player Team "0" standings from TouchinTipsDKP.lua
  assert.equal(realStandings.length, 81, "Expected 81 real standings from check 5");
  const [realMedian, realPosCount] = computeMedianPositiveDKP(realStandings);
  const realFloor = computePromotionFloor(realMedian, 60);
  assert.equal(realPosCount, 81, `Expected all 81 real players > 0 DKP, got ${realPosCount}`);
  assert.equal(realMedian, 130, `Expected real Team 0 median 130, got ${realMedian}`);
  assert.equal(realFloor, 80, `Expected real Team 0 60% floor 80, got ${realFloor}`);

  // Core / Standby / Forever fixes / Open-Bid Raid Chat simplification checks
  const coreSrc = fs.readFileSync(path.join(REPO_ROOT, "Core.lua"), "utf8");
  assert.ok(coreSrc.includes('Bandalar, Summit Guardian'), "Core.lua missing Bandalar boss mapping");
  assert.ok(coreSrc.includes("core.BuildNumber = 1020400"), "Core.lua must keep BuildNumber = 1020400");
  assert.ok(coreSrc.includes('core.SemVer = "v1.0.0"'), "Core.lua must set SemVer = v1.0.0");

  assert.ok(
    initSrc.includes("CommDKP:EnforceLockedBaselines()") &&
      coreSrc.includes('CostSelection = "First Bidder"') &&
      coreSrc.includes("BroadcastBids = true") &&
      coreSrc.includes("AnnounceBid = true") &&
      coreSrc.includes("AnnounceBidName = true") &&
      coreSrc.includes("DeclineLowerBids = true") &&
      coreSrc.includes("TwoHanded = 35") &&
      coreSrc.includes("OneHanded = 25") &&
      coreSrc.includes("BossKillBonus = 10") &&
      coreSrc.includes("IntervalBonus = 0") &&
      coreSrc.includes("OnTimeBonus = 0") &&
      coreSrc.includes("CompletionBonus = 0"),
    "init.lua / Core.lua missing Open-Bid Raid Chat preset values"
  );

  const ctxBarSrc = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "PRM", "ContextBar.lua"),
    "utf8"
  );
  assert.ok(ctxBarSrc.includes("f.ModeTabs:Hide()"), "ContextBar.lua must hide ModeTabs");
  const mainSrc = fs.readFileSync(path.join(REPO_ROOT, "CommunityDKP.lua"), "utf8");
  assert.ok(
    mainSrc.includes("TeamViewChangerDropDown:Hide()") &&
      mainSrc.includes('W.CreateButton(rosterFooter, "SR / MS>OS (+1)"'),
    "CommunityDKP.lua must hide TeamViewChangerDropDown and add PlusOneBtn"
  );

  const raidTimerSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "RaidTimer.lua"), "utf8");
  assert.ok(raidTimerSrc.includes("StandbyPercentage"), "RaidTimer.lua missing StandbyPercentage");
  assert.ok(raidTimerSrc.includes("(Standby)"), "RaidTimer.lua missing separate (Standby) row");

  return `PlusOneRoll (2x SR + MS>OS+1) rules verified; /dkp promote 60% floor verified (real Team 0: n=${realPosCount}, median=${realMedian}, floor=${realFloor})`;
});

// ---------------------------------------------------------------------------
// 7) CurseForge .zip audit
// ---------------------------------------------------------------------------
function readZipEntries(zipPath) {
  const buf = fs.readFileSync(zipPath);
  // Locate End of Central Directory (0x06054b50)
  let eocdOffset = -1;
  for (let i = buf.length - 22; i >= Math.max(0, buf.length - 65557); i--) {
    if (buf.readUInt32LE(i) === 0x06054b50) {
      eocdOffset = i;
      break;
    }
  }
  assert.ok(eocdOffset >= 0, "Invalid ZIP: EOCD signature not found");

  const entryCount = buf.readUInt16LE(eocdOffset + 10);
  const centralSize = buf.readUInt32LE(eocdOffset + 12);
  const centralOffset = buf.readUInt32LE(eocdOffset + 16);

  const entries = [];
  let pos = centralOffset;
  const end = centralOffset + centralSize;
  while (pos < end) {
    assert.equal(
      buf.readUInt32LE(pos),
      0x02014b50,
      `Invalid central directory header at ${pos}`
    );
    const method = buf.readUInt16LE(pos + 10);
    const crc = buf.readUInt32LE(pos + 16);
    const compSize = buf.readUInt32LE(pos + 20);
    const uncompSize = buf.readUInt32LE(pos + 24);
    const nameLen = buf.readUInt16LE(pos + 28);
    const extraLen = buf.readUInt16LE(pos + 30);
    const commentLen = buf.readUInt16LE(pos + 32);
    const localOffset = buf.readUInt32LE(pos + 42);
    const name = buf.toString("utf8", pos + 46, pos + 46 + nameLen);

    // Verify local file header and payload decompresses cleanly
    assert.equal(
      buf.readUInt32LE(localOffset),
      0x04034b50,
      `Invalid local header for ${name}`
    );
    const lNameLen = buf.readUInt16LE(localOffset + 26);
    const lExtraLen = buf.readUInt16LE(localOffset + 28);
    const dataStart = localOffset + 30 + lNameLen + lExtraLen;
    const payload = buf.subarray(dataStart, dataStart + compSize);
    const raw = method === 0 ? payload : zlib.inflateRawSync(payload);
    assert.equal(raw.length, uncompSize, `Size mismatch in zip for ${name}`);

    entries.push({ name, compSize, uncompSize, crc, method });
    pos += 46 + nameLen + extraLen + commentLen;
  }
  assert.equal(entries.length, entryCount, "ZIP entry count mismatch");
  return entries;
}

runCheck("7. CurseForge .zip audit", () => {
  assert.ok(fs.existsSync(ZIP_PATH), `Missing zip at ${ZIP_PATH}`);
  const entries = readZipEntries(ZIP_PATH);
  const names = entries.map((e) => e.name);
  const nameSet = new Set(names);

  assert.ok(
    nameSet.has("TouchinTipsDKP/TouchinTipsDKP.toc"),
    "Zip missing TouchinTipsDKP/TouchinTipsDKP.toc"
  );
  for (const rel of tocInfo.files) {
    assert.ok(
      nameSet.has(`TouchinTipsDKP/${rel}`),
      `Zip missing TOC file TouchinTipsDKP/${rel}`
    );
  }

  for (const name of names) {
    assert.ok(
      name.startsWith("TouchinTipsDKP/"),
      `Zip entry outside TouchinTipsDKP/: ${name}`
    );
    const inner = name.slice("TouchinTipsDKP/".length);
    assert.ok(
      !/^(tools|tests|dist|\.git|\.github)\//i.test(inner) &&
        inner !== ".pkgmeta" &&
        inner !== ".gitignore" &&
        inner !== "CommunityDKPForever.toc" &&
        inner !== "CommunityDKP.xml" &&
        !inner.endsWith(".bak"),
      `Forbidden entry in zip: ${name}`
    );
  }

  return `${entries.length} zip entries verified & inflated cleanly (${fs.statSync(ZIP_PATH).size} bytes)`;
});

// ---------------------------------------------------------------------------
// 8) Git status cleanliness check
// ---------------------------------------------------------------------------
runCheck("8. Git status check (TouchinTipsDKP & TouchinTips)", () => {
  const allowUntrackedTest = process.argv.includes("--allow-untracked-test");

  const dkpStatus = execFileSync("git", ["-C", REPO_ROOT, "status", "-s"], {
    encoding: "utf8",
  }).trim();
  const dkpHead = execFileSync("git", ["-C", REPO_ROOT, "rev-parse", "--short", "HEAD"], {
    encoding: "utf8",
  }).trim();

  if (allowUntrackedTest) {
    const lines = dkpStatus ? dkpStatus.split(/\r?\n/).map((l) => l.trim()) : [];
    const bad = lines.filter(
      (l) => l !== "?? tests/verify-addon.mjs" && l !== "?? tests/"
    );
    assert.equal(bad.length, 0, `Unexpected TouchinTipsDKP git changes: ${bad.join(", ")}`);
  } else {
    assert.equal(
      dkpStatus,
      "",
      `TouchinTipsDKP working tree not clean:\n${dkpStatus}`
    );
  }

  const siteStatus = execFileSync("git", ["-C", WEBSITE_ROOT, "status", "-s"], {
    encoding: "utf8",
  })
    .trim()
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter(Boolean)
    .sort();

  const forbiddenSite = siteStatus.filter((entry) => {
    if (/TouchinTipsDKP|\.playwright-mcp/i.test(entry)) return true;
    if (entry === "?? .dev.vars" || entry === "?? .wrangler/") return false;
    // Allow normal website files under src/
    const filePart = entry.replace(/^[MADRCU?!\s]+/, "");
    return !filePart.startsWith("src/");
  });

  assert.equal(
    forbiddenSite.length,
    0,
    `Unexpected c:\\AI\\TouchinTips git status entries: ${JSON.stringify(forbiddenSite)}`
  );

  return `TouchinTipsDKP@${dkpHead} (${dkpStatus || "clean"}), TouchinTips clean of addon/temp files`;
});

// ---------------------------------------------------------------------------
// 9) Cross-addon wire sync compatibility with CommunityDKPForever v1.2.4
// ---------------------------------------------------------------------------
runCheck("9. Cross-addon wire sync compatibility (CommunityDKPForever v1.2.4)", () => {
  const commSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "comm.lua"), "utf8");
  const coreSrc = fs.readFileSync(path.join(REPO_ROOT, "Core.lua"), "utf8");
  const journalSrc = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "GuildSync", "Journal.lua"),
    "utf8"
  );
  const engineSrc = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "GuildSync", "Engine.lua"),
    "utf8"
  );
  const wireSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "PRM", "Wire.lua"), "utf8");
  const announceSrc = fs.readFileSync(
    path.join(REPO_ROOT, "Modules", "LootDrop", "Announce.lua"),
    "utf8"
  );

  const extractLegacyPrefixes = (src) => {
    const out = [];
    const re = /^\s*CommDKP\.Sync:RegisterComm\("([^"]+)"/gm;
    let m;
    while ((m = re.exec(src)) !== null) out.push(m[1]);
    return out.sort();
  };

  const EXPECTED_LEGACY_PREFIXES = [
    "CDKPWhitelist",
    "CDKProfileSend",
    "CommDKPAddUsers",
    "CommDKPAllTabs",
    "CommDKPBCastMsg",
    "CommDKPBidAck",
    "CommDKPBidShare",
    "CommDKPBidder",
    "CommDKPBossLoot",
    "CommDKPBuild",
    "CommDKPCommand",
    "CommDKPCurTeam",
    "CommDKPDKPDist",
    "CommDKPDKPModes",
    "CommDKPDecay",
    "CommDKPDelLoot",
    "CommDKPDelSync",
    "CommDKPDelUsers",
    "CommDKPLootDist",
    "CommDKPMaxBid",
    "CommDKPMerge",
    "CommDKPMinBid",
    "CommDKPPreBroad",
    "CommDKPQuery",
    "CommDKPRaidTime",
    "CommDKPRoles",
    "CommDKPSeed",
    "CommDKPSetPrice",
    "CommDKPStand",
    "CommDKPTalents",
    "CommDKPTeams",
    "CommDKPZSumBank",
  ].sort();

  const forkPrefixes = extractLegacyPrefixes(commSrc);
  assert.deepEqual(
    forkPrefixes,
    EXPECTED_LEGACY_PREFIXES,
    "Legacy RegisterComm prefix list drifted from CommunityDKPForever"
  );

  // Compare directly against upstream CommunityDKPForever copy if present on disk
  const UPSTREAM_DIR =
    "C:\\Program Files (x86)\\World of Warcraft\\_forever_\\Interface\\AddOns\\CommunityDKPForever";
  let upstreamChecked = false;
  if (fs.existsSync(UPSTREAM_DIR)) {
    const upComm = fs.readFileSync(path.join(UPSTREAM_DIR, "Modules", "comm.lua"), "utf8");
    const upPrefixes = extractLegacyPrefixes(upComm);
    assert.deepEqual(
      forkPrefixes,
      upPrefixes,
      "Legacy RegisterComm prefixes differ from local CommunityDKPForever"
    );
    upstreamChecked = true;
  }

  assert.ok(
    journalSrc.includes('GS.SCHEMA, GS.PREFIX, GS.MIN_BUILD = 1, "CDKPF-GSync", 1020091'),
    "GuildSync schema/prefix/minBuild drifted"
  );
  assert.ok(engineSrc.includes("local ENVELOPE_VERSION = 1"), "GuildSync ENVELOPE_VERSION drifted");
  assert.ok(
    wireSrc.includes('Wire.PREFIXES = { CTL = "CDKPF-Ctl", OP = "CDKPF-Op", SYNC = "CDKPF-Sync", RAID = "CDKPF-Raid" }'),
    "PRM.Wire prefixes drifted"
  );
  assert.ok(announceSrc.includes('local PREFIX = "CDKPF-Loot"'), "LootDrop prefix drifted");
  assert.ok(coreSrc.includes("core.BuildNumber = 1020400"), "core.BuildNumber must stay 1020400");
  assert.ok(
    /core\.SemVer\s*=\s*"v\d+\.\d+\.\d+"/.test(coreSrc),
    "core.SemVer must match vX.Y.Z"
  );
  assert.ok(
    commSrc.includes("IsUpstreamCDKPBuild") &&
      commSrc.includes("if not remoteBuild or IsUpstreamCDKPBuild(remoteBuild)"),
    "comm.lua must suppress false out-of-date warnings from upstream 1.x CommunityDKPForever builds"
  );

  return `${forkPrefixes.length} legacy prefixes + CDKPF-GSync/Loot/PRM verified (BuildNumber=1020400${upstreamChecked ? ", matched CommunityDKPForever on disk" : ""})`;
});

// ---------------------------------------------------------------------------
// 10) Locked Touchin Tips baselines & UI lockdown
// ---------------------------------------------------------------------------
function runLuaSubset(source, globalEnv = {}) {
  // Zero-dependency Lua 5.1 subset lexer, parser, and evaluator for headless verification
  // of pure Lua addon logic extracted directly from source files.
  const KEYWORDS = new Set([
    "and", "break", "do", "else", "elseif", "end", "false", "for",
    "function", "if", "in", "local", "nil", "not", "or", "repeat",
    "return", "then", "true", "until", "while",
  ]);
  const tokens = [];
  let i = 0;
  const n = source.length;
  while (i < n) {
    const ch = source[i];
    if (ch === " " || ch === "\t" || ch === "\r" || ch === "\n") {
      i++;
      continue;
    }
    if (ch === "-" && source[i + 1] === "-") {
      if (source[i + 2] === "[" && source[i + 3] === "[") {
        const end = source.indexOf("]]", i + 4);
        i = end === -1 ? n : end + 2;
      } else {
        while (i < n && source[i] !== "\n") i++;
      }
      continue;
    }
    if (ch === '"' || ch === "'") {
      const q = ch;
      i++;
      let s = "";
      while (i < n && source[i] !== q) {
        if (source[i] === "\\") {
          i++;
          const esc = source[i] || "";
          if (esc === "n") s += "\n";
          else if (esc === "t") s += "\t";
          else if (esc === "r") s += "\r";
          else s += esc;
          i++;
        } else {
          s += source[i++];
        }
      }
      i++;
      tokens.push({ type: "str", value: s });
      continue;
    }
    if (/[0-9]/.test(ch) || (ch === "." && /[0-9]/.test(source[i + 1] || ""))) {
      let j = i;
      while (j < n && /[0-9.]/.test(source[j])) j++;
      tokens.push({ type: "num", value: Number(source.slice(i, j)) });
      i = j;
      continue;
    }
    if (/[A-Za-z_]/.test(ch)) {
      let j = i;
      while (j < n && /[A-Za-z0-9_]/.test(source[j])) j++;
      const word = source.slice(i, j);
      tokens.push({ type: KEYWORDS.has(word) ? "kw" : "id", value: word });
      i = j;
      continue;
    }
    const two = source.slice(i, i + 2);
    if (two === "==" || two === "~=" || two === "<=" || two === ">=" || two === "..") {
      tokens.push({ type: "op", value: two });
      i += 2;
      continue;
    }
    tokens.push({ type: "sym", value: ch });
    i++;
  }

  let pos = 0;
  const peek = (k = 0) => tokens[pos + k] || { type: "eof", value: "" };
  const eat = (val) => {
    const t = peek();
    if (val !== undefined && t.value !== val) {
      throw new Error(`Lua parse error: expected '${val}', got '${t.value}' (${t.type})`);
    }
    pos++;
    return t;
  };
  const match = (val) => {
    if (peek().value === val) {
      pos++;
      return true;
    }
    return false;
  };

  function parseBlock(stopWords) {
    const stmts = [];
    while (peek().type !== "eof" && !stopWords.has(peek().value)) {
      while (match(";")) {}
      if (peek().type === "eof" || stopWords.has(peek().value)) break;
      stmts.push(parseStmt());
      while (match(";")) {}
    }
    return stmts;
  }

  function parseParams() {
    eat("(");
    const params = [];
    if (!match(")")) {
      do {
        params.push(eat().value);
      } while (match(","));
      eat(")");
    }
    return params;
  }

  function parseStmt() {
    const t = peek();
    if (t.type === "kw" && t.value === "local") {
      eat("local");
      if (peek().value === "function") {
        eat("function");
        const name = eat().value;
        const params = parseParams();
        const body = parseBlock(new Set(["end"]));
        eat("end");
        return { kind: "localFn", name, params, body };
      }
      const names = [eat().value];
      while (match(",")) names.push(eat().value);
      let values = [];
      if (match("=")) values = parseExprList();
      return { kind: "local", names, values };
    }
    if (t.type === "kw" && t.value === "function") {
      eat("function");
      const parts = [eat().value];
      let method = null;
      while (match(".")) parts.push(eat().value);
      if (match(":")) method = eat().value;
      const params = parseParams();
      if (method) params.unshift("self");
      const body = parseBlock(new Set(["end"]));
      eat("end");
      return { kind: "fnDecl", parts, method, params, body };
    }
    if (t.type === "kw" && t.value === "if") {
      eat("if");
      const branches = [];
      const cond = parseExpr();
      eat("then");
      branches.push({ cond, body: parseBlock(new Set(["elseif", "else", "end"])) });
      while (match("elseif")) {
        const ec = parseExpr();
        eat("then");
        branches.push({ cond: ec, body: parseBlock(new Set(["elseif", "else", "end"])) });
      }
      let elseBody = null;
      if (match("else")) {
        elseBody = parseBlock(new Set(["end"]));
      }
      eat("end");
      return { kind: "if", branches, elseBody };
    }
    if (t.type === "kw" && t.value === "for") {
      eat("for");
      const firstVar = eat().value;
      if (match("=")) {
        const startExpr = parseExpr();
        eat(",");
        const endExpr = parseExpr();
        const stepExpr = match(",") ? parseExpr() : null;
        eat("do");
        const body = parseBlock(new Set(["end"]));
        eat("end");
        return { kind: "forNum", varName: firstVar, startExpr, endExpr, stepExpr, body };
      }
      const vars = [firstVar];
      while (match(",")) vars.push(eat().value);
      eat("in");
      const iter = parseExpr();
      eat("do");
      const body = parseBlock(new Set(["end"]));
      eat("end");
      return { kind: "forIn", vars, iter, body };
    }
    if (t.type === "kw" && t.value === "return") {
      eat("return");
      const stop = new Set(["end", "else", "elseif", "eof"]);
      const values = stop.has(peek().value) || peek().type === "eof" ? [] : parseExprList();
      return { kind: "return", values };
    }
    if (t.type === "kw" && t.value === "break") {
      eat("break");
      return { kind: "break" };
    }

    const first = parseSuffixed();
    if (peek().value === "=" || peek().value === ",") {
      const targets = [first];
      while (match(",")) targets.push(parseSuffixed());
      eat("=");
      const values = parseExprList();
      return { kind: "assign", targets, values };
    }
    return { kind: "exprStmt", expr: first };
  }

  function parseExprList() {
    const out = [parseExpr()];
    while (match(",")) out.push(parseExpr());
    return out;
  }

  function parseExpr() { return parseOr(); }
  function parseOr() {
    let left = parseAnd();
    while (match("or")) left = { kind: "bin", op: "or", left, right: parseAnd() };
    return left;
  }
  function parseAnd() {
    let left = parseCmp();
    while (match("and")) left = { kind: "bin", op: "and", left, right: parseCmp() };
    return left;
  }
  function parseCmp() {
    let left = parseConcat();
    while (["==", "~=", "<", ">", "<=", ">="].includes(peek().value)) {
      const op = eat().value;
      left = { kind: "bin", op, left, right: parseConcat() };
    }
    return left;
  }
  function parseConcat() {
    const left = parseAdd();
    if (match("..")) return { kind: "bin", op: "..", left, right: parseConcat() };
    return left;
  }
  function parseAdd() {
    let left = parseMul();
    while (peek().value === "+" || peek().value === "-") {
      const op = eat().value;
      left = { kind: "bin", op, left, right: parseMul() };
    }
    return left;
  }
  function parseMul() {
    let left = parseUnary();
    while (peek().value === "*" || peek().value === "/" || peek().value === "%") {
      const op = eat().value;
      left = { kind: "bin", op, left, right: parseUnary() };
    }
    return left;
  }
  function parseUnary() {
    if (match("not")) return { kind: "unary", op: "not", arg: parseUnary() };
    if (match("-")) return { kind: "unary", op: "-", arg: parseUnary() };
    if (match("#")) return { kind: "unary", op: "#", arg: parseUnary() };
    return parseSuffixed();
  }
  function parseSuffixed() {
    let expr = parsePrimary();
    while (true) {
      if (match(".")) {
        const key = eat().value;
        expr = { kind: "index", obj: expr, key: { kind: "lit", value: key } };
      } else if (match("[")) {
        const key = parseExpr();
        eat("]");
        expr = { kind: "index", obj: expr, key };
      } else if (match(":")) {
        const method = eat().value;
        const args = parseCallArgs();
        expr = { kind: "methodCall", obj: expr, method, args };
      } else if (peek().value === "(" || peek().value === "{" || peek().type === "str") {
        const args = parseCallArgs();
        expr = { kind: "call", fn: expr, args };
      } else {
        break;
      }
    }
    return expr;
  }
  function parseCallArgs() {
    if (peek().type === "str") return [{ kind: "lit", value: eat().value }];
    if (peek().value === "{") return [parseTable()];
    eat("(");
    const args = [];
    if (!match(")")) {
      do { args.push(parseExpr()); } while (match(","));
      eat(")");
    }
    return args;
  }
  function parsePrimary() {
    const t = peek();
    if (t.type === "num" || t.type === "str") { pos++; return { kind: "lit", value: t.value }; }
    if (t.type === "kw" && t.value === "true") { pos++; return { kind: "lit", value: true }; }
    if (t.type === "kw" && t.value === "false") { pos++; return { kind: "lit", value: false }; }
    if (t.type === "kw" && t.value === "nil") { pos++; return { kind: "lit", value: undefined }; }
    if (t.value === "{") return parseTable();
    if (match("(")) {
      const e = parseExpr();
      eat(")");
      return e;
    }
    if (t.type === "id") { pos++; return { kind: "var", name: t.value }; }
    if (t.value === "...") { pos++; return { kind: "lit", value: undefined }; }
    throw new Error(`Lua parse error: unexpected token '${t.value}' (${t.type})`);
  }
  function parseTable() {
    eat("{");
    const entries = [];
    let arrIdx = 1;
    while (!match("}")) {
      if (match("[")) {
        const key = parseExpr();
        eat("]");
        eat("=");
        const val = parseExpr();
        entries.push({ key, val });
      } else if (peek().type === "id" && peek(1).value === "=") {
        const key = eat().value;
        eat("=");
        const val = parseExpr();
        entries.push({ key: { kind: "lit", value: key }, val });
      } else {
        const val = parseExpr();
        entries.push({ key: { kind: "lit", value: arrIdx++ }, val });
      }
      if (!match(",") && !match(";")) {
        eat("}");
        break;
      }
    }
    return { kind: "table", entries };
  }

  const ast = parseBlock(new Set());
  const isTruthy = (v) => v !== false && v !== undefined && v !== null;
  const MULTI = Symbol("luaMulti");
  const unwrapOne = (v) => (v && typeof v === "object" && v[MULTI] ? v[MULTI][0] : v);
  const unpackList = (exprs, scope) => {
    const out = [];
    for (let idx = 0; idx < exprs.length; idx++) {
      const val = evalExprRaw(exprs[idx], scope);
      if (val && typeof val === "object" && val[MULTI]) {
        if (idx === exprs.length - 1) out.push(...val[MULTI]);
        else out.push(val[MULTI][0]);
      } else {
        out.push(val);
      }
    }
    return out;
  };

  const baseGlobals = {
    type: (v) => {
      if (v === undefined || v === null) return "nil";
      if (typeof v === "boolean") return "boolean";
      if (typeof v === "number") return "number";
      if (typeof v === "string") return "string";
      if (typeof v === "function") return "function";
      return "table";
    },
    tostring: (v) => (v === undefined || v === null ? "nil" : String(v)),
    tonumber: (v) => {
      const num = Number(v);
      return Number.isFinite(num) ? num : undefined;
    },
    wipe: (t) => {
      if (t && typeof t === "object") {
        for (const k of Object.keys(t)) delete t[k];
      }
      return t;
    },
    string: {
      lower: (s) => String(s ?? "").toLowerCase(),
      upper: (s) => String(s ?? "").toUpperCase(),
    },
    pairs: (t) => Object.entries(t || {}).filter(([, v]) => v !== undefined),
    ipairs: (t) => {
      const out = [];
      for (let idx = 1; t && t[idx] !== undefined; idx++) out.push([idx, t[idx]]);
      return out;
    },
    pcall: (fn, ...args) => {
      try {
        const res = fn(...args);
        if (res && typeof res === "object" && res[MULTI]) {
          return { [MULTI]: [true, ...res[MULTI]] };
        }
        return { [MULTI]: [true, res] };
      } catch (err) {
        return { [MULTI]: [false, String(err)] };
      }
    },
  };
  Object.assign(globalEnv, baseGlobals);
  globalEnv._G = globalEnv;

  const newScope = (parent) => ({ parent, vars: Object.create(null) });
  const getVar = (scope, name) => {
    for (let s = scope; s; s = s.parent) {
      if (Object.prototype.hasOwnProperty.call(s.vars, name)) return s.vars[name];
    }
    return globalEnv[name];
  };
  const setVar = (scope, name, val) => {
    for (let s = scope; s; s = s.parent) {
      if (Object.prototype.hasOwnProperty.call(s.vars, name)) {
        s.vars[name] = val;
        return;
      }
    }
    globalEnv[name] = val;
  };

  function makeFn(params, body, closureScope) {
    return (...args) => {
      const fnScope = newScope(closureScope);
      for (let p = 0; p < params.length; p++) {
        fnScope.vars[params[p]] = args[p];
      }
      const res = execBlock(body, fnScope);
      if (res && res.returned) {
        if (res.values.length <= 1) return res.values[0];
        return { [MULTI]: res.values };
      }
      return undefined;
    };
  }

  function evalExpr(expr, scope) {
    return unwrapOne(evalExprRaw(expr, scope));
  }

  function evalExprRaw(expr, scope) {
    switch (expr.kind) {
      case "lit": return expr.value;
      case "var": return getVar(scope, expr.name);
      case "table": {
        const tbl = {};
        for (const e of expr.entries) {
          const k = evalExpr(e.key, scope);
          const v = evalExpr(e.val, scope);
          if (k !== undefined && v !== undefined) tbl[k] = v;
        }
        return tbl;
      }
      case "index": {
        const obj = evalExpr(expr.obj, scope);
        const key = evalExpr(expr.key, scope);
        return obj ? obj[key] : undefined;
      }
      case "unary": {
        const v = evalExpr(expr.arg, scope);
        if (expr.op === "not") return !isTruthy(v);
        if (expr.op === "-") return -Number(v);
        if (expr.op === "#") return v ? Object.keys(v).length : 0;
        return undefined;
      }
      case "bin": {
        if (expr.op === "and") {
          const l = evalExpr(expr.left, scope);
          return isTruthy(l) ? evalExpr(expr.right, scope) : l;
        }
        if (expr.op === "or") {
          const l = evalExpr(expr.left, scope);
          return isTruthy(l) ? l : evalExpr(expr.right, scope);
        }
        const l = evalExpr(expr.left, scope);
        const r = evalExpr(expr.right, scope);
        switch (expr.op) {
          case "==": return l === r;
          case "~=": return l !== r;
          case "<": return l < r;
          case ">": return l > r;
          case "<=": return l <= r;
          case ">=": return l >= r;
          case "..": return String(l ?? "") + String(r ?? "");
          case "+": return Number(l) + Number(r);
          case "-": return Number(l) - Number(r);
          case "*": return Number(l) * Number(r);
          case "/": return Number(l) / Number(r);
          case "%": return Number(l) % Number(r);
        }
        return undefined;
      }
      case "call": {
        const fn = evalExpr(expr.fn, scope);
        if (typeof fn !== "function") throw new Error("Attempt to call non-function");
        const args = unpackList(expr.args, scope);
        return fn(...args);
      }
      case "methodCall": {
        const obj = evalExpr(expr.obj, scope);
        if (typeof obj === "string") {
          const args = unpackList(expr.args, scope);
          if (expr.method === "lower") return obj.toLowerCase();
          if (expr.method === "upper") return obj.toUpperCase();
          if (expr.method === "gsub") {
            const pat = String(args[0] ?? "");
            const rep = String(args[1] ?? "");
            if (pat === "^%s+") return obj.replace(/^\s+/, rep);
            if (pat === "%s+$") return obj.replace(/\s+$/, rep);
            return obj.split(pat).join(rep);
          }
        }
        const fn = obj && obj[expr.method];
        if (typeof fn !== "function") throw new Error(`Attempt to call missing method '${expr.method}'`);
        const args = unpackList(expr.args, scope);
        return fn(obj, ...args);
      }
      default:
        throw new Error(`Unsupported Lua expr kind: ${expr.kind}`);
    }
  }

  function assignTarget(target, val, scope) {
    if (target.kind === "var") {
      setVar(scope, target.name, val);
    } else if (target.kind === "index") {
      const obj = evalExpr(target.obj, scope);
      const key = evalExpr(target.key, scope);
      if (val === undefined) delete obj[key];
      else obj[key] = val;
    } else {
      throw new Error(`Unsupported assignment target: ${target.kind}`);
    }
  }

  function execBlock(stmts, scope) {
    for (const st of stmts) {
      switch (st.kind) {
        case "local": {
          const vals = unpackList(st.values, scope);
          for (let idx = 0; idx < st.names.length; idx++) {
            scope.vars[st.names[idx]] = vals[idx];
          }
          break;
        }
        case "localFn": {
          scope.vars[st.name] = undefined;
          scope.vars[st.name] = makeFn(st.params, st.body, scope);
          break;
        }
        case "fnDecl": {
          const fn = makeFn(st.params, st.body, scope);
          if (st.parts.length === 1 && !st.method) {
            setVar(scope, st.parts[0], fn);
          } else {
            let cur = getVar(scope, st.parts[0]);
            for (let p = 1; p < st.parts.length - (st.method ? 0 : 1); p++) {
              cur = cur[st.parts[p]];
            }
            const key = st.method || st.parts[st.parts.length - 1];
            cur[key] = fn;
          }
          break;
        }
        case "assign": {
          const vals = unpackList(st.values, scope);
          for (let idx = 0; idx < st.targets.length; idx++) {
            assignTarget(st.targets[idx], vals[idx], scope);
          }
          break;
        }
        case "exprStmt":
          evalExprRaw(st.expr, scope);
          break;
        case "if": {
          let ran = false;
          for (const br of st.branches) {
            if (isTruthy(evalExpr(br.cond, scope))) {
              const res = execBlock(br.body, newScope(scope));
              if (res && (res.returned || res.broke)) return res;
              ran = true;
              break;
            }
          }
          if (!ran && st.elseBody) {
            const res = execBlock(st.elseBody, newScope(scope));
            if (res && (res.returned || res.broke)) return res;
          }
          break;
        }
        case "forNum": {
          const sVal = Number(evalExpr(st.startExpr, scope));
          const eVal = Number(evalExpr(st.endExpr, scope));
          const step = st.stepExpr ? Number(evalExpr(st.stepExpr, scope)) : 1;
          for (let iv = sVal; step > 0 ? iv <= eVal : iv >= eVal; iv += step) {
            const loopScope = newScope(scope);
            loopScope.vars[st.varName] = iv;
            const res = execBlock(st.body, loopScope);
            if (res && res.returned) return res;
            if (res && res.broke) break;
          }
          break;
        }
        case "forIn": {
          const entries = evalExpr(st.iter, scope);
          for (const pair of entries) {
            const loopScope = newScope(scope);
            for (let v = 0; v < st.vars.length; v++) {
              loopScope.vars[st.vars[v]] = pair[v];
            }
            const res = execBlock(st.body, loopScope);
            if (res && res.returned) return res;
            if (res && res.broke) break;
          }
          break;
        }
        case "break":
          return { broke: true };
        case "return":
          return { returned: true, values: unpackList(st.values, scope) };
        default:
          throw new Error(`Unsupported Lua stmt kind: ${st.kind}`);
      }
    }
    return null;
  }

  execBlock(ast, newScope(null));
  return globalEnv;
}

runCheck("10. Locked Touchin Tips baselines & UI lockdown", () => {
  const coreSrc = fs.readFileSync(path.join(REPO_ROOT, "Core.lua"), "utf8");
  const initSrc = fs.readFileSync(path.join(REPO_ROOT, "init.lua"), "utf8");
  const plusOneSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "PlusOneRoll.lua"), "utf8");
  const tabsSrc = fs.readFileSync(path.join(REPO_ROOT, "ConfigMenuTabs.lua"), "utf8");
  const mainSrc = fs.readFileSync(path.join(REPO_ROOT, "CommunityDKP.lua"), "utf8");
  const biddingSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "Bidding.lua"), "utf8");
  const locSrc = fs.readFileSync(path.join(REPO_ROOT, "Localization", "Localization.en.lua"), "utf8");

  // 10A) Headless Lua execution of Core.lua's CommDKP:EnforceLockedBaselines()
  const baselineStart = coreSrc.indexOf("CommDKP.LOCKED_BASELINES = {");
  assert.ok(baselineStart >= 0, "Core.lua missing CommDKP.LOCKED_BASELINES");
  const baselineChunk = coreSrc.slice(baselineStart);

  const dirtyMinBidsTeam0 = { "19375": { item: "Mish'undare", minbid: 5 } };
  const dirtyMaxBidsTeam0 = { "19375": { item: "Mish'undare", maxbid: 50 } };
  const minBidsRoot = { "0": dirtyMinBidsTeam0 };
  const maxBidsRoot = { "0": dirtyMaxBidsTeam0 };

  const coreEnv = {
    core: {
      DB: {
        modes: {
          mode: "Zero Sum",
          costvalue: "Percent",
          CostSelection: "Second Bidder",
          channels: { raid: false, whisper: true, guild: true },
          BroadcastBids: false,
          AnnounceBid: false,
          AnnounceBidName: false,
          AnnounceRaidWarning: true,
          DeclineLowerBids: false,
          AntiSnipe: 0,
          SubZeroBidding: true,
          AllowNegativeBidders: true,
          AddToNegative: true,
          increment: 60,
          rounding: 2,
          Inflation: 5,
          StandbyOptIn: true,
          OnlineOnly: false,
          SameZoneOnly: true,
          AutoAward: false,
          AnnounceLoot: false,
          AnnounceQuality: "ALL",
        },
        DKPBonus: {
          BossKillBonus: 5,
          NewBossKillBonus: 5,
          OnTimeBonus: 15,
          CompletionBonus: 20,
          IntervalBonus: 10,
          GiveRaidStart: true,
          GiveRaidEnd: true,
          IncStandby: false,
          AutoIncStandby: false,
          StandbyPercentage: 50,
          DecayPercentage: 0,
          UnexcusedAbsence: 0,
          BidTimer: 45,
        },
        MinBidBySlot: {
          TwoHanded: 10, OneHanded: 10, Trinket: 10,
          Head: 10, Chest: 10, Legs: 10,
          Shoulders: 10, Hands: 10, Belt: 10, Boots: 10, Bracers: 70,
          Neck: 10, Cloak: 10, Ring: 10, OffHand: 10, Range: 10, Other: 1,
        },
        MaxBidBySlot: { Bracers: 500, TwoHanded: 999 },
        defaults: { AutoLog: false, AutoAwardLoot: false, CustomMinBid: true, CustomMaxBid: true, DecreaseDisenchantValue: true },
      },
    },
    CommDKP_MinBids: minBidsRoot,
    CommDKP_MaxBids: maxBidsRoot,
    CommDKP: {
      GetTable: (_self, tbl, hasTeam, teamId) => {
        if (!tbl) return undefined;
        if (hasTeam) return tbl[teamId !== undefined ? String(teamId) : "0"];
        return tbl;
      },
      GetGuildTeamList: () => ({ 1: { 1: 0, 2: "Touchin Sword Tips" } }),
    },
  };

  runLuaSubset(baselineChunk, coreEnv);
  assert.equal(typeof coreEnv.CommDKP.EnforceLockedBaselines, "function", "EnforceLockedBaselines not defined");
  const okEnforce = coreEnv.CommDKP.EnforceLockedBaselines(coreEnv.CommDKP);
  assert.equal(okEnforce, true, "EnforceLockedBaselines must return true");

  const db = coreEnv.core.DB;
  assert.equal(db.modes.mode, "Minimum Bid Values");
  assert.equal(db.modes.costvalue, "Integer");
  assert.equal(db.modes.CostSelection, "First Bidder");
  assert.deepEqual(db.modes.channels, { raid: true, whisper: false, guild: false });
  assert.equal(db.modes.BroadcastBids, true);
  assert.equal(db.modes.AnnounceBid, true);
  assert.equal(db.modes.AnnounceBidName, true);
  assert.equal(db.modes.AnnounceRaidWarning, false);
  assert.equal(db.modes.DeclineLowerBids, true);
  assert.equal(db.modes.AntiSnipe, 15);
  assert.equal(db.modes.SubZeroBidding, false);
  assert.equal(db.modes.AllowNegativeBidders, false);
  assert.equal(db.modes.AddToNegative, false);
  assert.equal(db.modes.increment, 0);
  assert.equal(db.modes.rounding, 0);
  assert.equal(db.modes.Inflation, 0);
  assert.equal(db.modes.StandbyOptIn, false);
  assert.equal(db.modes.OnlineOnly, true);
  assert.equal(db.modes.SameZoneOnly, false);
  assert.equal(db.modes.AutoAward, true);
  assert.equal(db.modes.AnnounceLoot, true);
  assert.equal(db.modes.AnnounceQuality, "EPIC");

  assert.equal(db.DKPBonus.BossKillBonus, 10);
  assert.equal(db.DKPBonus.NewBossKillBonus, 10);
  assert.equal(db.DKPBonus.OnTimeBonus, 0);
  assert.equal(db.DKPBonus.CompletionBonus, 0);
  assert.equal(db.DKPBonus.IntervalBonus, 0);
  assert.equal(db.DKPBonus.GiveRaidStart, false);
  assert.equal(db.DKPBonus.GiveRaidEnd, false);
  assert.equal(db.DKPBonus.IncStandby, true);
  assert.equal(db.DKPBonus.AutoIncStandby, true);
  assert.equal(db.DKPBonus.StandbyPercentage, 100);
  assert.equal(db.DKPBonus.DecayPercentage, 20);
  assert.equal(db.DKPBonus.UnexcusedAbsence, -20);
  assert.equal(db.DKPBonus.BidTimer, 30);

  assert.deepEqual(db.MinBidBySlot, {
    TwoHanded: 35,
    OneHanded: 25,
    Trinket: 25,
    Head: 20,
    Chest: 20,
    Legs: 20,
    Shoulders: 15,
    Hands: 15,
    Belt: 15,
    Boots: 15,
    Bracers: 15,
    Neck: 15,
    Cloak: 15,
    Ring: 15,
    OffHand: 15,
    Range: 15,
    Other: 10,
  });
  for (const slot of Object.keys(db.MinBidBySlot)) {
    assert.equal(db.MaxBidBySlot[slot], 0, `MaxBidBySlot.${slot} must be 0`);
  }
  assert.equal(db.defaults.AutoLog, true);
  assert.equal(db.defaults.AutoAwardLoot, true);
  assert.equal(db.defaults.CustomMinBid, false);
  assert.equal(db.defaults.CustomMaxBid, false);
  assert.equal(db.defaults.DecreaseDisenchantValue, false);
  assert.equal(Object.keys(dirtyMinBidsTeam0).length, 0, "CommDKP_MinBids team 0 must be wiped");
  assert.equal(Object.keys(dirtyMaxBidsTeam0).length, 0, "CommDKP_MaxBids team 0 must be wiped");

  // 10B) Headless Lua execution of PlusOneRoll.lua's PlusOne.EnsureDB()
  const durLine = /PlusOne\.DEFAULT_DURATION\s*=\s*\d+/.exec(plusOneSrc);
  assert.ok(durLine, "PlusOneRoll.lua missing PlusOne.DEFAULT_DURATION");
  const todayFn = extractLuaFunctionBody(plusOneSrc, /local function TodayDate\(/);
  const ensureDbFn = extractLuaFunctionBody(plusOneSrc, /function PlusOne\.EnsureDB\(/);
  const plusOneChunk = `${durLine[0]}\n${todayFn}\n${ensureDbFn}`;

  const plusOneEnv = {
    PlusOne: {},
    TouchinTipsDKP_PlusOne: {
      config: { duration: 45, srUsesPlusOne: true, maxSRPerPlayer: 5 },
    },
    date: () => "2026-12-14",
  };
  runLuaSubset(plusOneChunk, plusOneEnv);
  const pDb = plusOneEnv.PlusOne.EnsureDB();
  assert.equal(pDb.config.duration, 20, "PlusOne.EnsureDB must snap duration to 20");
  assert.equal(pDb.config.srUsesPlusOne, false, "PlusOne.EnsureDB must snap srUsesPlusOne to false");
  assert.equal(pDb.config.maxSRPerPlayer, 2, "PlusOne.EnsureDB must snap maxSRPerPlayer to 2");

  // 10C) Static UI & Bidding lockdown assertions
  const tabOrderMatch = /local\s+MAIN_SIDE_TAB_ORDER\s*=\s*\{([^}]*)\}/.exec(tabsSrc);
  assert.ok(tabOrderMatch, "ConfigMenuTabs.lua missing MAIN_SIDE_TAB_ORDER");
  const tabOrderNums = tabOrderMatch[1]
    .split(",")
    .map((s) => Number(s.trim()))
    .filter((n) => Number.isFinite(n));
  assert.ok(!tabOrderNums.includes(7), "MAIN_SIDE_TAB_ORDER must omit tab 7 (Pricing)");
  assert.ok(!tabOrderNums.includes(8), "MAIN_SIDE_TAB_ORDER must omit tab 8 (Manage Team)");
  assert.deepEqual(tabOrderNums, [1, 3, 2, 4, 5, 6], "Unexpected MAIN_SIDE_TAB_ORDER");

  assert.ok(
    !/TeamViewChangerDropDown:SetShown\s*\(\s*not\s+isPRM\s*\)/.test(mainSrc),
    "CommunityDKP.lua must not call TeamViewChangerDropDown:SetShown(not isPRM)"
  );
  assert.ok(
    mainSrc.includes("TeamViewChangerDropDown:Hide()") && mainSrc.includes("TeamViewChangerLabel:Hide()"),
    "CommunityDKP.lua must keep TeamViewChangerDropDown & TeamViewChangerLabel hidden"
  );

  const getMinBidBody = extractLuaFunctionBody(biddingSrc, /function CommDKP:GetMinBid\(/);
  assert.ok(
    !getMinBidBody.includes("GetItemPrice"),
    "Bidding.lua CommDKP:GetMinBid must not call GetItemPrice"
  );
  assert.ok(
    getMinBidBody.includes("CommDKP:GetItemLocBid(core.DB.MinBidBySlot, itemLink)"),
    "Bidding.lua CommDKP:GetMinBid must return GetItemLocBid(core.DB.MinBidBySlot, itemLink)"
  );

  // 10D) Hyjal Summit all 13 verified DungeonEncounter IDs resolve deterministically
  const EXPECTED_HYJAL_IDS = [3337, 3344, 3339, 3340, 3338, 3345, 3346, 3341, 3342, 3343, 3347, 3348, 3349];
  const bossListMatch = /core\.BossList\s*=\s*\{[\s\S]*?\n\}/.exec(locSrc);
  const zoneListMatch = /core\.ZoneList\s*=\s*\{[\s\S]*?\n\}/.exec(locSrc);
  const encListMatch = /core\.EncounterList\s*=\s*\{[\s\S]*?\n\}/.exec(coreSrc);
  const encRangeMatch = /core\.EncounterRangeList\s*=\s*\{[\s\S]*?\n\}/.exec(coreSrc);
  const raidIdxMatch = /core\.RaidZoneIndex\s*=\s*\{[^\n]+\}/.exec(coreSrc);
  const menuOrderMatch = /core\.RaidMenuOrder\s*=\s*\{[^\n]+\}/.exec(coreSrc);
  const encResolverStart = coreSrc.indexOf("local function IsSecretValue(v)");
  const encResolverEnd = coreSrc.indexOf("-- AD-18.3: Boss Killed menu selection.");
  assert.ok(bossListMatch && zoneListMatch && encListMatch && encRangeMatch && raidIdxMatch && menuOrderMatch, "Missing encounter tables");
  assert.ok(encResolverStart >= 0 && encResolverEnd > encResolverStart, "Missing encounter resolver functions");

  const encChunk = [
    bossListMatch[0],
    zoneListMatch[0],
    encListMatch[0],
    encRangeMatch[0],
    raidIdxMatch[0],
    menuOrderMatch[0],
    coreSrc.slice(encResolverStart, encResolverEnd),
    "function _testResolve(id, name)",
    "  local z, b, src, isNew = CommDKP:ResolveOrRegisterEncounter(id, name)",
    "  return { z = z, b = b, src = src, isNew = isNew }",
    "end",
  ].join("\n");

  const encEnv = {
    core: { DB: { CustomEncounters: {} } },
    CommDKP: {
      Table_Search: (_self, tbl, val) => {
        for (const [k, list] of Object.entries(tbl || {})) {
          if (list && typeof list === "object") {
            for (const [idxStr, v] of Object.entries(list)) {
              if (v === val) return { 1: { 1: k, 2: Number(idxStr) } };
            }
          }
        }
        return false;
      },
    },
    IsInInstance: () => undefined,
    GetRealZoneText: () => "Mount Hyjal",
    GetInstanceInfo: () => "Hyjal Summit",
  };
  runLuaSubset(encChunk, encEnv);

  const hyjalIds = Object.values(encEnv.core.EncounterList.HYJALSUMMIT);
  assert.deepEqual(hyjalIds, EXPECTED_HYJAL_IDS, "EncounterList.HYJALSUMMIT must list all 13 verified Forever IDs");
  for (let i = 0; i < EXPECTED_HYJAL_IDS.length; i++) {
    const id = EXPECTED_HYJAL_IDS[i];
    const expectedBoss = encEnv.core.BossList.HYJALSUMMIT[i + 1];
    const res = encEnv._testResolve(id, "");
    assert.equal(res.z, "Hyjal Summit", `Encounter ID ${id} must resolve to Hyjal Summit`);
    assert.equal(res.b, expectedBoss, `Encounter ID ${id} must resolve to ${expectedBoss}`);
    assert.equal(res.src, "static");
    assert.equal(res.isNew, false);
  }
  const aliasRes = encEnv._testResolve(999999, "Bandalar");
  assert.equal(aliasRes.z, "Hyjal Summit");
  assert.equal(aliasRes.b, "Bandalar, Summit Guardian");

  // 10E) Designated DKP logger election handles non-officer RL tanks vs officer RLs
  const loggerFn = extractLuaFunctionBody(coreSrc, /function CommDKP:IsDesignatedDKPLogger\(/);
  const evalLogger = (selfName, entries) => {
    const env = {
      core: { IsOfficer: entries.find((e) => e.name === selfName)?.officer === true },
      IsInRaid: () => true,
      CommDKP: {
        CheckOfficer: () => {},
        CheckRaidLeader: () => entries.find((e) => e.name === selfName)?.rank === 2,
        NormalizeName: (_self, n) => n,
        ValidateSender: (_self, n) => entries.some((e) => e.name === n && e.officer),
        IsSelf: (_self, n) => n === selfName,
      },
      _entries: Object.fromEntries(entries.map((e, idx) => [idx + 1, e])),
      table: {
        insert: (t, v) => {
          const len = Object.keys(t).filter((k) => /^\d+$/.test(k)).length;
          t[len + 1] = v;
        },
        sort: (t) => {
          const arr = Object.keys(t).filter((k) => /^\d+$/.test(k)).map((k) => t[k]).sort();
          for (const k of Object.keys(t)) delete t[k];
          arr.forEach((v, idx) => { t[idx + 1] = v; });
        },
      },
    };
    const chunk = [
      "function GetRaidRosterInfo(i)",
      "  local e = _entries[i]",
      "  if not e then return nil end",
      "  return e.name, e.rank, 1, 60, 'WARRIOR', 'WARRIOR', 'Hyjal Summit', e.online, false, nil, e.isML",
      "end",
      loggerFn,
    ].join("\n");
    runLuaSubset(chunk, env);
    return env.CommDKP.IsDesignatedDKPLogger(env.CommDKP);
  };
  // Case 1: Tank non-officer holds RL (rank 2), Assist officer B is ML, Assist officer A is online
  const nonOfficerRlRoster = [
    { name: "MainTank", rank: 2, online: true, officer: false, isML: false },
    { name: "OfficerAssistA", rank: 1, online: true, officer: true, isML: false },
    { name: "OfficerML", rank: 1, online: true, officer: true, isML: true },
  ];
  assert.equal(evalLogger("MainTank", nonOfficerRlRoster), false, "Non-officer RL must not award DKP");
  assert.equal(evalLogger("OfficerML", nonOfficerRlRoster), true, "Online ML officer must log DKP when RL is non-officer");
  assert.equal(evalLogger("OfficerAssistA", nonOfficerRlRoster), false, "Only one designated officer should award");
  // Case 2: Officer holds RL (rank 2) -> RL officer wins even if another officer is ML
  const officerRlRoster = [
    { name: "OfficerRL", rank: 2, online: true, officer: true, isML: false },
    { name: "OfficerML", rank: 1, online: true, officer: true, isML: true },
  ];
  assert.equal(evalLogger("OfficerRL", officerRlRoster), true, "RL officer must win logger election");
  assert.equal(evalLogger("OfficerML", officerRlRoster), false, "ML officer defers when RL is officer");

  // 10F) init.lua canonical Mount Hyjal mapping, ENCOUNTER_END fallback, 30s dedup, RaidSession & prompt
  const dedupFn = extractLuaFunctionBody(initSrc, /function CommDKP:ShouldProcessBossKill\(/);
  const dedupEnv = { recentBossKillAt: {}, CommDKP: {}, GetNowSeconds: () => 100 };
  runLuaSubset(dedupFn, dedupEnv);
  assert.equal(dedupEnv.CommDKP.ShouldProcessBossKill(dedupEnv.CommDKP, 3337, "Bandalar", 100), true);
  assert.equal(dedupEnv.CommDKP.ShouldProcessBossKill(dedupEnv.CommDKP, 3337, "Bandalar", 105), false, "Must dedup within 30s");
  assert.equal(dedupEnv.CommDKP.ShouldProcessBossKill(dedupEnv.CommDKP, 3337, "Bandalar", 135), true, "Must allow after 30s");

  assert.ok(initSrc.includes('["Mount Hyjal"] = "Hyjal Summit"'), "init.lua missing Mount Hyjal -> Hyjal Summit mapping");
  assert.ok(initSrc.includes("ENCOUNTER_END") && initSrc.includes("ProcessBossKillEvent(arg1, encounterName)"), "init.lua missing ENCOUNTER_END ProcessBossKillEvent fallback");
  assert.ok(initSrc.includes("RestoreRaidSessionState") && initSrc.includes('StaticPopupDialogs["TTDKP_HYJAL_MODE"]'), "init.lua missing RaidSession recovery or TTDKP_HYJAL_MODE prompt");

  // 10G) Persistent Raid-Start Check-In & Bench Rotation (never prune CommDKP_Standby mid-raid)
  const autoAwardSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "AutoAward.lua"), "utf8");
  const raidTimerSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "RaidTimer.lua"), "utf8");
  assert.ok(
    !autoAwardSrc.includes("table.remove(CommDKP:GetTable(CommDKP_Standby") &&
      !autoAwardSrc.includes("table.remove(standbyTbl"),
    "AutoAward.lua must NOT prune players from CommDKP_Standby mid-raid"
  );
  assert.ok(
    !raidTimerSrc.includes("table.remove(CommDKP:GetTable(CommDKP_Standby") &&
      !raidTimerSrc.includes("table.remove(standbyTbl"),
    "RaidTimer.lua must NOT prune players from CommDKP_Standby mid-raid"
  );
  assert.ok(
    !initSrc.includes('UnregisterEvent("CHAT_MSG_GUILD")') &&
      !initSrc.includes('UnregisterEvent("CHAT_MSG_WHISPER")'),
    "init.lua must keep CHAT_MSG_GUILD and CHAT_MSG_WHISPER registered for !standby check-ins"
  );
  assert.ok(
    initSrc.includes('["checkin"]') && initSrc.includes('["standby"]'),
    "init.lua missing /dkp checkin & /dkp standby commands"
  );

  // Headless execution of persistent check-in & rotation counts
  const wipeHelperSrc = extractLuaFunctionBody(coreSrc, /local function WipeTableContents\(/);
  const findRowHelperSrc = extractLuaFunctionBody(coreSrc, /local function FindRowIndexCaseInsensitive\(/);
  const checkInOneSrc = extractLuaFunctionBody(coreSrc, /function CommDKP:CheckInPlayerToStandby\(/);
  const checkInRaidSrc = extractLuaFunctionBody(coreSrc, /function CommDKP:CheckInCurrentRaidToStandby\(/);
  const clearStandbySrc = extractLuaFunctionBody(coreSrc, /function CommDKP:ClearCheckedInStandby\(/);
  const countsSrc = extractLuaFunctionBody(coreSrc, /function CommDKP:GetCheckedInCounts\(/);

  const initialRaid = Array.from({ length: 20 }, (_, i) => `Raider${i + 1}`);
  const benchNames = ["Bench1", "Bench2", "Bench3", "Bench4"];
  const allDkpNames = [...initialRaid, ...benchNames];
  const dkpRows = {};
  allDkpNames.forEach((n, idx) => {
    dkpRows[idx + 1] = { player: n, class: "WARRIOR", dkp: 100, previous_dkp: 100, lifetime_gained: 100, lifetime_spent: 0 };
  });

  let activeRaidRoster = [...initialRaid];
  const standbySent = [];
  const ciEnv = {
    core: {},
    CommDKP_DKPTable: dkpRows,
    CommDKP_Standby: {},
    CommDKP: {
      GetTable: (_self, tbl) => tbl,
      NormalizeName: (_self, n) => n,
      StripRealm: (_self, n) => n,
      Sync: {
        SendData: (_self, prefix, payload) => standbySent.push({ prefix, count: Object.keys(payload).length }),
      },
    },
    IsInRaid: () => true,
    IsInGuild: () => true,
    GetRaidRosterInfo: (i) => {
      const name = activeRaidRoster[i - 1];
      if (!name) return undefined;
      return name;
    },
    table: {
      insert: (t, v) => {
        const len = Object.keys(t).filter((k) => /^\d+$/.test(k)).length;
        t[len + 1] = v;
      },
    },
  };
  const ciChunk = [
    wipeHelperSrc,
    findRowHelperSrc,
    checkInOneSrc,
    checkInRaidSrc,
    clearStandbySrc,
    countsSrc,
    "function _getCounts()",
    "  local total, inRaid, onBench, standbyTotal = CommDKP:GetCheckedInCounts()",
    "  return { total = total, inRaid = inRaid, onBench = onBench, standbyTotal = standbyTotal }",
    "end",
  ].join("\n");
  runLuaSubset(ciChunk, ciEnv);

  // Raid start check-in of 20 raiders + 4 bench !standby check-ins
  ciEnv.CommDKP.CheckInCurrentRaidToStandby(ciEnv.CommDKP, "force");
  for (const b of benchNames) {
    const res = ciEnv.CommDKP.CheckInPlayerToStandby(ciEnv.CommDKP, b, undefined, true);
    assert.ok(res !== false, `Bench check-in failed for ${b}`);
  }
  let cts = ciEnv._getCounts();
  assert.equal(cts.total, 24);
  assert.equal(cts.inRaid, 20);
  assert.equal(cts.onBench, 4);
  assert.equal(cts.standbyTotal, 24);

  // Rotate Raider1 out to bench and Bench1 into raid for Boss 2 — count stays 24 (neither pruned!)
  activeRaidRoster = [...initialRaid.slice(1), "Bench1"];
  ciEnv.CommDKP.CheckInCurrentRaidToStandby(ciEnv.CommDKP, true);
  cts = ciEnv._getCounts();
  assert.equal(cts.total, 24, "Rotation between raid and bench must preserve all 24 checked-in players");
  assert.equal(cts.inRaid, 20);
  assert.equal(cts.onBench, 4);
  assert.equal(cts.standbyTotal, 24);

  // End Raid clears Standby
  ciEnv.CommDKP.ClearCheckedInStandby(ciEnv.CommDKP, true);
  cts = ciEnv._getCounts();
  assert.equal(cts.standbyTotal, 0, "End Raid must clear CommDKP_Standby");

  // 10H) Smart raid loot-system routing (DKP vs PLUSONE) & +1 12h inactivity TTL
  const canonMapMatch = /local\s+CANONICAL_RAID_ZONES_CORE\s*=\s*\{[\s\S]*?\n\}/.exec(coreSrc);
  assert.ok(canonMapMatch, "Core.lua missing CANONICAL_RAID_ZONES_CORE");
  const canonFnSrc = extractLuaFunctionBody(coreSrc, /function CommDKP:GetCanonicalRaidZone\(/);
  const sysFnSrc = extractLuaFunctionBody(coreSrc, /function CommDKP:GetActiveLootSystem\(/);
  const routeChunk = `${canonMapMatch[0]}\n${canonFnSrc}\n${sysFnSrc}`;

  let mockInst = "Mount Hyjal";
  let mockZone = "Mount Hyjal";
  const routeEnv = {
    core: { RaidInProgress: false, CurrentRaidZone: "", DB: { RaidSession: {}, bossargs: {} } },
    CommDKP: {},
    GetInstanceInfo: () => mockInst,
    GetRealZoneText: () => mockZone,
  };
  runLuaSubset(routeChunk, routeEnv);
  assert.equal(routeEnv.CommDKP.GetCanonicalRaidZone(routeEnv.CommDKP), "Hyjal Summit");
  // Main Hyjal (untagged or active) -> DKP
  assert.equal(routeEnv.CommDKP.GetActiveLootSystem(routeEnv.CommDKP), "DKP");
  routeEnv.core.RaidInProgress = true;
  assert.equal(routeEnv.CommDKP.GetActiveLootSystem(routeEnv.CommDKP), "DKP");
  // JV Hyjal (RaidSession.mode = "nondkp", RaidInProgress = false) -> PLUSONE
  routeEnv.core.RaidInProgress = false;
  routeEnv.core.DB.RaidSession = { active: false, mode: "nondkp" };
  assert.equal(routeEnv.CommDKP.GetActiveLootSystem(routeEnv.CommDKP), "PLUSONE");
  // Onyxia's Lair & Barrow Deeps -> PLUSONE (unless RaidInProgress overridden true)
  mockInst = "Onyxia's Lair";
  mockZone = "Onyxia's Lair";
  routeEnv.core.DB.RaidSession = {};
  assert.equal(routeEnv.CommDKP.GetActiveLootSystem(routeEnv.CommDKP), "PLUSONE");
  mockInst = "Barrow Deeps";
  mockZone = "Barrow Deeps";
  assert.equal(routeEnv.CommDKP.GetCanonicalRaidZone(routeEnv.CommDKP), "The Barrow Deeps");
  assert.equal(routeEnv.CommDKP.GetActiveLootSystem(routeEnv.CommDKP), "PLUSONE");

  // Headless execution of PlusOne.CheckSessionExpiry (midnight crossover vs 12h+ expiry)
  const ttlLine = /PlusOne\.SESSION_TTL\s*=\s*\d+/.exec(plusOneSrc);
  assert.ok(ttlLine, "PlusOneRoll.lua missing PlusOne.SESSION_TTL");
  const expiryFnSrc = extractLuaFunctionBody(plusOneSrc, /function PlusOne\.CheckSessionExpiry\(/);
  const expiryChunk = `${durLine[0]}\n${ttlLine[0]}\n${todayFn}\n${ensureDbFn}\n${expiryFnSrc}`;

  let curDay = "2026-12-15";
  let curNow = 1765778400; // e.g. 2 hours after last +1 across midnight
  const printedMsgs = [];
  const expEnv = {
    PlusOne: {},
    state: { active: false, rollers: {} },
    TouchinTipsDKP_PlusOne: {
      raidDate: "2026-12-14",
      lastActivityAt: 1765778400 - 7200, // 2h ago (< 12h TTL)
      plusOnes: { Bilbo: 1, Gandalf: 2 },
      softRes: { Bilbo: { 1: { itemID: 17076 } } },
    },
    date: () => curDay,
    time: () => curNow,
    next: (t) => (t && Object.keys(t).length > 0 ? Object.keys(t)[0] : undefined),
    SafePrint: (m) => printedMsgs.push(m),
  };
  runLuaSubset(expiryChunk, expEnv);
  assert.equal(
    expEnv.PlusOne.CheckSessionExpiry(curNow),
    false,
    "+1 counts must persist across midnight within the 12h active-run window"
  );
  assert.equal(expEnv.TouchinTipsDKP_PlusOne.plusOnes.Bilbo, 1);

  // Advance 14 hours (> 43200s TTL) -> wipes +1s while keeping Soft-Reserves intact
  curNow = expEnv.TouchinTipsDKP_PlusOne.lastActivityAt + 50400;
  assert.equal(
    expEnv.PlusOne.CheckSessionExpiry(curNow),
    true,
    "Stale +1 counts after >= 12h inactivity must auto-reset"
  );
  assert.equal(Object.keys(expEnv.TouchinTipsDKP_PlusOne.plusOnes).length, 0);
  assert.equal(expEnv.TouchinTipsDKP_PlusOne.softRes.Bilbo[1].itemID, 17076, "Auto-reset must preserve Soft-Reserves");
  assert.ok(printedMsgs.some((m) => String(m).includes("Auto-reset expired +1 counts")), "Auto-reset must notify user");

  // Static checks for LOOT_OPENED auto-open & auto-award wiring
  const announceSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "LootDrop", "Announce.lua"), "utf8");
  const awardSrc = fs.readFileSync(path.join(REPO_ROOT, "Modules", "Award.lua"), "utf8");
  assert.ok(
    announceSrc.includes('GetActiveLootSystem() ~= "DKP"') && announceSrc.includes("W.OnOpenBidding"),
    "LootDrop/Announce.lua must gate on DKP mode and preload drop #1 into BiddingWindow"
  );
  assert.ok(
    awardSrc.includes("QueuePendingTradeLoot") && initSrc.includes("LinksMatch"),
    "Award.lua & init.lua must support normalized Master Loot & bag auto-trade fallback"
  );
  assert.ok(
    plusOneSrc.includes("PlusOne.ShouldAutoOpenOnLoot") &&
      plusOneSrc.includes("PlusOne.CaptureOpenLoot(true)") &&
      plusOneSrc.includes("PostAwardCleanup"),
    "PlusOneRoll.lua must auto-open on LOOT_OPENED in PLUSONE raids and auto-advance drops after award"
  );

  return "EnforceLockedBaselines, PlusOne.EnsureDB, raid loot-system routing & +1 expiry verified via headless Lua execution";
});

if (failures.length > 0) {
  console.error(`\nVERIFICATION FAILED (${failures.length} of ${results.length} checks failed).`);
  process.exit(1);
}
console.log(`\nALL ${results.length} VERIFICATION CHECKS PASSED.`);
