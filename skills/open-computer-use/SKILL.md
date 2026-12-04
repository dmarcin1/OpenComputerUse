---
name: open-computer-use
description: Operate macOS desktop apps and browser tabs (Chrome/Safari/Edge/Brave/Arc, including Incognito & background tabs) using Open Computer Use (zero-install native Swift daemon + persistent JS REPL with cuaExt, hard windowId pinning, native Apple Events browser tab DOM/JS engine, cross-locale AXIdentifier, and local Apple Vision OCR). Use when automating macOS GUI apps, multi-window desktop workflows, or authenticated browser tabs without stealing focus.
---

# Open Computer Use (macOS Desktop & Browser Automation)

Open Computer Use runs a zero-install native macOS daemon (`open-computer-use-daemon`) exposing `AXUIElement` + `AXIdentifier`, hard multi-window `windowId` pinning, Codex-style floating Live PiP preview + curved virtual cursor, zero-conflict native Apple Events browser tab DOM/JS automation, `ScreenCaptureKit`, local Apple `Vision` OCR, `CGEvent.postToPid` + clipboard-preserving paste, and Touch ID policy protection over a single universal MCP + CLI interface.

## 0. Golden Routing Rule (Zero Focus Conflict & Zero Mis-Click)

1. **Web apps inside Chrome / Safari / Edge / Brave / Arc (especially multi-window, Incognito, or batch forms)**:
   - **ALWAYS use `cua.listTabs()` + `cua.getTab({ url })`** first!
   - Executes natively inside the exact pinned background/Incognito tab via macOS Apple Events JS (`tab.eval`, `tab.click`, `tab.hover`, `tab.fill`, `tab.waitFor`, `tab.getText`) with **0% focus conflict**, **0% cross-window mis-click risk**, and built-in filtering of hidden & `pointer-events: none` overlay clones:
     ```javascript
     const tabs = await cua.listTabs();
     const tab = await cua.getTab({ url: "console.example.com/admin", mode: "incognito" });
     const title = await tab.eval("document.title");
     await tab.hover(".more-actions-btn");           // Triggers hover-only dropdowns cleanly
     await tab.click("#editApi", { matchText: "Edit" }); // Skips pointer-events: none layers automatically
     await tab.fill("input[name='endpoint']", "192.0.2.10:8443");
     ```
   - Only fall back to desktop GUI clicks on a browser if Apple Events JS is disabled (`View -> Developer -> Allow JavaScript from Apple Events` / `显示 -> 开发者 -> 允许来自 Apple 事件的 JavaScript`) or for native OS dialogs (e.g. file pickers, browser chrome).
2. **Multi-window native macOS apps (e.g. 2+ Chrome / Finder / VS Code / Terminal windows)**:
   - **NEVER blindly click an unpinned multi-window app!** Call `await app.listWindows()` and pin the exact window via `const win = await app.window(windowId)` (or `await cua.getApp("Google Chrome", { windowId })`):
     ```javascript
     const chrome = await cua.getApp("Google Chrome");
     const wins = await chrome.listWindows();
     const target = wins.find((w) => w.title.includes("Admin Console"));
     const win = await chrome.window(target.windowId); // Hard-pinned: refuses to drift to another window!
     await win.getAXState({ disableDiffing: true });
     ```
   - Pinned window handles keep isolated AX element caches, lock ScreenCaptureKit screenshots & Live PiP onto that exact `CGWindowID`, protect the user's active window even inside the same app PID, and throw `[WINDOW_NOT_FOUND]` instead of silently clicking another window if closed.
3. **Hover-triggered menus & tooltips**:
   - Use `await app.hover(elementIndexOrPoint)` (or `await tab.hover(selector)` in browsers) instead of blind clicking.

## 1. Host-Aware Transport Routing

- **Inside Antigravity** (where shell `run_command` backgrounds after 10s):
  - Always use the **`open-computer-use` MCP `cua_js` tool** for GUI workflows. It blocks synchronously up to `timeout_ms: 120000` with zero 10s backgrounding cutoff and preserves JS bindings across turns.
  - Keep `timeout_ms` at the default (`120000`) for multi-step UI batches.
  - In long sessions, pass `save_images_only: true` on `cua_js` so screenshots are saved to disk paths instead of bloating context with inline base64 images (only omit or set `false` when visual inspection is required).
- **Inside Claude Code / Cursor / Codex / Terminal** (no 10s shell cutoff):
  - Either call MCP `cua_js` or use the fast CLI directly against the hot daemon (~100–200ms):
    ```bash
    open-computer-use js 'const apps = await cua.listApps({includeInstalled:false,emit:false}); cua.write(apps.map(a=>`${a.displayName} (${a.id})`).join("\n"));'
    ```

## 2. High-Speed Batching with Built-in `cuaExt`

Always combine **locate → act → wait → verify** inside a single `cua_js` call using pre-loaded `globalThis.cuaExt`:

```javascript
let app = await cua.getApp("com.apple.calculator");
const ax = await app.getAXState({ disableDiffing: true, emit: false });

// Locate controls cleanly across English & Chinese macOS locales
const clearIdx = cuaExt.findIndex(ax, '全部清除|清除|All Clear|Clear|^\\s*\\[\\d+\\]\\s+button\\s+"AC"');
const nineIdx  = cuaExt.findIndex(ax, /button\s+"9"/);
const mulIdx   = cuaExt.findIndex(ax, 'button "乘"|button "×"|button "Multiply"');
const sevenIdx = cuaExt.findIndex(ax, /button\s+"7"/);
const eqIdx    = cuaExt.findIndex(ax, 'button "等于"|button "="|button "Equals"');

if (clearIdx) await app.click(clearIdx);
for (const idx of [nineIdx, mulIdx, sevenIdx, eqIdx]) {
  if (idx !== null) await app.click(idx);
}
const updated = await app.getAXState({ disableDiffing: true, emit: false });
cua.write(cuaExt.queryAX(updated, "编辑字段|上个表达式|Value|Result"));
```

Available `cuaExt` helpers:
- `cuaExt.queryAX(ax, "term1|term2")` — filters large AX trees case-insensitively while preserving window and parent ancestor hierarchy.
- `cuaExt.findIndex(ax, matcher)` / `cuaExt.findToken(ax, matcher)` — returns first matching element integer index or snapshot-locked token (`"s3:21"`). Passing a token to `app.click(tok)` rejects stale indices (`[STALE_ELEMENT_TOKEN]`) if the UI shifted after a prior click!
- `await cuaExt.waitFor(app, matcher, { initialDelayMs: 250, timeoutMs: 4000, intervalMs: 350 })` — polls until a control appears and returns `{ found, index, token, ax }`.
- `await cuaExt.wait(ms)` — bounded async pause (default `350ms`) for AppKit sheet/document transitions.
- `await cuaExt.typeSafe(app, text)` — automatically routes ASCII to `typeText`, CJK/Emoji to clipboard-preserving `paste`, and `\n`/`\t` to `pressKey`.
- `await cuaExt.ocrFind(app, "Target")` — runs local Apple Vision OCR (`zh-Hans`, `en-US`, `zh-Hant`) and returns `{ hit, matches, ocr }` with window-relative logical `[hit.cx, hit.cy]` ready for `await app.click([hit.cx, hit.cy])`.

## 3. macOS & Simplified Chinese (`zh-Hans`) Reliability Rules

0. **Verify-and-Escalate Ladder (Zero-Conflict Default)**:
   - Every desktop action returns `{ ok, deliveryMode, effect: "confirmed" | "unverifiable" | "suspected_noop", detail }` verified via AX diff AND zero-copy Live PiP visual diff.
   - Default is `deliveryMode: "background"` (AX-first + window-targeted `CGEvent.postToPid` click & scroll + synthetic focus + instant focus-steal restoration), which works natively in background even on Qt/WeChat/Electron/Canvas apps without stealing focus or flashing the screen.
   - If an app exposes sparse AX nodes (`effect === "unverifiable"`), stay in background mode and verify visually via `ocr()` / `getScreenshot()`.
   - Reserve `{ deliveryMode: "foreground_transient" }` strictly as a **single-shot last resort** for a genuinely unresponsive control — **NEVER** call `foreground_transient` inside a `for` loop or scroll sweep (repeated window activation causes full-screen flickering!).
   - If an action triggers `[CONFIRMATION_REQUIRED]` (payment / transfer / permanent delete button), ask the user for explicit confirmation before retrying with `{ confirmDangerous: true }`.
1. **Prefer `id="..."` (`AXIdentifier`) over localized titles**:
   - System dialogs and AppKit views change titles across languages (`访达` vs `Finder`, `存储` vs `Save`), whereas `id="ListView"`, `id="saveAsNameTextField"`, `id="PathTextField"`, and `id="action-button-1"` remain stable across locales.
2. **Never tight-poll `cuaExt.waitFor` inside XPC Save/Open panels (`NSSavePanel`)**:
   - `openAndSavePanelService` stalls if AX is polled rapidly. Use a single `await cuaExt.wait(800)` followed by **one** `await app.getAXState({ disableDiffing: true })`.
   - For saving files cleanly, prefer `Cmd+Shift+G` inside the save dialog, wait `500ms`, paste the directory path with `app.paste(dirPath)` (note: avoid saving inside `/tmp` in sandboxed AppKit apps; prefer `$HOME/...`), press `Return`, then set filename and press `Return`.
3. **Avoid `\b` word boundaries next to CJK characters in JavaScript RegExp**:
   - `\b` only matches ASCII `\w` boundaries. Use `button "乘"` or string `|` matchers instead of `/\b乘\b/`.
4. **Use Apple Vision OCR before heavy vision screenshots**:
   - For PDFs (Preview), Canvas, charts, or custom-rendered controls lacking AX labels, call `await app.ocr()` or `await cuaExt.ocrFind(app, /pattern/)` first—it runs locally in milliseconds and gives exact logical `[cx, cy]` coordinates with minimal tokens.
   - Fall back to `await app.getScreenshot({ annotate: true })` when spatial layout or visual styling needs inspection.
5. **Text input best practices**:
   - Single-line settable inputs: `await app.setValue(idx, value)` if `[settable]` is present, otherwise `click(idx)` + `cuaExt.typeSafe(app, value)`.
   - Multiline, Chinese, or formatted content (Notes, Pages, Keynote, Mail): `await app.paste(text, { format: "text" | "md" | "html" })` (automatically restores the user's original clipboard).

## 4. Safety, Policy & Troubleshooting

- If an action returns **`[APPROVAL_REQUIRED]`**, do NOT retry in a loop or alter `~/.open-computer-use/policy.json` on your own—inform the user of the exact app name and `bundleId` so they can approve it (`open-computer-use allow add "<bundleId>"` or approve the native macOS prompt).
- Press **`Esc`** at any time (or call `cua_stop`) to immediately cancel active UI control.
- Run `cua_doctor` (MCP) or `open-computer-use doctor` (CLI) to check daemon binary, Socket, Accessibility/Screen Recording TCC permissions, and Touch ID status.
