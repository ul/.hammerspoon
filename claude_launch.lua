-- Start a new Claude Code session in the Claude desktop app from whatever I
-- am looking at: the selection, a link I just copied, or the current Chrome tab.
--
-- The desktop app handles `claude://code/new?q=<prompt>&folder=<abs path>`.
-- It opens a new session in that folder with the prompt in the composer, not
-- sent, so I can add instructions before I press Enter.
--
-- The folder guess learns from my own history. Every desktop session has a
-- metadata file (its folder) and a CLI transcript (its first prompt). The links
-- in old first prompts give "keys" (repo slug, Slack channel, Jira project...),
-- and a new link votes for the folders where the same keys were used before.

local M = {}

local HOME = os.getenv("HOME")
local SESSIONS_DIR = HOME .. "/Library/Application Support/Claude/claude-code-sessions"
local PROJECTS_DIR = HOME .. "/.claude/projects"
local CACHE_DIR = HOME .. "/.cache/hammerspoon"
local INDEX_PATH = CACHE_DIR .. "/claude-launch-index.json"

-- A clipboard change younger than this counts as "I just copied a link", and
-- it wins over the Chrome tab URL.
local RECENT_CLIP_SECONDS = 120
-- Old sessions vote less: a vote halves every HALF_LIFE_DAYS.
local HALF_LIFE_DAYS = 30
-- A transcript that is still missing after this long will never appear
-- (deleted, or a remote session), so we stop looking for it.
local GIVE_UP_SECONDS = 24 * 3600

-- How much one past session with a matching key votes for its folder.
-- Hosts are weak evidence: every Slack link shares one host.
local KEY_WEIGHT = {repo = 10, slack = 6, jira = 6, wiki = 4, host = 1}
-- A repo slug in the link that matches ~/<slug> is the strongest hint.
local LOCAL_REPO_BONUS = 50

---------------------------------------------------------------------------
-- Pure helpers (no hs.* calls), so they are easy to test in plain Lua.
---------------------------------------------------------------------------

--- Returns the set of folder-guessing keys found in text, as {key = true}.
function M.linkKeys(text)
    local keys = {}
    local function add(k)
        if k then
            keys[k] = true
        end
    end

    for url in text:gmatch("https?://[%w%-%._~:/%?#@!%$&'%*%+,;=%%]+") do
        local host, path = url:match("^https?://([^/%?#]+)(.*)$")
        if host then
            host = host:lower()
            add("host:" .. host)
            if host == "bitbucket.org" or host == "github.com" then
                local repo = path:match("^/[^/]+/([^/%?#]+)")
                if repo then
                    add("repo:" .. (repo:lower():gsub("%.git$", "")))
                end
            elseif host:match("slack%.com$") then
                local channel = path:match("/archives/(%w+)")
                add(channel and ("slack:" .. channel))
            end
            local space = path:match("/wiki/spaces/([^/%?#]+)")
            add(space and ("wiki:" .. space))
        end
    end

    -- Jira keys appear in /browse/ links and also as bare text ("DPB-2662").
    for project in text:gmatch("%f[%w]([A-Z][A-Z0-9]+)%-%d+%f[^%w]") do
        add("jira:" .. project)
    end

    return keys
end

--- Keys of a past session's first prompt. Scheduled tasks start with a whole
--- skill file full of links that I did not choose, so they teach nothing.
function M.promptKeys(prompt)
    if not prompt or prompt:match("^%s*<scheduled%-task") then
        return {}
    end
    return M.linkKeys(prompt)
end

local function keyKind(key)
    return key:match("^(%w+):")
end

local function keyLabel(key)
    local kind, value = key:match("^(%w+):(.*)$")
    local names = {repo = "repo", slack = "Slack channel", jira = "Jira project", wiki = "space", host = "site"}
    return (names[kind] or kind) .. " " .. value
end

--- Ranks folders for text. `sessions` is a list of {folder, t, keys}, where
--- t is a Unix time and keys is a list. `isDir(path)` checks the disk.
--- Returns a list of {folder, score, reason}, best first. Every folder in the
--- history is in the list, so the chooser also works as a plain folder picker.
function M.rankFolders(text, sessions, now, home, isDir)
    local wanted = M.linkKeys(text)
    local byFolder = {}

    local function entry(folder)
        local e = byFolder[folder]
        if not e then
            e = {folder = folder, score = 0, lastUsed = 0, hits = {}}
            byFolder[folder] = e
        end
        return e
    end

    for _, s in ipairs(sessions) do
        if s.folder then
            local e = entry(s.folder)
            e.lastUsed = math.max(e.lastUsed, s.t or 0)
            local decay = 0.5 ^ (math.max(0, now - (s.t or 0)) / 86400 / HALF_LIFE_DAYS)
            for _, key in ipairs(s.keys or {}) do
                if wanted[key] then
                    e.score = e.score + (KEY_WEIGHT[keyKind(key)] or 1) * decay
                    e.hits[key] = (e.hits[key] or 0) + 1
                end
            end
        end
    end

    local localRepo = {}
    for key in pairs(wanted) do
        local slug = key:match("^repo:(.+)$")
        if slug and isDir(home .. "/" .. slug) then
            local e = entry(home .. "/" .. slug)
            e.score = e.score + LOCAL_REPO_BONUS
            localRepo[e.folder] = true
        end
    end

    local ranked = {}
    for _, e in pairs(byFolder) do
        local reasons = {}
        if localRepo[e.folder] then
            table.insert(reasons, "repo in the link")
        end
        -- Explain with the most specific matching key, not with the host.
        local bestKey, bestWeight = nil, -1
        for key, count in pairs(e.hits) do
            local w = (KEY_WEIGHT[keyKind(key)] or 1) * count
            if w > bestWeight then
                bestKey, bestWeight = key, w
            end
        end
        if bestKey then
            local n = e.hits[bestKey]
            table.insert(reasons, string.format("%d past session%s with %s", n, n == 1 and "" or "s", keyLabel(bestKey)))
        end
        e.reason = #reasons > 0 and table.concat(reasons, " · ") or nil
        table.insert(ranked, e)
    end

    table.sort(ranked, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        return a.lastUsed > b.lastUsed
    end)
    return ranked
end

--- Percent-encodes s for a URL query value (RFC 3986 unreserved set kept).
function M.encode(s)
    return (s:gsub("[^%w%-%._~]", function(c)
        return string.format("%%%02X", c:byte())
    end))
end

function M.launchURL(prompt, folder)
    return "claude://code/new?q=" .. M.encode(prompt) .. "&folder=" .. M.encode(folder)
end

if not hs then
    return M
end

---------------------------------------------------------------------------
-- History index. Reading 170+ metadata files (up to 240 KB each) on every
-- key press is too slow, so we cache one small record per session on disk
-- and only read the sessions that are new since the last run.
---------------------------------------------------------------------------

local log = hs.logger.new("claudeLaunch", "info")
local index = nil

local function isDir(path)
    return hs.fs.attributes(path, "mode") == "directory"
end

local function loadIndex()
    if not index then
        index = (hs.fs.attributes(INDEX_PATH) and hs.json.read(INDEX_PATH)) or {}
    end
    return index
end

local function saveIndex()
    hs.fs.mkdir(HOME .. "/.cache")
    hs.fs.mkdir(CACHE_DIR)
    hs.json.write(index, INDEX_PATH, false, true)
end

-- Claude Code names a project folder after its cwd, with every
-- non-alphanumeric character replaced by "-".
local function transcriptPath(cwd, cliSessionId)
    local direct = PROJECTS_DIR .. "/" .. cwd:gsub("[^%w]", "-") .. "/" .. cliSessionId .. ".jsonl"
    if hs.fs.attributes(direct) then
        return direct
    end
    for dir in hs.fs.dir(PROJECTS_DIR) do
        local p = PROJECTS_DIR .. "/" .. dir .. "/" .. cliSessionId .. ".jsonl"
        if dir:sub(1, 1) ~= "." and hs.fs.attributes(p) then
            return p
        end
    end
end

local function firstUserPrompt(path)
    local f = io.open(path, "r")
    if not f then
        return nil
    end
    local prompt = nil
    local n = 0
    for line in f:lines() do
        n = n + 1
        if n > 200 then
            break
        end
        if line:find('"type":"user"', 1, true) then
            local ok, j = pcall(hs.json.decode, line)
            local content = ok and j and j.message and j.message.content
            if type(content) == "string" then
                prompt = content
            elseif type(content) == "table" then
                local parts = {}
                for _, block in ipairs(content) do
                    if type(block) == "table" and block.type == "text" then
                        table.insert(parts, block.text)
                    end
                end
                prompt = table.concat(parts, "\n")
            end
            if prompt then
                break
            end
        end
    end
    f:close()
    return prompt
end

local function sessionFiles()
    local files = {}
    if not isDir(SESSIONS_DIR) then
        return files
    end
    for a in hs.fs.dir(SESSIONS_DIR) do
        local da = SESSIONS_DIR .. "/" .. a
        if a:sub(1, 1) ~= "." and isDir(da) then
            for b in hs.fs.dir(da) do
                local db = da .. "/" .. b
                if b:sub(1, 1) ~= "." and isDir(db) then
                    for name in hs.fs.dir(db) do
                        local id = name:match("^(local_.+)%.json$")
                        if id then
                            files[id] = db .. "/" .. name
                        end
                    end
                end
            end
        end
    end
    return files
end

--- Adds new sessions to the index. Cheap when nothing is new.
function M.refreshIndex()
    loadIndex()
    local added = 0
    local now = os.time()
    for id, path in pairs(sessionFiles()) do
        if not index[id] then
            local meta = hs.json.read(path)
            local folder = meta and (meta.originCwd or meta.cwd)
            if folder then
                local t = math.floor((meta.createdAt or 0) / 1000)
                local tp = meta.cliSessionId and transcriptPath(meta.cwd or folder, meta.cliSessionId)
                local prompt = tp and firstUserPrompt(tp)
                -- A brand-new session may not have its transcript yet; try
                -- again on the next press instead of caching "no keys".
                if prompt or now - t > GIVE_UP_SECONDS then
                    local keys = {}
                    for k in pairs(M.promptKeys(prompt)) do
                        table.insert(keys, k)
                    end
                    index[id] = {folder = folder, t = t, keys = keys}
                    added = added + 1
                end
            end
        end
    end
    if added > 0 then
        log.i("indexed " .. added .. " new sessions")
        saveIndex()
    end
end

local function sessionList()
    local list = {}
    for _, s in pairs(loadIndex()) do
        table.insert(list, s)
    end
    return list
end

---------------------------------------------------------------------------
-- Capture: what does "this" mean right now?
---------------------------------------------------------------------------

local lastClipChange = 0
-- Global name: Hammerspoon stops watchers and timers that the GC collects.
claudeLaunchClipWatcher = hs.pasteboard.watcher.new(function()
    lastClipChange = hs.timer.secondsSinceEpoch()
end)
claudeLaunchClipWatcher:start()

local function chromeTabURL()
    local ok, url = hs.osascript.applescript(
        'tell application "Google Chrome" to return URL of active tab of front window'
    )
    if ok and type(url) == "string" and url ~= "" then
        return url
    end
end

local function trim(s)
    return s and s:match("^%s*(.-)%s*$")
end

-- Order: the selection, then a link copied in the last two minutes, then the
-- Chrome tab when Chrome is in front, then whatever the clipboard holds.
-- Copy is asynchronous, so we poll the change count for a short time.
local function capture(callback)
    local front = hs.application.frontmostApplication()
    local before = hs.pasteboard.changeCount()
    local started = hs.timer.secondsSinceEpoch()
    hs.eventtap.keyStroke({"cmd"}, "c", 0)

    M._captureTimer = hs.timer.doEvery(0.02, function()
        local changed = hs.pasteboard.changeCount() ~= before
        if not changed and hs.timer.secondsSinceEpoch() - started < 0.3 then
            return
        end
        M._captureTimer:stop()
        M._captureTimer = nil

        if changed then
            return callback(trim(hs.pasteboard.readString()), "selection")
        end
        local clip = trim(hs.pasteboard.readString())
        if clip and clip ~= "" and started - lastClipChange < RECENT_CLIP_SECONDS then
            return callback(clip, "clipboard")
        end
        if front and front:bundleID() == "com.google.Chrome" then
            local url = chromeTabURL()
            if url then
                return callback(url, "Chrome tab")
            end
        end
        callback(clip, "clipboard")
    end)
end

---------------------------------------------------------------------------
-- Chooser
---------------------------------------------------------------------------

local function tilde(path)
    if path:sub(1, #HOME) == HOME then
        return "~" .. path:sub(#HOME + 1)
    end
    return path
end

local function open(prompt, folder)
    hs.urlevent.openURL(M.launchURL(prompt, folder))
end

local function showChooser(prompt, source)
    local ok, err = pcall(M.refreshIndex)
    if not ok then
        log.e("index refresh failed: " .. tostring(err))
    end

    local ranked = M.rankFolders(prompt, sessionList(), os.time(), HOME, isDir)
    local choices = {}
    for _, e in ipairs(ranked) do
        if isDir(e.folder) then
            table.insert(choices, {text = tilde(e.folder), subText = e.reason, folder = e.folder})
        end
    end
    table.insert(choices, {text = "Other folder…", subText = "Pick a folder in Finder", other = true})

    local preview = prompt:gsub("%s+", " ")
    if #preview > 90 then
        preview = preview:sub(1, 87) .. "…"
    end

    if M._chooser then
        M._chooser:delete()
    end
    M._chooser = hs.chooser.new(function(choice)
        if not choice then
            return
        end
        if choice.other then
            local picked = hs.dialog.chooseFileOrFolder("Start the Claude session in:", HOME, false, true, false)
            if picked and picked["1"] then
                open(prompt, picked["1"])
            end
        else
            open(prompt, choice.folder)
        end
    end)
    M._chooser:choices(choices)
    M._chooser:placeholderText("[" .. source .. "] " .. preview)
    M._chooser:show()
end

--- Hotkey entry point.
function M.start()
    capture(function(text, source)
        if not text or text == "" then
            hs.alert.show("Claude: nothing selected or copied")
            return
        end
        showChooser(text, source)
    end)
end

-- Build the index after load, so the first key press does not wait for it.
M._warmTimer = hs.timer.doAfter(5, function()
    pcall(M.refreshIndex)
end)

return M
