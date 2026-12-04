#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");

const require = createRequire(path.join(repoRoot, "packages", "mcp-server", "package.json"));
const { Client } = await import(require.resolve("@modelcontextprotocol/sdk/client/index.js"));
const { StdioClientTransport } = await import(require.resolve("@modelcontextprotocol/sdk/client/stdio.js"));
const { StreamableHTTPClientTransport } = await import(
  require.resolve("@modelcontextprotocol/sdk/client/streamableHttp.js")
);

const daemonBin = path.join(repoRoot, "bin", "open-computer-use-daemon");
const mcpEntry = path.join(repoRoot, "packages", "mcp-server", "dist", "index.js");

assert.ok(fs.existsSync(daemonBin), `Missing zero-install daemon binary: ${daemonBin}. Run npm run build:native first.`);
assert.ok(fs.existsSync(mcpEntry), `Missing MCP server: ${mcpEntry}. Run npm run build:mcp first.`);

const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "open-computer-use-e2e-"));
const socketPath = path.join(tmpDir, "service.sock");
const policyPath = path.join(tmpDir, "policy.json");

// Start in allowlist mode allowing Finder via wildcard to verify wildcard + hot-reload + [APPROVAL_REQUIRED]
fs.writeFileSync(
  policyPath,
  JSON.stringify({
    mode: "allowlist",
    authRequired: false,
    allowedBundleIds: ["com.apple.find*"],
    deniedBundleIds: ["com.apple.keychainaccess"],
  }),
  { mode: 0o600 }
);

console.log(`[E2E] Starting zero-install open-computer-use-daemon headless on ${socketPath}...`);
const daemonProc = spawn(daemonBin, ["--headless"], {
  env: {
    ...process.env,
    OPEN_COMPUTER_USE_HOME: tmpDir,
    OPEN_COMPUTER_USE_SOCKET_PATH: socketPath,
  },
  stdio: ["ignore", "pipe", "pipe"],
});

let daemonStderr = "";
daemonProc.stderr.on("data", (d) => {
  daemonStderr += d.toString();
});

async function waitForSocket(p, timeoutMs = 5000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (fs.existsSync(p)) return;
    await new Promise((r) => setTimeout(r, 80));
  }
  throw new Error(`Timed out waiting for socket ${p}. Daemon stderr:\n${daemonStderr}`);
}

let httpProc = null;

try {
  await waitForSocket(socketPath);
  console.log("[E2E] Zero-install native daemon socket ready.");

  // -------------------------------------------------------------------------
  // 1. Test Stdio MCP Server in REPL mode (cua_js + cuaExt + OCR + policy)
  // -------------------------------------------------------------------------
  console.log("[E2E] Connecting MCP Client (Stdio, mode=repl)...");
  const replTransport = new StdioClientTransport({
    command: process.execPath,
    args: [mcpEntry, "--mode", "repl", "--socket", socketPath],
    env: {
      ...process.env,
      OPEN_COMPUTER_USE_HOME: tmpDir,
      OPEN_COMPUTER_USE_NO_AUTOLAUNCH: "1",
    },
  });
  const replClient = new Client({ name: "open-computer-use-e2e", version: "0.2.0" });
  await replClient.connect(replTransport);

  const replTools = await replClient.listTools();
  const replToolNames = replTools.tools.map((t) => t.name).sort();
  assert.deepEqual(replToolNames, ["cua_doctor", "cua_js", "cua_reset", "cua_stop"]);
  console.log("[E2E] REPL tools verified:", replToolNames.join(", "));

  // Doctor MCP tool
  const docRes = await replClient.callTool({ name: "cua_doctor", arguments: {} });
  assert.equal(docRes.isError ?? false, false);
  const docJson = JSON.parse(docRes.content[0].text);
  assert.equal(docJson.daemon.serverApiVersion, "OpenComputerUseIPC-1");
  console.log(
    `[E2E] cua_doctor passed: permissions=${JSON.stringify(docJson.daemon.permissions)}, touchId=${docJson.daemon.touchIdAvailable}`
  );

  // Turn 1: getState + progressive docs
  const t1 = await replClient.callTool({
    name: "cua_js",
    arguments: {
      title: "Inspecting system inventory",
      code: `let inv = await cua.getState();`,
    },
  });
  assert.equal(t1.isError, false, `Turn 1 failed: ${JSON.stringify(t1)}`);
  const t1Text = t1.content.find((c) => c.type === "text")?.text ?? "";
  assert.match(t1Text, /<open_computer_use_api_reference>/);
  assert.match(t1Text, /# Open Computer Use Inventory/);

  // Turn 2: negative policy test (non-allowlisted app blocked with [APPROVAL_REQUIRED])
  const blocked = await replClient.callTool({
    name: "cua_js",
    arguments: {
      title: "Testing allowlist block",
      code: `await cua.getApp("com.apple.keychainaccess");`,
    },
  });
  assert.equal(blocked.isError, true);
  assert.match(blocked.content[0].text, /\[APPROVAL_REQUIRED\]/);
  console.log("[E2E] Policy [APPROVAL_REQUIRED] block verified.");

  // Turn 3: live Finder AX (allowed via wildcard com.apple.find*) + AXIdentifier + cuaExt + Diff + Vision OCR + save_images_only
  if (docJson.daemon.permissions.accessibility) {
    const t3 = await replClient.callTool({
      name: "cua_js",
      arguments: {
        title: "Capturing Finder AX tree & testing cuaExt",
        code: `
          let finder = await cua.getApp("Finder");
          const fullAx = await finder.getAXState({ disableDiffing: true, emit: false });
          const filtered = cuaExt.queryAX(fullAx, "toolbar|searchfield|window");
          const winIdx = cuaExt.findIndex(fullAx, "window");
          cua.write(JSON.stringify({ fullLen: fullAx.length, filteredLen: filtered.length, winIdx, hasIdAttr: fullAx.includes('id="') }));
        `,
      },
    });
    assert.equal(t3.isError, false, `Finder cuaExt test failed: ${JSON.stringify(t3)}`);
    const t3Text = t3.content[0].text;
    const jsonLine = t3Text.trim().split("\n").pop();
    const axStats = JSON.parse(jsonLine);
    assert.ok(typeof axStats.winIdx === "number" && axStats.winIdx >= 1, `Expected valid window index >= 1, got ${axStats.winIdx}`);
    assert.ok(axStats.filteredLen > 0 && axStats.filteredLen <= axStats.fullLen);
    console.log(`[E2E] Live Finder AX + cuaExt + AXIdentifier verified:`, axStats);

    // Diff compression check
    const t4 = await replClient.callTool({
      name: "cua_js",
      arguments: { title: "Testing AX diff", code: `await finder.getAXState();` },
    });
    assert.equal(t4.isError, false);
    assert.ok(t4.content[0].text.length < axStats.fullLen * 0.5);
    console.log(`[E2E] Live AX diff verified (${t4.content[0].text.length} vs ${axStats.fullLen} chars).`);

    // Snapshot generation token + stale token rejection verification
    const tSnap = await replClient.callTool({
      name: "cua_js",
      arguments: {
        title: "Testing snapshot-locked elementToken and [STALE_ELEMENT_TOKEN] rejection",
        code: `
          const ax1 = await finder.getAXState({ disableDiffing: true, emit: false });
          const tok1 = cuaExt.findToken(ax1, "window");
          const ax2 = await finder.getAXState({ disableDiffing: true, emit: false });
          const snap1 = cuaExt.extractSnapshotId(ax1);
          const snap2 = cuaExt.extractSnapshotId(ax2);
          let staleErr = "";
          try {
            await finder.click(tok1);
          } catch (e) {
            staleErr = String(e && e.message ? e.message : e);
          }
          cua.write(JSON.stringify({ snap1, snap2, tok1, staleBlocked: staleErr.includes("[STALE_ELEMENT_TOKEN]") }));
        `,
      },
    });
    assert.equal(tSnap.isError, false, `Snapshot token test failed: ${JSON.stringify(tSnap)}`);
    const snapStats = JSON.parse(tSnap.content[0].text.trim().split("\n").pop());
    assert.notEqual(snapStats.snap1, snapStats.snap2, "Each AX capture must advance snapshotId");
    assert.equal(snapStats.staleBlocked, true, "Stale elementToken must fail with [STALE_ELEMENT_TOKEN]");
    console.log(`[E2E] Snapshot-locked elementToken + [STALE_ELEMENT_TOKEN] guard verified:`, snapStats);

    // Multi-window enumeration + hard windowId pinning + stale window guard check
    const tWin = await replClient.callTool({
      name: "cua_js",
      arguments: {
        title: "Testing listWindows and hard windowId pinning",
        code: `
          const wins = await finder.listWindows({ emit: false });
          let pinnedWid = null;
          let staleErr = "";
          if (wins.length > 0 && wins[0].windowId > 0) {
            const pinned = await finder.window(wins[0].windowId);
            pinnedWid = pinned.windowId;
            await pinned.getAXState({ emit: false });
          }
          try {
            await finder.window(999999999);
          } catch (e) {
            staleErr = String(e && e.message ? e.message : e);
          }
          cua.write(JSON.stringify({ count: wins.length, hasStdWin: wins.some(w => w.subrole === "AXStandardWindow" && !w.isMinimized), pinnedWid, staleBlocked: staleErr.includes("[WINDOW_NOT_FOUND]") }));
        `,
      },
    });
    assert.equal(tWin.isError, false, `Multi-window test failed: ${JSON.stringify(tWin)}`);
    const winStats = JSON.parse(tWin.content[0].text.trim().split("\n").pop());
    assert.equal(winStats.staleBlocked, true, "Stale windowId must fail with [WINDOW_NOT_FOUND] instead of falling back");
    console.log(`[E2E] Multi-window listWindows + hard windowId pinning + [WINDOW_NOT_FOUND] guard verified:`, winStats);

    if (docJson.daemon.permissions.screenRecording) {
      // Choose Finder if it has an open standard window; otherwise pick the first running app
      // with a real capturable window so E2E works even when all Finder windows are closed.
      let shotTargetCode = "finder";
      if (!winStats.hasStdWin) {
        const pickRes = await replClient.callTool({
          name: "cua_js",
          arguments: {
            title: "Finding running app with visible window for screenshot/OCR E2E",
            code: `
              const apps = await cua.listApps({ includeInstalled: false, emit: false });
              const hit = apps.find(a => a.id !== "com.apple.keychainaccess" && a.windows && a.windows.some(w => w.width >= 100 && w.height >= 100));
              cua.write(hit ? hit.id : "");
            `,
          },
        });
        const altBundle = (pickRes.content[0]?.text || "").trim().split("\n").pop()?.trim();
        if (altBundle) {
          fs.writeFileSync(
            policyPath,
            JSON.stringify({
              mode: "allowlist",
              authRequired: false,
              allowedBundleIds: ["com.apple.find*", altBundle],
              deniedBundleIds: ["com.apple.keychainaccess"],
            }),
            { mode: 0o600 }
          );
          const fts = new Date(Date.now() + 1000);
          fs.utimesSync(policyPath, fts, fts);
          await replClient.callTool({
            name: "cua_js",
            arguments: { title: `Binding ${altBundle} for screenshot/OCR`, code: `let shotApp = await cua.getApp(${JSON.stringify(altBundle)});` },
          });
          shotTargetCode = "shotApp";
        }
      }

      // Test save_images_only: true (disk-only, zero base64 bloat)
      const tShotDisk = await replClient.callTool({
        name: "cua_js",
        arguments: {
          title: "Testing save_images_only screenshot",
          save_images_only: true,
          code: `await ${shotTargetCode}.getScreenshot({ annotate: true });`,
        },
      });
      const shotText = tShotDisk.content[0]?.text ?? "";
      const isScreenLocked =
        tShotDisk.isError &&
        (shotText.includes("ScreenCaptureKit failed") || shotText.includes("No active display") || shotText.includes("No capturable window"));

      if (isScreenLocked) {
        console.log("[E2E] Display locked/asleep (ScreenCaptureKit paused by macOS) — skipping live screenshot/OCR pixel assertions.");
      } else {
        assert.equal(tShotDisk.isError, false, `save_images_only screenshot failed: ${JSON.stringify(tShotDisk)}`);
        assert.equal(tShotDisk.content.filter((c) => c.type === "image").length, 0, "save_images_only should omit inline base64");
        assert.match(shotText, /\[screenshot saved:/);
        console.log("[E2E] save_images_only screenshot verified (disk path only, 0 inline base64).");

        // Test inline screenshot (save_images_only: false)
        const tShotInline = await replClient.callTool({
          name: "cua_js",
          arguments: {
            title: "Testing inline screenshot",
            save_images_only: false,
            code: `await ${shotTargetCode}.getScreenshot({ annotate: false });`,
          },
        });
        assert.equal(tShotInline.isError, false, `inline screenshot failed: ${JSON.stringify(tShotInline)}`);
        const inlineImg = tShotInline.content.find((c) => c.type === "image");
        assert.ok(inlineImg && inlineImg.data.length > 1000);
        console.log(`[E2E] Inline ScreenCaptureKit PNG verified (${inlineImg.data.length} base64 chars).`);

        // Test native Apple Vision OCR live!
        const tOcr = await replClient.callTool({
          name: "cua_js",
          arguments: {
            title: "Running local Apple Vision OCR",
            code: `
              const ocr = await ${shotTargetCode}.ocr({ emit: false });
              JSON.stringify({ count: ocr.count, sample: ocr.items.slice(0, 3) });
            `,
          },
        });
        assert.equal(tOcr.isError, false, `Vision OCR failed: ${JSON.stringify(tOcr)}`);
        const ocrSummary = JSON.parse(tOcr.content[0].text);
        assert.ok(ocrSummary.count > 0, "Expected Apple Vision OCR to recognize at least 1 text item");
        assert.ok(typeof ocrSummary.sample[0].cx === "number" && typeof ocrSummary.sample[0].cy === "number");
        console.log(
          `[E2E] Live Apple Vision OCR verified (${ocrSummary.count} items, sample="${ocrSummary.sample[0].text}" @ [${ocrSummary.sample[0].cx},${ocrSummary.sample[0].cy}])!`
        );
      }
    }

    // Test zero-conflict native Apple Events browser tab enumeration
    const tTabs = await replClient.callTool({
      name: "cua_js",
      arguments: {
        title: "Listing open macOS browser tabs via native Apple Events",
        code: `
          const tabs = await cua.listTabs({ emit: false });
          cua.write(JSON.stringify({ count: tabs.length, browsers: [...new Set(tabs.map(t => t.browser))] }));
        `,
      },
    });
    assert.equal(tTabs.isError, false, `cua.listTabs() failed: ${JSON.stringify(tTabs)}`);
    const tabStats = JSON.parse(tTabs.content[0].text.trim().split("\n").pop());
    console.log(`[E2E] Native Apple Events cua.listTabs() verified:`, tabStats);
  }

  // Test policy hot-reload on disk (no daemon restart!)
  fs.writeFileSync(
    policyPath,
    JSON.stringify({
      mode: "allow_all",
      authRequired: false,
      allowedBundleIds: ["com.apple.find*"],
      deniedBundleIds: ["com.apple.keychainaccess"],
    }),
    { mode: 0o600 }
  );
  // Advance mtime slightly to ensure filesystem timestamp delta even on fast SSDs
  const future = new Date(Date.now() + 2000);
  fs.utimesSync(policyPath, future, future);
  const docAfterReload = await replClient.callTool({ name: "cua_doctor", arguments: {} });
  const reloaded = JSON.parse(docAfterReload.content[0].text);
  assert.equal(reloaded.policy.mode, "allow_all", "policy.json should hot-reload without restarting daemon");
  console.log("[E2E] policy.json hot-reload verified (allowlist -> allow_all).");

  await replClient.close();

  // -------------------------------------------------------------------------
  // 2. Test Fast CLI Subcommands (doctor, status, allow, js)
  // -------------------------------------------------------------------------
  const cliEnv = {
    ...process.env,
    OPEN_COMPUTER_USE_HOME: tmpDir,
    OPEN_COMPUTER_USE_SOCKET_PATH: socketPath,
    OPEN_COMPUTER_USE_NO_AUTOLAUNCH: "1",
  };
  const cliDoc = JSON.parse(
    execFileSync(process.execPath, [mcpEntry, "doctor", "--json", "--socket", socketPath], {
      env: cliEnv,
      encoding: "utf8",
    })
  );
  assert.equal(cliDoc.zeroInstallMode, true);
  assert.equal(cliDoc.daemonRunning, true);

  const cliJsOut = execFileSync(
    process.execPath,
    [mcpEntry, "js", "--socket", socketPath, `cua.write("cli-ok:" + (await cua.listApps({includeInstalled:false,emit:false})).length)`],
    { env: cliEnv, encoding: "utf8" }
  ).trim();
  assert.match(cliJsOut, /cli-ok:\d+/);
  console.log(`[E2E] Fast CLI subcommands verified (doctor + js -> ${cliJsOut.split("\n").pop()}).`);

  // -------------------------------------------------------------------------
  // 3. Test Atomic Tools Mode (15 tools incl. cua_ocr & cua_doctor)
  // -------------------------------------------------------------------------
  const toolsTransport = new StdioClientTransport({
    command: process.execPath,
    args: [mcpEntry, "--mode", "tools", "--socket", socketPath],
    env: cliEnv,
  });
  const toolsClient = new Client({ name: "open-computer-use-e2e-tools", version: "0.2.0" });
  await toolsClient.connect(toolsTransport);
  const atomicTools = await toolsClient.listTools();
  const atomicNames = atomicTools.tools.map((t) => t.name);
  assert.ok(atomicNames.includes("cua_ocr"), "Atomic tools mode should include cua_ocr");
  assert.ok(atomicNames.includes("cua_doctor"), "Atomic tools mode should include cua_doctor");
  await toolsClient.close();
  console.log(`[E2E] Atomic tools mode verified (${atomicTools.tools.length} tools).`);

  // -------------------------------------------------------------------------
  // 4. Test Streamable HTTP MCP Server + /health + full tool call
  // -------------------------------------------------------------------------
  const testPort = 13849;
  httpProc = spawn(
    process.execPath,
    [mcpEntry, "--mode", "repl", "--http", "--port", String(testPort), "--socket", socketPath],
    { env: cliEnv, stdio: ["ignore", "pipe", "pipe"] }
  );

  let healthy = false;
  const httpDeadline = Date.now() + 5000;
  while (Date.now() < httpDeadline) {
    try {
      const resp = await fetch(`http://127.0.0.1:${testPort}/health`);
      if (resp.ok) {
        const body = await resp.json();
        assert.equal(body.status, "ok");
        healthy = true;
        break;
      }
    } catch {
      await new Promise((r) => setTimeout(r, 120));
    }
  }
  assert.ok(healthy, "Streamable HTTP /health check failed");

  const httpClient = new Client({ name: "open-computer-use-e2e-http", version: "0.2.0" });
  const httpTransport = new StreamableHTTPClientTransport(new URL(`http://127.0.0.1:${testPort}/mcp`));
  await httpClient.connect(httpTransport);
  const httpCall = await httpClient.callTool({
    name: "cua_js",
    arguments: { code: `(await cua.listApps({ includeInstalled: false, emit: false })).length` },
  });
  assert.equal(httpCall.isError ?? false, false);
  const lastLine = httpCall.content[0].text.trim().split("\n").pop();
  assert.ok(Number(lastLine) > 0);
  await httpClient.close();
  console.log(`[E2E] Streamable HTTP MCP verified (${lastLine} running apps).`);

  console.log("\n[E2E] ALL ZERO-INSTALL END-TO-END CHECKS PASSED!");
} finally {
  if (httpProc && !httpProc.killed) httpProc.kill("SIGTERM");
  if (!daemonProc.killed) daemonProc.kill("SIGTERM");
  await new Promise((r) => setTimeout(r, 250));
  fs.rmSync(tmpDir, { recursive: true, force: true });
}
