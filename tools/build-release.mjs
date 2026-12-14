#!/usr/bin/env node
/**
 * Builds the CurseForge-ready TouchinTipsDKP-v<version>.zip, installs the clean addon
 * into WoW Forever Interface\AddOns\TouchinTipsDKP\, and translates SavedVariables into
 * TouchinTipsDKP.lua (leaving CommunityDKPForever and CommunityDKPForever.lua untouched).
 *
 * Zero external dependencies (Node ESM + built-in node:zlib).
 */

import fs from "node:fs";
import path from "node:path";
import zlib from "node:zlib";
import { fileURLToPath, pathToFileURL } from "node:url";
import { translateSavedVariables } from "./translate-savedvariables.mjs";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

export const REPO_ROOT = path.resolve(__dirname, "..");
export const WOW_ADDON_TARGET =
  "C:\\Program Files (x86)\\World of Warcraft\\_forever_\\Interface\\AddOns\\TouchinTipsDKP";

const EXCLUDED_TOP_LEVEL = new Set([
  "tools",
  "tests",
  "dist",
  ".git",
  ".github",
  ".pkgmeta",
  ".gitignore",
]);

function readAddonVersion(repoRoot) {
  const tocPath = path.join(repoRoot, "TouchinTipsDKP.toc");
  if (!fs.existsSync(tocPath)) {
    throw new Error(`Missing TouchinTipsDKP.toc at ${tocPath}`);
  }
  const toc = fs.readFileSync(tocPath, "utf8");
  const match = toc.match(/^##\s*Version:\s*(.+)$/m);
  return match ? match[1].trim() : "1.0.0";
}

function collectAddonFiles(dir, relBase = "") {
  const results = [];
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  entries.sort((a, b) => a.name.localeCompare(b.name));

  for (const entry of entries) {
    if (!relBase && EXCLUDED_TOP_LEVEL.has(entry.name)) continue;
    if (entry.name.endsWith(".bak")) continue;
    if (entry.name === "CommunityDKPForever.toc" || entry.name === "CommunityDKP.xml") {
      throw new Error(`Stale CommunityDKP file found in repo root: ${entry.name}`);
    }

    const fullPath = path.join(dir, entry.name);
    const relPath = relBase ? `${relBase}/${entry.name}` : entry.name;

    if (entry.isDirectory()) {
      results.push(...collectAddonFiles(fullPath, relPath));
    } else if (entry.isFile()) {
      results.push({ fullPath, relPath });
    }
  }
  return results;
}

// Standard CRC-32 table for pure Node ZIP archive construction
const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let i = 0; i < 256; i++) {
    let c = i;
    for (let j = 0; j < 8; j++) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[i] = c >>> 0;
  }
  return table;
})();

function crc32(buf) {
  let c = 0xffffffff;
  for (let i = 0; i < buf.length; i++) {
    c = CRC_TABLE[(c ^ buf[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function dosDateTime(date) {
  const year = Math.max(1980, date.getFullYear());
  const dosDate =
    ((year - 1980) << 9) | ((date.getMonth() + 1) << 5) | date.getDate();
  const dosTime =
    (date.getHours() << 11) | (date.getMinutes() << 5) | (date.getSeconds() >> 1);
  return { dosDate, dosTime };
}

function buildZipBuffer(entries) {
  const localParts = [];
  const centralParts = [];
  let offset = 0;

  for (const item of entries) {
    const nameBuf = Buffer.from(item.zipPath, "utf8");
    const rawBuf = fs.readFileSync(item.fullPath);
    const stat = fs.statSync(item.fullPath);
    const { dosDate, dosTime } = dosDateTime(stat.mtime);
    const crc = crc32(rawBuf);
    const deflated = zlib.deflateRawSync(rawBuf, { level: 9 });
    const useStore = deflated.length >= rawBuf.length;
    const method = useStore ? 0 : 8;
    const payload = useStore ? rawBuf : deflated;

    const localHeader = Buffer.alloc(30);
    localHeader.writeUInt32LE(0x04034b50, 0);
    localHeader.writeUInt16LE(20, 4);
    localHeader.writeUInt16LE(0x0800, 6); // UTF-8 filename flag
    localHeader.writeUInt16LE(method, 8);
    localHeader.writeUInt16LE(dosTime, 10);
    localHeader.writeUInt16LE(dosDate, 12);
    localHeader.writeUInt32LE(crc, 14);
    localHeader.writeUInt32LE(payload.length, 18);
    localHeader.writeUInt32LE(rawBuf.length, 22);
    localHeader.writeUInt16LE(nameBuf.length, 26);
    localHeader.writeUInt16LE(0, 28);

    localParts.push(localHeader, nameBuf, payload);

    const centralHeader = Buffer.alloc(46);
    centralHeader.writeUInt32LE(0x02014b50, 0);
    centralHeader.writeUInt16LE(20, 4);
    centralHeader.writeUInt16LE(20, 6);
    centralHeader.writeUInt16LE(0x0800, 8);
    centralHeader.writeUInt16LE(method, 10);
    centralHeader.writeUInt16LE(dosTime, 12);
    centralHeader.writeUInt16LE(dosDate, 14);
    centralHeader.writeUInt32LE(crc, 16);
    centralHeader.writeUInt32LE(payload.length, 20);
    centralHeader.writeUInt32LE(rawBuf.length, 24);
    centralHeader.writeUInt16LE(nameBuf.length, 28);
    centralHeader.writeUInt16LE(0, 30);
    centralHeader.writeUInt16LE(0, 32);
    centralHeader.writeUInt16LE(0, 34);
    centralHeader.writeUInt16LE(0, 36);
    centralHeader.writeUInt32LE(0, 38);
    centralHeader.writeUInt32LE(offset, 42);

    centralParts.push(centralHeader, nameBuf);
    offset += localHeader.length + nameBuf.length + payload.length;
  }

  const centralDirSize = centralParts.reduce((sum, b) => sum + b.length, 0);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(0, 4);
  eocd.writeUInt16LE(0, 6);
  eocd.writeUInt16LE(entries.length, 8);
  eocd.writeUInt16LE(entries.length, 10);
  eocd.writeUInt32LE(centralDirSize, 12);
  eocd.writeUInt32LE(offset, 16);
  eocd.writeUInt16LE(0, 20);

  return Buffer.concat([...localParts, ...centralParts, eocd]);
}

function installToWowAddons(files, targetDir) {
  fs.rmSync(targetDir, { recursive: true, force: true });
  fs.mkdirSync(targetDir, { recursive: true });
  for (const file of files) {
    const dest = path.join(targetDir, ...file.relPath.split("/"));
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.copyFileSync(file.fullPath, dest);
  }
}

export function buildRelease({
  repoRoot = REPO_ROOT,
  addonTarget = WOW_ADDON_TARGET,
  fixDec10Anomalies = false,
  skipInstall = false,
  skipSv = false,
} = {}) {
  const version = readAddonVersion(repoRoot);
  const files = collectAddonFiles(repoRoot);

  const zipEntries = files.map((f) => ({
    ...f,
    zipPath: `TouchinTipsDKP/${f.relPath}`,
  }));

  const distDir = path.join(repoRoot, "dist");
  fs.mkdirSync(distDir, { recursive: true });
  const zipPath = path.join(distDir, `TouchinTipsDKP-v${version}.zip`);
  const zipBuffer = buildZipBuffer(zipEntries);
  fs.writeFileSync(zipPath, zipBuffer);

  if (!skipInstall) {
    installToWowAddons(files, addonTarget);
  }

  let svResult = null;
  if (!skipSv) {
    svResult = translateSavedVariables({ fixDec10Anomalies });
  }

  return {
    version,
    fileCount: files.length,
    zipPath,
    zipBytes: zipBuffer.length,
    addonTarget: skipInstall ? null : addonTarget,
    svResult,
  };
}

if (
  process.argv[1] &&
  import.meta.url === pathToFileURL(path.resolve(process.argv[1])).href
) {
  const argv = new Set(process.argv.slice(2));
  const res = buildRelease({
    fixDec10Anomalies: argv.has("--fix-dec10-anomalies"),
    skipInstall: argv.has("--skip-install"),
    skipSv: argv.has("--skip-sv"),
  });

  console.log(
    `Built ${res.zipPath} (${res.fileCount} files, ${res.zipBytes} bytes)`
  );
  if (res.addonTarget) {
    console.log(`Installed ${res.fileCount} files -> ${res.addonTarget}`);
  }
  if (res.svResult) {
    console.log(
      `Translated SV -> ${res.svResult.outputPath} (players=${res.svResult.players}, history=${res.svResult.historyRows}, loot=${res.svResult.lootRows}, entries=${res.svResult.totalEntries})`
    );
  }
}
