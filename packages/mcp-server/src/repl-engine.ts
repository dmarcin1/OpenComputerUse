import fs from "node:fs";
import path from "node:path";
import util from "node:util";
import vm from "node:vm";
import * as acorn from "acorn";
import { createCuaExt } from "./cua-ext.js";
import { defaultDataDir } from "./ipc-client.js";
import { guardTextOutput } from "./output-guard.js";
import type { EmittedImage, ReplExecOptions, ReplExecResult } from "./types.js";

export const DEFAULT_REPL_TIMEOUT_MS = 120_000;
const MAX_TIMEOUT_MS = 300_000;

interface AstNode {
  type: string;
  start: number;
  end: number;
  [key: string]: any;
}

function collectPatternNames(pattern: AstNode | null | undefined, out: string[]): void {
  if (!pattern) return;
  switch (pattern.type) {
    case "Identifier":
      out.push(pattern.name);
      break;
    case "ObjectPattern":
      for (const prop of pattern.properties ?? []) {
        if (prop.type === "RestElement") {
          collectPatternNames(prop.argument, out);
        } else {
          collectPatternNames(prop.value, out);
        }
      }
      break;
    case "ArrayPattern":
      for (const el of pattern.elements ?? []) {
        collectPatternNames(el, out);
      }
      break;
    case "RestElement":
      collectPatternNames(pattern.argument, out);
      break;
    case "AssignmentPattern":
      collectPatternNames(pattern.left, out);
      break;
  }
}

export function transformReplSource(source: string): string {
  const ast = acorn.parse(source, {
    ecmaVersion: "latest",
    sourceType: "script",
    allowAwaitOutsideFunction: true,
    allowReturnOutsideFunction: true,
  }) as unknown as { body: AstNode[] };

  const body = ast.body;
  if (body.length === 0) {
    return "return undefined;";
  }

  const parts: string[] = [];
  let cursor = 0;

  for (let i = 0; i < body.length; i++) {
    const stmt = body[i];
    const isLast = i === body.length - 1;

    if (stmt.start > cursor) {
      parts.push(source.slice(cursor, stmt.start));
    }

    if (stmt.type === "VariableDeclaration") {
      const declPieces: string[] = [];
      for (const decl of stmt.declarations as AstNode[]) {
        const names: string[] = [];
        collectPatternNames(decl.id, names);
        const idSrc = source.slice(decl.id.start, decl.id.end);
        if (decl.init) {
          const initSrc = source.slice(decl.init.start, decl.init.end);
          if (decl.id.type === "Identifier") {
            declPieces.push(`globalThis[${JSON.stringify(decl.id.name)}] = (${initSrc});`);
          } else {
            const copyStmts = names
              .map((n) => `globalThis[${JSON.stringify(n)}] = ${n};`)
              .join(" ");
            declPieces.push(`{ let ${idSrc} = (${initSrc}); ${copyStmts} }`);
          }
        } else {
          for (const n of names) {
            declPieces.push(
              `if (!(${JSON.stringify(n)} in globalThis)) globalThis[${JSON.stringify(n)}] = undefined;`
            );
          }
        }
      }
      parts.push(declPieces.join("\n"));
    } else if (stmt.type === "FunctionDeclaration" && stmt.id?.name) {
      const name = stmt.id.name as string;
      const fnSrc = source.slice(stmt.start, stmt.end);
      parts.push(`${fnSrc}\nglobalThis[${JSON.stringify(name)}] = ${name};`);
    } else if (stmt.type === "ClassDeclaration" && stmt.id?.name) {
      const name = stmt.id.name as string;
      const clsSrc = source.slice(stmt.start, stmt.end);
      parts.push(`${clsSrc}\nglobalThis[${JSON.stringify(name)}] = ${name};`);
    } else if (isLast && stmt.type === "ExpressionStatement") {
      const exprSrc = source.slice(stmt.expression.start, stmt.expression.end);
      parts.push(`return (${exprSrc});`);
    } else {
      parts.push(source.slice(stmt.start, stmt.end));
    }

    cursor = stmt.end;
  }

  if (cursor < source.length) {
    parts.push(source.slice(cursor));
  }

  return parts.join("");
}

export interface ReplRuntimeHost {
  write: (value: unknown) => void;
  writeSystem: (value: string) => void;
  emitImage: (image: {
    bytes?: Uint8Array | Buffer;
    base64?: string;
    mimeType?: string;
    label?: string;
    filepath?: string;
    saveOnly?: boolean;
  }) => Promise<void>;
  sleep: (ms: number) => Promise<void>;
}

export class PersistentJSRepl {
  private context: vm.Context;
  private activeOutputs: string[] = [];
  private activeImages: EmittedImage[] = [];
  private activeSavedImages: Array<{ filepath: string; label?: string }> = [];
  private dataOutputWritten = false;
  private currentSaveImagesOnly = false;
  private readonly setupContext: (ctx: Record<string, unknown>, host: ReplRuntimeHost) => void;
  private readonly onResetCallback?: () => void;

  constructor(
    setupContext: (ctx: Record<string, unknown>, host: ReplRuntimeHost) => void,
    onResetCallback?: () => void
  ) {
    this.setupContext = setupContext;
    this.onResetCallback = onResetCallback;
    this.context = this.buildFreshContext();
  }

  reset(): void {
    this.onResetCallback?.();
    this.context = this.buildFreshContext();
  }

  private buildFreshContext(): vm.Context {
    const host: ReplRuntimeHost = {
      write: (value: unknown) => {
        this.dataOutputWritten = true;
        if (typeof value === "string") {
          this.activeOutputs.push(value);
        } else {
          this.activeOutputs.push(
            util.inspect(value, { depth: 4, maxArrayLength: 100, breakLength: 100 })
          );
        }
      },
      writeSystem: (value: string) => {
        this.activeOutputs.push(value);
      },
      emitImage: async (image) => {
        const mimeType = image.mimeType || "image/png";
        const saveOnly = image.saveOnly ?? this.currentSaveImagesOnly;

        let rawBuf: Buffer | null = null;
        if (image.bytes instanceof Uint8Array || Buffer.isBuffer(image.bytes)) {
          rawBuf = Buffer.from(image.bytes);
        } else if (typeof image.base64 === "string" && image.base64.length > 0) {
          rawBuf = Buffer.from(image.base64, "base64");
        } else {
          throw new Error(
            "emitImage expects { bytes: Uint8Array, mimeType?: string } or { base64: string }"
          );
        }

        if (saveOnly) {
          let targetPath = image.filepath;
          if (!targetPath) {
            const dir = path.join(defaultDataDir(), "screenshots");
            fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
            const ext = mimeType.includes("jpeg") ? "jpg" : "png";
            targetPath = path.join(dir, `shot-${Date.now()}-${Math.random().toString(36).slice(2, 6)}.${ext}`);
            fs.writeFileSync(targetPath, rawBuf, { mode: 0o600 });
          }
          this.dataOutputWritten = true;
          this.activeSavedImages.push({ filepath: targetPath, label: image.label });
          this.activeOutputs.push(
            `[screenshot saved: ${targetPath}${image.label ? ` (${image.label})` : ""}]`
          );
          return;
        }

        const base64 =
          typeof image.base64 === "string" && image.base64.length > 0
            ? image.base64
            : rawBuf.toString("base64");
        this.activeImages.push({ base64, mimeType, label: image.label, filepath: image.filepath });
      },
      sleep: (ms: number) =>
        new Promise((r) => setTimeout(r, Math.max(0, Math.min(ms, 60_000)))),
    };

    const customConsole = {
      log: (...args: unknown[]) => host.write(args.map(formatArg).join(" ")),
      info: (...args: unknown[]) => host.write(args.map(formatArg).join(" ")),
      warn: (...args: unknown[]) => host.write("[warn] " + args.map(formatArg).join(" ")),
      error: (...args: unknown[]) => host.write("[error] " + args.map(formatArg).join(" ")),
    };

    const sandbox: Record<string, unknown> = {
      console: customConsole,
      setTimeout,
      clearTimeout,
      setInterval,
      clearInterval,
      URL,
      URLSearchParams,
      TextEncoder,
      TextDecoder,
      Uint8Array,
      Buffer,
      AbortController,
      AbortSignal,
      structuredClone,
      sleep: host.sleep,
      cuaExt: createCuaExt(),
      // Codex-compatible nodeRepl helper surface
      nodeRepl: {
        write: host.write,
        emitImage: host.emitImage,
      },
    };

    this.setupContext(sandbox, host);
    return vm.createContext(sandbox);
  }

  async execute(code: string, optionsOrTimeout: number | ReplExecOptions = {}): Promise<ReplExecResult> {
    const opts: ReplExecOptions =
      typeof optionsOrTimeout === "number" ? { timeoutMs: optionsOrTimeout } : optionsOrTimeout;

    const trimmed = code.trim();
    if (!trimmed) {
      return {
        text: "Error: code must be non-empty JavaScript.",
        images: [],
        savedImages: [],
        durationMs: 0,
        isError: true,
      };
    }

    const effectiveTimeout = Math.max(
      1000,
      Math.min(MAX_TIMEOUT_MS, opts.timeoutMs ?? DEFAULT_REPL_TIMEOUT_MS)
    );
    this.activeOutputs = [];
    this.activeImages = [];
    this.activeSavedImages = [];
    this.dataOutputWritten = false;
    this.currentSaveImagesOnly = Boolean(opts.saveImagesOnly);
    const started = Date.now();

    let transformed: string;
    try {
      transformed = transformReplSource(trimmed);
    } catch (err) {
      return {
        text: `SyntaxError: ${err instanceof Error ? err.message : String(err)}`,
        images: [],
        savedImages: [],
        durationMs: Date.now() - started,
        isError: true,
      };
    }

    const wrapped = `(async () => {\n${transformed}\n})()`;

    try {
      const script = new vm.Script(wrapped, { filename: "open-computer-use-repl.js" });
      const promise = script.runInContext(this.context, { timeout: effectiveTimeout }) as Promise<unknown>;

      const returnValue = await withTimeout(promise, effectiveTimeout);
      const outputs = [...this.activeOutputs];

      if (!this.dataOutputWritten && this.activeImages.length === 0 && returnValue !== undefined) {
        if (!isOpaqueHandle(returnValue)) {
          outputs.push(
            typeof returnValue === "string"
              ? returnValue
              : util.inspect(returnValue, { depth: 4, maxArrayLength: 100 })
          );
        } else if (outputs.length === 0) {
          outputs.push("(ok)");
        }
      }

      const rawText =
        outputs.join("\n").trim() || (this.activeImages.length > 0 ? "(image emitted)" : "(ok)");
      const guarded = guardTextOutput(rawText, { fullOutput: opts.fullOutput });

      return {
        text: guarded.text,
        images: [...this.activeImages],
        savedImages: [...this.activeSavedImages],
        durationMs: Date.now() - started,
        isError: false,
      };
    } catch (err) {
      const message = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
      const partial = this.activeOutputs.length > 0 ? this.activeOutputs.join("\n") + "\n\n" : "";
      const guarded = guardTextOutput(`${partial}Error during execution:\n${message}`, {
        fullOutput: opts.fullOutput,
      });
      return {
        text: guarded.text,
        images: [...this.activeImages],
        savedImages: [...this.activeSavedImages],
        durationMs: Date.now() - started,
        isError: true,
      };
    }
  }
}

function formatArg(val: unknown): string {
  if (typeof val === "string") return val;
  return util.inspect(val, { depth: 4, maxArrayLength: 100 });
}

function isOpaqueHandle(val: unknown): boolean {
  if (val === null || typeof val !== "object") return false;
  return "__opencuaHandle" in (val as Record<string, unknown>);
}

function withTimeout<T>(promise: Promise<T>, ms: number): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(
        new Error(`JavaScript execution timed out after ${ms}ms. Increase timeout_ms for slow operations.`)
      );
    }, ms);
    promise.then(
      (v) => {
        clearTimeout(timer);
        resolve(v);
      },
      (e) => {
        clearTimeout(timer);
        reject(e);
      }
    );
  });
}
