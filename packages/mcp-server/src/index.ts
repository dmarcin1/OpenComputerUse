#!/usr/bin/env node
import { runCliSubcommand } from "./cli-commands.js";
import {
  defaultSocketPath,
  runHttpServer,
  runStdioServer,
  type ServerMode,
} from "./mcp-server.js";

const CLI_SUBCOMMANDS = new Set(["js", "ocr", "tabs", "windows", "status", "doctor", "allow", "stop", "reset"]);

function printHelp(): void {
  console.log(`Open Computer Use — Zero-Install macOS Computer Use CLI & MCP Server (v0.2.0)

Usage:
  open-computer-use [mcp] [MCP OPTIONS]      Start MCP Server (Stdio or Streamable HTTP)
  open-computer-use js '<code>' | -          Run JS directly against the hot native daemon (~100ms)
  open-computer-use tabs [browser]           List all open Chrome/Safari/Edge/Brave/Arc tabs (normal + incognito)
  open-computer-use windows <app>            List all windows (with windowId) for a multi-window macOS app
  open-computer-use ocr <app|img>            Run local Apple Vision OCR (returns logical [cx, cy])
  open-computer-use status [--start]         Inspect running daemon & policy status
  open-computer-use doctor [--json]          Diagnose daemon binary, TCC permissions, Touch ID & clients
  open-computer-use allow <subcmd>           Manage hot-reloading allowlist / denylist / Touch ID lock
  open-computer-use stop | reset             Emergency stop active control / reset AX diff cache

MCP Options:
  --mode <repl|tools|hybrid>  Tool surface mode (default: repl)
  --http                      Run Streamable HTTP MCP server instead of stdio
  --host <addr>               HTTP bind address (default: 127.0.0.1)
  --port <num>                HTTP listen port (default: 3847)
  --socket <path>             Native daemon Unix socket path
  --save-images-only          Default cua_js screenshots to disk paths instead of inline base64
  --enable-browser            Enable optional Playwright / Chrome CDP browser surface
  --cdp-url <url>             Connect browser surface to Chrome CDP endpoint
  --headless                  Launch native daemon headless (no MenuBar / HUD)
  --policy-mode <mode>        Override policy mode (prompt | allow_all | allowlist)
  -v, --version               Print version
  -h, --help                  Show this help`);
}

function parseMcpArgs(argv: string[]) {
  let mode: ServerMode = (process.env.OPEN_COMPUTER_USE_MODE as ServerMode) || "repl";
  let http = false;
  let host = "127.0.0.1";
  let port = 3847;
  let socketPath = defaultSocketPath();
  let enableBrowser = process.env.OPEN_COMPUTER_USE_ENABLE_BROWSER === "1";
  let cdpUrl = process.env.OPEN_COMPUTER_USE_CDP_URL;
  let defaultSaveImagesOnly = process.env.OPEN_COMPUTER_USE_SAVE_IMAGES_ONLY === "1";

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--help" || arg === "-h") {
      printHelp();
      process.exit(0);
    }
    if (arg === "-v" || arg === "--version") {
      console.log("0.2.0");
      process.exit(0);
    }
    if (arg === "--mode" && argv[i + 1]) {
      mode = argv[++i] as ServerMode;
    } else if (arg.startsWith("--mode=")) {
      mode = arg.slice("--mode=".length) as ServerMode;
    } else if (arg === "--http") {
      http = true;
    } else if (arg === "--host" && argv[i + 1]) {
      host = argv[++i];
    } else if (arg === "--port" && argv[i + 1]) {
      port = Number(argv[++i]);
    } else if (arg === "--socket" && argv[i + 1]) {
      socketPath = argv[++i];
    } else if (arg === "--save-images-only") {
      defaultSaveImagesOnly = true;
    } else if (arg === "--enable-browser") {
      enableBrowser = true;
    } else if (arg === "--cdp-url" && argv[i + 1]) {
      cdpUrl = argv[++i];
      enableBrowser = true;
    } else if (arg === "--headless") {
      process.env.OPEN_COMPUTER_USE_HEADLESS = "1";
    } else if (arg === "--policy-mode" && argv[i + 1]) {
      process.env.OPEN_COMPUTER_USE_POLICY_MODE = argv[++i];
    }
  }

  if (!["repl", "tools", "hybrid"].includes(mode)) {
    throw new Error(`Invalid --mode '${mode}'. Expected repl, tools, or hybrid.`);
  }

  return { mode, http, host, port, socketPath, enableBrowser, cdpUrl, defaultSaveImagesOnly };
}

async function main() {
  const argv = process.argv.slice(2);

  if (argv.length > 0 && CLI_SUBCOMMANDS.has(argv[0])) {
    const code = await runCliSubcommand(argv[0], argv.slice(1));
    process.exit(code);
  }

  const mcpArgv = argv[0] === "mcp" ? argv.slice(1) : argv;
  const opts = parseMcpArgs(mcpArgv);
  const config = {
    mode: opts.mode,
    socketPath: opts.socketPath,
    enableBrowser: opts.enableBrowser,
    cdpUrl: opts.cdpUrl,
    defaultSaveImagesOnly: opts.defaultSaveImagesOnly,
  };

  if (opts.http) {
    await runHttpServer(config, opts.host, opts.port);
  } else {
    await runStdioServer(config);
  }
}

main().catch((err) => {
  process.stderr.write(
    `[Open Computer Use] fatal: ${err instanceof Error ? err.stack || err.message : String(err)}\n`
  );
  process.exit(1);
});
