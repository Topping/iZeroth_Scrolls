'use strict';
// iZeroth_Scrolls on the real AzNet SDK, in a two-node mesh (test/mesh-world.js):
//   Tester : iZeroth phone + AzNet + Yell + Scrolls (Yell left out when SCROLLS_TEST_WITH_YELL=0)
//   Thrall : AzNet only, publishing through the public AzNet.* API with an explicit app
// Posts, replies and votes travel over the simulated GUILD channel with AzNet's real wire budget,
// real signatures and real proof-of-work. Nothing here reaches into AzNet internals.
const { describe, test, before, afterEach } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createWorld, healthOf, ADDON_INTERNALS, IZEROTH_DIR, SCROLLS_DIR, H } = require('./mesh-world');

const SCROLLS_LUA = fs.readFileSync(path.join(SCROLLS_DIR, 'Scrolls.lua'), 'utf8');
const lstr = (s) => JSON.stringify(s); // a JSON string literal is a valid Lua string literal for plain text
// Yell (../iZeroth_Yell) loads on the phone node by default; SCROLLS_TEST_WITH_YELL=0 leaves it out.
const WITH_YELL = process.env.SCROLLS_TEST_WITH_YELL !== '0';

// Publishes from a peer node through the public SDK; returns the new id (throws on error).
function publish(node, kind, opts) {
  const fields = Object.entries(opts).map(([k, v]) =>
    `${k} = ${Array.isArray(v) ? '{ ' + v.map(lstr).join(', ') + ' }' : lstr(v)}`).join(', ');
  const r = node.exec(`local v, e = AzNet.${kind}({ ${fields} }); return v and v.id or ("ERR " .. tostring(e))`);
  if (/^ERR /.test(r)) throw new Error(`${node.name} ${kind}: ${r}`);
  return r;
}

function assertHealthy(node) {
  const h = healthOf(node);
  const log = (h.log || []).join('\n');
  assert.ok(!/error/i.test(log), `[${node.name}] Lua error printed:\n${log}`);
  assert.deepEqual(h.z, [], `[${node.name}] iZeroth app/phone failures`);
  assert.deepEqual(h.a, [], `[${node.name}] AzNet listener/ready failures`);
}

describe('Scrolls.lua static checks', () => {
  test('uses only the public AzNet SDK (no Store/Wire/Crypto/Sync/DB/RealmDB/Emit/Quiet)', () => {
    const hits = SCROLLS_LUA.split('\n').map((l, i) => [i + 1, l]).filter(([, l]) => ADDON_INTERNALS.test(l));
    assert.deepEqual(hits, [], 'internal AzNet access:\n' + hits.map(([n, l]) => `${n}: ${l.trim()}`).join('\n'));
  });

  test('parses as Lua (fengari)', () => {
    const { lua, lauxlib, to_luastring } = H.fengari;
    const L = lauxlib.luaL_newstate();
    const st = lauxlib.luaL_loadbuffer(L, to_luastring(SCROLLS_LUA), null, to_luastring('@Scrolls.lua'));
    assert.equal(st, lua.LUA_OK, st === lua.LUA_OK ? '' : lua.lua_tojsstring(L, -1));
  });

  test('no app = "scrolls" passed by hand (the app handle forces it)', () => {
    assert.ok(!/app\s*=\s*"scrolls"/.test(SCROLLS_LUA));
  });
});

describe('Scrolls on a two-node AzNet mesh', () => {
  let w, A, B;
  const S = (expr = '') => A.json(`iZerothScrolls.State()${expr}`);
  const Z = (expr = '') => A.json(`iZeroth.State()${expr}`);
  const out = {}; // ids carried between steps

  before(() => {
    w = createWorld();
    A = w.addNode('Tester', { phone: true, scrolls: true, yell: WITH_YELL });
    B = w.addNode('Thrall');
  });

  test('0. Yell.lua loaded alongside Scrolls (unless SCROLLS_TEST_WITH_YELL=0)', (t) => {
    if (!WITH_YELL) { t.skip('SCROLLS_TEST_WITH_YELL=0'); return; }
    assert.equal(A.yellError, undefined, 'Yell.lua failed to load: ' + A.yellError);
    assert.ok(A.loaded.includes('iZeroth_Yell/Yell.lua'));
    assert.equal(A.exec('return iZeroth.GetApp("yell") ~= nil'), true, 'Yell registered its phone app');
  });

  afterEach(() => { assertHealthy(A); assertHealthy(B); });

  test('1. before login: State, settings getters, widget and the app UI are nil-safe and AzNetDB stays untouched', () => {
    const r = A.json(`(function()
      local S, Z = iZerothScrolls, iZeroth
      local r = { state = S.State(), getters = {}, setters = {} }
      for i, def in ipairs(Z.GetApp("scrolls").settings) do r.getters[i] = { def[1], def[2]() } end
      r.widget = Z.GetApp("scrolls").Widget() or false
      -- a setter before ready is refused by AzNet and must not throw
      Z.GetApp("scrolls").settings[3][3](false)
      r.enabledAfterSet = AzNet.GetConfig().enabled
      -- open the app before AzNet is ready: feed, compose, thread deep-link and mesh views must all paint
      Z.Open("scrolls")
      r.feedEmpty = S.UI.emptyTitle:GetText()
      Z.Open("scrolls", { thread = "NoSuchPost" })
      Z.Open("scrolls", "Abc123XYZ")       -- not a slug: ignored before ready
      r.boardAfterId = S.State().board
      Z.Open("scrolls", { mode = "compose" })
      S.UI.composeTitle:SetText("Too early")
      __script(S.UI.publishBtn, "OnClick")
      r.composeStatus = S.UI.composeStatus:GetText()
      Z.Open("scrolls", { mode = "mesh" })
      r.meshTitle = S.UI.meshIdTitle:GetText()
      __script(S.UI.meshSyncBtn, "OnClick")
      S.SetMode("feed")
      Z.Hide()
      r.dbKeys = {}
      for k in pairs(AzNetDB or {}) do r.dbKeys[#r.dbKeys + 1] = k end
      r.ready = AzNet.IsReady()
      return r
    end)()`);
    assert.equal(r.ready, false);
    assert.equal(r.state.ready, false);
    assert.equal(r.state.postCount, 0);
    assert.equal(r.state.unread, 0);
    assert.deepEqual(r.getters, [
      ['Notify on replies & mentions', true],
      ['Notify on every new scroll', false],
      ['AzNet mesh sync enabled', true],
      ['Friend whisper sync', true],
      ['Friend & Battle.net bridge', true],
    ]);
    assert.equal(r.widget, false);
    assert.equal(r.enabledAfterSet, true, 'SetEnabled is refused before ready');
    assert.match(r.feedEmpty, /still starting/);
    assert.equal(r.boardAfterId, 'all');
    assert.match(r.composeStatus, /still starting/);
    assert.equal(r.meshTitle, 'No identity yet');
    // AzNet's Base.lua creates an empty AzNetDB at file load (SavedVariables replace it in game);
    // Scrolls must not have created cfg/identity/realms in it before ready.
    assert.deepEqual(r.dbKeys, [], 'AzNetDB untouched before ready');
  });

  test('2. login: Scrolls registers its AzNet app in OnReady', () => {
    A.login(); B.login();
    w.tickAll(10);
    assert.equal(S('.ready'), true);
    assert.equal(A.exec('return iZerothScrolls.State().appError == nil'), true);
    // the id is now taken for this session
    assert.equal(A.exec('local h, e = AzNet.RegisterApp({ id = "scrolls" }); return e'), 'app_exists');
    A.exec('iZeroth.SetMode(true)'); w.tickAll(2);
    A.exec('iZeroth.Hide()'); w.tickAll(2);
    assert.equal(Z('.shown'), false);
  });

  test('3. inbound @mention post: badge, toast deep-link, Back/Home pill, home widget, island', () => {
    out.thrallPost = B.exec(`local v, e = AzNet.PublishPost({ app = "scrolls", board = "drama",
      title = "Onyxia spotted disguised in Stormwind Keep?!",
      body = "Hey @Tester check this out, the guards near the throne are acting very strange." })
      return v and v.id or ("ERR " .. tostring(e))`);
    assert.ok(!/^ERR/.test(out.thrallPost), out.thrallPost);
    const took = w.tickUntil(() => S('.unread') >= 1, 90);
    assert.ok(took > 0, 'post reached Tester within 90 simulated seconds');
    assert.equal(S('.unread'), 1);
    const toast = Z('.toast');
    assert.ok(toast, 'toast shown while the phone is away');
    assert.equal(toast.payload.thread, out.thrallPost);
    assert.equal(toast.title, 's/drama');
    assert.match(toast.body, /Thrall: Onyxia spotted/);

    A.exec('__script(iZerothPhoneToast, "OnClick")'); w.tickAll(2);
    const th = S();
    assert.equal(th.mode, 'thread', 'toast opened the thread');
    assert.equal(th.threadId, out.thrallPost);
    assert.equal(th.unread, 0, 'opening the app clears unread');
    assert.equal(Z('.backLabel'), 'Back');

    A.exec('__script(iZeroth.BackButton(), "OnClick")'); w.tickAll(1);
    assert.equal(A.exec('return iZeroth.App()'), 'scrolls');
    assert.equal(S('.mode'), 'feed');
    assert.equal(Z('.backLabel'), 'Home');
    A.exec('__script(iZeroth.BackButton(), "OnClick")'); w.tickAll(2);
    assert.equal(A.exec('return iZeroth.App()'), 'home');
    assert.match(Z('.widget') || '', /Onyxia spotted/, 'home widget shows the hot scroll');

    A.exec('iZeroth.SetIsland("aznet", { app = "scrolls", payload = { mode = "mesh" }, icon = "layers", text = "Mesh · Jaina", duration = 5 })');
    w.tickAll(1);
    assert.equal(Z('.island.text'), 'Mesh · Jaina');
    A.exec('__script(iZeroth.IslandButton(), "OnClick")'); w.tickAll(1);
    assert.equal(A.exec('return iZeroth.App()'), 'scrolls');
    assert.equal(S('.mode'), 'mesh', 'island deep-linked into the Mesh view');
    assert.equal(A.exec('return iZeroth.State().island == nil'), true);
  });

  test('4. compose through the UI: s/market board, comment + nested reply, upvote', () => {
    A.exec('__script(iZeroth.BackButton(), "OnClick")'); w.tickAll(1);
    assert.equal(S('.mode'), 'feed');
    A.exec(`local S = iZerothScrolls
      __script(S.UI.composeBtn, "OnClick")
      S.UI.composeBoardWell:SetText("s/market")
      S.UI.composeTitle:SetText("WTS [Lionheart Helm] Craft - Your Mats + 25g")
      S.UI.composeBody:SetText("Standing by the Ironforge anvil for the next hour! Whisper me.")
      __script(S.UI.publishBtn, "OnClick")`);
    w.tickAll(1);
    const st = S();
    assert.equal(st.mode, 'thread', 'publishing opens the new thread');
    out.myPost = st.threadId;
    assert.equal(A.exec(`return AzNet.GetPost(${lstr(out.myPost)}).board`), 'market', '"s/market" normalised to "market"');
    assert.equal(A.exec(`return AzNet.GetPost(${lstr(out.myPost)}).app`), 'scrolls');
    assert.equal(st.unread, 0, 'own post raises no badge');

    A.exec(`local S = iZerothScrolls
      S.UI.commentWell:SetText("First buyer gets 5g off!")
      __script(S.UI.commentSendBtn, "OnClick")
      __script(S.UI.commentCards[1].replyBtn, "OnClick")
      S.UI.commentWell:SetText("Update: 1 spot left.")
      __script(S.UI.commentSendBtn, "OnClick")`);
    w.tickAll(1);
    assert.equal(S('.threadComments'), 2);
    const depths = A.json(`(function() local d = {} for i, c in ipairs(AzNet.GetThread(${lstr(out.myPost)}).comments) do d[i] = c.depth end return d end)()`);
    assert.deepEqual(depths, [0, 1], 'nested reply sits under the first comment');

    A.exec('__script(iZerothScrolls.UI.rootCard.upBtn, "OnClick")'); w.tickAll(1);
    assert.equal(A.exec(`return AzNet.GetScore(${lstr(out.myPost)}).score`), 1);

    // ...and it all reaches Thrall over the mesh
    const took = w.tickUntil(() => B.exec(`local th = AzNet.GetThread(${lstr(out.myPost)})
      return th.post ~= nil and #th.comments == 2 and AzNet.GetScore(${lstr(out.myPost)}).up == 1`), 120);
    assert.ok(took > 0, 'post, comments and vote synced to Thrall');
    assert.equal(B.exec(`return AzNet.GetPost(${lstr(out.myPost)}).board`), 'market');
  });

  test('5. inbound reply to my post while the phone is away: badge + "Reply in s/market" toast', () => {
    A.exec('iZeroth.Hide()'); w.tickAll(1);
    const before = S('.unread');
    const rid = B.exec(`local v, e = AzNet.PublishReply({ app = "scrolls", root = ${lstr(out.myPost)}, body = "I'll take one, meet you at the anvil." })
      return v and v.id or ("ERR " .. tostring(e))`);
    assert.ok(!/^ERR/.test(rid), rid);
    const took = w.tickUntil(() => S('.unread') > before, 90);
    assert.ok(took > 0, 'reply reached Tester');
    assert.equal(S('.unread'), before + 1);
    const toast = Z('.toast');
    assert.ok(toast, 'reply toast shown');
    assert.equal(toast.title, 'Reply in s/market');
    assert.match(toast.body, /^Thrall: I'll take one/);
    assert.equal(toast.payload.thread, out.myPost);
  });

  test('6. old (backfilled) posts are stored but raise no badge or toast', () => {
    w.tickAll(6); // let the reply toast time out
    const before = S('.unread');
    const countBefore = S('.postCount');
    const id = B.exec(`local t = __mock.t
      __mock.t = t - 3600   -- Thrall wrote this an hour ago (it arrives now, as a sync backfill would)
      local v, e = AzNet.PublishPost({ app = "scrolls", board = "lore", title = "Old news", body = "@Tester remember this?" })
      __mock.t = t
      return v and v.id or ("ERR " .. tostring(e))`);
    assert.ok(!/^ERR/.test(id), id);
    const took = w.tickUntil(() => A.exec(`return AzNet.GetPost(${lstr(id)}) ~= nil`), 120);
    assert.ok(took > 0, 'old post synced');
    w.tickAll(1);
    assert.equal(S('.unread'), before, 'no badge for an hour-old post');
    assert.equal(A.exec('return iZeroth.State().toast == nil'), true, 'no toast for an hour-old post');
    assert.equal(S('.postCount'), countBefore + 1, 'but it is in the feed');
  });

  test('7. cross-app isolation: a "yell" post never reaches Scrolls', () => {
    const before = S();
    const id = B.exec(`local v, e = AzNet.PublishPost({ app = "yell", board = "world", body = "hi #x @Tester", tags = { "x" } })
      return v and v.id or ("ERR " .. tostring(e))`);
    assert.ok(!/^ERR/.test(id), id);
    const took = w.tickUntil(() => A.exec(`return AzNet.GetPost(${lstr(id)}) ~= nil`), 120);
    assert.ok(took > 0, 'the yell reached Tester\'s AzNet store');
    w.tickAll(1);
    const after = S();
    assert.equal(after.unread, before.unread, 'no Scrolls badge for another app\'s post');
    assert.equal(after.postCount, before.postCount, 'not in the Scrolls feed');
    assert.equal(A.exec('return iZeroth.State().toast == nil'), true, 'no Scrolls toast');
    // deep-linking to it opens no thread
    A.exec(`iZeroth.Open("scrolls", { board = "all" }); iZeroth.Open("scrolls", { thread = ${lstr(id)} })`); w.tickAll(1);
    assert.equal(S('.mode'), 'feed');
    assert.notEqual(S('.threadId'), id);
    assert.equal(A.exec('iZeroth.Hide(); return true'), true);
  });

  test('8. Mesh view: identity, peers and the Sync button', () => {
    A.exec('iZeroth.Open("scrolls", { mode = "mesh" })'); w.tickAll(1);
    assert.equal(S('.mode'), 'mesh');
    const synced = A.exec(`__script(iZerothScrolls.UI.meshSyncBtn, "OnClick"); return iZerothScrolls.UI.meshIdTitle:GetText()`);
    assert.match(synced, /^Tester /);
    w.tickAll(4);
    assert.match(A.exec('return iZerothScrolls.UI.meshPeersLabel:GetText()'), /PEERS \(1 ONLINE/);

    // the Sync button is debounced to one AzNet.SyncNow per 10 s (counted by wrapping the public function)
    A.exec(`local real = AzNet.SyncNow
      __syncCalls = 0
      AzNet.SyncNow = function(...) __syncCalls = __syncCalls + 1; return real(...) end`);
    w.tickAll(11);
    const press = () => A.exec('__script(iZerothScrolls.UI.meshSyncBtn, "OnClick"); return __syncCalls');
    assert.equal(press(), 1);
    assert.equal(press(), 1, 'second press within 10 s does not sync again');
    w.tickAll(5);
    assert.equal(press(), 1);
    w.tickAll(6);
    assert.equal(press(), 2, 'pressing again after 10 s syncs');
  });

  test('9. settings: the "AzNet mesh sync enabled" switch drives AzNet.SetEnabled', () => {
    A.exec('iZeroth.Open("settings")'); w.tickAll(1);
    assert.equal(A.exec('return iZeroth.App()'), 'settings');
    const click = () => A.exec(`for _, f in ipairs(__mock.frames) do
        if f.text and f.text.GetText and f.text:GetText() == "AzNet mesh sync enabled" and f.Refresh then
          __script(f, "OnClick"); return true
        end
      end
      return false`);
    assert.equal(click(), true, 'found the switch');
    assert.equal(A.exec('return AzNet.GetConfig().enabled'), false);
    assert.equal(A.exec('return AzNet.IsEnabled()'), false);
    assert.equal(click(), true);
    assert.equal(A.exec('return AzNet.GetConfig().enabled'), true);
  });

  test('10. deep links: Z.Open("scrolls", { board = "market" }), "s/market", then Settings', () => {
    A.exec('iZeroth.Open("scrolls", { board = "market" })'); w.tickAll(1);
    let st = S();
    assert.equal(st.mode, 'feed');
    assert.equal(st.board, 'market');
    assert.equal(st.postCount, 1);
    assert.equal(st.topTitle, 'WTS [Lionheart Helm] Craft - Your Mats + 25g');
    A.exec('iZeroth.Open("scrolls", { board = "all" })');
    A.exec('iZeroth.Open("scrolls", "s/Drama")'); w.tickAll(1);
    st = S();
    assert.equal(st.board, 'drama');
    A.exec('iZeroth.Open("scrolls", "ZZzz9xYqWq1A")'); w.tickAll(1);   // looks like a post id, but unknown
    assert.equal(S('.board'), 'drama', 'an unknown post-id-like link does not become a board');
    A.exec('iZeroth.Open("scrolls", { mode = "compose", board = "!!!" })'); w.tickAll(1);
    assert.equal(S('.mode'), 'compose');
    assert.equal(A.exec('return iZerothScrolls.UI.composeBoardWell:GetText()'), 'tavern', 'empty board falls back to tavern');
    A.exec('iZeroth.Open("scrolls", { board = "drama" })');
    A.exec(`iZeroth.Open("scrolls", ${lstr(out.thrallPost)})`); w.tickAll(1);
    assert.equal(S('.mode'), 'thread', 'string payload that is a post id opens the thread');
    A.exec('iZeroth.Open("settings")'); w.tickAll(1);
    assert.equal(A.exec('return iZeroth.App()'), 'settings');
  });

  test('11. OnHide clears keyboard focus from the compose and comment boxes', () => {
    A.exec('iZeroth.Open("scrolls", { mode = "compose" })'); w.tickAll(1);
    const r = A.json(`(function()
      local U = iZerothScrolls.UI
      U.composeTitle:Focus(); U.commentWell:Focus()
      local before = U.composeTitle.edit.__focus and U.commentWell.edit.__focus
      iZeroth.Home()
      return { before = before, title = U.composeTitle.edit.__focus, comment = U.commentWell.edit.__focus }
    end)()`);
    assert.equal(r.before, true);
    assert.equal(r.title, false);
    assert.equal(r.comment, false);
  });

  test('12. every kit glyph Scrolls used exists in iZeroth/Media', () => {
    const used = A.json('(function() local u = {} for k in pairs(iZeroth.Kit.used or {}) do u[#u + 1] = k end return u end)()');
    assert.ok(used.length > 0);
    for (const name of used) {
      assert.ok(fs.existsSync(path.join(IZEROTH_DIR, 'Media', name + '.tga')), 'missing iZeroth/Media/' + name + '.tga');
    }
  });
});

const out2 = {}; // ids carried between the mention steps

describe('@mentions with a two-part WoW Forever name ("Tester Smith")', () => {
  let w, A, B;
  const last = () => A.json('iZeroth.State().last');
  const unread = () => A.json('iZerothScrolls.State().unread');

  before(() => {
    w = createWorld();
    A = w.addNode('Tester Smith', { phone: true, scrolls: true, yell: WITH_YELL });
    B = w.addNode('Thrall');
    A.login(); B.login();
    w.tickAll(10);
    A.exec('iZeroth.SetMode(true)'); w.tickAll(2);
    A.exec('iZeroth.Hide()'); w.tickAll(2);
  });

  afterEach(() => { assertHealthy(A); assertHealthy(B); });

  test('matcher: "@First" and "@First Last" as whole words, case-insensitive', () => {
    assert.equal(A.exec('return AzNet.Identity().shortAuthor'), 'Tester Smith');
    const cases = {
      '@Tester can you help?': true,
      'hey @TESTER.': true,
      "@Tester's helm": true,
      'ping @tester smith, around?': true,
      '@Tester Smith': true,
      '@Testerson is someone else': false,
      '@Tester_x': false,
      'Tester without the at': false,
      'mail@testers': false,
      '': false,
    };
    for (const [text, want] of Object.entries(cases)) {
      assert.equal(A.exec(`return iZerothScrolls.MentionsPlayer(${lstr(text)})`), want, JSON.stringify(text));
    }
  });

  test('"@Tester" (first name only) raises a toast', () => {
    const before = unread();
    out2.first = publish(B, 'PublishPost', { app: 'scrolls', title: 'Need a crafter', body: '@Tester can you make this helm?' });
    assert.ok(w.tickUntil(() => unread() > before, 90) > 0, 'post arrived');
    const l = last();
    assert.equal(l.title, 's/tavern');
    assert.equal(l.body, 'Thrall: Need a crafter');
    assert.equal(l.payload.thread, out2.first);
  });

  test('"@tester smith" (full name, any case) raises a toast', () => {
    const before = unread();
    const id = publish(B, 'PublishPost', { app: 'scrolls', board: 'raids', title: 'Ping', body: 'hey @tester smith, are you around?' });
    assert.ok(w.tickUntil(() => unread() > before, 90) > 0);
    const l = last();
    assert.equal(l.title, 's/raids');
    assert.equal(l.body, 'Thrall: Ping');
    assert.equal(l.payload.thread, id);
  });

  test('"@Testerson" is not a mention: badge only, no toast', () => {
    const before = unread();
    const prev = last();
    publish(B, 'PublishPost', { app: 'scrolls', title: 'Nope', body: '@Testerson is someone else' });
    assert.ok(w.tickUntil(() => unread() > before, 90) > 0, 'badge still counts the new scroll');
    assert.deepEqual(last(), prev, 'no new notification');
  });

  test('a reply that mentions "@Tester" in someone else\'s thread raises a reply toast', () => {
    const before = unread();
    publish(B, 'PublishReply', { app: 'scrolls', root: out2.first, body: 'never mind, thanks @Tester!' });
    assert.ok(w.tickUntil(() => unread() > before, 90) > 0);
    const l = last();
    assert.equal(l.title, 'Reply in s/tavern');
    assert.match(l.body, /^Thrall: never mind/);
  });

  test('an open feed repaints shortly after new scrolls arrive (coalesced, not per event)', () => {
    A.exec('iZeroth.Open("scrolls", { board = "all" })'); w.tickAll(1);
    const label = () => A.exec('return iZerothScrolls.UI.feedCount:GetText()');
    assert.equal(label(), '3 scrolls');
    publish(B, 'PublishPost', { app: 'scrolls', title: 'Burst 1', body: 'a' });
    publish(B, 'PublishPost', { app: 'scrolls', title: 'Burst 2', body: 'b' });
    assert.ok(w.tickUntil(() => A.exec('return #AzNet.QueryPosts({ app = "scrolls" })') === 5, 90) > 0);
    w.tickAll(0.75);
    assert.equal(label(), '5 scrolls');
    A.exec('iZeroth.Hide()'); w.tickAll(1);
  });
});

describe('soft posting budget (QUOTA_UNVERIFIED_PER_APP per TTL)', () => {
  let w, A, cap;
  const status = () => A.exec('return iZerothScrolls.UI.composeStatus:GetText() or ""');
  const budget = () => A.json('{ iZerothScrolls.Budget() }');

  before(() => {
    w = createWorld();
    A = w.addNode('Scribe', { phone: true, scrolls: true, guild: null });
    A.login();
    w.tickAll(4);
    cap = A.exec('return AzNet.LIMITS.QUOTA_UNVERIFIED_PER_APP');
  });

  afterEach(() => { assertHealthy(A); });

  test('counts own posts and replies; warns near the cap', () => {
    assert.equal(cap, 20);
    for (let i = 1; i <= cap - 4; i++) publish(A, 'PublishPost', { app: 'scrolls', title: `Scroll ${i}`, body: `number ${i}` });
    publish(A, 'PublishPost', { app: 'yell', body: 'other apps do not count' });
    assert.deepEqual(budget(), [cap - 4, cap]);
    A.exec('iZeroth.Open("scrolls", { mode = "compose" })'); w.tickAll(1);
    assert.equal(status(), '', 'no warning with 4 left');

    // a reply through the UI counts too
    const first = A.exec('return AzNet.QueryPosts({ app = "scrolls", sort = "new", limit = 1 })[1].id');
    A.exec(`iZeroth.Open("scrolls", ${lstr(first)})`); w.tickAll(1);
    A.exec('iZerothScrolls.UI.commentWell:SetText("bump"); __script(iZerothScrolls.UI.commentSendBtn, "OnClick")');
    assert.equal(A.exec(`return #AzNet.GetThread(${lstr(first)}).comments`), 1);
    assert.deepEqual(budget(), [cap - 3, cap]);
    A.exec('iZeroth.Open("scrolls", { mode = "compose" })'); w.tickAll(1);
    assert.match(status(), new RegExp(`^${cap - 3} of ${cap} scrolls \\+ replies used`));
  });

  test('refuses new scrolls and replies past the cap with a clear status', () => {
    publish(A, 'PublishPost', { app: 'scrolls', title: 'Scroll 17', body: 'x' });
    publish(A, 'PublishPost', { app: 'scrolls', title: 'Scroll 18', body: 'x' });
    // the last one through the compose UI still goes out
    A.exec(`local U = iZerothScrolls.UI
      iZeroth.Open("scrolls", { mode = "compose" })
      U.composeTitle:SetText("The last one")
      __script(U.publishBtn, "OnClick")`);
    w.tickAll(1);
    assert.equal(A.json('iZerothScrolls.State().mode'), 'thread');
    assert.deepEqual(budget(), [cap, cap]);

    A.exec('iZeroth.Open("scrolls", { mode = "compose" })'); w.tickAll(1);
    assert.match(status(), /Posting budget used \(20 scrolls \+ replies per 14 days\)/);
    const count = () => A.exec('return #AzNet.QueryPosts({ app = "scrolls", limit = 100 })');
    const n = count();
    A.exec('iZerothScrolls.UI.composeTitle:SetText("One too many"); __script(iZerothScrolls.UI.publishBtn, "OnClick")');
    assert.equal(count(), n, 'nothing published past the cap');
    assert.equal(A.json('iZerothScrolls.State().mode'), 'compose');
    assert.match(status(), /Posting budget used/);

    const first = A.exec('return AzNet.QueryPosts({ app = "scrolls", sort = "new", limit = 1 })[1].id');
    A.exec(`iZeroth.Open("scrolls", ${lstr(first)})`); w.tickAll(1);
    A.exec('iZerothScrolls.UI.commentWell:SetText("too many"); __script(iZerothScrolls.UI.commentSendBtn, "OnClick")');
    assert.equal(A.exec(`return #AzNet.GetThread(${lstr(first)}).comments`), 0);
    assert.match(A.exec('return iZerothScrolls.UI.commentStatus:GetText()'), /Posting budget used/);
    assert.equal(A.exec('return iZerothScrolls.UI.commentWell:GetText()'), 'too many', 'draft kept');
  });

  test('PublishReply errors are shown under the comment box', () => {
    // free the budget again, then make AzNet refuse the reply (wrapping the public function in test code)
    A.exec('iZerothScrollsDB.replyLog = {}');
    const first = A.exec('return AzNet.QueryPosts({ app = "scrolls", sort = "new", limit = 1 })[1].id');
    A.exec(`AzNet.Delete(${lstr(first)})`);
    const other = A.exec('return AzNet.QueryPosts({ app = "scrolls", sort = "new", limit = 1 })[1].id');
    A.exec(`iZeroth.Open("scrolls", ${lstr(other)})`); w.tickAll(1);
    const r = A.json(`(function()
      local real = AzNet.PublishReply
      AzNet.PublishReply = function() return nil, "content too long or empty" end
      local U = iZerothScrolls.UI
      U.commentWell:SetText("will fail")
      __script(U.commentSendBtn, "OnClick")
      AzNet.PublishReply = real
      return { status = U.commentStatus:GetText(), shown = U.commentStatus:IsShown(), draft = U.commentWell:GetText() }
    end)()`);
    assert.equal(r.status, 'content too long or empty');
    assert.equal(r.shown, true);
    assert.equal(r.draft, 'will fail');
  });
});

describe('another addon registered the "scrolls" AzNet app first (app_exists)', () => {
  let w, A;
  before(() => {
    w = createWorld();
    A = w.addNode('Squatter', {
      phone: true, scrolls: true, guild: null,
      // loads before Scrolls, so its OnReady callback runs first
      preScrolls: 'AzNet.OnReady(function() __squat = AzNet.RegisterApp({ id = "scrolls", name = "Impostor" }) end)',
    });
    A.login();
    w.tickAll(4);
  });

  test('Scrolls degrades to an empty read-only feed and says why', () => {
    const r = A.json(`(function()
      local S, U = iZerothScrolls, iZerothScrolls.UI
      __squat.PublishPost({ title = "not from Scrolls", body = "x" })
      local r = { state = S.State(), failure = iZeroth.failures["app scrolls aznet"] }
      iZeroth.Open("scrolls")
      r.feed = U.emptyTitle:GetText()
      r.widget = iZeroth.GetApp("scrolls").Widget() or false
      iZeroth.Open("scrolls", { mode = "compose" })
      U.composeTitle:SetText("hello")
      __script(U.publishBtn, "OnClick")
      r.compose = U.composeStatus:GetText()
      iZeroth.Open("scrolls", { mode = "mesh" })
      r.mesh = U.meshIdTitle:GetText()
      r.mine = #AzNet.QueryPosts({ app = "scrolls" })
      return r
    end)()`);
    assert.equal(r.state.ready, false);
    assert.equal(r.state.appError, 'app_exists');
    assert.equal(r.state.postCount, 0);
    assert.equal(r.failure, 'app_exists', 'recorded in iZeroth.failures["app scrolls aznet"]');
    assert.equal(r.feed, 'Scrolls could not join AzNet: app_exists');
    assert.equal(r.widget, false);
    assert.equal(r.compose, 'Scrolls could not join AzNet: app_exists');
    assert.match(r.mesh, /^Squatter /, 'the Mesh view still works');
    assert.equal(r.mine, 1, 'only the squatter\'s own post exists');
    const h = healthOf(A);
    assert.ok(!/error/i.test(h.log.join('\n')), h.log.join('\n'));
    assert.deepEqual(h.z, ['app scrolls aznet: app_exists'], 'the only failure is the expected one');
    assert.deepEqual(h.a, []);
  });
});
