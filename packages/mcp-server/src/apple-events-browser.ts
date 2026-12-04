import { execFile } from "node:child_process";
import { promisify, types as utilTypes } from "node:util";
import type { NativeIPCClient } from "./ipc-client.js";
import type {
  NativeBrowserTabInfo,
  NativeTabDomOptions,
  NativeTabFillOptions,
  NativeTabQuery,
  NativeTabTarget,
  NativeTabWaitOptions,
} from "./types.js";

const execFileAsync = promisify(execFile);

export interface SupportedBrowserSpec {
  bundleId: string;
  name: string;
  family: "chromium" | "safari";
}

export const SUPPORTED_BROWSERS: SupportedBrowserSpec[] = [
  { bundleId: "com.google.Chrome", name: "Google Chrome", family: "chromium" },
  { bundleId: "com.google.Chrome.canary", name: "Google Chrome Canary", family: "chromium" },
  { bundleId: "com.microsoft.edgemac", name: "Microsoft Edge", family: "chromium" },
  { bundleId: "com.brave.Browser", name: "Brave Browser", family: "chromium" },
  { bundleId: "company.thebrowser.Browser", name: "Arc", family: "chromium" },
  { bundleId: "com.vivaldi.Vivaldi", name: "Vivaldi", family: "chromium" },
  { bundleId: "com.apple.Safari", name: "Safari", family: "safari" },
];

const BROWSER_BY_BUNDLE = new Map(SUPPORTED_BROWSERS.map((b) => [b.bundleId, b]));

async function runJxa<T>(script: string, payload: Record<string, unknown>, timeoutMs = 15_000): Promise<T> {
  try {
    const { stdout } = await execFileAsync("/usr/bin/osascript", ["-l", "JavaScript", "-e", script], {
      timeout: timeoutMs,
      maxBuffer: 16 * 1024 * 1024,
      env: {
        ...process.env,
        OCU_BROWSER_PAYLOAD: JSON.stringify(payload),
      },
    });
    const trimmed = stdout.trim();
    if (!trimmed) {
      throw new Error("Empty response from macOS browser Apple Events bridge.");
    }
    const parsed = JSON.parse(trimmed) as { ok?: boolean; data?: T; error?: string; errorCode?: string };
    if (parsed.ok === false) {
      throw formatBrowserError(parsed.error || "Unknown browser Apple Events error", payload.bundleId as string | undefined);
    }
    return parsed.data as T;
  } catch (err) {
    if (err instanceof Error && err.message.includes("[APPLE_EVENTS_JS_DISABLED]")) {
      throw err;
    }
    const errObj = err as { stderr?: unknown; message?: unknown } | null;
    const rawMsg =
      errObj && typeof errObj.stderr === "string"
        ? `${errObj.stderr.trim()} ${typeof errObj.message === "string" ? errObj.message : ""}`
        : err instanceof Error
          ? err.message
          : String(err);
    throw formatBrowserError(rawMsg, payload.bundleId as string | undefined);
  }
}

function formatBrowserError(raw: string, bundleId?: string): Error {
  const lower = raw.toLowerCase();
  const isJsDisabled =
    lower.includes("javascript through applescript is turned off") ||
    lower.includes("allow javascript from apple events") ||
    raw.includes("通过 AppleScript 执行 JavaScript") ||
    raw.includes("允许来自 Apple 事件的 JavaScript") ||
    raw.includes("已关闭");

  if (isJsDisabled) {
    const isSafari = bundleId === "com.apple.Safari";
    const guide = isSafari
      ? "Safari -> Settings -> Advanced (Show features for web developers) -> Develop -> Allow JavaScript from Apple Events (开发 -> 允许来自 Apple 事件的 JavaScript)"
      : "Chrome/Chromium Menu Bar -> View -> Developer -> Allow JavaScript from Apple Events (显示 -> 开发者 -> 允许来自 Apple 事件的 JavaScript)";
    return new Error(
      `[APPLE_EVENTS_JS_DISABLED] Browser JavaScript via Apple Events is disabled. Enable it once via: ${guide}`
    );
  }
  return new Error(raw.trim());
}

const JXA_LIST_TABS = `
ObjC.import("Foundation");
function readPayload() {
  const raw = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("OCU_BROWSER_PAYLOAD"));
  return JSON.parse(raw);
}
function run() {
  const payload = readPayload();
  const browsers = payload.browsers || [];
  const tabs = [];
  for (const b of browsers) {
    try {
      const app = Application(b.bundleId);
      if (!app.running()) continue;
      const wins = app.windows();
      for (let wi = 0; wi < wins.length; wi++) {
        const w = wins[wi];
        let wid = String(wi + 1);
        try { wid = String(w.id()); } catch {}
        let mode = "normal";
        if (b.family === "chromium") {
          try { mode = String(w.mode() || "normal"); } catch {}
        }
        let activeIdx = -1;
        let currentTabObj = null;
        if (b.family === "chromium") {
          try { activeIdx = Number(w.activeTabIndex()); } catch {}
        } else {
          try { currentTabObj = w.currentTab(); } catch {}
        }
        let wTabs = [];
        try { wTabs = w.tabs(); } catch { continue; }
        for (let ti = 0; ti < wTabs.length; ti++) {
          const t = wTabs[ti];
          let title = "";
          let url = "";
          try { title = b.family === "safari" ? String(t.name() || "") : String(t.title() || ""); } catch {}
          try { url = String(t.url() || ""); } catch {}
          let isActive = false;
          if (b.family === "chromium") {
            isActive = (ti + 1) === activeIdx;
          } else if (currentTabObj) {
            try { isActive = (String(currentTabObj.url() || "") === url && String(currentTabObj.name() || "") === title); } catch {}
          }
          tabs.push({
            browser: b.name,
            bundleId: b.bundleId,
            family: b.family,
            windowId: wid,
            windowIndex: wi + 1,
            tabIndex: ti + 1,
            mode: mode,
            active: isActive,
            title: title,
            url: url
          });
        }
      }
    } catch (e) {
      // Skip inaccessible browser windows gracefully
    }
  }
  return JSON.stringify({ ok: true, data: tabs });
}
`;

const JXA_TAB_ACTION = `
ObjC.import("Foundation");
function readPayload() {
  const raw = ObjC.unwrap($.NSProcessInfo.processInfo.environment.objectForKey("OCU_BROWSER_PAYLOAD"));
  return JSON.parse(raw);
}
function matchUrl(url, expected) {
  if (!expected) return true;
  return String(url || "").toLowerCase().indexOf(String(expected).toLowerCase()) !== -1;
}
function run() {
  const p = readPayload();
  const app = Application(p.bundleId);
  if (!app.running()) {
    return JSON.stringify({ ok: false, error: "Browser '" + p.bundleId + "' is not running." });
  }

  const wins = app.windows();
  let targetWin = null;
  let targetWinIndex = -1;
  let targetTab = null;
  let targetTabIndex = -1;

  function findTabInWindow(w, wi) {
    let tabs = [];
    try { tabs = w.tabs(); } catch { return null; }
    // 1. Check exact tabIndex first
    if (p.tabIndex && p.tabIndex >= 1 && p.tabIndex <= tabs.length) {
      const candidate = tabs[p.tabIndex - 1];
      let cUrl = "";
      try { cUrl = String(candidate.url() || ""); } catch {}
      if (!p.expectedUrl || matchUrl(cUrl, p.expectedUrl)) {
        return { w, wi, tab: candidate, ti: p.tabIndex };
      }
    }
    // 2. Auto-relocate inside the SAME window if tab index shifted
    if (p.expectedUrl) {
      for (let ti = 0; ti < tabs.length; ti++) {
        let cUrl = "";
        try { cUrl = String(tabs[ti].url() || ""); } catch {}
        if (matchUrl(cUrl, p.expectedUrl)) {
          return { w, wi, tab: tabs[ti], ti: ti + 1 };
        }
      }
    }
    return null;
  }

  // First try exact pinned windowId
  for (let wi = 0; wi < wins.length; wi++) {
    let wid = String(wi + 1);
    try { wid = String(wins[wi].id()); } catch {}
    if (String(wid) === String(p.windowId)) {
      const hit = findTabInWindow(wins[wi], wi + 1);
      if (hit) {
        targetWin = hit.w;
        targetWinIndex = hit.wi;
        targetTab = hit.tab;
        targetTabIndex = hit.ti;
      }
      break;
    }
  }

  // If pinned window was closed or tab moved to another window, only relocate when expectedUrl is specific
  if (!targetTab && p.expectedUrl && p.allowCrossWindowRelocate) {
    for (let wi = 0; wi < wins.length; wi++) {
      const hit = findTabInWindow(wins[wi], wi + 1);
      if (hit) {
        targetWin = hit.w;
        targetWinIndex = hit.wi;
        targetTab = hit.tab;
        targetTabIndex = hit.ti;
        break;
      }
    }
  }

  if (!targetTab || !targetWin) {
    return JSON.stringify({
      ok: false,
      error: "[TAB_NOT_FOUND] Pinned browser tab (window=" + p.windowId + ", tab=" + p.tabIndex + (p.expectedUrl ? ", url~=" + p.expectedUrl : "") + ") no longer exists or navigated away. Refusing to execute on another tab — call cua.listTabs() / cua.getTab() to re-bind."
    });
  }

  let resolvedWid = String(targetWinIndex);
  try { resolvedWid = String(targetWin.id()); } catch {}
  let mode = "normal";
  if (p.family === "chromium") {
    try { mode = String(targetWin.mode() || "normal"); } catch {}
  }

  function snapshotTab() {
    let title = "";
    let url = "";
    try { title = p.family === "safari" ? String(targetTab.name() || "") : String(targetTab.title() || ""); } catch {}
    try { url = String(targetTab.url() || ""); } catch {}
    let active = false;
    if (p.family === "chromium") {
      try { active = Number(targetWin.activeTabIndex()) === targetTabIndex; } catch {}
    } else {
      try { active = String(targetWin.currentTab().url() || "") === url; } catch {}
    }
    return {
      browser: p.browserName,
      bundleId: p.bundleId,
      family: p.family,
      windowId: resolvedWid,
      windowIndex: targetWinIndex,
      tabIndex: targetTabIndex,
      mode: mode,
      active: active,
      title: title,
      url: url
    };
  }

  try {
    if (p.op === "info") {
      return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: null } });
    }
    if (p.op === "navigate") {
      targetTab.url = String(p.url);
      return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: true } });
    }
    if (p.op === "reload") {
      if (p.family === "chromium") {
        targetTab.reload();
      } else {
        app.doJavaScript("location.reload()", { in: targetTab });
      }
      return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: true } });
    }
    if (p.op === "focus") {
      if (p.family === "chromium") {
        targetWin.activeTabIndex = targetTabIndex;
        targetWin.index = 1;
      } else {
        targetWin.currentTab = targetTab;
        targetWin.index = 1;
      }
      app.activate();
      return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: true } });
    }
    if (p.op === "eval") {
      const wrapped = "(function(){ try { const __r = (function(){ " + p.js + " })(); return JSON.stringify({ __ok: true, value: __r === undefined ? null : __r }); } catch (e) { return JSON.stringify({ __ok: false, error: String(e && e.stack ? e.stack : e) }); } })()";
      let rawOut;
      if (p.family === "safari") {
        rawOut = app.doJavaScript(wrapped, { in: targetTab });
      } else {
        rawOut = targetTab.execute({ javascript: wrapped });
      }
      if (rawOut === undefined || rawOut === null || rawOut === "") {
        return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: null } });
      }
      let parsedOut = null;
      try {
        parsedOut = JSON.parse(String(rawOut));
      } catch {
        return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: String(rawOut) } });
      }
      if (parsedOut && parsedOut.__ok === false) {
        return JSON.stringify({ ok: false, error: "Page JS error: " + parsedOut.error });
      }
      return JSON.stringify({ ok: true, data: { tab: snapshotTab(), value: parsedOut ? parsedOut.value : null } });
    }
    return JSON.stringify({ ok: false, error: "Unknown tab op: " + p.op });
  } catch (err) {
    return JSON.stringify({ ok: false, error: String(err) });
  }
}
`;

/**
 * Shared in-page helper injected into DOM methods (click / hover / fill / getText / waitFor).
 * Automatically filters out invisible elements and `pointer-events: none` overlay clones.
 */
const PAGE_FIND_VISIBLE_HELPER = `
function __ocuFindElements(selector, opts) {
  const allowNoPtr = Boolean(opts && opts.allowPointerEventsNone);
  const matchText = opts && opts.matchText ? String(opts.matchText).trim() : "";
  const nodes = Array.from(document.querySelectorAll(selector));
  const out = [];
  for (const el of nodes) {
    const cs = window.getComputedStyle(el);
    if (!cs || cs.display === "none" || cs.visibility === "hidden" || parseFloat(cs.opacity || "1") <= 0.01) continue;
    if (!allowNoPtr && cs.pointerEvents === "none") continue;
    const rect = el.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) continue;
    if (matchText) {
      const txt = String(el.innerText || el.textContent || el.value || el.getAttribute("aria-label") || el.getAttribute("placeholder") || "").trim();
      if (!txt.includes(matchText)) continue;
    }
    out.push(el);
  }
  return out;
}
`;

export function normalizeJsBody(code: string): string {
  const trimmed = code.trim();
  if (!trimmed) return "return null;";
  // If code looks like a statement block (contains explicit return or semicolons/declarations), keep as body
  if (
    /\breturn\b/.test(trimmed) ||
    /^(const|let|var|for|while|if|switch|try|function|class)\b/.test(trimmed) ||
    trimmed.includes(";")
  ) {
    return trimmed;
  }
  return `return (${trimmed});`;
}

export class AppleEventsBrowserBridge {
  private readonly ipc: NativeIPCClient;

  constructor(ipc: NativeIPCClient) {
    this.ipc = ipc;
  }

  async listTabs(opts?: { browser?: string }): Promise<NativeBrowserTabInfo[]> {
    const runningApps = await this.ipc.listApps(false);
    const runningSet = new Set(runningApps.filter((a) => a.isRunning).map((a) => a.id));

    const filter = opts?.browser?.trim().toLowerCase();
    const candidates = SUPPORTED_BROWSERS.filter((b) => {
      if (!runningSet.has(b.bundleId)) return false;
      if (!filter) return true;
      return b.bundleId.toLowerCase().includes(filter) || b.name.toLowerCase().includes(filter);
    });

    if (candidates.length === 0) {
      return [];
    }

    return runJxa<NativeBrowserTabInfo[]>(JXA_LIST_TABS, { browsers: candidates });
  }

  async getTab(query: string | NativeTabQuery): Promise<NativeTabTarget> {
    const q: NativeTabQuery = typeof query === "string" ? { url: query } : query;
    const tabs = await this.listTabs({ browser: q.browser });

    const matchesText = (value: string, matcher?: string | RegExp): boolean => {
      if (!matcher) return true;
      if (matcher instanceof RegExp || utilTypes.isRegExp(matcher)) {
        const rx = matcher as RegExp;
        if (rx.global || rx.sticky) rx.lastIndex = 0;
        return rx.test(value);
      }
      return value.toLowerCase().includes(matcher.toLowerCase());
    };

    const matched = tabs.filter((t) => {
      if (q.windowId !== undefined && String(t.windowId) !== String(q.windowId)) return false;
      if (q.tabIndex !== undefined && t.tabIndex !== q.tabIndex) return false;
      if (q.mode && t.mode.toLowerCase() !== q.mode.toLowerCase()) return false;
      if (!matchesText(t.url, q.url)) return false;
      if (!matchesText(t.title, q.title)) return false;
      return true;
    });

    if (matched.length === 0) {
      const sample = tabs
        .slice(0, 12)
        .map((t) => `[${t.browser} win=${t.windowId} tab=${t.tabIndex} ${t.mode}] "${t.title}" ${t.url}`)
        .join("\n");
      throw new Error(
        `No matching browser tab found for ${JSON.stringify(q)}. Open tabs (${tabs.length}):\n${sample || "(none)"}`
      );
    }

    // Prefer active tab when multiple tabs match the same filter
    const chosen = matched.find((t) => t.active) ?? matched[0];
    await this.ipc.authorizeApp(chosen.bundleId);

    const expectedUrl =
      q.strictUrl === false
        ? undefined
        : typeof q.url === "string" && q.url.trim()
          ? q.url.trim()
          : extractUrlAnchor(chosen.url);

    return this.createTabHandle(chosen, expectedUrl);
  }

  private createTabHandle(initial: NativeBrowserTabInfo, expectedUrl?: string): NativeTabTarget {
    let state: NativeBrowserTabInfo = { ...initial };
    const spec = BROWSER_BY_BUNDLE.get(state.bundleId) ?? {
      bundleId: state.bundleId,
      name: state.browser,
      family: state.family,
    };

    const callTab = async <T = unknown>(
      op: "info" | "eval" | "navigate" | "reload" | "focus",
      extra: Record<string, unknown> = {},
      strict = true
    ): Promise<T> => {
      await this.ipc.authorizeApp(state.bundleId);
      const res = await runJxa<{ tab: NativeBrowserTabInfo; value: T }>(JXA_TAB_ACTION, {
        op,
        bundleId: state.bundleId,
        browserName: spec.name,
        family: spec.family,
        windowId: state.windowId,
        tabIndex: state.tabIndex,
        expectedUrl: strict ? expectedUrl : undefined,
        allowCrossWindowRelocate: Boolean(expectedUrl),
        ...extra,
      });
      if (res?.tab) {
        state = res.tab;
      }
      return res.value;
    };

    const handle: NativeTabTarget = {
      get browser() {
        return state.browser;
      },
      get bundleId() {
        return state.bundleId;
      },
      get windowId() {
        return state.windowId;
      },
      get tabIndex() {
        return state.tabIndex;
      },
      get mode() {
        return state.mode;
      },
      get title() {
        return state.title;
      },
      get url() {
        return state.url;
      },

      async getInfo(): Promise<NativeBrowserTabInfo> {
        await callTab("info");
        return { ...state };
      },

      async eval<T = unknown>(jsCode: string): Promise<T> {
        return callTab<T>("eval", { js: normalizeJsBody(jsCode) });
      },

      async click(selector: string, opts?: NativeTabDomOptions): Promise<{ clicked: boolean; text: string }> {
        const js = `
          ${PAGE_FIND_VISIBLE_HELPER}
          const matches = __ocuFindElements(${JSON.stringify(selector)}, ${JSON.stringify(opts ?? {})});
          const idx = ${opts?.index ?? 0};
          const el = matches[idx];
          if (!el) throw new Error("No visible interactive element matched selector: " + ${JSON.stringify(selector)} + " (count=" + matches.length + ")");
          el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
          el.dispatchEvent(new MouseEvent("mouseover", { bubbles: true, cancelable: true }));
          el.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true }));
          el.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true }));
          el.click();
          return { clicked: true, text: String(el.innerText || el.textContent || el.value || "").trim().slice(0, 120) };
        `;
        return callTab("eval", { js });
      },

      async hover(selector: string, opts?: NativeTabDomOptions): Promise<{ hovered: boolean; text: string }> {
        const js = `
          ${PAGE_FIND_VISIBLE_HELPER}
          const matches = __ocuFindElements(${JSON.stringify(selector)}, ${JSON.stringify(opts ?? {})});
          const idx = ${opts?.index ?? 0};
          const el = matches[idx];
          if (!el) throw new Error("No visible element matched selector to hover: " + ${JSON.stringify(selector)});
          el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
          for (const type of ["pointerenter", "mouseenter", "mouseover", "mousemove"]) {
            el.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true }));
          }
          return { hovered: true, text: String(el.innerText || el.textContent || "").trim().slice(0, 120) };
        `;
        return callTab("eval", { js });
      },

      async fill(selector: string, value: string, opts?: NativeTabFillOptions): Promise<{ filled: boolean; value: string }> {
        const js = `
          ${PAGE_FIND_VISIBLE_HELPER}
          const matches = __ocuFindElements(${JSON.stringify(selector)}, ${JSON.stringify(opts ?? {})});
          const idx = ${opts?.index ?? 0};
          const el = matches[idx];
          if (!el) throw new Error("No visible input matched selector: " + ${JSON.stringify(selector)});
          el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
          el.focus();
          const val = ${JSON.stringify(value)};
          if (el.isContentEditable) {
            el.textContent = val;
            el.dispatchEvent(new Event("input", { bubbles: true }));
            el.dispatchEvent(new Event("change", { bubbles: true }));
          } else {
            const proto = el.tagName === "TEXTAREA" ? window.HTMLTextAreaElement.prototype : window.HTMLInputElement.prototype;
            const setter = Object.getOwnPropertyDescriptor(proto, "value")?.set;
            if (setter) setter.call(el, val);
            else el.value = val;
            el.dispatchEvent(new Event("input", { bubbles: true }));
            el.dispatchEvent(new Event("change", { bubbles: true }));
          }
          if (${opts?.blur ? "true" : "false"}) el.blur();
          return { filled: true, value: String(el.isContentEditable ? el.textContent : el.value) };
        `;
        return callTab("eval", { js });
      },

      async getText(selector?: string): Promise<string> {
        const js = selector
          ? `
            ${PAGE_FIND_VISIBLE_HELPER}
            const matches = __ocuFindElements(${JSON.stringify(selector)}, { allowPointerEventsNone: true });
            return matches.map(e => String(e.innerText || e.textContent || "").trim()).filter(Boolean).join("\\n");
          `
          : `return String(document.body ? document.body.innerText : "").trim();`;
        return callTab<string>("eval", { js });
      },

      async waitFor(selectorOrPredicate: string, opts?: NativeTabWaitOptions): Promise<{ found: boolean; result: unknown }> {
        const timeoutMs = opts?.timeoutMs ?? 10_000;
        const intervalMs = Math.max(120, opts?.intervalMs ?? 300);
        const deadline = Date.now() + timeoutMs;
        const isJsExpr = opts?.mode === "js";

        while (Date.now() < deadline) {
          const js = isJsExpr
            ? normalizeJsBody(selectorOrPredicate)
            : `
              ${PAGE_FIND_VISIBLE_HELPER}
              const matches = __ocuFindElements(${JSON.stringify(selectorOrPredicate)}, ${JSON.stringify(opts ?? {})});
              return matches.length > 0 ? { count: matches.length, text: String(matches[0].innerText || matches[0].textContent || "").trim().slice(0, 120) } : null;
            `;
          const val = await callTab("eval", { js });
          if (val) {
            return { found: true, result: val };
          }
          await new Promise((r) => setTimeout(r, intervalMs));
        }
        return { found: false, result: null };
      },

      async navigate(url: string): Promise<void> {
        await callTab("navigate", { url }, false);
      },

      async reload(): Promise<void> {
        await callTab("reload");
      },

      async focus(): Promise<void> {
        await callTab("focus");
      },
    };

    return handle;
  }
}

function extractUrlAnchor(url: string): string | undefined {
  try {
    const parsed = new URL(url);
    if (parsed.protocol === "http:" || parsed.protocol === "https:") {
      return `${parsed.origin}${parsed.pathname}`;
    }
  } catch {
    // Non-standard URL (chrome://, about:, etc.)
  }
  return url ? url.slice(0, 80) : undefined;
}
