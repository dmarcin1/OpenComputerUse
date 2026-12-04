#!/usr/bin/env node
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");
const mcpEntry = path.join(repoRoot, "packages", "mcp-server", "dist", "index.js");
const skillSrc = path.join(repoRoot, "skills", "open-computer-use", "SKILL.md");
const nodeBin = fs.existsSync("/opt/homebrew/bin/node")
  ? "/opt/homebrew/bin/node"
  : fs.existsSync("/usr/local/bin/node")
    ? "/usr/local/bin/node"
    : process.execPath;

const args = process.argv.slice(2);
const mode = args.includes("--tools")
  ? "tools"
  : args.includes("--hybrid")
    ? "hybrid"
    : "repl";
const enableBrowser = args.includes("--enable-browser");
const saveImagesOnly = args.includes("--save-images-only");

const serverArgs = [mcpEntry, "--mode", mode];
if (enableBrowser) serverArgs.push("--enable-browser");
if (saveImagesOnly) serverArgs.push("--save-images-only");

const mcpEntryConfig = {
  command: nodeBin,
  args: serverArgs,
};

let performedAction = false;

if (args.includes("--apply-antigravity")) {
  const agyConfigPath = path.join(os.homedir(), ".gemini", "config", "mcp_config.json");
  let existing = { mcpServers: {} };
  if (fs.existsSync(agyConfigPath)) {
    const raw = fs.readFileSync(agyConfigPath, "utf8").trim();
    if (raw) {
      existing = JSON.parse(raw);
      if (!existing.mcpServers || typeof existing.mcpServers !== "object") {
        existing.mcpServers = {};
      }
    }
  }
  delete existing.mcpServers.opencua;
  existing.mcpServers["open-computer-use"] = mcpEntryConfig;
  fs.mkdirSync(path.dirname(agyConfigPath), { recursive: true });
  fs.writeFileSync(agyConfigPath, JSON.stringify(existing, null, 2) + "\n", "utf8");
  console.log(`Updated Antigravity MCP config: ${agyConfigPath}`);
  performedAction = true;
}

if (args.includes("--install-skill") || args.includes("--install-skill-all")) {
  const targets = [
    path.join(os.homedir(), ".gemini", "config", "skills", "open-computer-use", "SKILL.md"),
  ];
  if (args.includes("--install-skill-all")) {
    targets.push(
      path.join(os.homedir(), ".claude", "skills", "open-computer-use", "SKILL.md"),
      path.join(os.homedir(), ".codex", "skills", "open-computer-use", "SKILL.md")
    );
  }
  for (const dest of targets) {
    fs.mkdirSync(path.dirname(dest), { recursive: true });
    fs.copyFileSync(skillSrc, dest);
    console.log(`Installed SKILL.md -> ${dest}`);
  }
  performedAction = true;
}

if (args.includes("--link-cli")) {
  const localBinDir = path.join(os.homedir(), ".local", "bin");
  const wrapperPath = path.join(localBinDir, "open-computer-use");
  fs.mkdirSync(localBinDir, { recursive: true });
  fs.writeFileSync(
    wrapperPath,
    `#!/usr/bin/env bash\nexec "${nodeBin}" "${mcpEntry}" "$@"\n`,
    { mode: 0o755 }
  );
  console.log(`Installed CLI wrapper -> ${wrapperPath}`);
  performedAction = true;
}

if (performedAction) {
  process.exit(0);
}

console.log(`# Open Computer Use — Zero-Install MCP & CLI Configuration (mode=${mode}, browser=${enableBrowser})

## 1. Antigravity (~/.gemini/config/mcp_config.json) / Cursor / Windsurf / Claude Desktop
${JSON.stringify({ mcpServers: { "open-computer-use": mcpEntryConfig } }, null, 2)}

## 2. Claude Code CLI
claude mcp add open-computer-use -- ${nodeBin} ${serverArgs.join(" ")}

## 3. Codex CLI (~/.codex/config.toml)
[mcp_servers.open-computer-use]
command = "${nodeBin}"
args = ${JSON.stringify(serverArgs)}

## 4. Universal Streamable HTTP (any LLM / LangGraph / OpenAI SDK / ADK)
${nodeBin} ${mcpEntry} --mode ${mode} --http --port 3847
# MCP Endpoint: http://127.0.0.1:3847/mcp
# Health Check: http://127.0.0.1:3847/health

Quick install flags:
  --apply-antigravity  Write MCP config to ~/.gemini/config/mcp_config.json
  --install-skill      Install SKILL.md to Antigravity (~/.gemini/config/skills/open-computer-use/)
  --install-skill-all  Install SKILL.md to Antigravity, Claude Code, and Codex
  --link-cli           Install ~/.local/bin/open-computer-use CLI wrapper
`);
