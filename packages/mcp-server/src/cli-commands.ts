import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { AppleEventsBrowserBridge } from "./apple-events-browser.js";
import { createCuaApi } from "./cua-sdk.js";
import {
  NativeIPCClient,
  defaultDataDir,
  defaultSocketPath,
  findDaemonBinary,
} from "./ipc-client.js";
import { DEFAULT_REPL_TIMEOUT_MS, PersistentJSRepl } from "./repl-engine.js";

async function readStdinAll(): Promise<string> {
  const chunks: Buffer[] = [];
  for await (const chunk of process.stdin) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks).toString("utf8");
}

function getFlagValue(args: string[], flag: string): string | undefined {
  for (let i = 0; i < args.length; i++) {
    if (args[i] === flag && args[i + 1]) return args[i + 1];
    if (args[i].startsWith(`${flag}=`)) return args[i].slice(flag.length + 1);
  }
  return undefined;
}

export async function runCliSubcommand(subcommand: string, args: string[]): Promise<number> {
  const socketPath = getFlagValue(args, "--socket") || defaultSocketPath();
  if (args.includes("--headless")) {
    process.env.OPEN_COMPUTER_USE_HEADLESS = "1";
  }

  const ipc = new NativeIPCClient(socketPath);
  try {
    switch (subcommand) {
      case "js":
        return await cmdJs(ipc, args);
      case "tabs":
        return await cmdTabs(ipc, args);
      case "windows":
        return await cmdWindows(ipc, args);
      case "ocr":
        return await cmdOcr(ipc, args);
      case "status":
        return await cmdStatus(ipc, args);
      case "doctor":
        return await cmdDoctor(ipc, args);
      case "allow":
        return await cmdAllow(ipc, args);
      case "stop": {
        const res = await ipc.stopSession();
        console.log(JSON.stringify(res));
        return 0;
      }
      case "reset": {
        const res = await ipc.resetState();
        console.log(JSON.stringify(res));
        return 0;
      }
      default:
        console.error(`Unknown subcommand '${subcommand}'. Run with --help for usage.`);
        return 1;
    }
  } finally {
    ipc.close();
  }
}

async function cmdJs(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const timeoutMs = Number(getFlagValue(args, "--timeout-ms") || DEFAULT_REPL_TIMEOUT_MS);
  const saveImagesOnly = !args.includes("--inline-images");
  const fullOutput = args.includes("--full-output");
  const jsonOutput = args.includes("--json");
  const filePath = getFlagValue(args, "--file");

  let code = "";
  if (filePath) {
    code = fs.readFileSync(filePath, "utf8");
  } else {
    const positionals: string[] = [];
    for (let i = 0; i < args.length; i++) {
      const a = args[i];
      if (a === "--timeout-ms" || a === "--socket" || a === "--title" || a === "--file") {
        i++;
        continue;
      }
      if (a.startsWith("--")) continue;
      positionals.push(a);
    }
    if (positionals.length === 1 && positionals[0] === "-") {
      code = await readStdinAll();
    } else if (positionals.length > 0) {
      code = positionals.join(" ");
    } else if (!process.stdin.isTTY) {
      code = await readStdinAll();
    }
  }

  if (!code.trim()) {
    console.error("Usage: open-computer-use js '<code>' | open-computer-use js - | open-computer-use js --file script.js");
    return 1;
  }

  const repl = new PersistentJSRepl((sandbox, host) => {
    const api = createCuaApi({ ipc, host });
    sandbox.cua = api;
    sandbox.computerUse = api;
  });

  const res = await repl.execute(code, { timeoutMs, saveImagesOnly, fullOutput });
  if (jsonOutput) {
    console.log(JSON.stringify(res, null, 2));
  } else {
    if (res.isError) {
      console.error(res.text);
    } else {
      console.log(res.text);
    }
  }
  return res.isError ? 1 : 0;
}

async function cmdTabs(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const jsonOutput = args.includes("--json");
  const browser = args.find((a) => !a.startsWith("-"));
  const bridge = new AppleEventsBrowserBridge(ipc);
  const tabs = await bridge.listTabs({ browser });
  if (jsonOutput) {
    console.log(JSON.stringify(tabs, null, 2));
    return 0;
  }
  if (tabs.length === 0) {
    console.log("No open browser tabs found.");
    return 0;
  }
  for (const t of tabs) {
    console.log(
      `[${t.browser} win=${t.windowId} tab=${t.tabIndex}${t.mode === "incognito" ? " incognito" : ""}${t.active ? " active" : ""}] "${t.title}" ${t.url}`
    );
  }
  return 0;
}

async function cmdWindows(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const jsonOutput = args.includes("--json");
  const target = args.find((a) => !a.startsWith("-"));
  if (!target) {
    console.error("Usage: open-computer-use windows <appNameOrBundleId> [--json]");
    return 1;
  }
  const res = await ipc.listWindows(target);
  if (jsonOutput) {
    console.log(JSON.stringify(res, null, 2));
    return 0;
  }
  console.log(`${res.displayName} (${res.app}) — ${res.count} window(s):`);
  for (const w of res.windows) {
    console.log(
      `  #${w.windowId} "${w.title}" (${Math.round(w.bounds.width)}x${Math.round(w.bounds.height)} @ ${Math.round(w.bounds.x)},${Math.round(w.bounds.y)})${w.isFocused ? " [focused]" : ""}${w.isMain ? " [main]" : ""}${w.isMinimized ? " [minimized]" : ""}`
    );
  }
  return 0;
}

async function cmdOcr(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const regionStr = getFlagValue(args, "--region");
  let region: [number, number, number, number] | undefined;
  if (regionStr) {
    const nums = regionStr.split(",").map((s) => Number(s.trim()));
    if (nums.length !== 4 || nums.some((n) => !Number.isFinite(n))) {
      console.error("--region must be x,y,width,height");
      return 1;
    }
    region = [nums[0], nums[1], nums[2], nums[3]];
  }

  const target = args.find((a) => !a.startsWith("-"));
  if (!target) {
    console.error("Usage: open-computer-use ocr <appNameOrBundleId|imagePath> [--region x,y,w,h]");
    return 1;
  }

  const isFile = fs.existsSync(target);
  const res = await ipc.ocr(isFile ? { imagePath: target, region } : { app: target, region });
  console.log(JSON.stringify(res, null, 2));
  return 0;
}

async function cmdStatus(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const ensureStarted = args.includes("--start");
  const ping = ensureStarted ? await ipc.ping() : await ipc.pingIfRunning();
  if (!ping) {
    console.log(
      JSON.stringify(
        {
          running: false,
          socketPath: defaultSocketPath(),
          daemonBinary: findDaemonBinary(),
        },
        null,
        2
      )
    );
    return 0;
  }
  const policy = await ipc.getPolicy();
  console.log(JSON.stringify({ running: true, daemon: ping, policy }, null, 2));
  return 0;
}

async function cmdDoctor(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const jsonMode = args.includes("--json");
  const binPath = findDaemonBinary();
  const dataDir = defaultDataDir();
  const agyMcpPath = path.join(os.homedir(), ".gemini", "config", "mcp_config.json");
  const agySkillPath = path.join(os.homedir(), ".gemini", "config", "skills", "open-computer-use", "SKILL.md");

  let agyConfigured = false;
  if (fs.existsSync(agyMcpPath)) {
    try {
      const cfg = JSON.parse(fs.readFileSync(agyMcpPath, "utf8"));
      agyConfigured = Boolean(cfg?.mcpServers?.["open-computer-use"]);
    } catch {
      agyConfigured = false;
    }
  }

  let daemonPing = null;
  let policy = null;
  let daemonError: string | null = null;
  try {
    daemonPing = await ipc.ping(5000);
    policy = await ipc.getPolicy();
  } catch (err) {
    daemonError = err instanceof Error ? err.message : String(err);
  }

  const report = {
    ok: Boolean(binPath && daemonPing && daemonPing.permissions.accessibility),
    platform: process.platform,
    nodeVersion: process.version,
    zeroInstallMode: true,
    daemonBinary: binPath,
    dataDir,
    socketPath: daemonPing?.socketPath ?? defaultSocketPath(),
    daemonRunning: Boolean(daemonPing),
    daemonPid: daemonPing?.pid ?? null,
    daemonVersion: daemonPing?.version ?? null,
    permissions: daemonPing?.permissions ?? null,
    touchIdAvailable: daemonPing?.touchIdAvailable ?? null,
    policy,
    integrations: {
      antigravityMcpConfigured: agyConfigured,
      antigravitySkillInstalled: fs.existsSync(agySkillPath),
    },
    ...(daemonError ? { daemonError } : {}),
  };

  if (jsonMode) {
    console.log(JSON.stringify(report, null, 2));
    return report.ok ? 0 : 1;
  }

  const check = (ok: boolean | null | undefined) => (ok ? "PASS" : "WARN");
  console.log("Open Computer Use — Doctor Report (Zero-Install Mode)");
  console.log("-----------------------------------------------------");
  console.log(`[${check(Boolean(binPath))}] Native daemon binary : ${binPath ?? "MISSING (run npm run build:native)"}`);
  console.log(`[${check(Boolean(daemonPing))}] Daemon IPC socket    : ${report.socketPath}${daemonPing ? ` (PID ${daemonPing.pid})` : ` (${daemonError})`}`);
  console.log(`[${check(daemonPing?.permissions.accessibility)}] Accessibility TCC   : ${daemonPing?.permissions.accessibility ? "Granted" : "Not granted (grant to your host terminal/IDE/Antigravity)"}`);
  console.log(`[${check(daemonPing?.permissions.screenRecording)}] Screen Recording TCC : ${daemonPing?.permissions.screenRecording ? "Granted" : "Not granted (required for screenshots & Vision OCR)"}`);
  console.log(`[${check(daemonPing?.touchIdAvailable)}] Touch ID / Owner Auth: ${daemonPing?.touchIdAvailable ? "Available" : "Unavailable"}`);
  console.log(`[INFO] Policy mode          : ${policy?.mode ?? "unknown"} (authRequired=${policy?.authRequired ?? false}, allowed=${policy?.allowedBundleIds.length ?? 0}, denied=${policy?.deniedBundleIds.length ?? 0})`);
  console.log(`[${check(agyConfigured)}] Antigravity MCP      : ${agyConfigured ? "Configured" : "Not configured (run node scripts/configure-clients.mjs --apply-antigravity)"}`);
  console.log(`[${check(report.integrations.antigravitySkillInstalled)}] Antigravity SKILL.md : ${report.integrations.antigravitySkillInstalled ? "Installed" : "Not installed (run node scripts/configure-clients.mjs --install-skill)"}`);

  return report.ok ? 0 : 1;
}

async function cmdAllow(ipc: NativeIPCClient, args: string[]): Promise<number> {
  const action = args[0] || "list";
  const requireAuth = args.includes("--auth");
  const current = await ipc.getPolicy();

  if (action === "list") {
    console.log(JSON.stringify(current, null, 2));
    return 0;
  }

  const target = args[1];
  const update: Record<string, unknown> = {
    ...(requireAuth ? { requireAuth: true } : {}),
  };

  if (action === "add") {
    if (!target) {
      console.error("Usage: open-computer-use allow add <bundleIdOrPattern> [--auth]");
      return 1;
    }
    const next = Array.from(new Set([...current.allowedBundleIds, target]));
    update.allowedBundleIds = next;
    update.authReason = `Add '${target}' to Open Computer Use allowlist`;
  } else if (action === "remove") {
    if (!target) {
      console.error("Usage: open-computer-use allow remove <bundleIdOrPattern> [--auth]");
      return 1;
    }
    update.allowedBundleIds = current.allowedBundleIds.filter((b) => b !== target);
    update.authReason = `Remove '${target}' from Open Computer Use allowlist`;
  } else if (action === "deny") {
    if (!target) {
      console.error("Usage: open-computer-use allow deny <bundleIdOrPattern> [--auth]");
      return 1;
    }
    update.deniedBundleIds = Array.from(new Set([...current.deniedBundleIds, target]));
    update.allowedBundleIds = current.allowedBundleIds.filter((b) => b !== target);
    update.authReason = `Deny '${target}' in Open Computer Use policy`;
  } else if (action === "undeny") {
    if (!target) {
      console.error("Usage: open-computer-use allow undeny <bundleIdOrPattern> [--auth]");
      return 1;
    }
    update.deniedBundleIds = current.deniedBundleIds.filter((b) => b !== target);
    update.authReason = `Un-deny '${target}' in Open Computer Use policy`;
  } else if (action === "mode") {
    if (!target || !["prompt", "allowlist", "allow_all"].includes(target)) {
      console.error("Usage: open-computer-use allow mode <prompt|allowlist|allow_all> [--auth]");
      return 1;
    }
    update.mode = target;
    update.authReason = `Switch Open Computer Use policy mode to '${target}'`;
  } else if (action === "auth") {
    if (!target || !["on", "off"].includes(target)) {
      console.error("Usage: open-computer-use allow auth <on|off>");
      return 1;
    }
    update.authRequired = target === "on";
    // Enabling or disabling Touch ID protection always asks for Touch ID verification
    update.requireAuth = true;
    update.authReason =
      target === "on"
        ? "Enable Touch ID protection for Open Computer Use policy changes"
        : "Disable Touch ID protection for Open Computer Use policy changes";
  } else {
    console.error("Usage: open-computer-use allow <list|add|remove|deny|undeny|mode|auth> ...");
    return 1;
  }

  const updated = await ipc.setPolicy(update);
  console.log(JSON.stringify(updated, null, 2));
  return 0;
}
