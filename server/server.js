import { WebSocketServer } from 'ws';
import { exec, execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { readFile, writeFile, rename } from 'node:fs/promises';
import { watchFile } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createServer } from 'node:http';
import os from 'node:os';

const execAsync = promisify(exec);
const execFileAsync = promisify(execFile);
const PORT = 8765;
const CONFIG_PORT = 8766;
const CONFIG_HOST = '127.0.0.1';
const SERVER_DIR = dirname(fileURLToPath(import.meta.url));
const SHORTCUTS_PATH = resolve(SERVER_DIR, 'shortcuts.json');
const CONFIG_HTML_PATH = resolve(SERVER_DIR, 'config.html');

async function getVolume() {
  const { stdout } = await execAsync(
    `osascript -e "output volume of (get volume settings)"`
  );
  return parseInt(stdout.trim(), 10);
}

async function setVolume(level) {
  const clamped = Math.max(0, Math.min(100, Math.round(level)));
  await execAsync(`osascript -e "set volume output volume ${clamped}"`);
  return clamped;
}

async function getMuted() {
  const { stdout } = await execAsync(
    `osascript -e "output muted of (get volume settings)"`
  );
  return stdout.trim() === 'true';
}

async function setMuted(muted) {
  await execAsync(
    `osascript -e "set volume ${muted ? 'with' : 'without'} output muted"`
  );
  return muted;
}

async function loadShortcuts() {
  try {
    const raw = await readFile(SHORTCUTS_PATH, 'utf8');
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    return parsed.filter((s) => s && typeof s.id === 'string');
  } catch (e) {
    if (e.code !== 'ENOENT') console.error('shortcuts load error', e);
    return [];
  }
}

function publicShortcuts(items) {
  return items.map(({ id, label, icon }) => ({
    id,
    label: label ?? id,
    icon: icon ?? null,
  }));
}

let lastShortcutsBroadcast = '';
async function broadcastShortcutsIfChanged() {
  try {
    const items = await loadShortcuts();
    const payload = JSON.stringify({
      type: 'shortcuts',
      items: publicShortcuts(items),
    });
    if (payload === lastShortcutsBroadcast) return;
    lastShortcutsBroadcast = payload;
    for (const c of wss.clients) {
      if (c.readyState === 1) c.send(payload);
    }
  } catch (e) {
    console.error('broadcast shortcuts error', e);
  }
}

const ALLOWED_TYPES = new Set(['applescript', 'shell', 'key', 'open']);

function normalizeShortcut(raw) {
  if (!raw || typeof raw !== 'object') return null;
  const { id, label, type, icon } = raw;
  if (typeof id !== 'string' || id.trim() === '') return null;
  if (!ALLOWED_TYPES.has(type)) return null;
  const out = {
    id: id.trim(),
    label: typeof label === 'string' && label.trim() !== '' ? label : id,
    type,
  };
  if (typeof icon === 'string' && icon.trim() !== '') out.icon = icon;
  if (type === 'applescript' || type === 'shell') {
    if (typeof raw.command !== 'string' || raw.command === '') return null;
    out.command = raw.command;
  } else if (type === 'key') {
    if (typeof raw.key !== 'string' || raw.key === '') return null;
    out.key = raw.key;
    out.modifiers = Array.isArray(raw.modifiers)
      ? raw.modifiers.filter((m) => typeof m === 'string')
      : [];
  } else if (type === 'open') {
    if (typeof raw.target !== 'string' || raw.target.trim() === '') return null;
    out.target = raw.target.trim();
  }
  return out;
}

async function saveShortcuts(items) {
  if (!Array.isArray(items)) throw new Error('expected array');
  const seen = new Set();
  const normalized = [];
  for (const raw of items) {
    const item = normalizeShortcut(raw);
    if (!item) throw new Error(`invalid shortcut: ${JSON.stringify(raw)}`);
    if (seen.has(item.id)) throw new Error(`duplicate id: ${item.id}`);
    seen.add(item.id);
    normalized.push(item);
  }
  const tmp = `${SHORTCUTS_PATH}.tmp`;
  await writeFile(tmp, `${JSON.stringify(normalized, null, 2)}\n`, 'utf8');
  await rename(tmp, SHORTCUTS_PATH);
  return normalized;
}

const MODIFIER_MAP = {
  command: 'command down',
  cmd: 'command down',
  control: 'control down',
  ctrl: 'control down',
  option: 'option down',
  alt: 'option down',
  shift: 'shift down',
};

async function runKeystroke(key, modifiers) {
  if (typeof key !== 'string' || key.length === 0) {
    throw new Error('invalid key');
  }
  const escapedKey = key.replace(/\\/g, '\\\\').replace(/"/g, '\\"');
  const mods = Array.isArray(modifiers)
    ? modifiers
        .map((m) => MODIFIER_MAP[String(m).toLowerCase()])
        .filter(Boolean)
    : [];
  const usingClause = mods.length ? ` using {${mods.join(', ')}}` : '';
  const script = `tell application "System Events" to keystroke "${escapedKey}"${usingClause}`;
  await execFileAsync('osascript', ['-e', script]);
}

async function runOpen(target) {
  if (typeof target !== 'string' || target === '') throw new Error('missing target');
  const expanded = target.replace(/^~(?=\/|$)/, os.homedir());
  const isUrl = /^[a-z][a-z0-9+.-]*:\/\//i.test(expanded);
  const isPath = expanded.startsWith('/') || expanded.startsWith('.');
  const args = isUrl || isPath ? [expanded] : ['-a', expanded];
  await execFileAsync('open', args);
}

async function runShortcut(item) {
  switch (item.type) {
    case 'applescript':
      if (typeof item.command !== 'string') throw new Error('missing command');
      await execFileAsync('osascript', ['-e', item.command]);
      return;
    case 'shell':
      if (typeof item.command !== 'string') throw new Error('missing command');
      await execAsync(item.command);
      return;
    case 'key':
      await runKeystroke(item.key, item.modifiers);
      return;
    case 'open':
      await runOpen(item.target);
      return;
    default:
      throw new Error(`unknown shortcut type: ${item.type}`);
  }
}

function getLocalIPs() {
  const ips = [];
  for (const ifaces of Object.values(os.networkInterfaces())) {
    for (const i of ifaces ?? []) {
      if (i.family === 'IPv4' && !i.internal) ips.push(i.address);
    }
  }
  return ips;
}

const wss = new WebSocketServer({ port: PORT });

let lastMuted = false;
let lastVolume = 0;
let pendingVolume = null;
let volumeRunning = false;

async function applyVolumeLoop() {
  if (volumeRunning) return;
  volumeRunning = true;
  try {
    while (pendingVolume !== null) {
      const target = pendingVolume;
      pendingVolume = null;
      lastVolume = await setVolume(target);
      broadcast({ type: 'state', volume: lastVolume, muted: lastMuted });
    }
  } catch (e) {
    console.error('volume error', e);
  } finally {
    volumeRunning = false;
  }
}

wss.on('connection', (ws) => {
  console.log('[+] client connected');

  ws.on('message', async (raw) => {
    let msg;
    try {
      msg = JSON.parse(raw.toString());
    } catch {
      return;
    }

    try {
      if (msg.type === 'set_volume') {
        pendingVolume = msg.value;
        applyVolumeLoop();
      } else if (msg.type === 'set_muted') {
        lastMuted = await setMuted(!!msg.value);
        broadcast({ type: 'state', volume: lastVolume, muted: lastMuted });
      } else if (msg.type === 'get_state') {
        [lastVolume, lastMuted] = await Promise.all([getVolume(), getMuted()]);
        ws.send(JSON.stringify({ type: 'state', volume: lastVolume, muted: lastMuted }));
      } else if (msg.type === 'get_shortcuts') {
        const items = await loadShortcuts();
        ws.send(
          JSON.stringify({ type: 'shortcuts', items: publicShortcuts(items) })
        );
      } else if (msg.type === 'run_shortcut') {
        const items = await loadShortcuts();
        const item = items.find((s) => s.id === msg.id);
        if (!item) {
          ws.send(
            JSON.stringify({
              type: 'shortcut_result',
              id: msg.id,
              ok: false,
              error: 'not found',
            })
          );
        } else {
          try {
            await runShortcut(item);
            ws.send(
              JSON.stringify({ type: 'shortcut_result', id: item.id, ok: true })
            );
          } catch (err) {
            ws.send(
              JSON.stringify({
                type: 'shortcut_result',
                id: item.id,
                ok: false,
                error: String(err.message ?? err),
              })
            );
          }
        }
      }
    } catch (e) {
      console.error('cmd error', e);
    }
  });

  ws.on('close', () => console.log('[-] client disconnected'));

  (async () => {
    try {
      [lastVolume, lastMuted] = await Promise.all([getVolume(), getMuted()]);
    } catch (e) {
      console.error('initial state error', e);
    }
    if (ws.readyState !== 1) return;
    ws.send(JSON.stringify({ type: 'state', volume: lastVolume, muted: lastMuted }));
    try {
      const items = await loadShortcuts();
      ws.send(JSON.stringify({ type: 'shortcuts', items: publicShortcuts(items) }));
    } catch (e) {
      console.error('initial shortcuts error', e);
    }
  })();
});

function broadcast(payload) {
  const data = JSON.stringify(payload);
  for (const c of wss.clients) {
    if (c.readyState === 1) c.send(data);
  }
}

console.log(`mac-remote server listening on :${PORT}`);
console.log('Reachable at:', getLocalIPs().map((ip) => `ws://${ip}:${PORT}`).join(', '));

let adbReady = false;
function setupAdbReverse(silent) {
  exec(`adb reverse tcp:${PORT} tcp:${PORT}`, (err) => {
    if (err) {
      if (adbReady) console.log('[adb] forward lost (device unplugged?)');
      adbReady = false;
      if (!silent) console.log('[adb] no device or adb not installed — Android USB forwarding inactive');
    } else {
      if (!adbReady) console.log(`[adb] Android USB forwarding ready (tcp:${PORT})`);
      adbReady = true;
    }
  });
}
setupAdbReverse(false);
setInterval(() => setupAdbReverse(true), 5000);

const configServer = createServer(async (req, res) => {
  try {
    if (req.method === 'GET' && (req.url === '/' || req.url === '/index.html')) {
      const html = await readFile(CONFIG_HTML_PATH);
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8' });
      res.end(html);
      return;
    }
    if (req.method === 'GET' && req.url === '/api/shortcuts') {
      const items = await loadShortcuts();
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(items));
      return;
    }
    if (req.method === 'POST' && req.url === '/api/shortcuts') {
      let body = '';
      for await (const chunk of req) body += chunk;
      try {
        const items = JSON.parse(body);
        const saved = await saveShortcuts(items);
        await broadcastShortcutsIfChanged();
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: true, items: saved }));
      } catch (err) {
        res.writeHead(400, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: false, error: String(err.message ?? err) }));
      }
      return;
    }
    res.writeHead(404);
    res.end('not found');
  } catch (err) {
    res.writeHead(500);
    res.end(String(err.message ?? err));
  }
});
configServer.listen(CONFIG_PORT, CONFIG_HOST, () => {
  console.log(`config GUI: http://${CONFIG_HOST}:${CONFIG_PORT}/`);
});

watchFile(SHORTCUTS_PATH, { interval: 1000 }, (curr, prev) => {
  if (curr.mtimeMs !== prev.mtimeMs) broadcastShortcutsIfChanged();
});
broadcastShortcutsIfChanged();
