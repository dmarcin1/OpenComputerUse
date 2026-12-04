import { types as utilTypes } from "node:util";
import type { AppTarget, OCROptions, OCRItem, OCRResult } from "./types.js";

export interface QueryAXOptions {
  maxMatches?: number;
}

export interface WaitForOptions {
  initialDelayMs?: number;
  timeoutMs?: number;
  intervalMs?: number;
  disableDiffing?: boolean;
}

export type LineMatcher = string | RegExp | ((line: string) => boolean);

function isHeaderLine(line: string): boolean {
  const trimmed = line.trim();
  return trimmed.startsWith("# App:") || trimmed.startsWith("# Open Menu") || /^Window:/iu.test(trimmed);
}

function isElementLine(line: string): boolean {
  return /^\s*(?:\[\d+\]|\d+)\s/u.test(line);
}

function depthOf(line: string): number {
  if (!line.trim()) return 999999;
  if (isHeaderLine(line)) return -1;
  const tabMatch = /^(\t+)/u.exec(line);
  if (tabMatch) return tabMatch[1].length;
  const spaceMatch = /^( +)/u.exec(line);
  if (spaceMatch) return spaceMatch[1].length;
  return 0;
}

function compileMatcher(matcher: LineMatcher): (line: string) => boolean {
  if (typeof matcher === "function") return matcher;
  // Cross-realm safe RegExp check (fixes RegExp literals passed from Node vm.Context REPL)
  if (matcher instanceof RegExp || utilTypes.isRegExp(matcher)) {
    const rx = matcher as RegExp;
    return (line: string) => {
      if (rx.global || rx.sticky) rx.lastIndex = 0;
      return rx.test(line);
    };
  }
  const raw = String(matcher ?? "").trim();
  if (!raw) return () => false;
  if (raw.includes("|")) {
    const terms = raw
      .split("|")
      .map((t) => t.trim().toLowerCase())
      .filter(Boolean);
    if (terms.length === 0) return () => false;
    return (line: string) => {
      const lower = line.toLowerCase();
      return terms.some((t) => lower.includes(t));
    };
  }
  const needle = raw.toLowerCase();
  return (line: string) => line.toLowerCase().includes(needle);
}

/**
 * Filters a compact AX tree by `|`-separated terms, RegExp, or predicate while automatically
 * preserving window headers and parent ancestor lines so element hierarchy stays intact.
 */
export function queryAX(axText: string, query: LineMatcher, opts: QueryAXOptions = {}): string {
  const raw = String(axText ?? "");
  if (!raw) return "";
  const lines = raw.split(/\r?\n/u);
  const maxMatches = Number(opts.maxMatches ?? 80);

  if (typeof query === "string" && !query.trim()) {
    return lines.slice(0, maxMatches).join("\n");
  }

  const pred = compileMatcher(query);

  const ownerOf = new Array<number>(lines.length).fill(-1);
  let currentOwner = -1;
  for (let i = 0; i < lines.length; i++) {
    if (isHeaderLine(lines[i]) || isElementLine(lines[i])) {
      currentOwner = i;
      ownerOf[i] = i;
    } else {
      ownerOf[i] = currentOwner;
    }
  }

  const matchedIndices: number[] = [];
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].trim() && pred(lines[i])) {
      matchedIndices.push(i);
      if (matchedIndices.length >= maxMatches) break;
    }
  }
  if (matchedIndices.length === 0) return "";

  const keep = new Set<number>();
  for (const idx of matchedIndices) {
    keep.add(idx);
    const anchorIdx = ownerOf[idx] >= 0 ? ownerOf[idx] : idx;
    keep.add(anchorIdx);
    let minDepth = depthOf(lines[anchorIdx]);
    for (let j = anchorIdx - 1; j >= 0; j--) {
      const line = lines[j];
      if (!line.trim() || (!isHeaderLine(line) && !isElementLine(line))) continue;
      const d = depthOf(line);
      if (d < minDepth) {
        keep.add(j);
        minDepth = d;
      }
      if (isHeaderLine(line)) break;
    }
  }

  return lines.filter((_, i) => keep.has(i)).join("\n");
}

/**
 * Returns the first matching element's integer index from an AX tree string, or null if not found.
 * Supports `[42] button ...` (Open Computer Use format) as well as `42 button ...`.
 */
export function findIndex(axText: string, matcher: LineMatcher): number | null {
  const lines = String(axText ?? "").split(/\r?\n/u);
  const pred = compileMatcher(matcher);
  for (const line of lines) {
    const m = /^\s*(?:\[(\d+)\]|(\d+))\s/u.exec(line);
    if (!m) continue;
    if (pred(line)) {
      return Number(m[1] ?? m[2]);
    }
  }
  return null;
}

/**
 * Extracts the snapshot generation tag (e.g. "s3") from an AX header line, if present.
 */
export function extractSnapshotId(axText: string): string | null {
  const m = /\[s(\d+)\]:/u.exec(String(axText ?? ""));
  return m ? `s${m[1]}` : null;
}

/**
 * Returns a snapshot-locked element token (e.g. "s3:21") for the first matching control.
 * Passing this token to app.click(token) prevents accidental mis-clicks if the UI shifts.
 */
export function findToken(axText: string, matcher: LineMatcher): string | null {
  const idx = findIndex(axText, matcher);
  if (idx === null) return null;
  const snap = extractSnapshotId(axText);
  return snap ? `${snap}:${idx}` : String(idx);
}

export function splitTypeSafeSegments(
  text: string
): Array<{ kind: "key"; key: "Return" | "Tab" } | { kind: "typeText" | "paste"; text: string }> {
  const raw = String(text ?? "");
  if (!raw) return [];
  const steps: Array<{ kind: "key"; key: "Return" | "Tab" } | { kind: "typeText" | "paste"; text: string }> = [];
  const controlParts = raw.split(/(\r\n|\n|\r|\t)/u);
  for (const part of controlParts) {
    if (!part) continue;
    if (part === "\r\n" || part === "\n" || part === "\r") {
      steps.push({ kind: "key", key: "Return" });
    } else if (part === "\t") {
      steps.push({ kind: "key", key: "Tab" });
    } else {
      const runs = part.match(/[\x20-\x7e]+|[^\x20-\x7e]+/gu) ?? [];
      for (const run of runs) {
        if (/^[\x20-\x7e]+$/u.test(run)) {
          steps.push({ kind: "typeText", text: run });
        } else {
          steps.push({ kind: "paste", text: run });
        }
      }
    }
  }
  return steps;
}

export function wait(ms = 350): Promise<void> {
  const clamped = Math.max(0, Math.min(30_000, Number(ms) || 0));
  return new Promise((resolve) => setTimeout(resolve, clamped));
}

export async function typeSafe(app: AppTarget, text: string): Promise<void> {
  const steps = splitTypeSafeSegments(text);
  for (const step of steps) {
    if (step.kind === "key") {
      await app.pressKey(step.key);
    } else if (step.kind === "typeText") {
      await app.typeText(step.text);
    } else {
      await app.paste(step.text, { format: "text" });
    }
  }
}

export async function waitFor(
  app: AppTarget,
  matcher: LineMatcher,
  opts: WaitForOptions = {}
): Promise<{ found: boolean; index: number | null; token: string | null; ax: string }> {
  const initialDelayMs = Math.max(0, Number(opts.initialDelayMs ?? 250));
  const timeoutMs = Math.max(200, Math.min(30_000, Number(opts.timeoutMs ?? 4000)));
  const intervalMs = Math.max(150, Number(opts.intervalMs ?? 350));
  const disableDiffing = opts.disableDiffing ?? true;

  if (initialDelayMs > 0) {
    await wait(initialDelayMs);
  }

  const deadline = Date.now() + timeoutMs;
  let lastAx = "";
  while (true) {
    lastAx = await app.getAXState({ disableDiffing, emit: false, noWait: true });
    const index = findIndex(lastAx, matcher);
    if (index !== null) {
      const snap = extractSnapshotId(lastAx);
      return { found: true, index, token: snap ? `${snap}:${index}` : String(index), ax: lastAx };
    }
    if (Date.now() >= deadline) {
      return { found: false, index: null, token: null, ax: lastAx };
    }
    await wait(Math.min(intervalMs, Math.max(50, deadline - Date.now())));
  }
}

export async function ocrFind(
  app: AppTarget,
  matcher: string | RegExp,
  opts: OCROptions = {}
): Promise<{ hit: OCRItem | null; matches: OCRItem[]; ocr: OCRResult }> {
  const ocr = await app.ocr({ ...opts, emit: false });
  const pred = compileMatcher(matcher);
  const matches = ocr.items.filter((item) => pred(item.text));
  return { hit: matches[0] ?? null, matches, ocr };
}

export function createCuaExt() {
  return {
    queryAX,
    findIndex,
    findToken,
    extractSnapshotId,
    wait,
    waitFor,
    typeSafe,
    ocrFind,
  };
}
