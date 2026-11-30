'use strict';
// A small multi-node WoW world for testing iZeroth_Scrolls against the real AzNet SDK.
//
// Every node is its own fengari Lua state running wow-mock.lua, a few per-node overrides, and the
// addon files in .toc order. Addon messages are routed between nodes by this file:
//   * each step of tickAll() runs __tick(dt) on every node, then delivers what was sent so far;
//   * GUILD frames go to every other node in the same guild, WHISPER frames to the named node;
//   * delivery always happens after the step, never re-entrantly inside SendAddonMessage.
//
// Sources are sibling repo checkouts, never the live game folder:
//   AzNet   : $AZNET_DIR or ../../AzNet   (its test/harness-env.js provides fengari + wow-mock.lua)
//   iZeroth : $IZEROTH_DIR or ../../iZeroth
//   Scrolls : this repo
//   Yell    : $YELL_DIR or ../../iZeroth_Yell (optional, opts.yell)
// AzNet is read-only from here: nothing in this file writes to it.
const fs = require('node:fs');
const path = require('node:path');

const AZNET_DIR = process.env.AZNET_DIR ? path.resolve(process.env.AZNET_DIR) : path.resolve(__dirname, '../../AzNet');
const H = require(path.join(AZNET_DIR, 'test/harness-env'));
const IZEROTH_DIR = process.env.IZEROTH_DIR ? path.resolve(process.env.IZEROTH_DIR) : path.resolve(__dirname, '../../iZeroth');
const SCROLLS_DIR = path.resolve(__dirname, '..');
const YELL_DIR = process.env.YELL_DIR ? path.resolve(process.env.YELL_DIR) : path.resolve(__dirname, '../../iZeroth_Yell');

const { lua, lauxlib, lualib, to_luastring } = H.fengari;
const IZEROTH_FILES = ['Base.lua', 'Kit.lua', 'Phone.lua', 'Apps.lua'];

// Lua strings come back from __json as one JS char per byte; turn them back into UTF-8 text.
function utf8ify(v) {
  if (typeof v === 'string') return Buffer.from(v, 'latin1').toString('utf8');
  if (Array.isArray(v)) return v.map(utf8ify);
  if (v && typeof v === 'object') {
    const o = {};
    for (const [k, x] of Object.entries(v)) o[k] = utf8ify(x);
    return o;
  }
  return v;
}

const PRELUDE = String.raw`
unpack = unpack or table.unpack
function issecretvalue() return false end
function wipe(t) for k in pairs(t) do t[k] = nil end return t end
date = date or (os and os.date) or function() return "" end
function strtrim(s) return (string.gsub(s or "", "^%s*(.-)%s*$", "%1")) end
local enc
enc = function(v, out)
  local t = type(v)
  if v == nil then out[#out + 1] = "null"
  elseif t == "boolean" then out[#out + 1] = tostring(v)
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then out[#out + 1] = "null"
    else out[#out + 1] = string.format("%.17g", v) end
  elseif t == "string" then out[#out + 1] = '"' .. v:gsub('[%c"\\\128-\255]', function(c) return string.format("\\u%04x", c:byte()) end) .. '"'
  elseif t == "table" then
    local n = #v
    local isArr = n > 0 or next(v) == nil
    if isArr then for k in pairs(v) do if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then isArr = false break end end end
    if isArr then
      out[#out + 1] = "["
      for i = 1, n do if i > 1 then out[#out + 1] = "," end enc(v[i], out) end
      out[#out + 1] = "]"
    else
      out[#out + 1] = "{"
      local first = true
      for k, val in pairs(v) do
        if (type(k) == "string" or type(k) == "number") and type(val) ~= "function" then
          if not first then out[#out + 1] = "," end
          first = false
          out[#out + 1] = string.format("%q", tostring(k)) .. ":"
          enc(val, out)
        end
      end
      out[#out + 1] = "}"
    end
  else out[#out + 1] = "null" end
end
function __json(v) local out = {}; enc(v, out); return table.concat(out) end
`;

function nodeOverrides(name, guild) {
  return `
__node = { name = ${JSON.stringify(name)}, guild = ${JSON.stringify(guild)} }
function UnitName(u) if u == "player" or u == nil then return __node.name, "" end return nil end
function UnitFullName(u) if u == "player" or u == nil then return __node.name, "" end return nil end
function GetRealmName() return "" end
function GetCurrentRegion() return 1 end
function IsInGuild() return __node.guild ~= nil end
function IsInGroup() return false end
function IsInRaid() return false end
function IsInInstance() return false end
function InCombatLockdown() return false end
function IsEncounterInProgress() return false end
function GetNumGuildMembers() return 0 end
function GetGuildRosterInfo() return nil end
function BNGetNumFriends() return 0, 0 end
C_BattleNet = {
  GetFriendAccountInfo = function() return nil end,
  GetFriendNumGameAccounts = function() return 0 end,
  GetFriendGameAccountInfo = function() return nil end,
  GetGameAccountInfoByID = function() return nil end,
  SendGameData = function() return false end,
}
function BNSendGameData() return false end
C_FriendList = {
  ShowFriends = function() end,
  GetNumFriends = function() return 0 end,
  GetFriendInfoByIndex = function() return nil end,
  GetFriendInfo = function() return nil end,
  IsIgnored = function() return false end,
}
function ChatFrame_AddMessageEventFilter() end
C_ChatInfo = {
  RegisterAddonMessagePrefix = function() return true end,
  SendAddonMessage = function(p, t, c, tgt) return __hostSend(p, t, c or "GUILD", tgt or "") end,
}
`;
}

function createWorld() {
  const nodes = new Map();
  let outbox = [];

  function addNode(name, opts = {}) {
    const guild = opts.guild === undefined ? 'Horde Bank' : opts.guild;
    const L = lauxlib.luaL_newstate();
    lualib.luaL_openlibs(L);
    const node = { name, guild, L, loaded: [] };

    const exec = (code, chunkName = '=exec') => {
      if (lauxlib.luaL_loadbuffer(L, to_luastring(code), null, to_luastring(chunkName)) !== lua.LUA_OK) {
        const m = lua.lua_tojsstring(L, -1); lua.lua_pop(L, 1);
        throw new Error(`[${name}] load ${chunkName}: ${m}`);
      }
      if (lua.lua_pcall(L, 0, 1, 0) !== lua.LUA_OK) {
        const m = lua.lua_tojsstring(L, -1); lua.lua_pop(L, 1);
        throw new Error(`[${name}] runtime ${chunkName}: ${m}`);
      }
      let out;
      const t = lua.lua_type(L, -1);
      if (t === lua.LUA_TSTRING) out = H.latin1(lua.lua_tostring(L, -1));
      else if (t === lua.LUA_TBOOLEAN) out = lua.lua_toboolean(L, -1);
      else if (t === lua.LUA_TNUMBER) out = lua.lua_tonumber(L, -1);
      lua.lua_pop(L, 1);
      return out;
    };
    node.exec = exec;
    node.json = (expr) => utf8ify(JSON.parse(exec(`return __json(${expr})`)));
    node.loadFile = (file, label) => { exec(fs.readFileSync(file, 'utf8'), '@' + label); node.loaded.push(label); };

    // SendAddonMessage: queue the frame; tickAll delivers it after the current step.
    lua.lua_pushcfunction(L, (Ls) => {
      const prefix = lua.lua_tojsstring(Ls, 1);
      const text = H.latin1(lua.lua_tostring(Ls, 2));
      const chan = lua.lua_tojsstring(Ls, 3);
      const target = lua.lua_isstring(Ls, 4) ? lua.lua_tojsstring(Ls, 4) : '';
      if (text.length > 255) throw new Error(`[${name}] frame > 255 bytes`);
      if (chan === 'GUILD' && !node.guild) { lua.lua_pushinteger(Ls, 9); return 1; }
      outbox.push({ from: name, prefix, text, chan, target });
      lua.lua_pushinteger(Ls, 0);
      return 1;
    });
    lua.lua_setglobal(L, '__hostSend');

    exec(PRELUDE, '=prelude');
    exec(H.readWowMock(), '@wow-mock.lua');
    exec(`math.randomseed(${H.TEST_SEED + nodes.size * 7919})`, '=seed');
    exec(nodeOverrides(name, guild), '=node-overrides');

    if (opts.phone) {
      for (const f of IZEROTH_FILES) node.loadFile(path.join(IZEROTH_DIR, f), 'iZeroth/' + f);
    }
    for (const f of H.AZNET_FILES) exec(H.readAddonFile(f), '@AzNet/' + f), node.loaded.push('AzNet/' + f);
    if (opts.yell) {
      // A load error is recorded (not thrown) so the caller can report it; tests assert it is unset.
      try { node.loadFile(path.join(YELL_DIR, 'Yell.lua'), 'iZeroth_Yell/Yell.lua'); } catch (e) { node.yellError = e.message; }
    }
    if (opts.preScrolls) exec(opts.preScrolls, '=pre-scrolls');   // e.g. another addon that loads first
    if (opts.scrolls) node.loadFile(path.join(SCROLLS_DIR, 'Scrolls.lua'), 'iZeroth_Scrolls/Scrolls.lua');
    if (opts.fastWire) {
      // TEST-ONLY speed-up (never in addon code): a faster wire budget so syncs settle in fewer steps.
      exec('local W = AzNet.Wire; W.RATE_BYTES_PER_SEC = 600; W.BURST_BYTES = 1200');
    }

    node.login = () => exec('__fire("PLAYER_LOGIN")');
    node.tick = (dt) => exec(`__tick(${dt})`);
    nodes.set(name, node);
    return node;
  }

  function deliver(batch) {
    for (const m of batch) {
      if (m.chan === 'GUILD') {
        const src = nodes.get(m.from);
        for (const dest of nodes.values()) {
          if (dest.name !== m.from && dest.guild && dest.guild === src.guild) {
            H.fire(dest.L, 'CHAT_MSG_ADDON', m.prefix, m.text, 'GUILD', m.from);
          }
        }
      } else if (m.chan === 'WHISPER') {
        // Forever names are "First Last": match the full name, else the first word
        const dest = nodes.get(String(m.target)) || nodes.get(String(m.target).replace(/ .*$/, ''));
        if (dest && dest.name !== m.from) H.fire(dest.L, 'CHAT_MSG_ADDON', m.prefix, m.text, 'WHISPER', m.from);
      }
      // PARTY / RAID / BNET: nobody is grouped or befriended in these worlds.
    }
  }

  function step(dt) {
    for (const n of nodes.values()) n.tick(dt);
    const batch = outbox;
    outbox = [];
    deliver(batch);
  }

  // Simulated seconds, all nodes in lockstep (each node's GetTime / GetServerTime advance by dt per step).
  function tickAll(seconds, dt = 0.25) {
    const steps = Math.ceil(seconds / dt);
    for (let i = 0; i < steps; i++) step(dt);
  }

  // Ticks until pred() is true (checked after every step); returns the simulated seconds it took, or -1.
  function tickUntil(pred, maxSeconds, dt = 0.25) {
    const steps = Math.ceil(maxSeconds / dt);
    for (let i = 1; i <= steps; i++) {
      step(dt);
      if (pred()) return i * dt;
    }
    return -1;
  }

  return { nodes, addNode, tickAll, tickUntil, pending: () => outbox.length };
}

// Checks every test makes on a node: no Lua error printed, no app/phone failures, no AzNet listener failures.
const ADDON_INTERNALS = /\b(A|AzNet)\.(Store|Wire|Crypto|Sync|DB|RealmDB|Emit|Quiet)\b/;
function healthOf(node) {
  return node.json(`(function()
    local out = { log = __mock.log, z = {}, a = {} }
    for k, v in pairs((iZeroth and iZeroth.failures) or {}) do
      if string.find(k, "^app ") or string.find(k, "phone") then out.z[#out.z + 1] = k .. ": " .. tostring(v) end
    end
    for k, v in pairs((AzNet and AzNet.failures) or {}) do
      if string.find(k, "^listener:") or k == "ready" then out.a[#out.a + 1] = k .. ": " .. tostring(v) end
    end
    return out
  end)()`);
}

module.exports = {
  AZNET_DIR, IZEROTH_DIR, SCROLLS_DIR, YELL_DIR, H,
  createWorld, healthOf, ADDON_INTERNALS,
};
