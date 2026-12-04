export function buildReplToolDescription(browserEnabled: boolean): string {
  const cdpSection = browserEnabled
    ? `- \`let tab = await cua.createBrowserTab("chrome", url)\` — open a URL via Playwright/CDP\n`
    : "";

  return `Control native macOS desktop apps and browser tabs (Chrome/Safari/Edge/Brave/Arc, including Incognito & background tabs) in zero-conflict background mode.

Prefer purpose-built CLI tools or APIs when available; use Open Computer Use when interacting with GUI apps or authenticated browser tabs.

- Top-level \`await\` is supported and top-level bindings (\`let\`/\`const\`/\`function\`) persist across calls until \`cua_reset\`.
- **Browser Web Apps (Chrome/Safari/Edge/Brave/Arc)**: PREFER \`await cua.listTabs()\` + \`let tab = await cua.getTab({ url })\` -> \`tab.eval()\` / \`tab.click()\` / \`tab.hover()\` / \`tab.fill()\` / \`tab.waitFor()\`. Executes natively in the exact background or Incognito tab via macOS Apple Events with ZERO focus conflict and ZERO risk of clicking the wrong window!
- **Multi-Window Native Apps**: Call \`await app.listWindows()\` and pin to a specific window via \`const win = await app.window(windowId)\` (or \`cua.getApp("App", { windowId })\`) so AX reads, screenshots, PiP, and clicks stay strictly locked onto that window.
- **Batch multi-step workflows into one call**: use \`cuaExt\` helpers (\`queryAX\`, \`findIndex\`, \`waitFor\`, \`typeSafe\`, \`ocrFind\`) and \`save_images_only: true\` to minimize latency and context bloat.
- On the first call (or after \`cua_reset\`), start with one entry point:

\`\`\`javascript
await cua.getState();                              // Running/installed apps + permissions
let tabs = await cua.listTabs();                   // All open Chrome/Safari/Edge/Brave/Arc tabs (normal + incognito)
let tab = await cua.getTab({ url: "example.com" });// Pin exact background/incognito browser tab (0 focus conflict)
let app = await cua.getApp("App");                 // Bind desktop app (use app.listWindows() + app.window(id) if multi-window)
\`\`\`
${cdpSection}
Use \`cua.write(value)\` (or \`console.log\`) for extra text output and \`await cua.emitImage({ bytes, mimeType })\` for custom images.`;
}

export function buildProgressiveApiReference(browserEnabled: boolean): string {
  const cdpNote = browserEnabled
    ? `\n  createBrowserTab(browserId: string, url?: string): Promise<any>;\n  listBrowsers(opts?: { emit?: boolean }): Promise<any[]>;`
    : "";

  return `<open_computer_use_api_reference>
## Open Computer Use Persistent REPL API (macOS)

\`\`\`typescript
type Vec2 = [x: number, y: number]; // Window-relative logical coordinates matching getScreenshot() & ocr()
type ElementRef = number | string;  // Plain index (21) or snapshot-locked token ("s3:21") from cuaExt.findToken()
type Direction = "up" | "down" | "left" | "right" | "u" | "d" | "l" | "r";
type MouseButton = "left" | "right" | "middle" | "l" | "r" | "m";
type DeliveryMode = "background" | "foreground_transient" | "foreground";
interface ActionResult { ok: boolean; deliveryMode: string; effect: "confirmed" | "unverifiable" | "suspected_noop"; detail?: string | null; }

interface OCRItem { text: string; confidence: number; x: number; y: number; w: number; h: number; cx: number; cy: number; }
interface OCRResult { filepath: string; logicalWidth: number; logicalHeight: number; count: number; items: OCRItem[]; }
interface AppWindowInfo { windowId: number; title: string; bounds: { x: number; y: number; width: number; height: number }; isMain: boolean; isFocused: boolean; isMinimized: boolean; isOnScreen: boolean; subrole: string; }
interface NativeBrowserTabInfo { browser: string; bundleId: string; windowId: string; windowIndex: number; tabIndex: number; mode: "normal" | "incognito"; active: boolean; title: string; url: string; }

interface BrowserTab {
  readonly browser: string; readonly bundleId: string; readonly windowId: string; readonly tabIndex: number; readonly mode: string; readonly title: string; readonly url: string;
  getInfo(): Promise<NativeBrowserTabInfo>;
  eval<T = unknown>(jsCode: string): Promise<T>; // Executes JS synchronously inside the exact background/incognito tab (0 focus steal!)
  click(selector: string, opts?: { index?: number; matchText?: string; allowPointerEventsNone?: boolean }): Promise<{ clicked: boolean; text: string }>;
  hover(selector: string, opts?: { index?: number; matchText?: string }): Promise<{ hovered: boolean; text: string }>;
  fill(selector: string, value: string, opts?: { index?: number; matchText?: string; blur?: boolean }): Promise<{ filled: boolean; value: string }>;
  getText(selector?: string): Promise<string>;
  waitFor(selectorOrJs: string, opts?: { timeoutMs?: number; intervalMs?: number; matchText?: string; mode?: "selector" | "js" }): Promise<{ found: boolean; result: unknown }>;
  navigate(url: string): Promise<void>;
  reload(): Promise<void>;
  focus(): Promise<void>; // Explicit opt-in to bring tab to front
}

interface App {
  readonly id: string;           // Bundle ID (e.g. "com.apple.calculator")
  readonly displayName: string;
  readonly windowId: number | null; // Non-null when hard-pinned to a specific CGWindowID
  listWindows(opts?: { emit?: boolean }): Promise<AppWindowInfo[]>;
  window(windowIdOrTitle: number | string): Promise<App>; // Returns a window-pinned App handle (refuses to drift to another window!)
  getAXState(opts?: { disableDiffing?: boolean; emit?: boolean; maxNodes?: number; noWait?: boolean }): Promise<string>;
  getScreenshot(opts?: { annotate?: boolean; fullScreen?: boolean; maxWidth?: number; emit?: boolean; saveOnly?: boolean }): Promise<Uint8Array>;
  getAXStateAndScreenshot(opts?: { disableDiffing?: boolean; annotate?: boolean; emit?: boolean; saveOnly?: boolean }): Promise<{ state: string; screenshot: Uint8Array }>;
  ocr(opts?: { region?: [x: number, y: number, w: number, h: number]; languages?: string[]; fullScreen?: boolean; emit?: boolean }): Promise<OCRResult>;

  click(target: ElementRef | Vec2, opts?: { mouseButton?: MouseButton; clickCount?: number; key?: string; durationMs?: number; coordinateSpace?: "window" | "screen"; useAXPress?: boolean; background?: boolean; deliveryMode?: DeliveryMode; confirmDangerous?: boolean }): Promise<ActionResult>;
  hover(target: ElementRef | Vec2, opts?: { coordinateSpace?: "window" | "screen"; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  drag(from: Vec2, to: Vec2, opts?: { durationMs?: number; steps?: number; coordinateSpace?: "window" | "screen"; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  scroll(target: ElementRef | Vec2, direction: Direction, distance?: number | { pages?: number; pixels?: number; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  setValue(element: ElementRef, value: string, opts?: { background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  selectText(element: ElementRef, text: string, opts?: { prefix?: string; suffix?: string; selectionType?: "text" | "cursor_before" | "cursor_after"; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  performSecondaryAction(element: ElementRef, action: string, opts?: { background?: boolean; deliveryMode?: DeliveryMode; confirmDangerous?: boolean }): Promise<ActionResult>;
  paste(text: string, opts?: { format?: "text" | "md" | "html"; restoreClipboard?: boolean; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  typeText(text: string, elementOrOpts?: ElementRef | { elementIndex?: number; elementToken?: string; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
  pressKey(key: string, opts?: { durationMs?: number; background?: boolean; deliveryMode?: DeliveryMode }): Promise<ActionResult>;
}

// Built-in global cuaExt helpers (pre-loaded in every REPL session)
declare const cuaExt: {
  queryAX(axText: string, query: string | RegExp | ((line: string) => boolean), opts?: { maxMatches?: number }): string;
  findIndex(axText: string, matcher: string | RegExp | ((line: string) => boolean)): number | null;
  findToken(axText: string, matcher: string | RegExp | ((line: string) => boolean)): string | null; // Returns "s3:21" snapshot-locked token
  extractSnapshotId(axText: string): string | null;
  waitFor(app: App, matcher: string | RegExp | ((line: string) => boolean), opts?: { initialDelayMs?: number; timeoutMs?: number; intervalMs?: number }): Promise<{ found: boolean; index: number | null; token: string | null; ax: string }>;
  wait(ms?: number): Promise<void>;
  typeSafe(app: App, text: string): Promise<void>; // ASCII -> typeText, CJK/Emoji -> clipboard-preserving paste, \\n/\\t -> pressKey
  ocrFind(app: App, matcher: string | RegExp, opts?: { region?: [number, number, number, number] }): Promise<{ hit: OCRItem | null; matches: OCRItem[]; ocr: OCRResult }>;
};

declare const cua: {
  getState(opts?: { emit?: boolean }): Promise<CuaInventory>;
  listApps(opts?: { includeInstalled?: boolean; emit?: boolean }): Promise<AppInfo[]>;
  getApp(nameOrBundleIdOrPath: string, opts?: { windowId?: number; windowTitle?: string; maxNodes?: number }): Promise<App>;
  listTabs(opts?: { browser?: string; emit?: boolean }): Promise<NativeBrowserTabInfo[]>;
  getTab(query: string | { url?: string | RegExp; title?: string | RegExp; browser?: string; mode?: "normal" | "incognito"; windowId?: string | number; tabIndex?: number; strictUrl?: boolean; emit?: boolean }): Promise<BrowserTab>;
  launchApp(nameOrBundleIdOrPath: string, opts?: { activate?: boolean }): Promise<void>;
  ocrImage(imagePath: string, opts?: { region?: [number, number, number, number]; languages?: string[]; emit?: boolean }): Promise<OCRResult>;${cdpNote}
  stop(): Promise<void>;
  write(value: unknown): void;
  emitImage(img: { bytes: Uint8Array; mimeType?: string; label?: string; saveOnly?: boolean }): Promise<void>;
  rewriteDocumentation(): void;
};
\`\`\`

## Best Practices
1. **Browser Tabs First (Zero-Conflict Web Automation)**: For Chrome / Safari / Edge / Brave / Arc web apps (especially multi-window, Incognito, or batch forms), ALWAYS prefer \`await cua.listTabs()\` + \`const tab = await cua.getTab({ url })\` -> \`tab.eval()\` / \`tab.click()\` / \`tab.hover()\` / \`tab.fill()\`. It executes directly in the locked background/incognito tab with ZERO focus steal and auto-filters invisible & \`pointer-events: none\` overlays.
2. **Pin Multi-Window Native Apps**: When an app has multiple windows (e.g. Normal + Incognito Chrome, 2 Finder or VS Code windows), call \`await app.listWindows()\` and lock via \`const win = await app.window(windowId)\` before GUI clicks/screenshots — pinned handles never drift to another window.
3. **Verify-and-Escalate Ladder (Zero-Conflict Default)**: Every action returns \`{ ok, deliveryMode, effect: "confirmed" | "unverifiable" | "suspected_noop", detail }\` verified via AX diff AND zero-copy Live PiP visual diff. Actions default to \`deliveryMode: "background"\` (AX-first + window-targeted \`postToPid\` click & scroll — works natively in background even on Qt/WeChat/Electron/Canvas apps). Stay in background mode whenever possible! Reserve \`{ deliveryMode: "foreground_transient" }\` strictly as a **single-shot last resort** (NEVER put \`foreground_transient\` inside a \`for\` loop or scroll sweep, as repeated activation will flash the user's screen).
4. **Prevent Shifted-Index Mis-Clicks**: Use \`const tok = cuaExt.findToken(ax, 'id="Save"')\` (\`"s3:21"\`) and pass \`await app.click(tok)\` — stale tokens from older snapshots fail fast with \`[STALE_ELEMENT_TOKEN]\` instead of clicking a shifted button.
5. **High-Risk Safety Gate**: Destructive or payment clicks return \`[CONFIRMATION_REQUIRED]\`; ask the user first before retrying with \`{ confirmDangerous: true }\`. For PDFs/Canvas/unlabeled UIs, use \`await cuaExt.ocrFind(app, "Target")\`. Do NOT rapid-poll \`cuaExt.waitFor\` inside \`NSSavePanel\`.
</open_computer_use_api_reference>`;
}
