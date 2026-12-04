import type { BrowserInfo, BrowserTabInfo, ObservationOptions, TabTarget, Vec2 } from "./types.js";
import type { ReplRuntimeHost } from "./repl-engine.js";

interface PlaywrightLike {
  chromium: {
    connectOverCDP(endpointURL: string): Promise<any>;
    launch(opts?: Record<string, unknown>): Promise<any>;
  };
}

export class OptionalBrowserAdapter {
  private readonly cdpUrl: string | null;
  private browser: any = null;
  private browserType: "cdp" | "playwright" = "cdp";
  private readonly tabMap = new Map<string, any>();
  private tabCounter = 1;

  constructor(cdpUrl?: string) {
    this.cdpUrl = cdpUrl?.trim() || process.env.OPEN_COMPUTER_USE_CDP_URL?.trim() || null;
  }

  private async loadPlaywright(): Promise<PlaywrightLike> {
    try {
      const modName = "playwright-core";
      return (await import(modName)) as unknown as PlaywrightLike;
    } catch {
      throw new Error(
        "Browser surface requires 'playwright-core'. Install it with: npm --prefix packages/mcp-server install playwright-core"
      );
    }
  }

  private async ensureBrowser(): Promise<any> {
    if (this.browser && this.browser.isConnected?.() !== false) {
      return this.browser;
    }

    const pw = await this.loadPlaywright();
    const candidateCdp = this.cdpUrl || "http://127.0.0.1:9222";

    try {
      this.browser = await pw.chromium.connectOverCDP(candidateCdp);
      this.browserType = "cdp";
      return this.browser;
    } catch (cdpErr) {
      if (this.cdpUrl) {
        throw new Error(
          `Failed to connect to Chrome CDP at ${this.cdpUrl}: ${cdpErr instanceof Error ? cdpErr.message : String(cdpErr)}`
        );
      }
      // Fall back to launching a managed Chromium browser
      this.browser = await pw.chromium.launch({ headless: false });
      this.browserType = "playwright";
      return this.browser;
    }
  }

  private registerPage(page: any): string {
    for (const [id, existing] of this.tabMap.entries()) {
      if (existing === page) return id;
    }
    const id = `tab-${this.tabCounter++}`;
    this.tabMap.set(id, page);
    return id;
  }

  async listBrowsers(): Promise<BrowserInfo[]> {
    const browser = await this.ensureBrowser();
    const contexts: any[] = browser.contexts?.() ?? [];
    const tabs: BrowserTabInfo[] = [];

    for (const ctx of contexts) {
      for (const page of ctx.pages?.() ?? []) {
        const id = this.registerPage(page);
        let title = "";
        try {
          title = await page.title();
        } catch {
          title = "";
        }
        tabs.push({
          id,
          browserId: this.browserType,
          title,
          url: page.url?.() ?? "",
        });
      }
    }

    return [
      {
        id: this.browserType,
        name: this.browserType === "cdp" ? "Chrome (CDP)" : "Chromium (Managed)",
        type: this.browserType,
        tabs,
      },
    ];
  }

  async createTab(url: string | undefined, host: ReplRuntimeHost): Promise<TabTarget> {
    const browser = await this.ensureBrowser();
    const contexts: any[] = browser.contexts?.() ?? [];
    const ctx = contexts[0] ?? (await browser.newContext());
    const page = await ctx.newPage();
    if (url) {
      await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30_000 });
    }
    const id = this.registerPage(page);
    const handle = this.wrapPage(id, page, host);
    await handle.getAXState({ emit: true });
    return handle;
  }

  async getTab(
    reference: string | { url?: string; id?: string },
    host: ReplRuntimeHost
  ): Promise<TabTarget> {
    const browsers = await this.listBrowsers();
    const allTabs = browsers.flatMap((b) => b.tabs);

    let matchedId: string | undefined;
    if (typeof reference === "string") {
      matchedId = allTabs.find((t) => t.id === reference)?.id;
    } else if (reference.id) {
      matchedId = allTabs.find((t) => t.id === reference.id)?.id;
    } else if (reference.url) {
      const needle = reference.url;
      const exact = allTabs.find((t) => t.url === needle);
      const prefix = allTabs.find((t) => t.url.includes(needle));
      matchedId = (exact ?? prefix)?.id;
    }

    if (!matchedId) {
      throw new Error(`No matching browser tab found for reference: ${JSON.stringify(reference)}`);
    }
    const page = this.tabMap.get(matchedId);
    if (!page) {
      throw new Error(`Browser tab ${matchedId} is no longer open.`);
    }
    const handle = this.wrapPage(matchedId, page, host);
    await handle.getAXState({ emit: true });
    return handle;
  }

  private wrapPage(id: string, page: any, host: ReplRuntimeHost): TabTarget {
    const browserId = this.browserType;
    const handle: TabTarget & { __opencuaHandle: true } = {
      __opencuaHandle: true,
      id,
      browserId,
      page,
      async getAXState(options?: ObservationOptions): Promise<string> {
        let snap = "";
        if (typeof page.locator === "function" && typeof page.locator("body").ariaSnapshot === "function") {
          snap = await page.locator("body").ariaSnapshot();
        } else {
          snap = await page.evaluate(() => document.body?.innerText?.slice(0, 8000) ?? "");
        }
        const title = await page.title().catch(() => "");
        const text = `# Browser Tab [${id}] "${title}" (${page.url()})\n${snap}`;
        if (options?.emit !== false) {
          host.write(text);
        }
        return text;
      },
      async getScreenshot(options?: ObservationOptions): Promise<Uint8Array> {
        const buf: Buffer = await page.screenshot({ type: "png" });
        const bytes = new Uint8Array(buf);
        if (options?.emit !== false) {
          await host.emitImage({ bytes, mimeType: "image/png", label: `Tab ${id}` });
        }
        return bytes;
      },
      async goto(url: string): Promise<void> {
        await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30_000 });
      },
      async back(): Promise<void> {
        await page.goBack({ waitUntil: "domcontentloaded" });
      },
      async forward(): Promise<void> {
        await page.goForward({ waitUntil: "domcontentloaded" });
      },
      async reload(): Promise<void> {
        await page.reload({ waitUntil: "domcontentloaded" });
      },
      async close(): Promise<void> {
        await page.close();
      },
      async click(selectorOrPoint: string | Vec2): Promise<void> {
        if (Array.isArray(selectorOrPoint)) {
          await page.mouse.click(selectorOrPoint[0], selectorOrPoint[1]);
        } else {
          await page.locator(selectorOrPoint).first().click();
        }
      },
      async fill(selector: string, value: string): Promise<void> {
        await page.locator(selector).first().fill(value);
      },
      async pressKey(key: string): Promise<void> {
        await page.keyboard.press(key);
      },
      async evaluate<T = unknown>(fnOrExpr: string | ((...args: any[]) => T), ...args: any[]): Promise<T> {
        return page.evaluate(fnOrExpr, ...args);
      },
    };
    return handle;
  }

  async close(): Promise<void> {
    this.tabMap.clear();
    if (this.browser && this.browserType === "playwright") {
      try {
        await this.browser.close();
      } catch {
        // Ignore close errors
      }
    }
    this.browser = null;
  }
}
