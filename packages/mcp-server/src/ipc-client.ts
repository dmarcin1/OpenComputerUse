import { spawn } from "node:child_process";
import fs from "node:fs";
import net from "node:net";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type {
  ActionResult,
  AppInfo,
  AppWindowInfo,
  NativeAppStateResponse,
  NativePingResponse,
  OCRResult,
  PolicySnapshot,
  ScreenshotMetadata,
} from "./types.js";

export const EXPECTED_IPC_VERSION = "OpenComputerUseIPC-1";
const MAX_FRAME_BYTES = 16 * 1024 * 1024;
const DEFAULT_RPC_TIMEOUT_MS = 120_000;

export class OpenCUARPCError extends Error {
  readonly code: number;

  constructor(code: number, message: string) {
    super(message);
    this.name = "OpenComputerUseRPCError";
    this.code = code;
  }
}

export function encodeFrame(jsonPayload: string): Buffer {
  const body = Buffer.from(jsonPayload, "utf8");
  if (body.length > MAX_FRAME_BYTES) {
    throw new Error(`Open Computer Use IPC frame too large: ${body.length} bytes`);
  }
  const frame = Buffer.allocUnsafe(4 + body.length);
  frame.writeUInt32LE(body.length, 0);
  body.copy(frame, 4);
  return frame;
}

export function decodeFrames(buffer: Buffer): { messages: string[]; remaining: Buffer } {
  const messages: string[] = [];
  let offset = 0;
  while (buffer.length - offset >= 4) {
    const length = buffer.readUInt32LE(offset);
    if (length > MAX_FRAME_BYTES) {
      throw new Error(`Incoming Open Computer Use IPC frame too large: ${length} bytes`);
    }
    const total = 4 + length;
    if (buffer.length - offset < total) {
      break;
    }
    messages.push(buffer.subarray(offset + 4, offset + total).toString("utf8"));
    offset += total;
  }
  return {
    messages,
    remaining: offset > 0 ? buffer.subarray(offset) : buffer,
  };
}

export function defaultDataDir(): string {
  return (
    process.env.OPEN_COMPUTER_USE_HOME?.trim() || path.join(os.homedir(), ".open-computer-use")
  );
}

export function defaultSocketPath(): string {
  const customSocket = process.env.OPEN_COMPUTER_USE_SOCKET_PATH?.trim();
  if (customSocket) return customSocket;
  return path.join(defaultDataDir(), "ipc", "service.sock");
}

export function findDaemonBinary(): string | null {
  const moduleDir = path.dirname(fileURLToPath(import.meta.url));
  const repoRoot = path.resolve(moduleDir, "..", "..", "..");

  const candidates = [
    process.env.OPEN_COMPUTER_USE_BIN_PATH?.trim(),
    path.join(repoRoot, "bin", "open-computer-use-daemon"),
    path.join(repoRoot, "native-macos", ".build", "release", "open-computer-use-daemon"),
    path.join(repoRoot, "native-macos", ".build", "debug", "open-computer-use-daemon"),
  ].filter((p): p is string => Boolean(p));

  for (const binPath of candidates) {
    if (fs.existsSync(binPath)) {
      return binPath;
    }
  }
  return null;
}

interface PendingCall {
  resolve: (value: unknown) => void;
  reject: (reason: Error) => void;
  timer: NodeJS.Timeout;
}

export class NativeIPCClient {
  private readonly socketPath: string;
  private socket: net.Socket | null = null;
  private connectPromise: Promise<net.Socket> | null = null;
  private readBuffer: Buffer = Buffer.alloc(0);
  private nextId = 1;
  private readonly pending = new Map<number, PendingCall>();

  constructor(socketPath: string = defaultSocketPath()) {
    this.socketPath = socketPath;
  }

  async ping(timeoutMs = 3000): Promise<NativePingResponse> {
    return this.request<NativePingResponse>("ping", {}, timeoutMs);
  }

  /**
   * Probes an already-running daemon without triggering auto-launch.
   */
  async pingIfRunning(timeoutMs = 1500): Promise<NativePingResponse | null> {
    if (!fs.existsSync(this.socketPath)) return null;
    try {
      const sock = await this.openSocketOnce(timeoutMs);
      void sock;
      return await this.request<NativePingResponse>("ping", {}, timeoutMs);
    } catch {
      return null;
    }
  }

  async listApps(includeInstalled = true): Promise<AppInfo[]> {
    return this.request<AppInfo[]>("listApps", { includeInstalled }, 20_000);
  }

  async launchApp(
    app: string,
    activate = false
  ): Promise<{ id: string; displayName: string; pid: number }> {
    return this.request("launchApp", { app, activate }, 25_000);
  }

  async authorizeApp(app: string): Promise<{ ok: boolean; id: string; displayName: string; pid: number }> {
    return this.request("authorizeApp", { app }, DEFAULT_RPC_TIMEOUT_MS);
  }

  async listWindows(app: string): Promise<{ app: string; displayName: string; count: number; windows: AppWindowInfo[] }> {
    return this.request("listWindows", { app }, 20_000);
  }

  async getAppState(params: {
    app: string;
    windowId?: number;
    windowTitle?: string;
    disableDiff?: boolean;
    includeScreenshot?: boolean;
    annotate?: boolean;
    maxNodes?: number;
    noWait?: boolean;
  }): Promise<NativeAppStateResponse> {
    return this.request<NativeAppStateResponse>("getAppState", params, DEFAULT_RPC_TIMEOUT_MS);
  }

  async getScreenshot(params: {
    app: string;
    windowId?: number;
    annotate?: boolean;
    fullScreen?: boolean;
    maxWidth?: number;
    noWait?: boolean;
  }): Promise<ScreenshotMetadata> {
    return this.request<ScreenshotMetadata>("getScreenshot", params, 30_000);
  }

  async ocr(params: {
    app?: string;
    windowId?: number;
    imagePath?: string;
    region?: [number, number, number, number];
    languages?: string[];
    fullScreen?: boolean;
    noWait?: boolean;
  }): Promise<OCRResult> {
    return this.request<OCRResult>("ocr", params, 30_000);
  }

  async performAction(
    app: string,
    action: Record<string, unknown>,
    windowId?: number
  ): Promise<ActionResult> {
    return this.request<ActionResult>(
      "performAction",
      { app, action, ...(windowId ? { windowId } : {}) },
      DEFAULT_RPC_TIMEOUT_MS
    );
  }

  async stopSession(): Promise<{ stopped: boolean }> {
    return this.request("stopSession", {}, 5000);
  }

  async resetState(app?: string, windowId?: number): Promise<{ reset: boolean }> {
    return this.request(
      "resetState",
      { ...(app ? { app } : {}), ...(windowId ? { windowId } : {}) },
      5000
    );
  }

  async getPermissions(): Promise<{ accessibility: boolean; screenRecording: boolean }> {
    return this.request("getPermissions", {}, 5000);
  }

  async requestPermissions(
    accessibility = true,
    screenRecording = true
  ): Promise<{ accessibility: boolean; screenRecording: boolean }> {
    return this.request("requestPermissions", { accessibility, screenRecording }, 10_000);
  }

  async authenticate(reason: string): Promise<{ ok: boolean; unavailable: boolean; error: string | null }> {
    return this.request("authenticate", { reason }, DEFAULT_RPC_TIMEOUT_MS);
  }

  async getPolicy(): Promise<PolicySnapshot> {
    return this.request<PolicySnapshot>("getPolicy", {}, 5000);
  }

  async setPolicy(policy: Record<string, unknown>): Promise<PolicySnapshot> {
    return this.request<PolicySnapshot>("setPolicy", policy, DEFAULT_RPC_TIMEOUT_MS);
  }

  async request<T = unknown>(
    method: string,
    params: Record<string, unknown> = {},
    timeoutMs = DEFAULT_RPC_TIMEOUT_MS
  ): Promise<T> {
    const sock = await this.ensureConnected();
    const id = this.nextId++;
    const payload = JSON.stringify({
      jsonrpc: "2.0",
      id,
      method,
      params,
    });

    return new Promise<T>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`Open Computer Use IPC request '${method}' timed out after ${timeoutMs}ms`));
      }, timeoutMs);

      this.pending.set(id, {
        resolve: resolve as (v: unknown) => void,
        reject,
        timer,
      });

      try {
        sock.write(encodeFrame(payload));
      } catch (err) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(err instanceof Error ? err : new Error(String(err)));
      }
    });
  }

  close(): void {
    const sock = this.socket;
    this.socket = null;
    this.connectPromise = null;
    if (sock) {
      sock.destroy();
    }
    this.rejectAllPending(new Error("Open Computer Use IPC client closed"));
  }

  private async ensureConnected(): Promise<net.Socket> {
    if (this.socket && !this.socket.destroyed) {
      return this.socket;
    }
    if (this.connectPromise) {
      return this.connectPromise;
    }

    this.connectPromise = this.connectWithAutoLaunch().finally(() => {
      this.connectPromise = null;
    });
    return this.connectPromise;
  }

  private async connectWithAutoLaunch(): Promise<net.Socket> {
    try {
      return await this.openSocketOnce(350);
    } catch {
      await this.launchNativeDaemon();
    }

    const deadline = Date.now() + 7000;
    let lastError: Error | null = null;
    while (Date.now() < deadline) {
      try {
        return await this.openSocketOnce(800);
      } catch (err) {
        lastError = err instanceof Error ? err : new Error(String(err));
        await new Promise((r) => setTimeout(r, 120));
      }
    }

    throw new Error(
      `Failed to connect to open-computer-use-daemon at ${this.socketPath}: ${lastError?.message ?? "timeout"}. ` +
        `Run 'npm run build:native' in OpenComputerUse first.`
    );
  }

  /**
   * Zero-install daemon launch: spawns the compiled native binary directly so it inherits
   * macOS TCC permissions from the host (Antigravity / Terminal / Cursor / Claude Code)
   * without requiring any /Applications/*.app installation.
   */
  private async launchNativeDaemon(): Promise<void> {
    if (process.env.OPEN_COMPUTER_USE_NO_AUTOLAUNCH === "1") {
      return;
    }

    const binPath = findDaemonBinary();
    if (!binPath) {
      throw new Error(
        "Native daemon binary 'bin/open-computer-use-daemon' not found. Run 'npm run build:native' first."
      );
    }

    const args = process.env.OPEN_COMPUTER_USE_HEADLESS === "1" ? ["--headless"] : [];
    const child = spawn(binPath, args, {
      stdio: "ignore",
      detached: true,
      env: {
        ...process.env,
        OPEN_COMPUTER_USE_SOCKET_PATH: this.socketPath,
      },
    });
    child.unref();
  }

  private openSocketOnce(timeoutMs: number): Promise<net.Socket> {
    return new Promise((resolve, reject) => {
      const sock = net.createConnection(this.socketPath);
      let settled = false;

      const timer = setTimeout(() => {
        if (!settled) {
          settled = true;
          sock.destroy();
          reject(new Error(`Socket connect timed out (${this.socketPath})`));
        }
      }, timeoutMs);

      sock.once("connect", () => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        this.attachSocket(sock);
        resolve(sock);
      });

      sock.once("error", (err) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        sock.destroy();
        reject(err);
      });
    });
  }

  private attachSocket(sock: net.Socket): void {
    this.socket = sock;
    this.readBuffer = Buffer.alloc(0);

    sock.on("data", (chunk: Buffer) => {
      this.readBuffer = Buffer.concat([this.readBuffer, chunk]);
      try {
        const { messages, remaining } = decodeFrames(this.readBuffer);
        this.readBuffer = remaining;
        for (const msg of messages) {
          this.handleMessage(msg);
        }
      } catch (err) {
        const error = err instanceof Error ? err : new Error(String(err));
        sock.destroy(error);
      }
    });

    sock.on("error", (err) => {
      if (this.socket === sock) {
        this.socket = null;
      }
      this.rejectAllPending(err);
    });

    sock.on("close", () => {
      if (this.socket === sock) {
        this.socket = null;
      }
      this.rejectAllPending(new Error("Open Computer Use native daemon connection closed"));
    });
  }

  private handleMessage(raw: string): void {
    let parsed: { id?: number; result?: unknown; error?: { code?: number; message?: string } };
    try {
      parsed = JSON.parse(raw);
    } catch {
      return;
    }
    if (typeof parsed.id !== "number") return;
    const call = this.pending.get(parsed.id);
    if (!call) return;
    this.pending.delete(parsed.id);
    clearTimeout(call.timer);

    if (parsed.error) {
      call.reject(
        new OpenCUARPCError(
          parsed.error.code ?? -32603,
          parsed.error.message ?? "Unknown Open Computer Use RPC error"
        )
      );
    } else {
      call.resolve(parsed.result);
    }
  }

  private rejectAllPending(err: Error): void {
    for (const [id, call] of this.pending) {
      clearTimeout(call.timer);
      call.reject(err);
      this.pending.delete(id);
    }
  }
}
