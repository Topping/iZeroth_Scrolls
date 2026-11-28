'use strict';
// End-to-end integration test: iZeroth SDK v2 + AzNet Layer 1 + iZeroth_Scrolls + iZeroth_Yell!
// Verifies K.Input, Z.Header, deep-link toast/Open payloads, Dynamic Island Live Activities,
// smart "< Back" / "< Home" chrome pill, compose, nested threads, CRDT votes, and media assets.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ADDONS = 'f:\\blizzard\\World of Warcraft\\_forever_\\Interface\\AddOns';
const { newState } = require(path.join(ADDONS, 'Transit', 'tools', 'test', 'lua-harness'));

test('iZeroth SDK v2 + AzNet + Scrolls: K.Input, deep-links, Dynamic Island, smart Back pill, nested threads, and media check', () => {
  const h = newState();
  h.file('tools\\test\\wow-mock.lua');
  h.exec(`
    C_ChatInfo = {
      RegisterAddonMessagePrefix = function() return true end,
      SendAddonMessage = function() return 0 end,
    }
    function IsInGuild() return true end
    function IsInRaid() return false end
    function IsInGroup() return false end
    function IsInInstance() return false end
    function InCombatLockdown() return false end
  `);

  for (const f of ['Base.lua', 'Kit.lua', 'Phone.lua', 'Apps.lua']) h.file('..\\iZeroth\\' + f);
  for (const f of ['Base.lua', 'Crypto.lua', 'Store.lua', 'Wire.lua', 'Sync.lua']) h.file('..\\AzNet\\' + f);
  h.file('..\\iZeroth_Yell\\Yell.lua');
  h.file('..\\iZeroth_Scrolls\\Scrolls.lua');

  h.exec(`
    local function ticks(n) for _ = 1, n do __tick(0.05) end end
    __fire("PLAYER_LOGIN")
    ticks(6)

    local Z, A, S = iZeroth, AzNet, iZerothScrolls
    __out = { sdk = Z.SDK }

    -- 1. Turn phone on (home screen), then hide phone so incoming @mention produces a clickable Toast!
    Z.SetMode(true); ticks(6)
    Z.Hide(); ticks(8)

    local pPriv, pPub, pKid = A.Crypto.GenerateKeyPair("thrall-seed")
    local ts = A.Now() - 120
    local cert = {
      author = "Thrall-Testrealm", kid = pKid, pub = pPub, ts = ts,
      sig = A.Crypto.Sign(pPriv, pPub, A.Store.CertSignString("Thrall-Testrealm", pKid, pPub, ts))
    }
    __fire("CHAT_MSG_ADDON", A.PREFIX, A.Wire.EncodeCert(cert), "GUILD", "Thrall-Testrealm")

    local wire = A.Store.BuildBodyWire("P", {
      app = "scrolls", board = "drama",
      title = "Onyxia spotted disguised in Stormwind Keep?!",
      body = "Hey @Tester check this out — the guards near the throne are acting very strange.",
    })
    local thrallPostId = A.Store.MakeEnvId("P", "Thrall-Testrealm", pKid, ts, wire)
    local stem = A.Store.EnvStem("P", "Thrall-Testrealm", pKid, ts, wire)
    local pow = A.Crypto.MintPoW(stem, 6)
    local sig = A.Crypto.Sign(pPriv, pPub, A.Store.EnvSignString("P", "Thrall-Testrealm", pKid, ts, pow, wire))
    __fire("CHAT_MSG_ADDON", A.PREFIX, A.Wire.EncodeEnvelope({
      kind = "P", author = "Thrall-Testrealm", kid = pKid, ts = ts, pow = pow, sig = sig, wire = wire
    }), "GUILD", "Thrall-Testrealm")
    ticks(4)

    __out.beforeOpen = S.State()
    __out.phoneToast = Z.State()

    -- 2. Deep-Link Toast Click: clicking iZerothPhoneToast pulls out the phone and opens THAT EXACT THREAD!
    __script(iZerothPhoneToast, "OnClick"); ticks(8)
    __out.afterToastClick = S.State()
    __out.backInThread = Z.State().backLabel

    -- 3. Smart "< Back" Chrome Button: in thread mode it says "Back" and pops to Feed; in feed mode it says "Home" and goes Home!
    __script(Z.BackButton(), "OnClick"); ticks(4)
    __out.afterFirstBack = { app = Z.App(), mode = S.State().mode, backLabel = Z.State().backLabel }
    __script(Z.BackButton(), "OnClick"); ticks(4)
    __out.afterSecondBack = { app = Z.App(), homeWidget = Z.State().widget }

    -- 4. Dynamic Island Live Activity: discovering a new peer lights up the island; clicking it deep-links to Mesh view!
    Z.SetIsland("aznet", { app = "scrolls", payload = { mode = "mesh" }, icon = "layers", text = "Mesh · Jaina", duration = 5 })
    ticks(4)
    __out.islandActive = Z.State().island
    __script(Z.IslandButton(), "OnClick"); ticks(6)
    __out.afterIslandClick = { app = Z.App(), mode = S.State().mode, island = Z.State().island }

    -- Step back to Feed, then compose a brand-new Scroll using K.Input!
    __script(Z.BackButton(), "OnClick"); ticks(2)
    __script(S.UI.composeBtn, "OnClick"); ticks(2)
    __out.inCompose = S.State().mode
    S.UI.composeBoardWell:SetText("market")
    S.UI.composeTitle:SetText("WTS [Lionheart Helm] Craft - Your Mats + 25g")
    S.UI.composeBody:SetText("Standing by the Ironforge anvil for the next hour! Whisper me.")
    __script(S.UI.publishBtn, "OnClick"); ticks(4)
    __out.afterPublish = S.State()

    -- Post a comment + nested reply using K.Input!
    S.UI.commentWell:SetText("First buyer gets 5g off!")
    __script(S.UI.commentSendBtn, "OnClick"); ticks(2)
    __script(S.UI.commentCards[1].replyBtn, "OnClick"); ticks(1)
    S.UI.commentWell:SetText("Update: 1 spot left.")
    __script(S.UI.commentSendBtn, "OnClick"); ticks(2)
    __out.threadWithReplies = S.State()

    -- Upvote root post!
    __script(S.UI.rootCard.upBtn, "OnClick"); ticks(1)
    __out.upvotedScore = A.GetScore(__out.afterPublish.threadId).score

    -- Direct programmatic deep-link Z.Open("scrolls", { board = "market" })
    Z.Open("scrolls", { board = "market" }); ticks(2)
    __out.deepBoard = S.State()

    -- Settings check
    Z.Open("settings"); ticks(6)
    __out.inSettings = Z.App()

    local fails = {}
    for k, v in pairs(Z.failures or {}) do
      if string.find(k, "app ") or k == "phone" or k == "gestures" then fails[#fails + 1] = k .. ": " .. tostring(v) end
    end
    for k, v in pairs(A.failures or {}) do
      if string.find(k, "listener:") then fails[#fails + 1] = k .. ": " .. tostring(v) end
    end
    __out.fails = fails

    local used = {}
    for k in pairs(Z.Kit.used) do used[#used + 1] = k end
    __out.used = used
    __out.thrallPostId = thrallPostId
    __out.log = __mock.log
  `);

  const o = h.json('__out');
  const log = o.log.join('\n');
  assert.ok(!/error/i.test(log), 'Lua error printed:\n' + log);
  assert.deepEqual(o.fails, [], 'No iZeroth or AzNet failures');
  assert.equal(o.sdk, 2, 'iZeroth SDK bumped to v2');

  // Toast deep-link opens exact thread!
  assert.equal(o.beforeOpen.unread, 1);
  assert.ok(o.phoneToast.toast && o.phoneToast.toast.payload && o.phoneToast.toast.payload.thread === o.thrallPostId);
  assert.equal(o.afterToastClick.mode, 'thread', 'Clicking toast deep-linked straight into Thread view');
  assert.equal(o.afterToastClick.threadId, o.thrallPostId);

  // Smart Back/Home chrome pill!
  assert.equal(o.backInThread, 'Back', 'Chrome pill says Back inside sub-page');
  assert.equal(o.afterFirstBack.app, 'scrolls', 'First Back click stays in Scrolls');
  assert.equal(o.afterFirstBack.mode, 'feed', 'First Back click pops Thread -> Feed');
  assert.equal(o.afterFirstBack.backLabel, 'Home', 'Chrome pill switches back to Home on root feed');
  assert.equal(o.afterSecondBack.app, 'home', 'Second Back click goes Home');
  assert.match(o.afterSecondBack.homeWidget, /Onyxia spotted/);

  // Dynamic Island Live Activity!
  assert.ok(o.islandActive && o.islandActive.text === 'Mesh · Jaina', 'Dynamic Island expanded with live text');
  assert.equal(o.afterIslandClick.app, 'scrolls');
  assert.equal(o.afterIslandClick.mode, 'mesh', 'Clicking Dynamic Island deep-linked into Mesh view');
  assert.equal(o.afterIslandClick.island, undefined, 'Clicking Dynamic Island cleared activity');

  // K.Input compose + nested comments + CRDT vote + programmatic board deep-link
  assert.equal(o.inCompose, 'compose');
  assert.equal(o.afterPublish.mode, 'thread');
  assert.equal(o.threadWithReplies.threadComments, 2);
  assert.equal(o.upvotedScore, 1);
  assert.equal(o.deepBoard.mode, 'feed');
  assert.equal(o.deepBoard.board, 'market');
  assert.equal(o.inSettings, 'settings');

  for (const name of o.used) {
    assert.ok(
      fs.existsSync(path.join(ADDONS, 'iZeroth', 'Media', name + '.tga')),
      'Missing iZeroth\\Media\\' + name + '.tga'
    );
  }
});
