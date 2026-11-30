-------------------------------------------------------------------------------
--  iZeroth_Scrolls/Scrolls.lua - Decentralized Reddit ("Scrolls") for iZeroth.
--  Built on top of Layer-1 `AzNet`:
--    * Community boards (`s/tavern`, `s/drama`, `s/market`, `s/raids`, `s/lore`
--      + user-created custom mesh boards).
--    * Hot (gravity decay), New, and Top sorting with Sybil-resistant CRDT
--      upvotes & downvotes.
--    * Full nested comment trees, inline reply composer, author-signed deletes,
--      local muting, push notifications on replies/@mentions, and a live AzNet
--      Mesh & Identity inspector.
--  Uses only the public AzNet SDK (API_VERSION >= 1): every read and write goes
--  through the "scrolls" app handle from AzNet.RegisterApp, obtained in OnReady.
--  Before AzNet is ready (or if registration fails) the app shows an empty,
--  read-only feed.
-------------------------------------------------------------------------------
local Z = iZeroth
local A = AzNet
if type(Z) ~= "table" or type(Z.RegisterApp) ~= "function" then return end
if type(A) ~= "table" or type(A.OnReady) ~= "function" or type(A.RegisterApp) ~= "function"
    or (tonumber(A.API_VERSION) or 0) < 1 then
    if type(A) == "table" and type(Z.Print) == "function" then
        Z.Print("Scrolls needs a newer AzNet (SDK API_VERSION 1 or later).")
    end
    return
end

local APP_ID = "scrolls"
local FRESH_SECS = 900       -- only badge/notify for items this new (sync backfills older ones)
local SYNC_DEBOUNCE = 10     -- seconds between manual Mesh "Sync" presses
local REPAINT_EVERY = 0.5    -- event-driven repaints are coalesced to this rate
local WIDGET_EVERY = 10      -- home widget re-queries at most this often (unless a post changes)
local app = nil              -- AzNet app handle (dot-call), set in OnReady
local appErr = nil           -- RegisterApp error, if it failed
local myId = nil             -- cached AzNet.Identity()

local K = Z.Kit
local C, KA, SIZE = K.C, K.A, K.SIZE
local Quiet, Num = Z.Quiet, Z.Num
local floor, max, min = math.floor, math.max, math.min
local sub, find, format, gsub = string.sub, string.find, string.format, string.gsub

iZerothScrolls = iZerothScrolls or {}
iZerothScrollsDB = iZerothScrollsDB or {}
local App = iZerothScrolls

local CORAL = Z.Rgb("FF6338")
local DOWN_BLUE = Z.BLUE
local DEFAULT_BOARDS = { "tavern", "drama", "market", "raids", "lore" }
local SORTS = {
    { id = "hot", label = "Hot" },
    { id = "new", label = "New" },
    { id = "top", label = "Top" },
}

local st = {
    mode = "feed",          -- "feed" | "thread" | "compose" | "mesh"
    prevMode = "feed",
    board = "all",
    sort = "hot",
    threadId = nil,
    replyParentId = nil,    -- nil => root post; commentId => nested reply
    replyParentWho = nil,
    composeBoard = "tavern",
    unread = 0,
    built = false,
}

local ui = {
    views = {},
    boardChips = {},
    sortChips = {},
    postCards = {},
    commentCards = {},
    composeChips = {},
    peerRows = {},
    muteRows = {},
}

local function db()
    if type(iZerothScrollsDB) ~= "table" then iZerothScrollsDB = {} end
    local d = iZerothScrollsDB
    if d.notifyReplies == nil then d.notifyReplies = true end
    if d.notifyNewPosts == nil then d.notifyNewPosts = false end
    return d
end

local function isAppVisible()
    return Z.IsShown() and Z.App() == "scrolls"
end

-------------------------------------------------------------------------------
--  AzNet access (nil-safe before ready)
-------------------------------------------------------------------------------
local function identity()
    if not myId then myId = A.Identity() end   -- nil before ready
    return myId
end
local function myAuthor() local id = identity(); return id and id.author end
local function myShort() local id = identity(); return id and id.shortAuthor end

local function query(opts)
    if not app then return {} end
    local r = app.QueryPosts(opts)
    return type(r) == "table" and r or {}
end

local function getThread(id)
    if not (app and id) then return nil end
    return app.GetThread(id)
end

-- "s/Market " -> "market"; trim + lowercase before stripping s/ or r/, as AzNet does
local function normBoard(s)
    if type(s) ~= "string" then return "" end
    local b = string.lower((gsub(s, "^%s*(.-)%s*$", "%1")))
    b = (gsub(b, "^[sr]/", ""))
    return A.SanitizeSlug(b, 20)
end

-- A deep-link string that is a board: "market", "s/Market". Post ids (mixed-case
-- base64 such as "ITa7yqzcsGUo") are not, unless written with an s/ or r/ prefix.
local function boardFromLink(s)
    if type(s) ~= "string" then return nil end
    local raw = (gsub(s, "^%s*(.-)%s*$", "%1"))
    local b = normBoard(raw)
    if b == "" then return nil end
    if b == raw or find(string.lower(raw), "^[sr]/") then return b end
    return nil
end

-------------------------------------------------------------------------------
--  Soft posting budget. Gossip peers store at most QUOTA_UNVERIFIED_PER_APP
--  posts + replies per author per app over TTL_SECONDS; past that our scrolls
--  stop spreading. Posts are counted from the store; replies from a local log
--  (the SDK has no "replies by author" query).
-------------------------------------------------------------------------------
local BUDGET_WARN = 3   -- warn when this many (or fewer) are left

local function limits()
    local L = type(A.LIMITS) == "table" and A.LIMITS or {}
    return Num(L.QUOTA_UNVERIFIED_PER_APP) or 20, Num(L.TTL_SECONDS) or 1209600
end

local function replyLog(author, since)
    local d = db()
    if type(d.replyLog) ~= "table" then d.replyLog = {} end
    local list = type(d.replyLog[author]) == "table" and d.replyLog[author] or {}
    local keep = {}
    for _, ts in ipairs(list) do
        if type(ts) == "number" and ts >= since then keep[#keep + 1] = ts end
    end
    d.replyLog[author] = keep
    return keep
end

-- used, cap: our scrolls items (posts + logged replies) within the TTL window
local function budget()
    local cap, ttl = limits()
    local me = myAuthor()
    if not (app and me) then return 0, cap end
    local since = A.Now() - ttl
    local posts = query({ author = me, since = since, sort = "new", limit = cap + 1 })
    return #posts + #replyLog(me, since), cap
end

local function budgetFullText(cap)
    return format("Posting budget used (%d scrolls + replies per 14 days). It frees up as your old scrolls expire.", cap)
end

local function isFresh(v)
    return type(v) == "table" and type(v.ts) == "number" and A.Now() - v.ts <= FRESH_SECS
end

local function errText(err)
    if err == "not_ready" then return "AzNet is still starting…" end
    return tostring(err or "Could not publish")
end

local function notReadyText()
    if appErr then return "Scrolls could not join AzNet: " .. appErr end
    return "AzNet is still starting…"
end

local function ago(ts)
    local d = max(0, A.Now() - (ts or A.Now()))
    if d < 45 then return "now" end
    if d < 3600 then return floor(d / 60) .. "m" end
    if d < 86400 then return floor(d / 3600) .. "h" end
    return floor(d / 86400) .. "d"
end

local function textHeight(fs, text, width, fontSize, lineH)
    local ok, h = pcall(fs.GetStringHeight, fs)
    if ok and Num(h) and h > 4 then return h end
    local charsPerLine = max(12, floor((width or 200) / ((fontSize or 12) * 0.52)))
    local lines = 1
    for line in string.gmatch((text or "") .. "\n", "([^\n]*)\n") do
        lines = lines + max(1, floor((#line + charsPerLine - 1) / charsPerLine)) - 1
        if line ~= "" then lines = lines + 0 end
    end
    local rawLines = max(1, math.ceil(max(1, #(text or "")) / charsPerLine))
    local nlCount = 0
    for _ in string.gmatch(text or "", "\n") do nlCount = nlCount + 1 end
    return max(lineH or 16, (rawLines + nlCount) * (lineH or 16))
end

local function snippet(s, lim)
    s = gsub(s or "", "%s*\n+%s*", " ")
    if #s <= lim then return s end
    return sub(s, 1, lim - 1) .. "…"
end

-------------------------------------------------------------------------------
--  Small Reusable UI Helpers
-------------------------------------------------------------------------------
local function styleVoteRail(upIcon, downIcon, scoreFs, score, myVote)
    scoreFs:SetText(tostring(score or 0))
    if myVote == 1 then
        K.Tint(upIcon, CORAL, 1)
        K.Tint(downIcon, C.text2, 0.55)
        K.Color(scoreFs, CORAL, 1)
    elseif myVote == -1 then
        K.Tint(upIcon, C.text2, 0.55)
        K.Tint(downIcon, DOWN_BLUE, 1)
        K.Color(scoreFs, DOWN_BLUE, 1)
    else
        K.Tint(upIcon, C.text2, 0.8)
        K.Tint(downIcon, C.text2, 0.8)
        K.Color(scoreFs, C.text, 0.9)
    end
end

local paintAll -- forward

local function toggleVote(targetId, dir)
    if not app then return end
    local cur = app.GetScore(targetId).myVote
    local nextVal = (cur == dir) and 0 or dir
    app.Vote(targetId, nextVal)
    paintAll()
end

-------------------------------------------------------------------------------
--  Navigation Between Views (Feed / Thread / Compose / Mesh)
-------------------------------------------------------------------------------
local function setMode(mode)
    if mode ~= st.mode then st.prevMode = st.mode end
    st.mode = mode
    if not st.built then
        if Z.SyncBack then Z.SyncBack() end
        return
    end
    for k, f in pairs(ui.views) do
        f:SetShown(k == mode)
    end
    if ui.composeTitle and mode ~= "compose" then
        ui.composeTitle:Blur()
        ui.composeBody:Blur()
        ui.composeBoardWell:Blur()
    end
    if ui.commentWell and mode ~= "thread" then
        ui.commentWell:Blur()
    end
    if Z.SyncBack then Z.SyncBack() end
    paintAll()
end

local function openThread(postId)
    st.threadId = postId
    st.replyParentId = nil
    st.replyParentWho = nil
    st.commentStatus = nil
    if ui.threadContent then ui.threadContent.Reset() end
    setMode("thread")
end

local function openCompose(defaultBoard)
    st.composeBoard = (defaultBoard and defaultBoard ~= "all") and defaultBoard
        or (st.board ~= "all" and st.board) or "tavern"
    if ui.composeBoardWell then ui.composeBoardWell:SetText(st.composeBoard) end
    if ui.composeTitle then ui.composeTitle:SetText("") end
    if ui.composeBody then ui.composeBody:SetText("") end
    if ui.composeStatus then
        ui.composeStatus:SetText("")
        local used, cap = budget()
        if used >= cap then
            ui.composeStatus:SetText(budgetFullText(cap))
            K.Color(ui.composeStatus, Z.RED, 1)
        elseif used >= cap - BUDGET_WARN then
            ui.composeStatus:SetText(format("%d of %d scrolls + replies used in the last 14 days.", used, cap))
            K.Color(ui.composeStatus, C.amber, 1)
        end
    end
    setMode("compose")
end

-------------------------------------------------------------------------------
--  View 1: Feed View
-------------------------------------------------------------------------------
local function acquirePostCard(parent, i, width)
    local c = ui.postCards[i]
    if c then return c end
    c = CreateFrame("Button", nil, parent)
    c:SetWidth(width - 20)
    c.bg = K.Slice(c, "rr14", "BACKGROUND", 0)
    c.bg:SetVertexColor(1, 1, 1, 0.05)
    c.border = K.Slice(c, "rr14b", "BACKGROUND", 1)
    c.border:SetVertexColor(1, 1, 1, 0.07)
    c.hl = K.Slice(c, "rr14", "BACKGROUND", 2)
    c.hl:SetVertexColor(1, 1, 1, 1)
    K.Hover(c, c.hl, 0, 0.035)

    -- Left Vote Rail
    c.upBtn = CreateFrame("Button", nil, c)
    c.upBtn:SetSize(28, 22)
    c.upBtn:SetPoint("TOPLEFT", c, "TOPLEFT", 5, -8)
    c.upIcon = K.Icon(c.upBtn, "chevron-up", 15, C.text2)
    c.upIcon:SetPoint("CENTER")

    c.score = K.Text(c, SIZE.small, C.text, "medium", { justify = "CENTER", width = 30 })
    c.score:SetPoint("TOP", c.upBtn, "BOTTOM", 0, -1)

    c.downBtn = CreateFrame("Button", nil, c)
    c.downBtn:SetSize(28, 22)
    c.downBtn:SetPoint("TOP", c.score, "BOTTOM", 0, -1)
    c.downIcon = K.Icon(c.downBtn, "chevron-down", 15, C.text2)
    c.downIcon:SetPoint("CENTER")

    local contentW = (width - 20) - 48
    c.contentW = contentW

    c.meta = K.Text(c, SIZE.label, C.text2, "regular", { width = contentW })
    c.meta:SetPoint("TOPLEFT", c, "TOPLEFT", 38, -10)

    c.title = K.Text(c, SIZE.body, C.text, "medium", { wrap = true, width = contentW })
    c.title:SetPoint("TOPLEFT", c, "TOPLEFT", 38, -26)

    c.preview = K.Text(c, SIZE.small, C.text2, "regular", { wrap = true, width = contentW })

    c.repIcon = K.Icon(c, "reply", 12, C.text2, 0.75)
    c.repText = K.Text(c, SIZE.label, C.text2, "medium")
    c.repText:SetPoint("LEFT", c.repIcon, "RIGHT", 4, 0)

    c.upBtn:SetScript("OnClick", function() if c.postId then toggleVote(c.postId, 1) end end)
    c.downBtn:SetScript("OnClick", function() if c.postId then toggleVote(c.postId, -1) end end)
    c:SetScript("OnClick", function() if c.postId then openThread(c.postId) end end)

    ui.postCards[i] = c
    return c
end

local function paintFeed()
    if not ui.views.feed or not ui.views.feed:IsShown() then return end
    local W = Z.SW
    local stats = A.Stats()
    local online = stats.peersOnline or 0
    ui.meshLabel:SetText(online > 0 and (online .. (online == 1 and " peer" or " peers")) or "Mesh")
    K.Tint(ui.meshDot, online > 0 and C.teal or C.amber, 1)

    -- Dynamic board chips (All + default boards + any active custom mesh boards)
    local boardList = { { board = "all", label = "All" } }
    local seen = { all = true }
    for _, b in ipairs(DEFAULT_BOARDS) do
        seen[b] = true
        boardList[#boardList + 1] = { board = b, label = "s/" .. b }
    end
    for _, info in ipairs((app and app.ListBoards()) or {}) do
        if not seen[info.board] and #boardList < 9 then
            seen[info.board] = true
            boardList[#boardList + 1] = { board = info.board, label = "s/" .. info.board }
        end
    end

    for _, ch in ipairs(ui.boardChips) do ch:Hide() end
    local x, rowY = 12, -40
    for i, item in ipairs(boardList) do
        local ch = ui.boardChips[i]
        if not ch then
            ch = K.Chip(ui.views.feed, "", { height = 22 })
            ui.boardChips[i] = ch
        end
        ch:SetLabel(item.label)
        ch:SetSelected(st.board == item.board)
        local bId = item.board
        ch:SetScript("OnClick", function()
            st.board = bId
            if ui.feedContent then ui.feedContent.Reset() end
            paintFeed()
        end)
        local cw = ch:GetWidth() or 48
        if x + cw > W - 12 and x > 12 then
            x = 12
            rowY = rowY - 26
        end
        ch:ClearAllPoints()
        ch:SetPoint("TOPLEFT", ui.views.feed, "TOPLEFT", x, rowY)
        ch:Show()
        x = x + cw + 5
    end

    local sortY = rowY - 28
    for i, s in ipairs(SORTS) do
        local ch = ui.sortChips[i]
        ch:ClearAllPoints()
        ch:SetPoint("TOPLEFT", ui.views.feed, "TOPLEFT", 12 + (i - 1) * 54, sortY)
        ch:SetSelected(st.sort == s.id)
    end

    local posts = query({ board = st.board, sort = st.sort, limit = 80 })
    ui.feedCount:ClearAllPoints()
    ui.feedCount:SetPoint("RIGHT", ui.views.feed, "TOPRIGHT", -14, sortY - 11)
    ui.feedCount:SetText(#posts .. (#posts == 1 and " scroll" or " scrolls"))

    local divY = sortY - 26
    ui.feedDiv:ClearAllPoints()
    ui.feedDiv:SetPoint("TOPLEFT", ui.views.feed, "TOPLEFT", 12, divY)
    ui.feedDiv:SetPoint("TOPRIGHT", ui.views.feed, "TOPRIGHT", -12, divY)

    ui.feedView:ClearAllPoints()
    ui.feedView:SetPoint("TOPLEFT", ui.views.feed, "TOPLEFT", 0, divY - 2)
    ui.feedView:SetPoint("BOTTOMRIGHT", ui.views.feed, "BOTTOMRIGHT", 0, 0)

    for _, card in ipairs(ui.postCards) do card:Hide() end
    if #posts == 0 then
        ui.emptyCard:Show()
        if not app then
            ui.emptyTitle:SetText(notReadyText())
        else
            ui.emptyTitle:SetText(st.board == "all" and "No scrolls on the mesh yet" or ("Nothing in s/" .. st.board .. " yet"))
        end
        ui.feedContent.SetContentHeight(190)
        return
    end
    ui.emptyCard:Hide()

    local me = myAuthor()
    local y = 8
    for i, p in ipairs(posts) do
        local c = acquirePostCard(ui.feedContent, i, W)
        c.postId = p.id
        styleVoteRail(c.upIcon, c.downIcon, c.score, p.score, p.myVote)

        local badge = p.verified and " |cff5dcaa5✓|r" or ""
        local mine = (p.author == me) and " · |cff5dcaa5you|r" or ""
        c.meta:SetText(format("|cffff7a54s/%s|r · %s%s · %s%s", p.board, p.shortAuthor, badge, ago(p.ts), mine))

        local titleStr = p.title ~= "" and p.title or snippet(p.body, 80)
        c.title:SetText(titleStr)
        local tH = textHeight(c.title, titleStr, c.contentW, SIZE.body, 16)

        local curY = 26 + tH + 4
        if p.body ~= "" and p.title ~= "" then
            local prev = snippet(p.body, 110)
            c.preview:SetText(prev)
            c.preview:ClearAllPoints()
            c.preview:SetPoint("TOPLEFT", c, "TOPLEFT", 38, -curY)
            c.preview:Show()
            curY = curY + textHeight(c.preview, prev, c.contentW, SIZE.small, 15) + 6
        else
            c.preview:Hide()
            curY = curY + 4
        end

        c.repIcon:ClearAllPoints()
        c.repIcon:SetPoint("TOPLEFT", c, "TOPLEFT", 38, -curY - 1)
        c.repText:SetText(p.replyCount .. (p.replyCount == 1 and " comment" or " comments"))
        local cardH = max(76, curY + 22)
        c:SetHeight(cardH)
        c:ClearAllPoints()
        c:SetPoint("TOPLEFT", ui.feedContent, "TOPLEFT", 10, -y)
        c:Show()
        y = y + cardH + 8
    end
    ui.feedContent.SetContentHeight(y + 12)
end

-------------------------------------------------------------------------------
--  View 2: Thread & Nested Comment Tree View
-------------------------------------------------------------------------------
local function acquireCommentCard(parent, i)
    local c = ui.commentCards[i]
    if c then return c end
    c = CreateFrame("Frame", nil, parent)
    c.bg = K.Slice(c, "rr8", "BACKGROUND", 0)
    c.bg:SetVertexColor(1, 1, 1, 0.04)
    c.bar = K.Solid(c, "ARTWORK", C.teal, 0.35, 1)
    c.bar:SetWidth(2)

    c.meta = K.Text(c, SIZE.label, C.text2, "medium")
    c.meta:SetPoint("TOPLEFT", c, "TOPLEFT", 10, -8)

    c.body = K.Text(c, SIZE.small, C.text, "regular", { wrap = true })
    c.body:SetPoint("TOPLEFT", c, "TOPLEFT", 10, -24)

    c.upBtn = CreateFrame("Button", nil, c)
    c.upBtn:SetSize(20, 18)
    c.upIcon = K.Icon(c.upBtn, "chevron-up", 13, C.text2)
    c.upIcon:SetPoint("CENTER")

    c.score = K.Text(c, SIZE.label, C.text2, "medium", { justify = "CENTER", width = 22 })
    c.score:SetPoint("LEFT", c.upBtn, "RIGHT", 0, 0)

    c.downBtn = CreateFrame("Button", nil, c)
    c.downBtn:SetSize(20, 18)
    c.downBtn:SetPoint("LEFT", c.score, "RIGHT", 0, 0)
    c.downIcon = K.Icon(c.downBtn, "chevron-down", 13, C.text2)
    c.downIcon:SetPoint("CENTER")

    c.replyBtn = CreateFrame("Button", nil, c)
    c.replyBtn:SetSize(46, 18)
    c.replyBtn:SetPoint("LEFT", c.downBtn, "RIGHT", 6, 0)
    c.replyTxt = K.Text(c.replyBtn, SIZE.label, C.teal, "medium")
    c.replyTxt:SetPoint("LEFT", 2, 0)
    c.replyTxt:SetText("Reply")

    c.delBtn = CreateFrame("Button", nil, c)
    c.delBtn:SetSize(46, 18)
    c.delBtn:SetPoint("LEFT", c.replyBtn, "RIGHT", 4, 0)
    c.delTxt = K.Text(c.delBtn, SIZE.label, Z.RED, "regular")
    c.delTxt:SetPoint("LEFT", 2, 0)
    c.delTxt:SetText("Delete")

    c.upBtn:SetScript("OnClick", function() if c.commentId then toggleVote(c.commentId, 1) end end)
    c.downBtn:SetScript("OnClick", function() if c.commentId then toggleVote(c.commentId, -1) end end)
    c.replyBtn:SetScript("OnClick", function()
        if not c.commentId then return end
        st.replyParentId = c.commentId
        st.replyParentWho = c.authorShort
        paintAll()
        if ui.commentWell then ui.commentWell.edit:SetFocus() end
    end)
    c.delBtn:SetScript("OnClick", function()
        if c.commentId and app then app.Delete(c.commentId); paintAll() end
    end)

    ui.commentCards[i] = c
    return c
end

local function paintThread()
    if not ui.views.thread or not ui.views.thread:IsShown() then return end
    local W = Z.SW
    local th = getThread(st.threadId)
    local post = th and th.post or nil
    for _, c in ipairs(ui.commentCards) do c:Hide() end

    if not post then
        setMode("feed")
        return
    end

    local me = myAuthor()
    ui.threadHeaderBoard:SetText("s/" .. post.board)

    -- Configure top-right Delete (if own) or Mute (if other)
    if post.author == me then
        ui.threadActionBtn.text:SetText("Delete")
        K.Color(ui.threadActionBtn.text, Z.RED, 1)
        ui.threadActionBtn:SetScript("OnClick", function()
            if app then app.Delete(post.id) end
            setMode("feed")
        end)
    else
        local muted = A.IsMuted(post.author, post.kid)
        ui.threadActionBtn.text:SetText(muted and "Unmute" or "Mute")
        K.Color(ui.threadActionBtn.text, C.text2, 1)
        ui.threadActionBtn:SetScript("OnClick", function()
            A.Mute(post.author, not muted)
            if not muted then setMode("feed") else paintThread() end
        end)
    end

    -- Root post card
    local rc = ui.rootCard
    styleVoteRail(rc.upIcon, rc.downIcon, rc.score, post.score, post.myVote)
    rc.upBtn:SetScript("OnClick", function() toggleVote(post.id, 1) end)
    rc.downBtn:SetScript("OnClick", function() toggleVote(post.id, -1) end)

    local badge = post.verified and " |cff5dcaa5✓|r" or ""
    rc.meta:SetText(format("%s%s (@%s) · %s", post.shortAuthor, badge, post.kid, ago(post.ts)))

    local bodyW = (W - 20) - 48
    local titleStr = post.title ~= "" and post.title or "(Untitled)"
    rc.title:SetText(titleStr)
    local tH = textHeight(rc.title, titleStr, bodyW, SIZE.input, 18)

    local curY = 28 + tH + 6
    if post.body ~= "" then
        rc.body:SetText(post.body)
        rc.body:ClearAllPoints()
        rc.body:SetPoint("TOPLEFT", rc, "TOPLEFT", 38, -curY)
        rc.body:Show()
        curY = curY + textHeight(rc.body, post.body, bodyW, SIZE.body, 16) + 10
    else
        rc.body:Hide()
        curY = curY + 6
    end
    local rootH = max(84, curY + 8)
    rc:SetHeight(rootH)
    rc:ClearAllPoints()
    rc:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 10, -8)

    -- Reply composer box
    local compY = 8 + rootH + 8
    ui.replyTargetBtn:ClearAllPoints()
    ui.replyTargetBtn:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 14, -compY)
    if st.replyParentId then
        ui.replyTargetTxt:SetText("Replying to @" .. tostring(st.replyParentWho or "comment") .. "  ×")
        K.Color(ui.replyTargetTxt, C.teal, 1)
    else
        ui.replyTargetTxt:SetText("Add a comment")
        K.Color(ui.replyTargetTxt, C.text2, 1)
    end

    compY = compY + 20
    ui.commentWell:ClearAllPoints()
    ui.commentWell:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 10, -compY)
    ui.commentSendBtn:ClearAllPoints()
    ui.commentSendBtn:SetPoint("LEFT", ui.commentWell, "RIGHT", 6, 0)

    local y = compY + 38 + 10
    if st.commentStatus and st.commentStatus ~= "" then
        ui.commentStatus:ClearAllPoints()
        ui.commentStatus:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 14, -(compY + 38))
        ui.commentStatus:SetText(st.commentStatus)
        ui.commentStatus:Show()
        y = y + textHeight(ui.commentStatus, st.commentStatus, Z.SW - 28, SIZE.label, 14) + 4
    else
        ui.commentStatus:SetText("")
        ui.commentStatus:Hide()
    end
    local comments = th.comments or {}
    ui.commentsHdr:ClearAllPoints()
    ui.commentsHdr:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 14, -y)
    ui.commentsHdr:SetText(#comments > 0 and ("COMMENTS (" .. #comments .. ")") or "NO COMMENTS YET")
    y = y + 20

    for i, cm in ipairs(comments) do
        local cc = acquireCommentCard(ui.threadContent, i)
        cc.commentId = cm.id
        cc.authorShort = cm.shortAuthor
        local indent = (cm.depth or 0) * 11
        local cardW = (W - 20) - indent
        cc:SetWidth(cardW)
        cc.body:SetWidth(cardW - 20)

        if (cm.depth or 0) > 0 then
            cc.bar:Show()
            cc.bar:ClearAllPoints()
            cc.bar:SetPoint("TOPLEFT", cc, "TOPLEFT", -5, -4)
            cc.bar:SetPoint("BOTTOMLEFT", cc, "BOTTOMLEFT", -5, 4)
        else
            cc.bar:Hide()
        end

        local cBadge = cm.verified and " |cff5dcaa5✓|r" or ""
        cc.meta:SetText(format("%s%s · %s", cm.shortAuthor, cBadge, ago(cm.ts)))
        cc.body:SetText(cm.body)
        local bH = textHeight(cc.body, cm.body, cardW - 20, SIZE.small, 15)

        local actY = 24 + bH + 5
        cc.upBtn:ClearAllPoints()
        cc.upBtn:SetPoint("TOPLEFT", cc, "TOPLEFT", 6, -actY)
        styleVoteRail(cc.upIcon, cc.downIcon, cc.score, cm.score, cm.myVote)
        cc.delBtn:SetShown(cm.author == me)

        local cH = actY + 22
        cc:SetHeight(cH)
        cc:ClearAllPoints()
        cc:SetPoint("TOPLEFT", ui.threadContent, "TOPLEFT", 10 + indent, -y)
        cc:Show()
        y = y + cH + 6
    end

    ui.threadContent.SetContentHeight(y + 18)
end

-------------------------------------------------------------------------------
--  View 3: Post Composer View
-------------------------------------------------------------------------------
local function submitPost()
    local board = normBoard(ui.composeBoardWell.edit:GetText() or st.composeBoard)
    if board == "" then board = "tavern" end
    local title = A.SanitizeText(ui.composeTitle.edit:GetText() or "", 110, false)
    local body = A.SanitizeText(ui.composeBody.edit:GetText() or "", 800, true)
    if title == "" then
        ui.composeStatus:SetText("Give your scroll a title first.")
        K.Color(ui.composeStatus, C.amber, 1)
        return
    end
    if not app then
        ui.composeStatus:SetText(notReadyText())
        K.Color(ui.composeStatus, Z.RED, 1)
        return
    end
    local used, cap = budget()
    if used >= cap then
        ui.composeStatus:SetText(budgetFullText(cap))
        K.Color(ui.composeStatus, Z.RED, 1)
        return
    end
    local created, err = app.PublishPost({
        board = board,
        title = title,
        body = body,
    })
    if not created then
        ui.composeStatus:SetText(errText(err))
        K.Color(ui.composeStatus, Z.RED, 1)
        return
    end
    st.board = "all"
    openThread(created.id)
end

local function paintCompose()
    if not ui.views.compose or not ui.views.compose:IsShown() then return end
    local curBoard = normBoard(ui.composeBoardWell.edit:GetText() or st.composeBoard)
    for i, b in ipairs(DEFAULT_BOARDS) do
        if ui.composeChips[i] then ui.composeChips[i]:SetSelected(curBoard == b) end
    end
    local bodyLen = #(ui.composeBody.edit:GetText() or "")
    ui.composeCounter:SetText(bodyLen .. "/800")
end

-------------------------------------------------------------------------------
--  View 4: AzNet Mesh & Identity Inspector
-------------------------------------------------------------------------------
local function paintMesh()
    if not ui.views.mesh or not ui.views.mesh:IsShown() then return end
    local s = A.Stats()
    local id = identity()
    if id then
        ui.meshIdTitle:SetText(format("%s  |cff5dcaa5@%s|r", id.shortAuthor, id.kid))
        ui.meshIdSub:SetText("189-bit Schnorr keypair · Direct-verified")
    else
        ui.meshIdTitle:SetText("No identity yet")
        ui.meshIdSub:SetText(notReadyText())
    end
    ui.meshStatsLine1:SetText(format("%d items · %d key certs · digest %s", s.envelopes, s.certs, sub(s.digest or "", 1, 8)))
    ui.meshStatsLine2:SetText(format("TX %dB (%df) · RX %dB (%df) · %d blocked",
        s.bytesSent, s.framesSent, s.bytesRecv, s.framesRecv, (s.rejectedSig or 0) + (s.rejectedPoW or 0)))

    local peers = A.Peers()
    for _, r in ipairs(ui.peerRows) do r:Hide() end
    local y = 128
    ui.meshPeersLabel:ClearAllPoints()
    ui.meshPeersLabel:SetPoint("TOPLEFT", ui.meshContent, "TOPLEFT", 18, -y)
    ui.meshPeersLabel:SetText(format("PEERS (%d ONLINE / %d KNOWN)", s.peersOnline, s.peersKnown))
    y = y + 20

    if #peers == 0 then
        ui.meshNoPeers:ClearAllPoints()
        ui.meshNoPeers:SetPoint("TOPLEFT", ui.meshContent, "TOPLEFT", 18, -y)
        ui.meshNoPeers:Show()
        y = y + 36
    else
        ui.meshNoPeers:Hide()
        for i = 1, min(20, #peers) do
            local p = peers[i]
            local row = ui.peerRows[i]
            if not row then
                row = CreateFrame("Frame", nil, ui.meshContent)
                row:SetSize(Z.SW - 24, 38)
                local bg = K.Slice(row, "rr8", "BACKGROUND", 0)
                bg:SetVertexColor(1, 1, 1, 0.045)
                row.name = K.Text(row, SIZE.small, C.text, "medium")
                row.name:SetPoint("TOPLEFT", row, "TOPLEFT", 10, -6)
                row.sub = K.Text(row, SIZE.label, C.text2, "regular")
                row.sub:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 10, 6)
                row.state = K.Text(row, SIZE.label, C.teal, "medium", { justify = "RIGHT" })
                row.state:SetPoint("RIGHT", row, "RIGHT", -10, 0)
                ui.peerRows[i] = row
            end
            local vBadge = p.verified and " |cff5dcaa5✓|r" or ""
            row.name:SetText(format("%s%s  |cff8b939e@%s|r", p.shortName, vBadge, p.kid or "?"))
            row.sub:SetText(format("%s · %s", p.chan, ago(p.lastSeen)))
            row.state:SetText(p.online and (p.inSync and "synced" or "online") or "offline")
            K.Color(row.state, p.online and C.teal or C.text2, 1)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", ui.meshContent, "TOPLEFT", 12, -y)
            row:Show()
            y = y + 42
        end
    end

    local mutes = A.MutedList()
    for _, r in ipairs(ui.muteRows) do r:Hide() end
    if #mutes > 0 then
        y = y + 6
        ui.meshMutesLabel:ClearAllPoints()
        ui.meshMutesLabel:SetPoint("TOPLEFT", ui.meshContent, "TOPLEFT", 18, -y)
        ui.meshMutesLabel:Show()
        y = y + 20
        for i = 1, min(15, #mutes) do
            local m = mutes[i]
            local row = ui.muteRows[i]
            if not row then
                row = CreateFrame("Button", nil, ui.meshContent)
                row:SetSize(Z.SW - 24, 32)
                local bg = K.Slice(row, "rr8", "BACKGROUND", 0)
                bg:SetVertexColor(1, 1, 1, 0.045)
                row.name = K.Text(row, SIZE.small, C.text, "regular")
                row.name:SetPoint("LEFT", row, "LEFT", 10, 0)
                row.act = K.Text(row, SIZE.label, C.teal, "medium", { justify = "RIGHT" })
                row.act:SetPoint("RIGHT", row, "RIGHT", -10, 0)
                row.act:SetText("Unmute")
                ui.muteRows[i] = row
            end
            row.name:SetText(m.key)
            local key = m.key
            row:SetScript("OnClick", function() A.Mute(key, false); paintMesh() end)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", ui.meshContent, "TOPLEFT", 12, -y)
            row:Show()
            y = y + 36
        end
    else
        ui.meshMutesLabel:Hide()
    end

    ui.meshContent.SetContentHeight(y + 20)
end

paintAll = function()
    if not st.built then return end
    if st.mode == "feed" then paintFeed()
    elseif st.mode == "thread" then paintThread()
    elseif st.mode == "compose" then paintCompose()
    elseif st.mode == "mesh" then paintMesh() end
end

-------------------------------------------------------------------------------
--  Build All 4 Sub-Views Inside the iZeroth App Body
-------------------------------------------------------------------------------
local function buildApp(_, body, width)
    -- 1. FEED VIEW
    local feed = CreateFrame("Frame", nil, body)
    feed:SetAllPoints()
    ui.views.feed = feed

    local title = K.Text(feed, 24, C.text, "medium")
    title:SetPoint("TOPLEFT", feed, "TOPLEFT", 16, -6)
    title:SetText("Scrolls")

    local composeBtn = K.Button(feed, nil, "primary", {
        icon = "feather", height = 28,
        onClick = function() openCompose() end,
    })
    composeBtn:SetWidth(32)
    composeBtn.fill:SetVertexColor(CORAL[1], CORAL[2], CORAL[3], 1)
    composeBtn.icon:SetVertexColor(1, 1, 1, 1)
    composeBtn:SetPoint("TOPRIGHT", feed, "TOPRIGHT", -12, -6)
    ui.composeBtn = composeBtn

    local meshBtn = CreateFrame("Button", nil, feed)
    meshBtn:SetSize(74, 24)
    meshBtn:SetPoint("RIGHT", composeBtn, "LEFT", -6, 0)
    local mBg = K.PillShape(meshBtn, 24, "BACKGROUND", 0)
    mBg:SetVertexColor(1, 1, 1, KA.soft)
    local mHl = K.PillShape(meshBtn, 24, "BACKGROUND", 1)
    mHl:SetVertexColor(1, 1, 1, 1)
    K.Hover(meshBtn, mHl, 0, 0.06)
    ui.meshDot = K.Tex(meshBtn, "circle", "OVERLAY", 1)
    ui.meshDot:SetSize(7, 7)
    ui.meshDot:SetPoint("LEFT", meshBtn, "LEFT", 10, 0)
    K.Tint(ui.meshDot, C.teal, 1)
    ui.meshLabel = K.Text(meshBtn, SIZE.label, C.text2, "medium")
    ui.meshLabel:SetPoint("LEFT", ui.meshDot, "RIGHT", 5, 0)
    meshBtn:SetScript("OnClick", function() setMode("mesh") end)
    ui.meshBtn = meshBtn

    for i, s in ipairs(SORTS) do
        local ch = K.Chip(feed, s.label, { height = 22 })
        local sId = s.id
        ch:SetScript("OnClick", function()
            st.sort = sId
            if ui.feedContent then ui.feedContent.Reset() end
            paintFeed()
        end)
        ui.sortChips[i] = ch
    end
    ui.feedCount = K.Text(feed, SIZE.label, C.text2, "regular", { justify = "RIGHT" })
    ui.feedDiv = K.Divider(feed)

    local feedView, feedContent = Z.Scroller(feed, -124, 0)
    ui.feedView, ui.feedContent = feedView, feedContent

    local empty = Z.Card(feedContent, -14, 150)
    ui.emptyCard = empty
    ui.emptyTitle = K.Text(empty, SIZE.body, C.text, "medium", { justify = "CENTER", width = width - 48 })
    ui.emptyTitle:SetPoint("TOP", empty, "TOP", 0, -18)
    local emptyBody = K.Text(empty, SIZE.small, C.text2, "regular", { wrap = true, justify = "CENTER", width = width - 52 })
    emptyBody:SetPoint("TOP", empty, "TOP", 0, -40)
    emptyBody:SetText("Scrolls sync peer-to-peer through AzNet whenever you share a guild, party, or city hub with other players.")
    local firstBtn = K.Button(empty, "Write the first Scroll", "primary", {
        height = 30, onClick = function() openCompose() end,
    })
    firstBtn.fill:SetVertexColor(CORAL[1], CORAL[2], CORAL[3], 1)
    K.Color(firstBtn.text, C.white, 1)
    firstBtn:SetWidth(width - 64)
    firstBtn:SetPoint("BOTTOM", empty, "BOTTOM", 0, 14)
    ui.firstBtn = firstBtn

    -- 2. THREAD VIEW
    local thread = CreateFrame("Frame", nil, body)
    thread:SetAllPoints()
    thread:Hide()
    ui.views.thread = thread

    local thBar = Z.Header(thread, "s/tavern", {
        backLabel = "Feed",
        onBack = function() setMode("feed") end,
        rightLabel = "Delete",
        rightWidth = 60,
    })
    K.Color(thBar.title, CORAL, 1)
    ui.threadBackBtn = thBar.back
    ui.threadHeaderBoard = thBar.title
    ui.threadActionBtn = thBar.right

    local _, thContent = Z.Scroller(thread, -41, 0)
    ui.threadContent = thContent

    local rc = CreateFrame("Frame", nil, thContent)
    rc:SetWidth(width - 20)
    local rcBg = K.Slice(rc, "rr14", "BACKGROUND", 0)
    rcBg:SetVertexColor(1, 1, 1, 0.055)
    local rcBd = K.Slice(rc, "rr14b", "BACKGROUND", 1)
    rcBd:SetVertexColor(1, 1, 1, 0.08)

    rc.upBtn = CreateFrame("Button", nil, rc); rc.upBtn:SetSize(28, 22); rc.upBtn:SetPoint("TOPLEFT", rc, "TOPLEFT", 5, -10)
    rc.upIcon = K.Icon(rc.upBtn, "chevron-up", 16, C.text2); rc.upIcon:SetPoint("CENTER")
    rc.score = K.Text(rc, SIZE.small, C.text, "medium", { justify = "CENTER", width = 30 })
    rc.score:SetPoint("TOP", rc.upBtn, "BOTTOM", 0, -1)
    rc.downBtn = CreateFrame("Button", nil, rc); rc.downBtn:SetSize(28, 22); rc.downBtn:SetPoint("TOP", rc.score, "BOTTOM", 0, -1)
    rc.downIcon = K.Icon(rc.downBtn, "chevron-down", 16, C.text2); rc.downIcon:SetPoint("CENTER")

    local rcBodyW = (width - 20) - 48
    rc.meta = K.Text(rc, SIZE.label, C.text2, "regular", { width = rcBodyW })
    rc.meta:SetPoint("TOPLEFT", rc, "TOPLEFT", 38, -10)
    rc.title = K.Text(rc, SIZE.input, C.text, "medium", { wrap = true, width = rcBodyW })
    rc.title:SetPoint("TOPLEFT", rc, "TOPLEFT", 38, -28)
    rc.body = K.Text(rc, SIZE.body, C.text, "regular", { wrap = true, width = rcBodyW })
    ui.rootCard = rc

    local rtBtn = CreateFrame("Button", nil, thContent)
    rtBtn:SetSize(width - 28, 18)
    ui.replyTargetTxt = K.Text(rtBtn, SIZE.label, C.text2, "medium")
    ui.replyTargetTxt:SetPoint("LEFT", 0, 0)
    rtBtn:SetScript("OnClick", function()
        st.replyParentId = nil
        st.replyParentWho = nil
        paintThread()
    end)
    ui.replyTargetBtn = rtBtn

    local sendComment = function()
        local txt = A.SanitizeText(ui.commentWell:GetText() or "", 420, true)
        if txt == "" or not st.threadId then return end
        if not app then
            st.commentStatus = notReadyText()
            paintThread()
            return
        end
        local used, cap = budget()
        if used >= cap then
            st.commentStatus = budgetFullText(cap)
            paintThread()
            return
        end
        local parentId = st.replyParentId or st.threadId
        local created, err = app.PublishReply({
            root = st.threadId,
            parent = parentId,
            body = txt,
        })
        if not created then
            st.commentStatus = errText(err or "Could not send the reply")
            paintThread()
            return
        end
        local me = myAuthor()
        if me then
            local log = replyLog(me, A.Now() - select(2, limits()))
            log[#log + 1] = Num(created.ts) or A.Now()
        end
        st.commentStatus = nil
        ui.commentWell:SetText("")
        ui.commentWell:Blur()
        st.replyParentId = nil
        st.replyParentWho = nil
        paintThread()
    end
    ui.commentWell = K.Input(thContent, {
        width = width - 20 - 58, height = 32, maxLetters = 420,
        placeholder = "Write a reply...", onEnter = sendComment,
    })
    ui.commentSendBtn = K.Button(thContent, "Send", "primary", { height = 32, onClick = sendComment })
    ui.commentSendBtn:SetWidth(52)
    ui.commentStatus = K.Text(thContent, SIZE.label, Z.RED, "regular", { wrap = true, width = width - 28 })
    ui.commentStatus:Hide()
    ui.commentsHdr = K.Text(thContent, SIZE.label, C.text2, "medium")

    -- 3. COMPOSE VIEW
    local comp = CreateFrame("Frame", nil, body)
    comp:SetAllPoints()
    comp:Hide()
    ui.views.compose = comp

    local cBar = Z.Header(comp, "New Scroll", {
        backLabel = "Cancel",
        onBack = function() setMode("feed") end,
        rightLabel = "Post",
        rightKind = "primary",
        rightWidth = 54,
        onRight = submitPost,
    })
    cBar.right.fill:SetVertexColor(CORAL[1], CORAL[2], CORAL[3], 1)
    K.Color(cBar.right.text, C.white, 1)
    ui.publishBtn = cBar.right

    local _, cContent = Z.Scroller(comp, -41, 0)
    local cy = Z.Label(cContent, -4, "BOARD (S/...)")
    local cx = 12
    for i, b in ipairs(DEFAULT_BOARDS) do
        local ch = K.Chip(cContent, "s/" .. b, { height = 22 })
        local bName = b
        ch:SetScript("OnClick", function()
            st.composeBoard = bName
            ui.composeBoardWell:SetText(bName)
            paintCompose()
        end)
        local cw = ch:GetWidth() or 52
        if cx + cw > width - 12 and cx > 12 then cx = 12; cy = cy - 26 end
        ch:SetPoint("TOPLEFT", cContent, "TOPLEFT", cx, cy)
        cx = cx + cw + 5
        ui.composeChips[i] = ch
    end
    cy = cy - 30
    ui.composeBoardWell = K.Input(cContent, {
        width = width - 24, height = 30, maxLetters = 20, placeholder = "board name (e.g. tavern)",
        onChanged = function() if st.mode == "compose" then paintCompose() end end,
    })
    ui.composeBoardWell:SetPoint("TOPLEFT", cContent, "TOPLEFT", 12, cy)
    cy = cy - 38

    cy = Z.Label(cContent, cy, "TITLE")
    ui.composeTitle = K.Input(cContent, {
        width = width - 24, height = 34, maxLetters = 110, placeholder = "An interesting title...",
    })
    ui.composeTitle:SetPoint("TOPLEFT", cContent, "TOPLEFT", 12, cy)
    cy = cy - 42

    cy = Z.Label(cContent, cy, "BODY")
    ui.composeCounter = K.Text(cContent, SIZE.label, C.text2, "regular", { justify = "RIGHT" })
    ui.composeCounter:SetPoint("TOPRIGHT", cContent, "TOPRIGHT", -16, cy + 18)
    ui.composeBody = K.Input(cContent, {
        width = width - 24, height = 154, maxLetters = 800, multiLine = true,
        placeholder = "Write your post...",
        onChanged = function() if st.mode == "compose" then paintCompose() end end,
    })
    ui.composeBody:SetPoint("TOPLEFT", cContent, "TOPLEFT", 12, cy)
    cy = cy - 162

    ui.composeStatus = K.Text(cContent, SIZE.small, C.amber, "regular", { wrap = true, width = width - 32 })
    ui.composeStatus:SetPoint("TOPLEFT", cContent, "TOPLEFT", 16, cy)
    cContent.SetContentHeight(-cy + 40)

    -- 4. MESH & IDENTITY INSPECTOR VIEW
    local mesh = CreateFrame("Frame", nil, body)
    mesh:SetAllPoints()
    mesh:Hide()
    ui.views.mesh = mesh

    local mBar = Z.Header(mesh, "AzNet Mesh", {
        backLabel = "Feed",
        onBack = function() setMode("feed") end,
        rightLabel = "Sync",
        rightWidth = 54,
        onRight = function()
            -- at most one manual sync per SYNC_DEBOUNCE seconds; SyncNow flushes the wire itself
            local t = A.MonoTime()
            if not st.lastSyncAt or t - st.lastSyncAt >= SYNC_DEBOUNCE then
                if A.SyncNow() ~= nil then st.lastSyncAt = t end
            end
            paintMesh()
        end,
    })
    ui.meshSyncBtn = mBar.right

    local _, mContent = Z.Scroller(mesh, -41, 0)
    ui.meshContent = mContent
    local idCard = Z.Card(mContent, -10, 104)
    ui.meshIdTitle = K.Text(idCard, SIZE.body, C.text, "medium")
    ui.meshIdTitle:SetPoint("TOPLEFT", idCard, "TOPLEFT", 12, -12)
    ui.meshIdSub = K.Text(idCard, SIZE.label, C.teal, "regular")
    ui.meshIdSub:SetPoint("TOPLEFT", idCard, "TOPLEFT", 12, -32)
    ui.meshStatsLine1 = K.Text(idCard, SIZE.small, C.text2, "regular")
    ui.meshStatsLine1:SetPoint("TOPLEFT", idCard, "TOPLEFT", 12, -56)
    ui.meshStatsLine2 = K.Text(idCard, SIZE.label, C.text2, "regular")
    ui.meshStatsLine2:SetPoint("TOPLEFT", idCard, "TOPLEFT", 12, -76)

    ui.meshPeersLabel = K.Text(mContent, SIZE.label, C.text2, "medium")
    ui.meshNoPeers = K.Text(mContent, SIZE.small, C.text2, "regular", { wrap = true, width = width - 36 })
    ui.meshNoPeers:SetText("Walk near other players in cities or join a guild/group to discover peers automatically.")
    ui.meshMutesLabel = K.Text(mContent, SIZE.label, C.text2, "medium")
    ui.meshMutesLabel:SetText("MUTED AUTHORS")

    st.built = true
    setMode(st.mode)
end

-------------------------------------------------------------------------------
--  Real-Time AzNet Events -> Badges, Banner Notifications & Live Repaint
-------------------------------------------------------------------------------
local function escapePattern(s)
    return (gsub(s, "([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1"))
end

-- "@First" or "@First Last" (WoW Forever names), case-insensitive, as a whole word:
-- "@Tester," and "@tester smith" match "Tester Smith"; "@Testerson" does not.
-- Bytes >= 128 count as letters so "@Jos" never matches "@José".
local NAME_END = "%f[^%w_\128-\255]"
local function mentionsPlayer(text)
    if type(text) ~= "string" or text == "" then return false end
    local full = string.lower(myShort() or "")
    if full == "" then return false end
    local t = string.lower(text)
    if find(t, "@" .. escapePattern(full) .. NAME_END) then return true end
    local first = string.match(full, "^(%S+)%s")
    return first ~= nil and find(t, "@" .. escapePattern(first) .. NAME_END) ~= nil
end

-- Event-driven repaints only mark the screen dirty; the pump below paints at
-- most every REPAINT_EVERY seconds, so a sync burst of 50 items costs one paint.
local dirty, widgetStale = false, true
local function repaint()
    widgetStale = true
    if isAppVisible() then dirty = true end
end

local pump = CreateFrame("Frame")
local pumpAcc, agoAcc = 0, 0
pump:SetScript("OnUpdate", function(_, dt)
    dt = Num(dt) or 0
    pumpAcc, agoAcc = pumpAcc + dt, agoAcc + dt
    if pumpAcc < REPAINT_EVERY then return end
    pumpAcc = 0
    if agoAcc >= 30 then agoAcc = 0; if isAppVisible() then dirty = true end end   -- refresh "2m"-style times
    if not dirty then return end
    dirty = false
    if isAppVisible() then paintAll() end
end)

-- `v` is a flat PostView. Events also fire for our own posts and for old posts
-- backfilled by sync, so only fresh posts from others raise a badge or toast.
local function onPost(v)
    if type(v) ~= "table" then return end
    if v.author ~= myAuthor() and not A.IsMuted(v.author, v.kid) and isFresh(v) and not isAppVisible() then
        st.unread = st.unread + 1
        Z.SetBadge("scrolls", st.unread)
        if db().notifyNewPosts or mentionsPlayer(v.title) or mentionsPlayer(v.body) then
            local headline = (v.title and v.title ~= "") and v.title or snippet(v.body, 72)
            Z.Notify("scrolls", "s/" .. tostring(v.board or "tavern"),
                tostring(v.shortAuthor or A.ShortName(v.author)) .. ": " .. tostring(headline or ""), "book", { thread = v.id })
        end
    end
    repaint()
end

-- `v` is a flat CommentView (root, parent, body, author, ...).
local function onReply(v)
    if type(v) ~= "table" then return end
    local me = myAuthor()
    if v.author ~= me and not A.IsMuted(v.author, v.kid) and isFresh(v) and not isAppVisible() then
        local rootV = v.root and app and app.GetPost(v.root)
        local parentV = v.parent and v.parent ~= v.root and app and app.GetItem(v.parent)
        local repliesToMe = (me ~= nil and ((rootV and rootV.author == me) or (parentV and parentV.author == me)))
            or mentionsPlayer(v.body)
        if repliesToMe then
            st.unread = st.unread + 1
            Z.SetBadge("scrolls", st.unread)
            if db().notifyReplies then
                local board = rootV and rootV.board or "scrolls"
                Z.Notify("scrolls", "Reply in s/" .. board,
                    tostring(v.shortAuthor or A.ShortName(v.author)) .. ": " .. snippet(v.body, 72), "reply", { thread = v.root })
            end
        end
    end
    repaint()
end

-- Global (not app-scoped) events are safe to subscribe before ready.
for _, ev in ipairs({ "peer", "sync", "cert", "mute" }) do
    A.On(ev, repaint)
end

A.OnReady(function()
    local h, err = A.RegisterApp({ id = APP_ID, name = "Scrolls", version = 1, boards = DEFAULT_BOARDS })
    if not h then
        appErr = tostring(err)
        Z.failures["app scrolls aznet"] = appErr
        repaint()
        return
    end
    app = h
    myId = A.Identity()
    -- app-scoped: only "scrolls" items arrive here, never other AzNet apps'
    app.On("post", onPost)
    app.On("reply", onReply)
    app.On("vote", repaint)
    app.On("delete", repaint)
    repaint()
end)

-------------------------------------------------------------------------------
--  Register Scrolls + AzNet Settings on iZeroth (SDK v2)
-------------------------------------------------------------------------------
Z.RegisterApp({
    id = "scrolls",
    name = "Scrolls",
    glyph = "book",
    color = CORAL,
    ink = C.white,
    order = 21,
    Build = buildApp,
    OnShow = function()
        st.unread = 0
        Z.SetBadge("scrolls", nil)
        paintAll()
    end,
    OnHide = function()
        -- clear keyboard focus when the app leaves the screen (iZeroth SDK guidance)
        for _, box in ipairs({ ui.composeTitle, ui.composeBody, ui.composeBoardWell, ui.commentWell }) do
            if box and box.Blur then box:Blur() end
        end
    end,
    OnOpen = function(payload)
        if type(payload) == "string" and payload ~= "" then
            if app and app.GetPost(payload) then
                openThread(payload)
            else
                -- not a known post: a board ("market", "s/Market"). Anything that looks like
                -- a post id (mixed case, no s/ prefix) is ignored rather than becoming a board.
                local b = boardFromLink(payload)
                if b then st.board = b end
                setMode("feed")
            end
        elseif type(payload) == "table" then
            if payload.thread and app and app.GetPost(payload.thread) then
                openThread(payload.thread)
            elseif payload.mode == "mesh" then
                setMode("mesh")
            elseif payload.mode == "compose" then
                local b = payload.board and normBoard(payload.board) or nil
                openCompose(b and (b ~= "" and b or "tavern") or nil)
            elseif payload.board then
                local b = normBoard(payload.board)
                st.board = b ~= "" and b or "all"
                setMode("feed")
            end
        end
    end,
    CanBack = function()
        return st.mode ~= "feed"
    end,
    OnBack = function()
        if st.mode ~= "feed" then
            setMode("feed")
            return true
        end
        return false
    end,
    OnSwipe = function(dir)
        if st.mode ~= "feed" then return end
        local idx = 1
        for i, s in ipairs(SORTS) do if s.id == st.sort then idx = i; break end end
        if dir == "left" and idx < #SORTS then st.sort = SORTS[idx + 1].id; paintFeed()
        elseif dir == "right" and idx > 1 then st.sort = SORTS[idx - 1].id; paintFeed() end
    end,
    Widget = function()
        -- called once a second on the home screen: re-query only when a scrolls item
        -- changed (widgetStale) or every WIDGET_EVERY seconds (hot rank decays with time)
        local t = A.MonoTime()
        if widgetStale or not st.widgetAt or t - st.widgetAt >= WIDGET_EVERY then
            widgetStale = false
            st.widgetAt = t
            local hot = query({ sort = "hot", limit = 1 })[1]
            st.widget = hot and {
                label = "s/" .. hot.board,
                icon = "book",
                color = CORAL,
                title = hot.title ~= "" and hot.title or snippet(hot.body, 40),
                text = format("%d pts · %d comments · by %s", hot.score, hot.replyCount, hot.shortAuthor),
                payload = { thread = hot.id },
            } or nil
        end
        return st.widget
    end,
    settings = {
        { "Notify on replies & mentions", function() return db().notifyReplies end, function(v) db().notifyReplies = v end },
        { "Notify on every new scroll", function() return db().notifyNewPosts end, function(v) db().notifyNewPosts = v end },
        -- AzNet-wide switches (public SDK; the setters refuse before AzNet is ready)
        { "AzNet mesh sync enabled", function() return A.GetConfig().enabled end, function(v) A.SetEnabled(v and true or false) end },
        { "Friend whisper sync", function() return A.GetConfig().whisperSync end, function(v) A.SetWhisperSync(v and true or false) end },
        { "Friend & Battle.net bridge", function() return A.GetConfig().friendBridge end, function(v) A.SetFriendBridge(v and true or false) end },
    },
})

-------------------------------------------------------------------------------
--  Programmatic Helpers for Automated Tests & Debugging
-------------------------------------------------------------------------------
App.OpenThread = openThread
App.OpenCompose = openCompose
App.SetBoard = function(b) st.board = b or "all"; paintAll() end
App.SetSort = function(s) st.sort = s or "hot"; paintAll() end
App.SetMode = setMode
App.SubmitCompose = submitPost
App.UI = ui
App.Budget = budget                 -- used, cap
App.MentionsPlayer = mentionsPlayer

function App.State()
    local posts = query({ board = st.board, sort = st.sort, limit = 50 })
    local th = getThread(st.threadId)
    return {
        ready = app ~= nil,
        appError = appErr,
        mode = st.mode,
        board = st.board,
        sort = st.sort,
        unread = st.unread,
        postCount = #posts,
        topTitle = posts[1] and posts[1].title or nil,
        topScore = posts[1] and posts[1].score or nil,
        threadId = st.threadId,
        threadComments = th and #th.comments or 0,
    }
end
