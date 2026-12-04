import fs from "node:fs/promises";
import http from "node:http";
import { randomUUID } from "node:crypto";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { z } from "zod";
import { OptionalBrowserAdapter } from "./browser-adapter.js";
import { createCuaApi } from "./cua-sdk.js";
import { buildReplToolDescription } from "./docs.js";
import { NativeIPCClient, defaultSocketPath, findDaemonBinary } from "./ipc-client.js";
import { DEFAULT_REPL_TIMEOUT_MS, PersistentJSRepl } from "./repl-engine.js";

export type ServerMode = "repl" | "tools" | "hybrid";

export interface OpenCUAServerConfig {
  mode: ServerMode;
  socketPath: string;
  enableBrowser: boolean;
  cdpUrl?: string;
  defaultSaveImagesOnly?: boolean;
}

export function createOpenCUAMcpServer(config: OpenCUAServerConfig): {
  server: McpServer;
  cleanup: () => Promise<void>;
} {
  const ipc = new NativeIPCClient(config.socketPath);
  const browserAdapter = config.enableBrowser
    ? new OptionalBrowserAdapter(config.cdpUrl)
    : undefined;

  const repl = new PersistentJSRepl(
    (sandbox, host) => {
      const api = createCuaApi({ ipc, host, browserAdapter });
      sandbox.cua = api;
      sandbox.computerUse = api;
    },
    () => {
      void ipc.resetState().catch(() => {});
    }
  );

  const server = new McpServer(
    {
      name: "open-computer-use",
      version: "0.2.0",
    },
    {
      instructions:
        config.mode === "tools"
          ? "Control macOS desktop apps through Open Computer Use atomic tools. Prefer elementIndex from cua_get_app_state or coordinates from cua_ocr."
          : "UI automation through Open Computer Use persistent JavaScript REPL (`cua_js`) using `cua` and built-in `cuaExt` helpers.",
    }
  );

  // =========================================================================
  // Mode: REPL (1:1 Codex `cua_repl` experience + cuaExt + Vision OCR)
  // =========================================================================
  if (config.mode === "repl" || config.mode === "hybrid") {
    server.tool(
      "cua_js",
      buildReplToolDescription(config.enableBrowser),
      {
        code: z
          .string()
          .min(1)
          .describe("JavaScript to execute in the persistent Open Computer Use runtime (top-level await, cua, cuaExt)."),
        title: z
          .string()
          .optional()
          .describe("Short user-facing description of what this step is doing (e.g. 'Computing 9*7 in Calculator')."),
        timeout_ms: z
          .number()
          .int()
          .min(1000)
          .max(300000)
          .optional()
          .default(DEFAULT_REPL_TIMEOUT_MS)
          .describe("Execution timeout in milliseconds (default: 120000)."),
        save_images_only: z
          .boolean()
          .optional()
          .describe("If true, screenshots are saved to disk and returned as file paths instead of inline base64 images."),
        full_output: z
          .boolean()
          .optional()
          .default(false)
          .describe("If true, disable automatic disk spill for outputs >32 KB or >800 lines."),
      },
      async ({ code, timeout_ms, save_images_only, full_output }) => {
        const result = await repl.execute(code, {
          timeoutMs: timeout_ms,
          saveImagesOnly: save_images_only ?? config.defaultSaveImagesOnly ?? false,
          fullOutput: full_output,
        });
        const content: Array<
          | { type: "text"; text: string }
          | { type: "image"; data: string; mimeType: string }
        > = [{ type: "text", text: result.text }];

        for (const img of result.images) {
          content.push({
            type: "image",
            data: img.base64,
            mimeType: img.mimeType,
          });
        }

        return {
          content,
          isError: result.isError,
        };
      }
    );

    server.tool(
      "cua_reset",
      "Reset the persistent Open Computer Use JavaScript session and clear AX tree diff caches. Does not close native apps.",
      {},
      async () => {
        repl.reset();
        return {
          content: [{ type: "text", text: "Open Computer Use REPL session reset." }],
        };
      }
    );
  }

  // =========================================================================
  // Mode: Atomic Tools (Universal fallback for any LLM / weak-code models)
  // =========================================================================
  if (config.mode === "tools" || config.mode === "hybrid") {
    server.tool(
      "cua_list_apps",
      "List running and installed macOS apps along with their bundle IDs, open windows, and Open Computer Use permission status.",
      {
        include_installed: z.boolean().optional().default(true),
      },
      async ({ include_installed }) => {
        const [ping, apps] = await Promise.all([
          ipc.ping(),
          ipc.listApps(include_installed),
        ]);
        return {
          content: [
            {
              type: "text",
              text: JSON.stringify(
                { permissions: ping.permissions, policyMode: ping.policyMode, apps },
                null,
                2
              ),
            },
          ],
        };
      }
    );

    server.tool(
      "cua_list_windows",
      "List all open windows (with numeric windowId, title, bounds, and focus state) for a macOS app so multi-window apps can be pinned safely.",
      {
        app: z.string().min(1).describe("App display name or bundle ID (e.g. 'Google Chrome')."),
      },
      async ({ app }) => {
        const res = await ipc.listWindows(app);
        return { content: [{ type: "text", text: JSON.stringify(res, null, 2) }] };
      }
    );

    server.tool(
      "cua_get_app_state",
      "Capture compact accessibility tree (with element indices, AXIdentifier ids, and incremental diff) and optional window screenshot for a macOS app. Pass window_id or window_title to pin a specific window safely.",
      {
        app: z.string().min(1).describe("App display name, bundle ID (e.g. com.apple.Notes), or .app path."),
        window_id: z.number().int().optional().describe("Optional CGWindowID from cua_list_windows to hard-pin a specific window."),
        window_title: z.string().optional().describe("Optional window title substring to bind a specific window."),
        disable_diff: z.boolean().optional().default(false),
        include_screenshot: z.boolean().optional().default(false),
        annotate: z.boolean().optional().default(false),
        save_images_only: z.boolean().optional().default(false),
      },
      async ({ app, window_id, window_title, disable_diff, include_screenshot, annotate, save_images_only }) => {
        const res = await ipc.getAppState({
          app,
          windowId: window_id,
          windowTitle: window_title,
          disableDiff: disable_diff,
          includeScreenshot: include_screenshot,
          annotate,
        });
        const content: Array<
          | { type: "text"; text: string }
          | { type: "image"; data: string; mimeType: string }
        > = [{ type: "text", text: res.text }];

        if (res.screenshot) {
          if (save_images_only) {
            content.push({ type: "text", text: `[screenshot saved: ${res.screenshot.filepath}]` });
          } else {
            const bytes = await fs.readFile(res.screenshot.filepath);
            content.push({
              type: "image",
              data: bytes.toString("base64"),
              mimeType: res.screenshot.mimeType,
            });
          }
        }
        return { content };
      }
    );

    server.tool(
      "cua_screenshot",
      "Capture a window screenshot of a macOS app via ScreenCaptureKit (optionally pinned by window_id and annotated with element index badges).",
      {
        app: z.string().min(1),
        window_id: z.number().int().optional(),
        annotate: z.boolean().optional().default(false),
        full_screen: z.boolean().optional().default(false),
        save_images_only: z.boolean().optional().default(false),
      },
      async ({ app, window_id, annotate, full_screen, save_images_only }) => {
        const meta = await ipc.getScreenshot({ app, windowId: window_id, annotate, fullScreen: full_screen });
        const summary = `Screenshot of ${app}: ${Math.round(meta.logicalWidth)}x${Math.round(meta.logicalHeight)} logical px -> ${meta.filepath}`;
        if (save_images_only) {
          return { content: [{ type: "text", text: summary }] };
        }
        const bytes = await fs.readFile(meta.filepath);
        return {
          content: [
            { type: "text", text: summary },
            { type: "image", data: bytes.toString("base64"), mimeType: meta.mimeType },
          ],
        };
      }
    );

    server.tool(
      "cua_ocr",
      "Run local Apple Vision OCR on an app window (or image file) to find visible text and window-relative logical [cx, cy] click coordinates.",
      {
        app: z.string().optional().describe("App display name or bundle ID."),
        window_id: z.number().int().optional(),
        image_path: z.string().optional().describe("Optional local image file path instead of app."),
        region: z
          .tuple([z.number(), z.number(), z.number(), z.number()])
          .optional()
          .describe("Optional logical crop rectangle [x, y, width, height]."),
        languages: z.array(z.string()).optional(),
      },
      async ({ app, window_id, image_path, region, languages }) => {
        const res = await ipc.ocr({ app, windowId: window_id, imagePath: image_path, region, languages });
        return {
          content: [{ type: "text", text: JSON.stringify(res, null, 2) }],
        };
      }
    );

    server.tool(
      "cua_click",
      "Click an accessibility element by element_token (e.g. 's3:21', safest) or element_index, or at window-relative [x, y] coordinates. Returns structured deliveryMode & effect ('confirmed' | 'unverifiable' | 'suspected_noop').",
      {
        app: z.string().min(1),
        window_id: z.number().int().optional(),
        element_index: z.number().int().optional(),
        element_token: z.string().optional().describe("Snapshot-locked token e.g. 's3:21' preventing shifted-index mis-clicks."),
        x: z.number().optional(),
        y: z.number().optional(),
        mouse_button: z.enum(["left", "right", "middle"]).optional().default("left"),
        click_count: z.number().int().min(1).max(3).optional().default(1),
        modifier_key: z.string().optional(),
        background: z.boolean().optional().default(true).describe("Operate in background without stealing focus or moving real cursor (default: true)."),
        delivery_mode: z.enum(["background", "foreground_transient", "foreground"]).optional(),
        confirm_dangerous: z.boolean().optional().default(false).describe("Explicit confirmation acknowledgement for high-risk controls."),
      },
      async ({ app, window_id, element_index, element_token, x, y, mouse_button, click_count, modifier_key, background, delivery_mode, confirm_dangerous }) => {
        const res = await ipc.performAction(
          app,
          {
            type: "click",
            elementIndex: element_index,
            elementToken: element_token,
            x,
            y,
            mouseButton: mouse_button,
            clickCount: click_count,
            key: modifier_key,
            background,
            ...(delivery_mode ? { deliveryMode: delivery_mode } : {}),
            ...(confirm_dangerous ? { confirmDangerous: true } : {}),
          },
          window_id
        );
        return { content: [{ type: "text", text: JSON.stringify(res) }] };
      }
    );

    server.tool(
      "cua_hover",
      "Hover over an accessibility element or window-relative [x, y] coordinates without clicking (triggers hover dropdowns & tooltips).",
      {
        app: z.string().min(1),
        window_id: z.number().int().optional(),
        element_index: z.number().int().optional(),
        x: z.number().optional(),
        y: z.number().optional(),
        background: z.boolean().optional().default(true),
      },
      async ({ app, window_id, element_index, x, y, background }) => {
        await ipc.performAction(
          app,
          {
            type: "hover",
            elementIndex: element_index,
            x,
            y,
            background,
          },
          window_id
        );
        return { content: [{ type: "text", text: "Hovered." }] };
      }
    );

    server.tool(
      "cua_set_value",
      "Directly set the accessibility value of a settable text field/control by element_index.",
      {
        app: z.string().min(1),
        element_index: z.number().int(),
        value: z.string(),
      },
      async ({ app, element_index, value }) => {
        await ipc.performAction(app, { type: "setValue", elementIndex: element_index, value });
        return { content: [{ type: "text", text: "Value set." }] };
      }
    );

    server.tool(
      "cua_paste",
      "Paste plain text, Markdown, or HTML into the active focus of an app while preserving and restoring the user's clipboard.",
      {
        app: z.string().min(1),
        text: z.string(),
        format: z.enum(["text", "md", "html"]).optional().default("text"),
      },
      async ({ app, text, format }) => {
        await ipc.performAction(app, { type: "paste", text, format });
        return { content: [{ type: "text", text: `Pasted (${format}).` }] };
      }
    );

    server.tool(
      "cua_type_text",
      "Type Unicode text at the current focus (or after clicking element_index).",
      {
        app: z.string().min(1),
        text: z.string(),
        element_index: z.number().int().optional(),
      },
      async ({ app, text, element_index }) => {
        await ipc.performAction(app, { type: "typeText", text, elementIndex: element_index });
        return { content: [{ type: "text", text: "Typed text." }] };
      }
    );

    server.tool(
      "cua_press_key",
      "Press a key or chord (e.g. 'Return', 'Escape', 'cmd+l', 'cmd+shift+p', 'Up').",
      {
        app: z.string().min(1),
        key: z.string().min(1),
        duration_ms: z.number().optional(),
      },
      async ({ app, key, duration_ms }) => {
        await ipc.performAction(app, { type: "pressKey", key, durationMs: duration_ms });
        return { content: [{ type: "text", text: `Pressed ${key}.` }] };
      }
    );

    server.tool(
      "cua_scroll",
      "Scroll an element or window coordinate up, down, left, or right.",
      {
        app: z.string().min(1),
        direction: z.enum(["up", "down", "left", "right"]),
        element_index: z.number().int().optional(),
        x: z.number().optional(),
        y: z.number().optional(),
        pages: z.number().positive().optional().default(1),
      },
      async ({ app, direction, element_index, x, y, pages }) => {
        await ipc.performAction(app, {
          type: "scroll",
          direction,
          elementIndex: element_index,
          x,
          y,
          pages,
        });
        return { content: [{ type: "text", text: `Scrolled ${direction} (${pages} page).` }] };
      }
    );

    server.tool(
      "cua_drag",
      "Drag smoothly from [from_x, from_y] to [to_x, to_y] in window-relative logical coordinates.",
      {
        app: z.string().min(1),
        from_x: z.number(),
        from_y: z.number(),
        to_x: z.number(),
        to_y: z.number(),
      },
      async ({ app, from_x, from_y, to_x, to_y }) => {
        await ipc.performAction(app, {
          type: "drag",
          fromX: from_x,
          fromY: from_y,
          toX: to_x,
          toY: to_y,
        });
        return { content: [{ type: "text", text: "Dragged." }] };
      }
    );

    server.tool(
      "cua_select_text",
      "Select text or place cursor before/after a substring inside an editable element.",
      {
        app: z.string().min(1),
        element_index: z.number().int(),
        text: z.string(),
        prefix: z.string().optional(),
        suffix: z.string().optional(),
        selection_type: z.enum(["text", "cursor_before", "cursor_after"]).optional().default("text"),
      },
      async ({ app, element_index, text, prefix, suffix, selection_type }) => {
        await ipc.performAction(app, {
          type: "selectText",
          elementIndex: element_index,
          text,
          prefix,
          suffix,
          selectionType: selection_type,
        });
        return { content: [{ type: "text", text: "Text selected." }] };
      }
    );

    server.tool(
      "cua_secondary_action",
      "Perform a secondary accessibility action exposed on an element (e.g. 'AXShowMenu', 'AXIncrement').",
      {
        app: z.string().min(1),
        element_index: z.number().int(),
        action: z.string().min(1),
      },
      async ({ app, element_index, action }) => {
        await ipc.performAction(app, {
          type: "performSecondaryAction",
          elementIndex: element_index,
          action,
        });
        return { content: [{ type: "text", text: `Performed ${action}.` }] };
      }
    );
  }

  // Always expose lightweight stop & doctor diagnostics
  server.tool(
    "cua_stop",
    "Immediately stop any active Open Computer Use UI automation and dismiss the on-screen control banner.",
    {},
    async () => {
      await ipc.stopSession();
      return { content: [{ type: "text", text: "Open Computer Use control stopped." }] };
    }
  );

  server.tool(
    "cua_doctor",
    "Diagnose Open Computer Use daemon health, macOS TCC permissions (Accessibility & Screen Recording), Touch ID availability, and current app policy.",
    {},
    async () => {
      const binPath = findDaemonBinary();
      const [ping, policy] = await Promise.all([ipc.ping(), ipc.getPolicy()]);
      return {
        content: [
          {
            type: "text",
            text: JSON.stringify({ daemonBinary: binPath, daemon: ping, policy }, null, 2),
          },
        ],
      };
    }
  );

  const cleanup = async () => {
    await browserAdapter?.close();
    ipc.close();
  };

  return { server, cleanup };
}

export async function runStdioServer(config: OpenCUAServerConfig): Promise<void> {
  const { server, cleanup } = createOpenCUAMcpServer(config);
  const transport = new StdioServerTransport();
  await server.connect(transport);

  const shutdown = async () => {
    await cleanup();
    process.exit(0);
  };
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);
}

export async function runHttpServer(
  config: OpenCUAServerConfig,
  host: string,
  port: number
): Promise<http.Server> {
  const sessions = new Map<
    string,
    {
      transport: StreamableHTTPServerTransport;
      server: McpServer;
      cleanup: () => Promise<void>;
    }
  >();

  const httpServer = http.createServer(async (req, res) => {
    const url = new URL(req.url || "/", `http://${host}:${port}`);

    if (url.pathname === "/health") {
      const ipc = new NativeIPCClient(config.socketPath);
      try {
        const ping = await ipc.ping(2500);
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify({ status: "ok", mode: config.mode, native: ping }));
      } catch (err) {
        res.writeHead(503, { "content-type": "application/json" });
        res.end(
          JSON.stringify({
            status: "degraded",
            error: err instanceof Error ? err.message : String(err),
          })
        );
      } finally {
        ipc.close();
      }
      return;
    }

    if (url.pathname !== "/mcp") {
      res.writeHead(404, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "Not found. Use POST/GET /mcp or GET /health." }));
      return;
    }

    const sessionIdHeader = req.headers["mcp-session-id"];
    const sessionId = Array.isArray(sessionIdHeader) ? sessionIdHeader[0] : sessionIdHeader;

    try {
      if (sessionId && sessions.has(sessionId)) {
        const existing = sessions.get(sessionId)!;
        await existing.transport.handleRequest(req, res);
        return;
      }

      if (req.method === "POST") {
        const { server, cleanup } = createOpenCUAMcpServer(config);
        const transport = new StreamableHTTPServerTransport({
          sessionIdGenerator: () => randomUUID(),
          onsessioninitialized: (sid) => {
            sessions.set(sid, { transport, server, cleanup });
          },
        });
        transport.onclose = () => {
          if (transport.sessionId) {
            const entry = sessions.get(transport.sessionId);
            sessions.delete(transport.sessionId);
            void entry?.cleanup();
          }
        };
        await server.connect(transport);
        await transport.handleRequest(req, res);
        return;
      }

      res.writeHead(400, { "content-type": "application/json" });
      res.end(JSON.stringify({ error: "Missing or unknown mcp-session-id." }));
    } catch (err) {
      if (!res.headersSent) {
        res.writeHead(500, { "content-type": "application/json" });
        res.end(JSON.stringify({ error: err instanceof Error ? err.message : String(err) }));
      }
    }
  });

  await new Promise<void>((resolve) => {
    httpServer.listen(port, host, () => resolve());
  });

  process.stderr.write(
    `[Open Computer Use MCP] Streamable HTTP listening at http://${host}:${port}/mcp (mode=${config.mode}, socket=${config.socketPath})\n`
  );

  const shutdown = async () => {
    for (const entry of sessions.values()) {
      await entry.cleanup();
    }
    sessions.clear();
    httpServer.close(() => process.exit(0));
  };
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);

  return httpServer;
}

export { defaultSocketPath };
