import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { normalizeJsBody } from "../dist/apple-events-browser.js";
import { extractSnapshotId, findIndex, findToken, queryAX, splitTypeSafeSegments } from "../dist/cua-ext.js";
import { decodeFrames, encodeFrame } from "../dist/ipc-client.js";
import { guardTextOutput } from "../dist/output-guard.js";
import { PersistentJSRepl, transformReplSource } from "../dist/repl-engine.js";

test("IPC 4-byte LE framing round-trips single, batched, and chunked frames", () => {
  const m1 = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "ping" });
  const m2 = JSON.stringify({ jsonrpc: "2.0", id: 2, result: { text: "你好世界 🚀" } });

  const combined = Buffer.concat([encodeFrame(m1), encodeFrame(m2)]);

  let acc = Buffer.alloc(0);
  const received = [];
  for (let i = 0; i < combined.length; i += 7) {
    acc = Buffer.concat([acc, combined.subarray(i, i + 7)]);
    const { messages, remaining } = decodeFrames(acc);
    received.push(...messages);
    acc = remaining;
  }

  assert.equal(acc.length, 0);
  assert.deepEqual(received, [m1, m2]);
});

test("PersistentJSRepl supports top-level await, let/const persistence, cuaExt, and saveImagesOnly", async () => {
  const repl = new PersistentJSRepl((sandbox, host) => {
    sandbox.api = {
      async fetchPair() {
        return { a: 10, b: 32 };
      },
      write: host.write,
    };
  });

  // Turn 1: let + top-level await + destructuring
  const r1 = await repl.execute(`
    const { a, b } = await api.fetchPair();
    let total = a + b;
    function addOne(n) { return n + 1; }
    total;
  `);
  assert.equal(r1.isError, false);
  assert.equal(r1.text, "42");

  // Turn 2: reuse persisted bindings + redeclare let + verify cuaExt exists
  const r2 = await repl.execute(`
    let total = addOne(total) + a;
    api.write("sum=" + total + ",hasExt=" + (typeof cuaExt.queryAX === "function"));
  `);
  assert.equal(r2.isError, false);
  assert.equal(r2.text, "sum=53,hasExt=true");

  // Turn 3: inline image mode
  const pngStub = new Uint8Array([137, 80, 78, 71]);
  const r3 = await repl.execute(
    `await nodeRepl.emitImage({ bytes: new Uint8Array([137, 80, 78, 71]), mimeType: "image/png" });`,
    { saveImagesOnly: false }
  );
  assert.equal(r3.isError, false);
  assert.equal(r3.images.length, 1);
  assert.equal(r3.images[0].base64, Buffer.from(pngStub).toString("base64"));

  // Turn 4: saveImagesOnly mode writes to disk and omits inline base64
  const tmpHome = fs.mkdtempSync(path.join(os.tmpdir(), "ocu-img-"));
  const prevHome = process.env.OPEN_COMPUTER_USE_HOME;
  process.env.OPEN_COMPUTER_USE_HOME = tmpHome;
  try {
    const r4 = await repl.execute(
      `await nodeRepl.emitImage({ bytes: new Uint8Array([137, 80, 78, 71]), mimeType: "image/png", label: "Calc" });`,
      { saveImagesOnly: true }
    );
    assert.equal(r4.isError, false);
    assert.equal(r4.images.length, 0);
    assert.equal(r4.savedImages.length, 1);
    assert.ok(fs.existsSync(r4.savedImages[0].filepath));
    assert.match(r4.text, /\[screenshot saved:/);
  } finally {
    if (prevHome === undefined) delete process.env.OPEN_COMPUTER_USE_HOME;
    else process.env.OPEN_COMPUTER_USE_HOME = prevHome;
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }

  // Turn 5: reset clears persisted bindings
  repl.reset();
  const r5 = await repl.execute(`typeof total`);
  assert.equal(r5.isError, false);
  assert.equal(r5.text, "undefined");
});

test("PersistentJSRepl reports syntax errors, runtime errors, and enforces timeout", async () => {
  const repl = new PersistentJSRepl(() => {});

  const syntaxErr = await repl.execute(`const x = ;`);
  assert.equal(syntaxErr.isError, true);
  assert.match(syntaxErr.text, /SyntaxError/);

  const runtimeErr = await repl.execute(`throw new Error("boom");`);
  assert.equal(runtimeErr.isError, true);
  assert.match(runtimeErr.text, /boom/);

  const timeoutErr = await repl.execute(`await sleep(5000);`, 1000);
  assert.equal(timeoutErr.isError, true);
  assert.match(timeoutErr.text, /timed out/i);
});

test("cuaExt.queryAX preserves ancestor hierarchy and cuaExt.findIndex locates elements cleanly", () => {
  const ax = [
    '# App: 访达 (com.apple.finder) | Window: "下载" (1200x800 @ 0,25)',
    '[1] window "下载"',
    '  [2] toolbar id="MainToolbar"',
    '    [3] button "返回"',
    '    [4] searchfield id="SearchField" [settable]',
    '  [5] scrollarea',
    '    [6] outline "边栏" id="Sidebar"',
    '      [7] row',
    '        [8] text value="个人收藏"',
    '      [9] row',
    '        [10] text value="下载"',
  ].join("\n");

  const filtered = queryAX(ax, 'id="SearchField"|个人收藏');
  assert.match(filtered, /# App: 访达/);
  assert.match(filtered, /\[1\] window "下载"/);
  assert.match(filtered, /\[2\] toolbar id="MainToolbar"/);
  assert.match(filtered, /\[4\] searchfield id="SearchField"/);
  assert.match(filtered, /\[6\] outline "边栏" id="Sidebar"/);
  assert.match(filtered, /\[8\] text value="个人收藏"/);
  assert.ok(!filtered.includes('[3] button "返回"'), "Unmatched sibling should be pruned");

  assert.equal(findIndex(ax, 'id="SearchField"'), 4);
  assert.equal(findIndex(ax, "不存在|个人收藏"), 8);
  assert.equal(findIndex(ax, /outline.*Sidebar/), 6);
  assert.equal(findIndex(ax, "totally-missing"), null);
});

test("cuaExt.splitTypeSafeSegments splits ASCII, CJK, emoji, and control keys cleanly", () => {
  const segs = splitTypeSafeSegments("hello 你好\nworld\t🚀");
  assert.deepEqual(segs, [
    { kind: "typeText", text: "hello " },
    { kind: "paste", text: "你好" },
    { kind: "key", key: "Return" },
    { kind: "typeText", text: "world" },
    { kind: "key", key: "Tab" },
    { kind: "paste", text: "🚀" },
  ]);
});

test("guardTextOutput spills oversized text to 0600 file with head+tail preview and respects fullOutput", () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), "ocu-spill-"));
  try {
    const big = Array.from({ length: 1000 }, (_, i) => `line-${i}: ${"x".repeat(40)}`).join("\n");

    const spilled = guardTextOutput(big, { outputDir: tmpDir });
    assert.equal(spilled.spilled, true);
    assert.ok(spilled.filepath && fs.existsSync(spilled.filepath));
    assert.equal(fs.readFileSync(spilled.filepath, "utf8"), big);
    assert.equal(fs.statSync(spilled.filepath).mode & 0o777, 0o600);
    assert.match(spilled.text, /line-0:/);
    assert.match(spilled.text, /line-999:/);
    assert.match(spilled.text, /output spilled to disk/);

    const full = guardTextOutput(big, { outputDir: tmpDir, fullOutput: true });
    assert.equal(full.spilled, false);
    assert.equal(full.text, big);
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
});

test("transformReplSource handles class declarations and comments cleanly", () => {
  const out = transformReplSource(`
    // leading comment
    class Helper { ping() { return "pong"; } }
    new Helper().ping();
  `);
  assert.match(out, /globalThis\["Helper"\] = Helper/);
  assert.match(out, /return \(new Helper\(\)\.ping\(\)\)/);
});

test("normalizeJsBody wraps plain expressions and preserves multi-statement bodies", () => {
  assert.equal(normalizeJsBody("document.title"), "return (document.title);");
  assert.equal(normalizeJsBody("const x = 1; return x + 2;"), "const x = 1; return x + 2;");
  assert.equal(normalizeJsBody("   "), "return null;");
});

test("cuaExt.findToken extracts snapshot generation tags and cross-realm RegExp works inside vm REPL", async () => {
  const sample = [
    '# App: 计算器 (com.apple.calculator) | Window #42 [s7]: "计算器" (230x408 @ 0,0)',
    '  [8] button "清除" id="Clear"',
    '  [19] button "1" id="One"',
  ].join("\n");

  assert.equal(extractSnapshotId(sample), "s7");
  assert.equal(findToken(sample, 'id="One"'), "s7:19");

  const repl = new PersistentJSRepl(() => {});
  const res = await repl.execute(`
    const ax = ${JSON.stringify(sample)};
    JSON.stringify({
      idx: cuaExt.findIndex(ax, /id="(AllClear|Clear)"/),
      tok: cuaExt.findToken(ax, /id="One"/),
    });
  `);
  assert.equal(res.isError, false, res.text);
  assert.deepEqual(JSON.parse(res.text.trim()), { idx: 8, tok: "s7:19" });
});
