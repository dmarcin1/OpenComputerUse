import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const BUILTIN_APP_HINTS: Record<string, string> = {
  "com.google.Chrome": [
    "- **Multi-window / Incognito / web form workflows**: PREFER `await cua.listTabs()` + `const tab = await cua.getTab({ url: '...' })` -> `tab.eval(...)` / `tab.click(...)` / `tab.hover(...)` / `tab.fill(...)`! It targets the exact background or Incognito tab via native Apple Events with ZERO focus conflict and ZERO cross-window mis-click risk.",
    "- If doing GUI clicks/screenshots across multiple Chrome windows, call `await app.listWindows()` and pin the exact window via `const win = await app.window(windowId)` so actions never drift to another Chrome window.",
    "- Address bar shortcut: pressKey('cmd+l'), then paste(url) + pressKey('Return').",
  ].join("\n"),
  "com.apple.Safari": [
    "- **Background tab DOM/JS**: PREFER `await cua.listTabs({ browser: 'Safari' })` + `const tab = await cua.getTab({ url: '...' })` for zero-conflict background tab automation.",
    "- If multiple Safari windows are open, pin via `await app.listWindows()` + `await app.window(windowId)`.",
    "- Address bar shortcut: pressKey('cmd+l'), then paste(url) + pressKey('Return').",
  ].join("\n"),
  "com.microsoft.edgemac": [
    "- PREFER `cua.listTabs()` + `cua.getTab({ url })` for zero-conflict background/InPrivate tab DOM/JS automation, or `app.listWindows()` + `app.window(id)` for GUI window pinning.",
  ].join("\n"),
  "com.brave.Browser": [
    "- PREFER `cua.listTabs()` + `cua.getTab({ url })` for zero-conflict background/Private tab DOM/JS automation, or `app.listWindows()` + `app.window(id)` for GUI window pinning.",
  ].join("\n"),
  "company.thebrowser.Browser": [
    "- PREFER `cua.listTabs()` + `cua.getTab({ url })` for zero-conflict background tab DOM/JS automation, or `app.listWindows()` + `app.window(id)` for GUI window pinning.",
  ].join("\n"),
  "com.apple.Notes": [
    "- Use paste(content, { format: 'md' }) or paste(html, { format: 'html' }) for clean rich formatting (headings, bold, bullet lists) instead of typing raw Markdown.",
    "- New note shortcut: pressKey('cmd+n').",
  ].join("\n"),
  "com.apple.iWork.Pages": [
    "- Prefer paste(html, { format: 'html' }) or paste(md, { format: 'md' }) for formatted document sections.",
    "- After pasting rich content, call getScreenshot() to verify layout visually.",
  ].join("\n"),
  "com.apple.iWork.Keynote": [
    "- Prefer paste(html, { format: 'html' }) into an active text box; verify slide fit with getScreenshot().",
  ].join("\n"),
  "com.apple.finder": [
    "- Go to Folder shortcut: pressKey('cmd+shift+g'), paste the full path, then pressKey('Return').",
    "- Prefer shell/filesystem tools over Finder UI when simply reading or moving files.",
  ].join("\n"),
  "com.microsoft.VSCode": [
    "- Command Palette: pressKey('cmd+shift+p'); Quick Open file: pressKey('cmd+p').",
    "- Prefer editor/filesystem tools when editing source files directly.",
  ].join("\n"),
  "com.apple.calculator": [
    "- Calculator accepts direct keyboard input (digits, +, -, *, /, Return, Escape to clear) in addition to clicking AX buttons.",
  ].join("\n"),
};

/**
 * Returns one-time app-specific guidance for a given bundle ID, checking user overrides
 * under ~/.opencua/app-hints/<bundleId>.md first, then built-in hints.
 */
export function getAppHint(bundleId: string): string | null {
  const customDir = path.join(
    process.env.OPEN_COMPUTER_USE_HOME?.trim() || path.join(os.homedir(), ".open-computer-use"),
    "app-hints"
  );
  const customFile = path.join(customDir, `${bundleId}.md`);
  if (fs.existsSync(customFile)) {
    try {
      const content = fs.readFileSync(customFile, "utf8").trim();
      if (content) return content;
    } catch {
      // Ignore unreadable custom hint
    }
  }
  return BUILTIN_APP_HINTS[bundleId] ?? null;
}
