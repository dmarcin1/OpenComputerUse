import fs from "node:fs/promises";
import { getAppHint } from "./app-hints.js";
import { AppleEventsBrowserBridge } from "./apple-events-browser.js";
import type { OptionalBrowserAdapter } from "./browser-adapter.js";
import { buildProgressiveApiReference } from "./docs.js";
import type { NativeIPCClient } from "./ipc-client.js";
import type { ReplRuntimeHost } from "./repl-engine.js";
import type {
  ActionResult,
  AppInfo,
  AppTarget,
  AppWindowInfo,
  BrowserInfo,
  ClickOptions,
  CuaInventory,
  DeliveryMode,
  Direction,
  DragOptions,
  ElementRef,
  HoverOptions,
  NativeBrowserTabInfo,
  NativeTabQuery,
  NativeTabTarget,
  OCROptions,
  OCRResult,
  ObservationOptions,
  PasteOptions,
  PressKeyOptions,
  ScreenshotMetadata,
  ScreenshotOptions,
  ScrollOptions,
  SelectTextOptions,
  StateOptions,
  TabTarget,
  TypeTextOptions,
  Vec2,
} from "./types.js";

export interface CuaSdkOptions {
  ipc: NativeIPCClient;
  host: ReplRuntimeHost;
  browserAdapter?: OptionalBrowserAdapter;
}

export function createCuaApi(options: CuaSdkOptions) {
  const { ipc, host, browserAdapter } = options;
  const nativeBrowser = new AppleEventsBrowserBridge(ipc);
  const browserEnabled = Boolean(browserAdapter);
  let docsEmitted = false;
  const shownAppHints = new Set<string>();

  function emitDocsOnce(): void {
    if (docsEmitted) return;
    docsEmitted = true;
    host.writeSystem(buildProgressiveApiReference(browserEnabled));
  }

  function formatAppStateWithHint(bundleId: string, rawText: string, observedUrl: string | null): string {
    const parts: string[] = [];
    if (!shownAppHints.has(bundleId)) {
      shownAppHints.add(bundleId);
      const hint = getAppHint(bundleId);
      if (hint) {
        parts.push(`<app_hints bundle="${bundleId}">\n${hint}\n</app_hints>`);
      }
    }
    if (observedUrl && !rawText.includes(`# URL: ${observedUrl}`)) {
      parts.push(`# URL: ${observedUrl}`);
    }
    parts.push(rawText);
    return parts.join("\n");
  }

  async function readScreenshotBytes(meta: ScreenshotMetadata): Promise<Uint8Array> {
    const buf = await fs.readFile(meta.filepath);
    return new Uint8Array(buf);
  }

  function formatOCR(label: string, res: OCRResult): string {
    const lines = [
      `# Vision OCR: ${label} (${Math.round(res.logicalWidth)}x${Math.round(res.logicalHeight)} logical px, ${res.count} text items)`,
      ...res.items.map(
        (it) => `- "${it.text}" @ center=[${it.cx}, ${it.cy}] box=[${it.x},${it.y},${it.w}x${it.h}] conf=${it.confidence}`
      ),
    ];
    return lines.join("\n");
  }

  function assignTargetRef(action: Record<string, unknown>, target: ElementRef | Vec2): void {
    if (Array.isArray(target)) {
      action.x = target[0];
      action.y = target[1];
    } else if (typeof target === "string") {
      if (/^\d+$/u.test(target.trim())) {
        action.elementIndex = Number(target.trim());
      } else {
        action.elementToken = target.trim();
      }
    } else {
      action.elementIndex = target;
    }
  }

  function bindApp(bundleId: string, displayName: string, pinnedWindowId?: number): AppTarget {
    const wid = pinnedWindowId && pinnedWindowId > 0 ? pinnedWindowId : undefined;
    const handle: AppTarget & { __opencuaHandle: true } = {
      __opencuaHandle: true,
      id: bundleId,
      displayName,
      windowId: wid ?? null,

      async listWindows(opts?: ObservationOptions): Promise<AppWindowInfo[]> {
        const res = await ipc.listWindows(bundleId);
        if (opts?.emit !== false) {
          const lines = [
            `# Windows of ${res.displayName} (${res.app}): ${res.count}`,
            ...res.windows.map(
              (w) =>
                `- #${w.windowId} "${w.title}" (${Math.round(w.bounds.width)}x${Math.round(w.bounds.height)} @ ${Math.round(w.bounds.x)},${Math.round(w.bounds.y)})${w.isFocused ? " [focused]" : ""}${w.isMain ? " [main]" : ""}${w.isMinimized ? " [minimized]" : ""}`
            ),
          ];
          host.write(lines.join("\n"));
        }
        return res.windows;
      },

      async window(windowIdOrTitle: number | string): Promise<AppTarget> {
        let resolvedWid: number;
        if (typeof windowIdOrTitle === "number") {
          resolvedWid = windowIdOrTitle;
          const res = await ipc.getAppState({
            app: bundleId,
            windowId: resolvedWid,
            disableDiff: true,
            includeScreenshot: false,
          });
          host.write(formatAppStateWithHint(res.app, res.text, res.observedUrl));
        } else {
          const res = await ipc.getAppState({
            app: bundleId,
            windowTitle: windowIdOrTitle,
            disableDiff: true,
            includeScreenshot: false,
          });
          if (!res.windowId) {
            throw new Error(`Could not resolve numeric windowId for "${windowIdOrTitle}" in ${displayName}.`);
          }
          resolvedWid = res.windowId;
          host.write(formatAppStateWithHint(res.app, res.text, res.observedUrl));
        }
        return bindApp(bundleId, displayName, resolvedWid);
      },

      async getAXState(opts?: StateOptions): Promise<string> {
        const res = await ipc.getAppState({
          app: bundleId,
          windowId: wid,
          disableDiff: opts?.disableDiffing ?? false,
          includeScreenshot: false,
          maxNodes: opts?.maxNodes,
          noWait: opts?.noWait,
        });
        const formatted = formatAppStateWithHint(res.app, res.text, res.observedUrl);
        if (opts?.emit !== false) {
          host.write(formatted);
        }
        return formatted;
      },

      async getScreenshot(opts?: ScreenshotOptions): Promise<Uint8Array> {
        const meta = await ipc.getScreenshot({
          app: bundleId,
          windowId: wid,
          annotate: opts?.annotate ?? false,
          fullScreen: opts?.fullScreen ?? false,
          maxWidth: opts?.maxWidth,
          noWait: opts?.noWait,
        });
        const bytes = await readScreenshotBytes(meta);
        if (opts?.emit !== false) {
          host.write(
            `# Screenshot: ${displayName}${wid ? ` #${wid}` : ""} (${Math.round(meta.logicalWidth)}x${Math.round(meta.logicalHeight)} logical px, window origin ${Math.round(meta.originX)},${Math.round(meta.originY)})${opts?.annotate ? " [annotated]" : ""}`
          );
          await host.emitImage({
            bytes,
            mimeType: meta.mimeType,
            label: wid ? `${displayName} #${wid}` : displayName,
            filepath: meta.filepath,
            saveOnly: opts?.saveOnly,
          });
        }
        return bytes;
      },

      async getAXStateAndScreenshot(opts?: StateOptions & ScreenshotOptions) {
        const res = await ipc.getAppState({
          app: bundleId,
          windowId: wid,
          disableDiff: opts?.disableDiffing ?? false,
          includeScreenshot: true,
          annotate: opts?.annotate ?? false,
          maxNodes: opts?.maxNodes,
          noWait: opts?.noWait,
        });
        if (!res.screenshot) {
          throw new Error(`Screenshot was not returned for ${displayName}`);
        }
        const formatted = formatAppStateWithHint(res.app, res.text, res.observedUrl);
        const bytes = await readScreenshotBytes(res.screenshot);
        if (opts?.emit !== false) {
          host.write(formatted);
          host.write(
            `# Screenshot: ${displayName}${wid ? ` #${wid}` : ""} (${Math.round(res.screenshot.logicalWidth)}x${Math.round(res.screenshot.logicalHeight)} logical px)`
          );
          await host.emitImage({
            bytes,
            mimeType: res.screenshot.mimeType,
            label: wid ? `${displayName} #${wid}` : displayName,
            filepath: res.screenshot.filepath,
            saveOnly: opts?.saveOnly,
          });
        }
        return { state: formatted, screenshot: bytes, metadata: res.screenshot };
      },

      async ocr(opts?: OCROptions): Promise<OCRResult> {
        const res = await ipc.ocr({
          app: bundleId,
          windowId: wid,
          region: opts?.region,
          languages: opts?.languages,
          fullScreen: opts?.fullScreen,
          noWait: opts?.noWait,
        });
        if (opts?.emit !== false) {
          host.write(formatOCR(wid ? `${displayName} #${wid}` : displayName, res));
        }
        return res;
      },

      async click(target: ElementRef | Vec2, opts?: ClickOptions): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "click",
          mouseButton: opts?.mouseButton ?? "left",
          clickCount: opts?.clickCount ?? 1,
          key: opts?.key,
          durationMs: opts?.durationMs,
          coordinateSpace: opts?.coordinateSpace ?? "window",
          ...(opts?.useAXPress !== undefined ? { useAXPress: opts.useAXPress } : {}),
          background: opts?.background ?? true,
          ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
          ...(opts?.confirmDangerous ? { confirmDangerous: true } : {}),
        };
        assignTargetRef(action, target);
        return ipc.performAction(bundleId, action, wid);
      },

      async hover(target: ElementRef | Vec2, opts?: HoverOptions): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "hover",
          coordinateSpace: opts?.coordinateSpace ?? "window",
          background: opts?.background ?? true,
          ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
        };
        assignTargetRef(action, target);
        return ipc.performAction(bundleId, action, wid);
      },

      async drag(from: Vec2, to: Vec2, opts?: DragOptions): Promise<ActionResult> {
        return ipc.performAction(
          bundleId,
          {
            type: "drag",
            fromX: from[0],
            fromY: from[1],
            toX: to[0],
            toY: to[1],
            durationMs: opts?.durationMs,
            steps: opts?.steps,
            coordinateSpace: opts?.coordinateSpace ?? "window",
            background: opts?.background ?? true,
            ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
          },
          wid
        );
      },

      async scroll(
        target: ElementRef | Vec2,
        direction: Direction,
        distance?: number | ScrollOptions
      ): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "scroll",
          direction,
          background: true,
        };
        assignTargetRef(action, target);
        if (typeof distance === "number") {
          action.pages = distance;
        } else if (distance && typeof distance === "object") {
          if (distance.pages !== undefined) action.pages = distance.pages;
          if (distance.pixels !== undefined) action.pixels = distance.pixels;
          if (distance.coordinateSpace !== undefined) action.coordinateSpace = distance.coordinateSpace;
          if (distance.background !== undefined) action.background = distance.background;
          if (distance.deliveryMode !== undefined) action.deliveryMode = distance.deliveryMode;
        }
        return ipc.performAction(bundleId, action, wid);
      },

      async setValue(
        element: ElementRef,
        value: string,
        opts?: { background?: boolean; deliveryMode?: DeliveryMode }
      ): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "setValue",
          value,
          background: opts?.background ?? true,
          ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
        };
        assignTargetRef(action, element);
        return ipc.performAction(bundleId, action, wid);
      },

      async selectText(element: ElementRef, text: string, opts?: SelectTextOptions): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "selectText",
          text,
          prefix: opts?.prefix,
          suffix: opts?.suffix,
          selectionType: opts?.selectionType ?? "text",
          background: opts?.background ?? true,
          ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
        };
        assignTargetRef(action, element);
        return ipc.performAction(bundleId, action, wid);
      },

      async performSecondaryAction(
        element: ElementRef,
        actName: string,
        opts?: { background?: boolean; deliveryMode?: DeliveryMode; confirmDangerous?: boolean }
      ): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "performSecondaryAction",
          action: actName,
          background: opts?.background ?? true,
          ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
          ...(opts?.confirmDangerous ? { confirmDangerous: true } : {}),
        };
        assignTargetRef(action, element);
        return ipc.performAction(bundleId, action, wid);
      },

      async paste(text: string, opts?: PasteOptions): Promise<ActionResult> {
        return ipc.performAction(
          bundleId,
          {
            type: "paste",
            text,
            format: opts?.format ?? "text",
            restoreClipboard: opts?.restoreClipboard ?? true,
            background: opts?.background ?? true,
            ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
          },
          wid
        );
      },

      async typeText(text: string, elementOrOpts?: ElementRef | TypeTextOptions): Promise<ActionResult> {
        const action: Record<string, unknown> = {
          type: "typeText",
          text,
          background: true,
        };
        if (typeof elementOrOpts === "number" || typeof elementOrOpts === "string") {
          assignTargetRef(action, elementOrOpts);
        } else if (elementOrOpts && typeof elementOrOpts === "object") {
          if (elementOrOpts.elementIndex !== undefined) action.elementIndex = elementOrOpts.elementIndex;
          if (elementOrOpts.elementToken !== undefined) action.elementToken = elementOrOpts.elementToken;
          if (elementOrOpts.background !== undefined) action.background = elementOrOpts.background;
          if (elementOrOpts.deliveryMode !== undefined) action.deliveryMode = elementOrOpts.deliveryMode;
        }
        return ipc.performAction(bundleId, action, wid);
      },

      async pressKey(key: string, opts?: PressKeyOptions): Promise<ActionResult> {
        return ipc.performAction(
          bundleId,
          {
            type: "pressKey",
            key,
            durationMs: opts?.durationMs,
            background: opts?.background ?? true,
            ...(opts?.deliveryMode ? { deliveryMode: opts.deliveryMode } : {}),
          },
          wid
        );
      },
    };
    return handle;
  }

  const cua = {
    computer: {
      target: "mac" as const,
      async launch_app(input: { app: string; activate?: boolean }): Promise<void> {
        await ipc.launchApp(input.app, input.activate ?? false);
      },
    },

    async getState(opts?: ObservationOptions): Promise<CuaInventory> {
      emitDocsOnce();
      const errors: string[] = [];
      const [ping, apps] = await Promise.all([ipc.ping(), ipc.listApps(true)]);

      let browsers: BrowserInfo[] = [];
      if (browserAdapter) {
        try {
          browsers = await browserAdapter.listBrowsers();
        } catch (err) {
          errors.push(`browser: ${err instanceof Error ? err.message : String(err)}`);
        }
      }

      const inventory: CuaInventory = {
        apps,
        browsers,
        permissions: ping.permissions,
        ...(errors.length > 0 ? { errors } : {}),
      };

      if (opts?.emit !== false) {
        const running = apps.filter((a) => a.isRunning);
        const lines: string[] = [
          `# Open Computer Use Inventory (Accessibility=${ping.permissions.accessibility ? "OK" : "MISSING"}, ScreenRecording=${ping.permissions.screenRecording ? "OK" : "MISSING"}, Policy=${ping.policyMode})`,
          `## Running Apps (${running.length}):`,
          ...running.map((a) => {
            const wins = a.windows
              .map((w) => `"${w.title}"`)
              .filter((t) => t !== '""')
              .join(", ");
            return `- ${a.displayName} (${a.id})${a.isFrontmost ? " [frontmost]" : ""}${wins ? ` — windows: ${wins}` : ""}`;
          }),
          `## Installed Apps (not running): ${apps.length - running.length} (call cua.listApps() for full list, or cua.getApp("Name") to launch automatically)`,
        ];
        if (browsers.length > 0) {
          lines.push(`## Connected Browsers (${browsers.length}):`);
          for (const b of browsers) {
            lines.push(`- ${b.name} (${b.id}): ${b.tabs.length} tabs`);
            for (const t of b.tabs.slice(0, 15)) {
              lines.push(`    [${t.id}] "${t.title}" ${t.url}`);
            }
          }
        }
        if (errors.length > 0) {
          lines.push(`## Notes: ${errors.join("; ")}`);
        }
        host.write(lines.join("\n"));
      }
      return inventory;
    },

    async initialize(opts?: ObservationOptions): Promise<CuaInventory> {
      return cua.getState(opts);
    },

    async listApps(opts?: { includeInstalled?: boolean; emit?: boolean }): Promise<AppInfo[]> {
      emitDocsOnce();
      const apps = await ipc.listApps(opts?.includeInstalled ?? true);
      if (opts?.emit !== false) {
        const summary = apps
          .map((a) => `${a.isRunning ? "[running]" : "[installed]"} ${a.displayName} (${a.id})`)
          .join("\n");
        host.write(summary);
      }
      return apps;
    },

    async launchApp(app: string, opts?: { activate?: boolean }): Promise<void> {
      emitDocsOnce();
      await ipc.launchApp(app, opts?.activate ?? false);
    },

    async getApp(
      target: string,
      opts?: { windowId?: number; windowTitle?: string; maxNodes?: number }
    ): Promise<AppTarget> {
      if (typeof target !== "string" || !target.trim()) {
        throw new Error("cua.getApp() requires a non-empty app name, bundle ID, or .app path.");
      }
      emitDocsOnce();
      const res = await ipc.getAppState({
        app: target,
        windowId: opts?.windowId,
        windowTitle: opts?.windowTitle,
        maxNodes: opts?.maxNodes,
        disableDiff: true,
        includeScreenshot: false,
      });
      const formatted = formatAppStateWithHint(res.app, res.text, res.observedUrl);
      host.write(formatted);
      const pinnedWid =
        opts?.windowId ?? (opts?.windowTitle && res.windowId ? res.windowId : undefined);
      return bindApp(res.app, res.displayName, pinnedWid);
    },

    async listTabs(opts?: { browser?: string; emit?: boolean }): Promise<NativeBrowserTabInfo[]> {
      emitDocsOnce();
      const tabs = await nativeBrowser.listTabs({ browser: opts?.browser });
      if (opts?.emit !== false) {
        const lines = [
          `# Open Browser Tabs (${tabs.length}):`,
          ...tabs.map(
            (t) =>
              `- [${t.browser} win=${t.windowId} tab=${t.tabIndex}${t.mode === "incognito" ? " incognito" : ""}${t.active ? " active" : ""}] "${t.title}" ${t.url}`
          ),
        ];
        host.write(lines.join("\n"));
      }
      return tabs;
    },

    async getTab(
      reference: string | (NativeTabQuery & { id?: string; emit?: boolean })
    ): Promise<NativeTabTarget | TabTarget> {
      emitDocsOnce();
      if (browserAdapter && typeof reference === "object" && reference.id) {
        return browserAdapter.getTab(
          {
            id: reference.id,
            url: typeof reference.url === "string" ? reference.url : undefined,
          },
          host
        );
      }
      const tab = await nativeBrowser.getTab(reference);
      const shouldEmit = typeof reference === "string" ? true : reference.emit !== false;
      if (shouldEmit) {
        host.write(
          `# Pinned Browser Tab: [${tab.browser} win=${tab.windowId} tab=${tab.tabIndex}${tab.mode === "incognito" ? " incognito" : ""}] "${tab.title}" ${tab.url}`
        );
      }
      return tab;
    },

    async ocrImage(imagePath: string, opts?: OCROptions): Promise<OCRResult> {
      emitDocsOnce();
      const res = await ipc.ocr({
        imagePath,
        region: opts?.region,
        languages: opts?.languages,
      });
      if (opts?.emit !== false) {
        host.write(formatOCR(imagePath, res));
      }
      return res;
    },

    async listBrowsers(opts?: ObservationOptions): Promise<BrowserInfo[]> {
      emitDocsOnce();
      if (!browserAdapter) {
        throw new Error("Browser surface is disabled. Start Open Computer Use MCP with --enable-browser.");
      }
      const browsers = await browserAdapter.listBrowsers();
      if (opts?.emit !== false) {
        host.write(JSON.stringify(browsers, null, 2));
      }
      return browsers;
    },

    async createBrowserTab(_browserId: string, url?: string): Promise<TabTarget> {
      emitDocsOnce();
      if (!browserAdapter) {
        throw new Error("Playwright CDP tab creation is disabled. Start MCP with --enable-browser, or use cua.listTabs() / cua.getTab({ url }) for native zero-conflict Apple Events browser control.");
      }
      return browserAdapter.createTab(url, host);
    },

    async stop(): Promise<void> {
      await ipc.stopSession();
    },

    async resetNativeState(app?: string): Promise<void> {
      shownAppHints.clear();
      await ipc.resetState(app);
    },

    write(value: unknown): void {
      host.write(value);
    },

    async emitImage(image: {
      bytes?: Uint8Array | Buffer;
      base64?: string;
      mimeType?: string;
      label?: string;
      filepath?: string;
      saveOnly?: boolean;
    }): Promise<void> {
      await host.emitImage(image);
    },

    rewriteDocumentation(): void {
      docsEmitted = true;
      host.writeSystem(buildProgressiveApiReference(browserEnabled));
    },
  };

  return cua;
}
