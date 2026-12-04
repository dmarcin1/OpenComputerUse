import fs from "node:fs";
import os from "node:os";
import path from "node:path";

export const DEFAULT_MAX_OUTPUT_BYTES = 32 * 1024;
export const DEFAULT_MAX_OUTPUT_LINES = 800;

export interface OutputGuardOptions {
  fullOutput?: boolean;
  maxBytes?: number;
  maxLines?: number;
  outputDir?: string;
}

export function defaultOutputsDir(): string {
  const home =
    process.env.OPEN_COMPUTER_USE_HOME?.trim() || path.join(os.homedir(), ".open-computer-use");
  return path.join(home, "outputs");
}

/**
 * Prevents oversized AX trees or logs from flooding the LLM context window.
 * Instead of silently dropping the middle, saves the complete text to ~/.open-computer-use/outputs/
 * (0600 permissions) and returns a head+tail preview with the file path.
 */
export function guardTextOutput(text: string, opts: OutputGuardOptions = {}): {
  text: string;
  spilled: boolean;
  filepath?: string;
} {
  if (opts.fullOutput) {
    return { text, spilled: false };
  }

  const maxBytes = opts.maxBytes ?? DEFAULT_MAX_OUTPUT_BYTES;
  const maxLines = opts.maxLines ?? DEFAULT_MAX_OUTPUT_LINES;
  const byteLen = Buffer.byteLength(text, "utf8");
  const lines = text.split(/\r?\n/u);

  if (byteLen <= maxBytes && lines.length <= maxLines) {
    return { text, spilled: false };
  }

  const dir = opts.outputDir ?? defaultOutputsDir();
  fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  const filename = `out-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.txt`;
  const filepath = path.join(dir, filename);
  fs.writeFileSync(filepath, text, { encoding: "utf8", mode: 0o600 });
  pruneOldOutputs(dir, 40);

  const headLines = lines.slice(0, 120);
  const tailLines = lines.slice(-40);
  let preview = [
    headLines.join("\n"),
    `\n... [output spilled to disk: ${lines.length} lines / ${(byteLen / 1024).toFixed(1)} KB -> ${filepath}]`,
    `... [tip: use cuaExt.queryAX(ax, "term1|term2") to filter AX trees, or pass full_output: true]\n`,
    tailLines.join("\n"),
  ].join("\n");

  if (Buffer.byteLength(preview, "utf8") > maxBytes) {
    const half = Math.floor(maxBytes * 0.45);
    preview =
      text.slice(0, half) +
      `\n\n... [output spilled to disk: ${lines.length} lines / ${(byteLen / 1024).toFixed(1)} KB -> ${filepath}] ...\n\n` +
      text.slice(-Math.floor(maxBytes * 0.2));
  }

  return { text: preview, spilled: true, filepath };
}

function pruneOldOutputs(dir: string, keepCount: number): void {
  try {
    const entries = fs
      .readdirSync(dir)
      .filter((f) => f.startsWith("out-") && f.endsWith(".txt"))
      .map((f) => {
        const full = path.join(dir, f);
        return { full, mtime: fs.statSync(full).mtimeMs };
      })
      .sort((a, b) => b.mtime - a.mtime);

    for (const stale of entries.slice(keepCount)) {
      try {
        fs.unlinkSync(stale.full);
      } catch {
        // Ignore cleanup race
      }
    }
  } catch {
    // Ignore prune errors
  }
}
