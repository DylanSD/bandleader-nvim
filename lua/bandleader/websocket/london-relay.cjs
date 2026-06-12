// London WebSocket relay — keeps a persistent WebSocket connection to the
// london-nvim-server and forwards messages bidirectionally via stdin/stdout.
//
// Usage: node london-relay.mjs ws://127.0.0.1:4096
//
// Stdin  → WebSocket (each line is a JSON message to send)
// Stdout ← WebSocket (each JSON message received is printed on its own line)
//
// Protocol:
//   - On successful connection, prints "__connected__\n" to stdout
//   - Each line on stdin is parsed as JSON and sent to the server
//   - Each message received from the server is printed as JSON to stdout
//   - On exit, the process exits with code 0

let WebSocket;
const path = require("path");
const os = require("os");

function requireWs() {
  // Try standard require first (works when NODE_PATH is set)
  try { return require("ws"); } catch {}

  // Try NVM global paths (NVM dirs keep the "v" prefix, e.g. v22.22.2)
  const nvmPaths = [
    process.env.NVM_DIR && path.join(process.env.NVM_DIR, "versions/node", process.version, "lib/node_modules"),
    path.join(os.homedir(), ".nvm/versions/node", process.version, "lib/node_modules"),
    process.env.PREFIX && path.join(process.env.PREFIX, "lib/node_modules"),
  ].filter(Boolean);

  for (const p of nvmPaths) {
    try {
      return require(path.join(p, "ws"));
    } catch {}
  }

  // Try system global
  try { return require("ws"); } catch {}

  return null;
}

WebSocket = requireWs();
if (!WebSocket) {
  process.stderr.write("Error: ws package not found. Install with: npm install -g ws\n");
  process.exit(1);
}

const url = process.argv[2];
if (!url) {
  process.stderr.write("Usage: node london-relay.mjs <ws-url>\n");
  process.exit(1);
}

let ws = null;
let reconnectTimer = null;
let reconnectDelay = 2000;
const maxReconnectDelay = 30000;

function connect() {
  if (ws) {
    ws.removeAllListeners();
    ws.close();
  }

  ws = new WebSocket(url);

  ws.on("open", () => {
    process.stdout.write("__connected__\n");
    reconnectDelay = 2000;
  });

  ws.on("message", (data) => {
    const msg = data.toString();
    try {
      const parsed = JSON.parse(msg);
      process.stdout.write(JSON.stringify(parsed) + "\n");
    } catch {
      process.stdout.write(msg + "\n");
    }
  });

  ws.on("error", (err) => {
    process.stderr.write(`WebSocket error: ${err.message}\n`);
  });

  ws.on("close", () => {
    ws = null;
    reconnectTimer = setTimeout(() => {
      reconnectDelay = Math.min(reconnectDelay * 2, maxReconnectDelay);
      connect();
    }, reconnectDelay);
  });
}

process.stdin.setEncoding("utf-8");
process.stdin.on("data", (chunk) => {
  const lines = chunk.toString().split("\n");
  for (const line of lines) {
    const trimmed = line.trim();
    if (trimmed === "" || trimmed === "__connected__") continue;
    if (ws && ws.readyState === WebSocket.OPEN) {
      try {
        ws.send(trimmed);
      } catch (err) {
        process.stderr.write(`Send error: ${err.message}\n`);
      }
    }
  }
});

process.on("SIGINT", () => {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  if (ws) ws.close();
  process.exit(0);
});

process.on("SIGTERM", () => {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  if (ws) ws.close();
  process.exit(0);
});

connect();
