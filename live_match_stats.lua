-- Live match stats overlay for PES 2021 Sider: live team and player stats, momentum, pitch areas, ratings and match output files.
-- Reads player stats from game memory, finds the team blocks, and writes match.json, match.log and team_blocks_address_log.csv;
-- Author: Quelarion
-- Credits: research for PES2017 from https://implyingrigged.info/wiki/SEN%3AP-AI/Game_Memory_Layout/PES2017, tips for PES2021 by Yopen71

-- ---------- Module setup and JSON helpers ----------
local m = {}
local C = ffi.C
ffi.cdef("int CreateDirectoryA(const char*, void*);")
local VERSION = "0.7.7"
local JSON_NULL = {}
local JSON_ARRAY = {} -- marker key; sider's sandbox has no setmetatable

local function jsonArray()
    return { [JSON_ARRAY] = true }
end

-- ---------- Bin file layouts ----------
local BIN_FILE = {
    pa = "common\\etc\\pesdb\\playerassignment.bin",
    team = "common\\etc\\pesdb\\team.bin",
    player = "common\\etc\\pesdb\\player.bin",
}

-- PlayerAssignment.bin: 16-byte records; byte 13 holds Position * 4 (0 = goalkeeper)
local PA_LAYOUT = { record = 16, player = 4, team = 8, position = 13 }
-- Team.bin
local TEAM_LAYOUT = { record = 1532, id = 8, name = 368, nameLen = 70 }
-- Player.bin
local PLAYER_LAYOUT = { record = 312, id = 8, name = 0xFB, nameLen = 29 } -- 28 name bytes plus terminator

-- Team block in game memory: 40 slots of STRIDE bytes each
local STRIDE, TEAM_SIZE, ID_OFFSET = 0x2134, 40, 0x4
local PERIODS = 9 -- period blocks per stat, one uint32 each
local EOM_PERIODS = PERIODS - 1 -- the last period is the penalty shootout, left out of end-of-match totals
local SLOT_STATE_OFFSET, EMPTY_SLOT = 0x18EC, 0xFF
local RATING_OFFSET = 0x1934
local STARTING_OFFSET, PLAYING_POS_OFFSET = 0x1933, 0x18F8 -- Starting 11 flag (1 = starter), Current Playing Position (13 = benched)

-- ---------- Keys, search window and output folder ----------
-- F7, F8, F9, F10; scan page: - and = change SCAN_INTERVAL, 9 and 0 change SCAN_BUDGET_MS
local KEYS = { mode = 0x76, load = 0x77, poll = 0x78, save = 0x79,
    intervalDown = 0xBD, intervalUp = 0xBB, budgetDown = 0x39, budgetUp = 0x30 }

local MEM_COMMIT, PAGE_READWRITE, PAGE_EXECUTE_READWRITE = 0x1000, 0x04, 0x40
local HINT = { start = 0x7FF4A0000000, limit = 0x7FF500000000, home = 0xB5C0, away = 0x4C10, awayOffset = 0x59650 } -- search window, block starts (low 16 bits), away offset from home
-- Ranked by logged home block hits, most frequent first
local SCAN_RANGES = {
    { 0x7FF4F0005BC0, 0x7FF500000000 },
    { 0x7FF4D0005BC0, 0x7FF4E0000000 },
    { 0x7FF4E0005BC0, 0x7FF4F0000000 },
    { 0x7FF4C0005BC0, 0x7FF4D0000000 },
    { 0x7FF4B0005BC0, 0x7FF4C0000000 },
    { 0x7FF4A0005BC0, 0x7FF4B0000000 },
}
local SCAN_CHUNK = 4 * 1024 * 1024 -- bytes of address range per scan step
local SCAN_INTERVAL = 1 -- frames between scan steps
local SCAN_BUDGET_MS = 5 -- milliseconds of scanning per step, so no frame stalls
local SCAN_LIMITS = { interval = 60, budgetMs = 20 } -- largest values the scan page and settings.ini accept
local CHUNKS = {}
for _, r in ipairs(SCAN_RANGES) do
    local lo = r[1]
    repeat
        local hi = math.min(lo + SCAN_CHUNK, r[2])
        CHUNKS[#CHUNKS + 1] = { lo, hi }
        lo = hi
    until hi >= r[2]
end
local BLOCK_LOG_FILE, SEED_LIMIT = "team_blocks_address_log.csv", 32
local OUT = { dirReady = false, dir = "live-match-stats\\", pollFile = "settings.ini" }

-- Returns a path inside the output folder under the sider root, creating the folder on first use.
local function outputPath(ctx, name)
    local dir = ctx.sider_dir .. OUT.dir
    if not OUT.dirReady then
        C.CreateDirectoryA(dir, nil) -- fails silently if the folder exists; io.open reports real problems
        OUT.dirReady = true
    end
    return dir .. name
end

-- ---------- Stat tables ----------
-- Player position ticker: 140 uint32 counters, 14 rows of 10 cells, row by row from the own corner flag.
local ZONE_OFF, CELL_COUNT, CELL_COLS = 0x1938, 140, 10

-- Labelled confirmed_stats.csv variables keyed by offset from the player block start; "?" and unlabelled rows are left out.
-- Period stats are 9 uint32 blocks (no type). Other entries have a type, and get no team, pitch or weight flags.
-- team: m main column, x full column (extra page), * possession input, nil not team-wise.
-- pitch: per-pitch-area column; momentum, finalThird and motm: CSV weights, nil when blank.
local STATS = {
    { off = 0x4, name = "player ID", type = "uint32" },
    { off = 0x8, name = "goals", team = "x", motm = 1 },
    { off = 0x2C, name = "own goals", team = "x" },
    -- free kick and penalty goals are subsets of goals (0x8), never added to it
    { off = 0x50, name = "free kick goal", team = "x" },
    { off = 0x74, name = "penalty goal", team = "x", motm = -0.25 },
    { off = 0x98, name = "assists", motm = 0.75 },
    { off = 0xBC, name = "chances created", team = "x", pitch = true, motm = 0.25 },
    { off = 0xE0, name = "shots attempted", team = "m", pitch = true, momentum = 5 },
    { off = 0x14C, name = "headed shots" },
    { off = 0x170, name = "shots with strong foot" },
    { off = 0x194, name = "shots with weak foot" },
    { off = 0x26C, name = "shots on target", team = "m", momentum = 10 },
    { off = 0x2B4, name = "shots from inside the box", team = "x" },
    { off = 0x2D8, name = "free kick shots" },
    { off = 0x2FC, name = "penalty shots", team = "x" },
    { off = 0x320, name = "all attempted passes", team = "m", pitch = true },
    { off = 0x344, name = "all completed passes", team = "m", pitch = true, finalThird = 2 },
    { off = 0x368, name = "attempted short passes", team = "x" },
    { off = 0x38C, name = "completed short passes", team = "x" },
    { off = 0x3B0, name = "attempted through ball", team = "x" },
    { off = 0x3D4, name = "completed through ball", team = "x" },
    { off = 0x3F8, name = "attempted long passes", team = "x" },
    { off = 0x41C, name = "completed long passes", team = "x" },
    { off = 0x440, name = "attempted crosses", team = "m", momentum = 2 },
    { off = 0x464, name = "completed crosses", team = "m", momentum = 4 },
    { off = 0x488, name = "Pass type: low, attempted", team = "x" },
    { off = 0x4AC, name = "Pass type: low, completed", team = "x" },
    { off = 0x4D0, name = "Pass type: high, attempted", team = "x" },
    { off = 0x4F4, name = "Pass type: high, completed", team = "x" },
    { off = 0x518, name = "Pass type: of which low through, attempted", team = "x" },
    { off = 0x53C, name = "Pass type: of which low through, completed", team = "x" },
    { off = 0x560, name = "Pass type: of which high through, attempted", team = "x" },
    { off = 0x584, name = "Pass type: of which high through, completed", team = "x" },
    { off = 0x5A8, name = "Pass direction: forward, attempted", team = "x" },
    { off = 0x5CC, name = "Pass direction: forward, completed", team = "x" },
    { off = 0x5F0, name = "Pass direction: lateral, attempted", team = "x" },
    { off = 0x614, name = "Pass direction: lateral, completed", team = "x" },
    { off = 0x638, name = "Pass direction: backward, attempted", team = "x" },
    { off = 0x65C, name = "Pass direction: backward, completed", team = "x" },
    { off = 0x6EC, name = "attempted tackles", team = "m", pitch = true },
    { off = 0x710, name = "successful tackles", team = "m", pitch = true, momentum = 5, finalThird = 5 },
    { off = 0x7A0, name = "clearances", team = "m", pitch = true, momentum = -3 },
    { off = 0x7C4, name = "fouls", team = "m", pitch = true, momentum = -5 },
    { off = 0x7E8, name = "offside", team = "m", momentum = -1 },
    { off = 0x80C, name = "yellow cards", team = "x" },
    { off = 0x830, name = "red cards", team = "x" },
    { off = 0x89C, name = "free kicks", team = "m", pitch = true, finalThird = 2 },
    { off = 0x8E4, name = "corner kicks", team = "m", momentum = 5 },
    { off = 0x974, name = "touch in", team = "x", pitch = true, finalThird = 1 },
    { off = 0xADC, name = "balls won", team = "x", pitch = true, momentum = 3, finalThird = 5, motm = 0.2 },
    { off = 0xB00, name = "interceptions", team = "m", pitch = true, momentum = 3, finalThird = 5 },
    { off = 0xC8C, name = "balls lost", team = "x", motm = -0.25 },
    { off = 0x12BC, name = "saves", team = "m", motm = 0.5 },
    { off = 0x1304, name = "raw possession var 1", team = "*" },
    { off = 0x1328, name = "raw possession var 2", team = "*" },
    { off = 0x134C, name = "raw possession var 3", team = "*" },
    { off = 0x1370, name = "raw possession var 4", team = "*" },
    { off = 0x1394, name = "raw possession var 5", team = "*" },
    { off = 0x13B8, name = "raw possession var 6", team = "*" },
    { off = 0x13DC, name = "raw possession var 7", team = "*" },
    { off = 0x185C, name = "average speed" },
    { off = 0x18EC, name = "minute on", type = "uint8" },
    { off = 0x18ED, name = "minute off", type = "uint8" },
    { off = 0x18F0, name = "Substitution value", type = "uint8" },
    { off = 0x18F8, name = "Current Playing Position", type = "uint8" },
    { off = 0x18FC, name = "Time played in position", type = "uint32" },
    { off = 0x1932, name = "captain", type = "uint8" },
    { off = 0x1933, name = "starting 11", type = "uint8" },
    { off = 0x1934, name = "rating", type = "float32" },
    { off = ZONE_OFF, name = "player position ticker", type = "uint32" },
    { off = 0x1B68, name = "time on pitch", type = "uint32" },
    { off = 0x1B88, name = "Stamina", type = "uint32" },
    { off = 0x1B8C, name = "Total Distance Covered", type = "float32" },
    { off = 0x1B90, name = "Distance dribbled", type = "float32" },
    { off = 0x1B94, name = "Total Pass Distance", type = "float32" },
}
local STAT_BY_OFF = {}
for _, e in ipairs(STATS) do STAT_BY_OFF[e.off] = e end

local JSON_TEAM_OFFS = {
    0x8, 0xBC, 0xE0, 0x26C, 0x320, 0x344, 0x368, 0x38C, 0x3B0, 0x3D4, 0x3F8, 0x41C,
    0x440, 0x464, 0x6EC, 0x710, 0x7A0, 0x7C4, 0x7E8, 0x80C, 0x830, 0x89C, 0x8E4,
    0xADC, 0xB00, 0xC8C, 0x12BC, 0x1B8C,
}
local JSON_PLAYER_OFFS = {
    0x8, 0x2C, 0x50, 0x74, 0x98, 0xBC, 0xE0, 0x14C, 0x170, 0x194, 0x26C, 0x2B4,
    0x2D8, 0x2FC, 0x320, 0x344, 0x368, 0x38C, 0x3B0, 0x3D4, 0x3F8, 0x41C, 0x440,
    0x464, 0x6EC, 0x710, 0x7A0, 0x7C4, 0x7E8, 0x80C, 0x830, 0x974, 0xADC, 0xB00,
    0xC8C, 0x12BC, 0x185C, 0x18EC, 0x18ED, 0x18F8, 0x1934, 0x1B68, 0x1B8C, 0x1B90,
    0x1B94,
}
local JSON_TEAM_STATS, JSON_PLAYER_STATS = {}, {}
for _, off in ipairs(JSON_TEAM_OFFS) do JSON_TEAM_STATS[#JSON_TEAM_STATS + 1] = STAT_BY_OFF[off] end
for _, off in ipairs(JSON_PLAYER_OFFS) do JSON_PLAYER_STATS[#JSON_PLAYER_STATS + 1] = STAT_BY_OFF[off] end

-- Period stats summed per team, and the possession inputs (team "*").
local SUM_OFFS, POSS_OFFS = {}, {}
for _, e in ipairs(STATS) do
    if not e.type then SUM_OFFS[#SUM_OFFS + 1] = e.off end
    if e.team == "*" then POSS_OFFS[#POSS_OFFS + 1] = e.off end
end

local NEXT_MODE = { momentum = "extra", extra = "pitch", pitch = "main", main = "ratings", ratings = "scan", scan = "momentum" }

-- ---------- Polling and timing constants ----------
local POLLING_STEP = 5 -- match seconds between momentum and event samples
local POLL_EOM, POLL_EVENT, POLL_FULL = 1, 2, 3 -- end of match only, + event polling, + momentum polling
local POLL_LABEL = { "end-of-match", "events", "momentum" }
local MOMENTUM_ALPHA = 0.075
-- Nominal clock end of each period, extra time included; each period opens at the previous end.
local PERIOD_END = { [1] = 45 * 60, [2] = 90 * 60, [3] = 105 * 60, [4] = 120 * 60 }
local PERIOD_START = { [1] = 0, [2] = PERIOD_END[1], [3] = PERIOD_END[2], [4] = PERIOD_END[3] }
local OVERLAY_CHARS = 120 -- overlay width in characters, Lucida Console
local MOMENTUM_PLOT_W = math.floor(OVERLAY_CHARS * 0.7) -- share of the overlay width used by the plot
local MOMENTUM_HALF_ROWS = 6 -- plot rows above and below the zero line
-- Stats with a momentum or final third weight, snapshotted for the momentum score.
local MOMENTUM_OFFS = {}
for _, e in ipairs(STATS) do
    if e.momentum or e.finalThird then MOMENTUM_OFFS[#MOMENTUM_OFFS + 1] = e.off end
end

local MOTM_STATS, MOTM_OFFS = {}, {}
for _, e in ipairs(STATS) do
    if e.motm then
        MOTM_STATS[#MOTM_STATS + 1] = e
        MOTM_OFFS[#MOTM_OFFS + 1] = e.off
    end
end

-- Stats polled for the pitch page, in CSV order.
local PITCH_OFFS = {}
for _, e in ipairs(STATS) do
    if e.pitch then PITCH_OFFS[#PITCH_OFFS + 1] = e.off end
end
-- 14 pitch zones: 7 bands of 2 rows from the own end, each split into a left and right half of 5 cells.
local ZONE_COUNT = 14
local PITCH_HEAD = {}
for z = 1, ZONE_COUNT do
    PITCH_HEAD[z] = string.format("%d%s", math.ceil(z / 2), z % 2 == 1 and "L" or "R")
end
-- Zone index of each cell, cells numbered 1 to CELL_COUNT in ticker order.
local CELL_ZONE = {}
for i = 1, CELL_COUNT do
    local row, col = math.floor((i - 1) / CELL_COLS), (i - 1) % CELL_COLS
    CELL_ZONE[i] = math.floor(row / 2) * 2 + (col < CELL_COLS / 2 and 1 or 2)
end
local FINAL_THIRD_FROM = 11 -- first zone of rows 10 to 13, the last 40 cells
local UNASSIGNED = ZONE_COUNT + 1 -- pitch-table index for actions no zone could take
local KEEPER_ZONE = 1 -- zone for unassigned goalkeeper actions
PITCH_HEAD[UNASSIGNED] = "none"
-- Every stat read at each momentum step: momentum, pitch and possession inputs.
local SNAP_OFFS, inSnap = {}, {}
for _, list in ipairs({ MOMENTUM_OFFS, PITCH_OFFS, POSS_OFFS }) do
    for _, off in ipairs(list) do
        if not inSnap[off] then
            inSnap[off] = true
            SNAP_OFFS[#SNAP_OFFS + 1] = off
        end
    end
end

-- ---------- Match settings labels ----------
local DIFFICULTY = { "Beginner", "Amateur", "Regular", "Professional", "Top Player", "Super Star", "Legend" }
-- Home weather categories set in Calcio_homeWeather.lua, keyed by ctx.weather then ctx.weather_effects.
local WEATHER_CATEGORY = {
    [0] = { [0] = "Sunny" },
    [1] = { [0] = "Cloudy", [1] = "Light Rain", [2] = "Rainy" },
    [2] = { [2] = "Snowy" },
}

-- Returns the weather category name, or "-" for an unknown pair.
local function weatherName(weather, effects)
    local row = weather and WEATHER_CATEGORY[weather]
    return row and effects and row[effects] or "-"
end

local TIME_OF_DAY = { "day", "night" }

-- ---------- Shared state and helpers ----------
-- Shared state for the core.
local S = {
    rosters = {},        -- team ID -> player IDs in file order
    teamNames = {},      -- team ID -> name
    buffers = {},        -- file key -> raw chunks being collected
    decoded = {},        -- file key -> decoded bytes, kept until team IDs are known
    homeId = nil,
    awayId = nil,
    lastHome = nil,      -- block start (slot 0) found by the search
    lastAway = nil,
    snapshot = nil,      -- { home, away } read by F8
    ratings = nil,       -- { home, away } from the last F8 read, for the ratings page
    overlayTable = nil,  -- cached overlay table text for the snapshot
    mode = "momentum",       -- stat mode: main, extra, momentum, pitch or ratings
    overlayVisible = false,
    stadiumName = nil,
    matchSettings = nil, -- read when a search starts, shown on the overlay
    autoSearched = false, -- true once the current match has started an automatic search
    matchData = nil,
    matchJsonSaved = false,
    periodEnd = {},      -- period -> highest clock seen, gives each period's real length
    momentumEvents = {}, -- { t, minute, symbol, side, text } filled by cpoll.sample
    penalties = {},      -- shootout kicks { taker, keeper, outcome } filled by cpoll.recordPenalties
    shootoutStarted = nil, -- true once the clock reaches 90:00 or the clock stops
    pollLevel = POLL_FULL, -- POLL_EOM, POLL_EVENT or POLL_FULL, cycled with F9
    cont = nil,          -- { home, away } possession credit per period, from event or momentum polling
    status = "waiting for teams and PlayerAssignment.bin",
    advanced = false, -- advanced_settings in [advanced] of settings.ini, shows the scan page
}

local names, namesLoaded = {}, false -- player ID -> name, from Player.bin

local function zeros()
    local t = {}
    for p = 1, PERIODS do t[p] = 0 end
    return t
end

local function sumOf(list)
    local s = 0
    for _, v in ipairs(list) do s = s + v end
    return s
end

local function countIds(ids)
    local need = {}
    for _, id in ipairs(ids) do need[id] = (need[id] or 0) + 1 end
    return need
end

local function teamName(id)
    return S.teamNames[id] or string.format("team %d", id)
end

-- Returns the TIMESTAMP_HOMETEAM_AWAYTEAM_ prefix for this match's output file names.
local function matchPrefix()
    local function safe(name) return (name:gsub('[<>:"/\\|%?%*]', "_")) end
    return S.matchStamp .. "_" .. safe(teamName(S.homeId)) .. "_" .. safe(teamName(S.awayId)) .. "_"
end

-- Returns the integer percentage of part in total, or nil if total is zero.
local function ratioOf(part, total)
    if total == 0 then return nil end
    return math.floor(100 * part / total + 0.5)
end

-- Returns the integer share of own in own + other.
local function percentOf(own, other)
    return ratioOf(own, own + other)
end

-- ---------- Possession ----------
-- Possession inputs per period for one team, summed over the seven raw counters.
local function rawPossession(team)
    local t = zeros()
    for _, off in ipairs(POSS_OFFS) do
        for p = 1, PERIODS do t[p] = t[p] + team.sums[off][p] end
    end
    return t
end

-- Sum of the possession inputs for one side of a momentum or event snapshot.
local function possessionW(side, totals)
    local w = 0
    for _, off in ipairs(POSS_OFFS) do w = w + totals[side][off] end
    return w
end

-- Credits dt seconds to the side whose possession inputs rose more, in that period.
local function creditPossession(dh, da, dt, period)
    if dh == da or dt <= 0 then return end
    local side = dh > da and "home" or "away"
    S.cont[side][period] = S.cont[side][period] + dt
end

-- Per-period possession for team and rival: raw counters at end of match, else the credited seconds.
local function possessionOf(team, rival, side)
    if S.pollLevel == POLL_EOM then return rawPossession(team), rawPossession(rival) end
    local cont = S.cont or { home = zeros(), away = zeros() }
    if side == "home" then return cont.home, cont.away end
    return cont.away, cont.home
end

-- ---------- Bin file parsing and name lookup ----------
-- Returns team ID -> player IDs sorted by Position, file order within a position.
local function parseAssignment(data, wantedTeams)
    local rows = {}
    for base = 0, #data - PA_LAYOUT.record, PA_LAYOUT.record do
        local teamId = memory.unpack("u32", data:sub(base + PA_LAYOUT.team + 1, base + PA_LAYOUT.team + 4))
        if wantedTeams[teamId] then
            local n = #rows + 1
            rows[n] = {
                team = teamId,
                id = memory.unpack("u32", data:sub(base + PA_LAYOUT.player + 1, base + PA_LAYOUT.player + 4)),
                pos = data:byte(base + PA_LAYOUT.position + 1),
                idx = n,
            }
        end
    end
    table.sort(rows, function(a, b)
        if a.team ~= b.team then return a.team < b.team end
        if a.pos ~= b.pos then return a.pos < b.pos end
        return a.idx < b.idx
    end)
    local roster = {}
    for _, r in ipairs(rows) do
        local list = roster[r.team] or {}
        roster[r.team] = list
        list[#list + 1] = r.id
    end
    return roster
end

-- Returns team ID -> name, for the wanted teams only.
local function parseTeams(data, wantedTeams)
    local found = {}
    for base = 0, #data - TEAM_LAYOUT.record, TEAM_LAYOUT.record do
        local id = memory.unpack("u32", data:sub(base + TEAM_LAYOUT.id + 1, base + TEAM_LAYOUT.id + 4))
        if wantedTeams[id] then
            found[id] = data:sub(base + TEAM_LAYOUT.name + 1, base + TEAM_LAYOUT.name + TEAM_LAYOUT.nameLen):match("^[^%z]*")
        end
    end
    return found
end

-- Returns player ID -> name, for the wanted players only.
local function parsePlayers(data, wantedPlayers)
    local found = {}
    for base = 0, #data - PLAYER_LAYOUT.record, PLAYER_LAYOUT.record do
        local id = memory.unpack("u32", data:sub(base + PLAYER_LAYOUT.id + 1, base + PLAYER_LAYOUT.id + 4))
        if wantedPlayers[id] then
            found[id] = data:sub(base + PLAYER_LAYOUT.name + 1, base + PLAYER_LAYOUT.name + PLAYER_LAYOUT.nameLen):match("^[^%z]*")
        end
    end
    return found
end

-- Looks up the roster players' names from Player.bin.
local function resolveNames()
    names, namesLoaded = {}, false
    if not S.decoded[BIN_FILE.player] then return end
    local wanted = {}
    for _, list in pairs(S.rosters) do
        for _, id in ipairs(list) do wanted[id] = true end
    end
    names = parsePlayers(S.decoded[BIN_FILE.player], wanted)
    namesLoaded = true
end

-- Looks up the two teams' rosters and names. Runs when team IDs or a bin file arrives.
local function resolveTeams()
    if not S.homeId or not S.awayId then return end
    local wantedTeams = { [S.homeId] = true, [S.awayId] = true }
    S.rosters, S.teamNames = {}, {}
    if S.decoded[BIN_FILE.pa] then S.rosters = parseAssignment(S.decoded[BIN_FILE.pa], wantedTeams) end
    if S.decoded[BIN_FILE.team] then S.teamNames = parseTeams(S.decoded[BIN_FILE.team], wantedTeams) end
    resolveNames()
    log(string.format("rosters: home %d players, away %d players",
        #(S.rosters[S.homeId] or {}), #(S.rosters[S.awayId] or {})))
    S.status = (S.rosters[S.homeId] and S.rosters[S.awayId]) and "rosters loaded, waiting for match clock 0:01"
        or "waiting for PlayerAssignment.bin"
end

-- ---------- Team block search ----------
local mbi = ffi.new("MEMORY_BASIC_INFORMATION[1]")
local mbiSize = ffi.sizeof(mbi[0])

-- Returns true if [addr, addr+len) is committed read/write memory inside the search window.
local function readable(addr, len)
    local stop = addr + len
    if addr < HINT.start or stop > HINT.limit then return false end
    while addr < stop do
        if C.VirtualQuery(ffi.cast("void*", addr), mbi, mbiSize) == 0 then return false end
        local info = mbi[0]
        local protect = info.Protect
        if info.State ~= MEM_COMMIT or (protect ~= PAGE_READWRITE and protect ~= PAGE_EXECUTE_READWRITE) then
            return false
        end
        local size = tonumber(info.RegionSize)
        if size == 0 then return false end
        addr = tonumber(ffi.cast("uint64_t", info.BaseAddress)) + size
    end
    return true
end

-- True if the block at base fits the roster pattern: 11 starters with one keeper and one captain, and 7 or more benched players.
local function isRosterBlock(base)
    if not readable(base, TEAM_SIZE * STRIDE) then return false end
    local span = STARTING_OFFSET - SLOT_STATE_OFFSET + 1 -- bytes from minute on to starting 11; fields below index into this span
    local firstPos = memory.read(base + PLAYING_POS_OFFSET, 1):byte(1)
    local firstId = memory.unpack("u32", memory.read(base + ID_OFFSET, 4))
    if firstId == 0 or (firstPos ~= 0 and firstPos ~= 13) then return false end
    local starters, keepers, captains, benched = 0, 0, 0, 0
    for i = 0, TEAM_SIZE - 1 do
        local slot = base + i * STRIDE
        local st = memory.read(slot + SLOT_STATE_OFFSET, span)
        local on, pos = st:byte(1), st:byte(PLAYING_POS_OFFSET - SLOT_STATE_OFFSET + 1)
        local captain, starting = st:byte(0x1932 - SLOT_STATE_OFFSET + 1), st:byte(span)
        if starting == 1 then
            starters = starters + 1
            if starters > 11 or on ~= 0 or pos >= 13 then return false end
            if memory.unpack("u32", memory.read(slot + ID_OFFSET, 4)) == 0 then return false end
            if pos == 0 then keepers = keepers + 1 end
            if captain == 1 then captains = captains + 1 end
            if keepers > 1 or captains > 1 then return false end
        elseif starting == 0 and pos == 13 and on == EMPTY_SLOT then
            benched = benched + 1
        end
    end
    return starters == 11 and keepers == 1 and captains == 1 and benched >= 7
end

-- True if a roster block sits at base and another at the fixed away offset from it.
local function isBlockPair(base)
    return isRosterBlock(base) and isRosterBlock(base + HINT.awayOffset)
end

local cpoll = { frames = 0, penaltySaves = {}, cache = {} } -- match event log: monitor, logged subs and last counts, functions in the do block below

-- Returns home block starts from earlier searches, most frequent first.
local function loadSeeds(ctx)
    local entries, byKey = {}, {}
    local f = io.open(outputPath(ctx, BLOCK_LOG_FILE), "rt")
    if f then
        local row, prev = 0, nil
        for line in f:lines() do
            local h, w = line:match("^(0x%x+),(0x%x+)")
            if h then
                row = row + 1
                local key = h .. w
                if key ~= prev then
                    local e = byKey[key]
                    if not e then
                        e = { home = tonumber(h), away = tonumber(w), count = 0 }
                        byKey[key] = e
                        entries[#entries + 1] = e
                    end
                    e.count, e.last = e.count + 1, row
                    prev = key
                end
            end
        end
        f:close()
    end
    table.sort(entries, function(x, y)
        if x.count ~= y.count then return x.count > y.count end
        return x.last > y.last
    end)
    local homes = {}
    for i = 1, math.min(SEED_LIMIT, #entries) do homes[i] = entries[i].home end
    return homes
end

-- ---------- Search driver ----------
local finishSearch -- forward declaration

-- Returns the match clock as period and mm:ss.
local function matchClock()
    local s = match and match.stats and match.stats()
    if not s then return "unknown" end
    return string.format("period %d %02d:%02d", s.period, s.clock_minutes, s.clock_seconds)
end

-- True once the match clock has moved past 0:00 in period 1; locks F9.
local function matchStarted()
    local s = match and match.stats and match.stats()
    return s ~= nil and (s.period > 1 or s.clock_minutes * 60 + s.clock_seconds > 0)
end

-- Returns the home block start from the cached and logged seeds if its block pair fits, or nil.
local function quickFind(cached, seeds)
    if cached and isBlockPair(cached) then return cached end
    for _, s in ipairs(seeds) do
        if isBlockPair(s) then return s end
    end
    return nil
end

-- Starts the spread scan; scanStep drives it.
local function beginScan()
    S.scan = { next = 1, wait = 1, frames = 0, cpu = 0 }
end

-- Checks home block starts (low 16 bits = HINT.home) every SCAN_INTERVAL frames, up to SCAN_BUDGET_MS milliseconds each time.
local function scanStep()
    local job = S.scan
    if not job then return end
    job.frames = job.frames + 1
    job.wait = job.wait - 1
    if job.wait > 0 then return end
    job.wait = SCAN_INTERVAL
    local t = os.clock()
    local found
    while not found and job.next <= #CHUNKS and os.clock() - t < SCAN_BUDGET_MS / 1000 do
        local c = CHUNKS[job.next]
        job.addr = job.addr or c[1] + (HINT.home - c[1]) % 0x10000
        if job.addr < c[2] then
            if isBlockPair(job.addr) then found = job.addr end
            job.addr = job.addr + 0x10000
        else
            job.next, job.addr = job.next + 1, nil
        end
    end
    job.cpu = job.cpu + (os.clock() - t)
    if not found and job.next <= #CHUNKS then
        S.status = string.format("searching... %d%%", math.floor(job.next * 100 / #CHUNKS))
        if job.next % 32 == 0 and job.logged ~= job.next then
            job.logged = job.next
            log(string.format("scan: chunk %d of %d, %d frames", job.next, #CHUNKS, job.frames))
        end
        return
    end
    S.scan = nil
    local f = S.find
    f.chunks, f.frames, f.cpu = f.chunks + (found and job.next or job.next - 1), f.frames + job.frames, f.cpu + job.cpu
    if found then f.results.home, f.results.away = found, found + HINT.awayOffset end
    finishSearch()
end

local function describe(side, teamId, count, base)
    local name = teamName(teamId)
    if base then
        return string.format("%s %s (team %d, %d players): %s", side, name, teamId, count, memory.hex(base))
    end
    return string.format("%s %s (team %d, %d players): not found", side, name, teamId, count)
end

local function clearSnapshot()
    S.snapshot, S.overlayTable = nil, nil
end

-- Reads the match settings when a search starts. The stadium-server name wins over the game's name.
local function readMatchSettings(ctx)
    local server = ctx.stadium_server
    return {
        timeofday = ctx.timeofday,
        weather = ctx.weather,
        weather_effects = ctx.weather_effects,
        difficulty = ctx.difficulty,
        match_time = ctx.match_time,
        stadium = server and server.name or S.stadiumName,
    }
end

-- Appends the home and away block starts of a successful search to the block log.
local function logBlock(ctx, a, b)
    local path = outputPath(ctx, BLOCK_LOG_FILE)
    local f = io.open(path, "at")
    if not f then
        log("cannot write " .. path)
        return
    end
    f:write(memory.hex(a), ",", memory.hex(b), "\n")
    f:close()
    log("block starts logged to " .. BLOCK_LOG_FILE)
end

-- Ends the search and reports the match clock span and the scan cost.
function finishSearch()
    local f = S.find
    S.find = nil
    local a, b = f.results.home, f.results.away
    S.lastHome, S.lastAway = a, b
    local clock = match and match.stats and match.stats()
    S.scanDoneClock = (a and b and clock) and string.format("%02d:%02d", clock.clock_minutes, clock.clock_seconds) or nil
    S.momentum = nil
    S.cont = { home = zeros(), away = zeros() }
    cpoll.lastT, cpoll.nextAt = nil, nil
    if a and b then
        S.matchStamp = os.date("%Y%m%d_%H%M%S")
        S.matchData = { goals = jsonArray(), cards = jsonArray(), events = jsonArray(), pendingAssists = jsonArray() }
        S.matchJsonSaved = false
        cpoll.counts = nil
        cpoll.penaltySaves = {}
        cpoll.cache = {}
        S.penalties, S.shootoutStarted = {}, nil
        cpoll.monitor = {
            { base = a, need = countIds(f.homeIds), teamId = S.homeId },
            { base = b, need = countIds(f.awayIds), teamId = S.awayId },
        }
    else
        cpoll.monitor = nil
    end
    local lines = { describe("Home", S.homeId, #f.homeIds, a), describe("Away", S.awayId, #f.awayIds, b) }
    if a and b then logBlock(f.ctx, a, b) end
    for _, line in ipairs(lines) do log(line) end
    local report = string.format("scan: match clock %s to %s, %d chunks of %d KiB every %d frames, scan cpu %.3f s over %d frames",
        f.startClock, matchClock(), f.chunks, SCAN_CHUNK / 1024, SCAN_INTERVAL, f.cpu, f.frames)
    log(report)
    S.status = string.format("search complete: home %s, away %s", a and "found" or "not found", b and "found" or "not found")
end

local function search(ctx)
    if S.find then
        S.status = "scan already running"
        return
    end
    clearSnapshot()
    S.matchSettings = readMatchSettings(ctx)
    if not S.homeId or not S.awayId then
        S.status = "no teams yet (set_teams has not fired)"
        log(S.status)
        return
    end
    local homeIds, awayIds = S.rosters[S.homeId], S.rosters[S.awayId]
    if not homeIds or not awayIds then
        S.status = string.format("no roster in PlayerAssignment.bin for team %s or %s",
            tostring(S.homeId), tostring(S.awayId))
        log(S.status)
        return
    end

    local homeSeeds = loadSeeds(ctx)
    S.find = {
        ctx = ctx, homeIds = homeIds, awayIds = awayIds, homeSeeds = homeSeeds,
        results = {}, startClock = matchClock(), cpu = 0, frames = 0, chunks = 0,
    }
    local base = quickFind(S.lastHome, homeSeeds)
    if base then
        S.find.results.home, S.find.results.away = base, base + HINT.awayOffset
        return finishSearch()
    end
    beginScan()
end

-- Starts one search per match once the clock is non-zero, teams and rosters are known.
local function autoSearch(ctx)
    if S.autoSearched or S.find or not (S.homeId and S.awayId) then return end
    if not (S.rosters[S.homeId] and S.rosters[S.awayId]) then return end
    local stats = match and match.stats and match.stats()
    local clock = stats and (stats.clock_minutes * 60 + stats.clock_seconds) or 0
    if clock == 0 then return end
    S.autoSearched = true
    S.status = "searching..."
    search(ctx)
end

-- ---------- Team stats and ratings ----------
local function zeroTeamSums(team)
    team.sums = {}
    for _, off in ipairs(SUM_OFFS) do team.sums[off] = zeros() end
end

-- Adds one stat record's per-period values to the team sums.
local function addSums(team, rec)
    for _, off in ipairs(SUM_OFFS) do
        local row = team.sums[off]
        for p = 1, EOM_PERIODS do
            local at = off + (p - 1) * 4
            row[p] = row[p] + memory.unpack("u32", rec:sub(at + 1, at + 4))
        end
    end
end

local function statValueOf(rec, stat)
    if stat.type == "uint8" then return rec:byte(stat.off + 1) end
    if stat.type == "uint32" then return memory.unpack("u32", rec:sub(stat.off + 1, stat.off + 4)) end
    if stat.type == "float32" then return memory.unpack("f", rec:sub(stat.off + 1, stat.off + 4)) end
    local total = 0
    for p = 1, EOM_PERIODS do
        local at = stat.off + (p - 1) * 4
        total = total + memory.unpack("u32", rec:sub(at + 1, at + 4))
    end
    return total
end

-- Reads one block into { name, sums, ratings, players }. sums[off] holds per-period values.
local function readTeam(base, ids, teamId)
    if not readable(base, TEAM_SIZE * STRIDE) then
        return nil, "block is outside readable memory"
    end
    local need = countIds(ids)
    local team = { name = teamName(teamId) }
    zeroTeamSums(team)
    team.players = {}
    team.jsonTypedSums = {}
    local have = {}
    team.ratings = {}
    for i = 0, TEAM_SIZE - 1 do
        local rec = memory.read(base + i * STRIDE, STRIDE)
        local id = memory.unpack("u32", rec:sub(ID_OFFSET + 1, ID_OFFSET + 4))
        have[id] = (have[id] or 0) + 1
        if rec:byte(SLOT_STATE_OFFSET + 1) ~= EMPTY_SLOT then
            addSums(team, rec)
            for _, stat in ipairs(JSON_TEAM_STATS) do
                if stat.type then
                    team.jsonTypedSums[stat.off] = (team.jsonTypedSums[stat.off] or 0) + statValueOf(rec, stat)
                end
            end
            local isKeeper = rec:byte(PLAYING_POS_OFFSET + 1) == 0
            if need[id] then
                local player = {
                    id = id,
                    slot = i,
                    name = names[id] or "?",
                    rating = memory.unpack("f", rec:sub(RATING_OFFSET + 1, RATING_OFFSET + 4)),
                    keeper = isKeeper,
                    team = team.name,
                    minuteIn = rec:byte(SLOT_STATE_OFFSET + 1),
                    minuteOff = rec:byte(SLOT_STATE_OFFSET + 2),
                    starter = rec:byte(STARTING_OFFSET + 1) > 0,
                    playingPos = rec:byte(PLAYING_POS_OFFSET + 1),
                    order = #team.players + 1,
                    totals = {},
                    typedStats = {},
                }
                for _, off in ipairs(SUM_OFFS) do
                    player.totals[off] = statValueOf(rec, STAT_BY_OFF[off])
                end
                for _, stat in ipairs(JSON_PLAYER_STATS) do
                    if stat.type then player.typedStats[stat.off] = statValueOf(rec, stat) end
                end
                player.motmStats = {}
                for j, off in ipairs(MOTM_OFFS) do player.motmStats[j] = player.totals[off] end
                team.players[#team.players + 1] = player
                team.ratings[#team.ratings + 1] = player
            end
        end
    end
    for id, n in pairs(need) do
        if (have[id] or 0) < n then
            return nil, "block no longer holds the roster"
        end
    end
    return team
end

-- Game rating decides the shortlist; the weighted stat rating is only used to break its ties.
local function manOfTheMatch(home, away)
    local topRating, candidates = -math.huge, {}
    for _, team in ipairs({ home, away }) do
        for _, player in ipairs(team.ratings) do
            player.motm = false
            if player.rating > topRating then
                topRating, candidates = player.rating, { player }
            elseif player.rating == topRating then
                candidates[#candidates + 1] = player
            end
        end
    end
    if #candidates == 1 then
        candidates[1].motm = true
        return candidates
    end
    if #candidates == 0 then return candidates end

    local topMotmRating, winners = -math.huge, {}
    for _, player in ipairs(candidates) do
        local rating = 0
        for i, stat in ipairs(MOTM_STATS) do
            rating = rating + player.motmStats[i] * stat.motm
        end
        if rating > topMotmRating then
            topMotmRating, winners = rating, { player }
        elseif rating == topMotmRating then
            winners[#winners + 1] = player
        end
    end
    for _, player in ipairs(winners) do player.motm = true end
    return winners
end

local function fail(msg)
    S.status = msg
    log("F8: " .. msg)
end

local function loadStats()
    clearSnapshot()
    if not S.lastHome or not S.lastAway then
        fail("team blocks not found yet, the search runs automatically once the clock starts")
        return
    end
    local homeIds, awayIds = S.rosters[S.homeId], S.rosters[S.awayId]
    if not homeIds or not awayIds then
        fail("no roster in PlayerAssignment.bin for these teams")
        return
    end
    local home, herr = readTeam(S.lastHome, homeIds, S.homeId)
    if not home then
        fail("home: " .. herr)
        return
    end
    local away, aerr = readTeam(S.lastAway, awayIds, S.awayId)
    if not away then
        fail("away: " .. aerr)
        return
    end
    local motm = S.matchEnded and manOfTheMatch(home, away) or {}
    S.snapshot = { home = home, away = away, motm = motm }
    S.status = "stats loaded"
    log(string.format("F8: stats loaded for %s and %s", home.name, away.name))
end

-- ---------- JSON encoding ----------
local function jsonEscape(s)
    local out = { '"' }
    for i = 1, #s do
        local b = s:byte(i)
        if b == 34 then
            out[#out + 1] = '\\"'
        elseif b == 92 then
            out[#out + 1] = '\\\\'
        elseif b == 8 then
            out[#out + 1] = '\\b'
        elseif b == 9 then
            out[#out + 1] = '\\t'
        elseif b == 10 then
            out[#out + 1] = '\\n'
        elseif b == 12 then
            out[#out + 1] = '\\f'
        elseif b == 13 then
            out[#out + 1] = '\\r'
        elseif b < 32 then
            out[#out + 1] = string.format("\\u%04x", b)
        else
            out[#out + 1] = s:sub(i, i)
        end
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function jsonEncode(value)
    local kind = type(value)
    if value == JSON_NULL then return "null" end
    if kind == "nil" then return "null" end
    if kind == "boolean" then return value and "true" or "false" end
    if kind == "number" then
        if value ~= value or value == math.huge or value == -math.huge then return "null" end
        return string.format("%.15g", value)
    end
    if kind == "string" then return jsonEscape(value) end
    if kind ~= "table" then error("unsupported JSON value: " .. kind) end

    local fields = {}
    if value[JSON_ARRAY] then
        for i = 1, #value do fields[i] = jsonEncode(value[i]) end
        return "[" .. table.concat(fields, ",") .. "]"
    end

    local keys = {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys)
    for i, key in ipairs(keys) do
        fields[i] = jsonEscape(key) .. ":" .. jsonEncode(value[key])
    end
    return "{" .. table.concat(fields, ",") .. "}"
end

local function jsonRatio(part, total)
    return ratioOf(part or 0, total or 0) or JSON_NULL
end

local function jsonPlayerStats(player)
    local stats = {}
    for _, stat in ipairs(JSON_PLAYER_STATS) do
        stats[stat.name] = stat.type and player.typedStats[stat.off] or player.totals[stat.off]
    end
    return stats
end

local function matchDurationMinutes()
    local lastPeriod, seconds = 0, 0
    for p = 1, PERIODS do
        if S.periodEnd[p] then lastPeriod = p end
    end
    if lastPeriod == 0 then return 90 end
    for p = 1, lastPeriod do
        seconds = seconds + math.max(0, (S.periodEnd[p] or PERIOD_END[p]) - PERIOD_START[p])
    end
    return math.floor(seconds / 60)
end

local function playerDerivedStats(stats, opposingTeam)
    local minuteIn = stats["minute on"] or 0
    local minuteOff = stats["minute off"] or 0
    if minuteOff == 0xFF then minuteOff = matchDurationMinutes() end
    local derived = {
        average_speed_kmh = (stats["average speed"] or 0) / 71.5,
        percent_completed_all_passes = jsonRatio(stats["all completed passes"], stats["all attempted passes"]),
        percent_completed_short_passes = jsonRatio(stats["completed short passes"], stats["attempted short passes"]),
        percent_completed_through_balls = jsonRatio(stats["completed through ball"], stats["attempted through ball"]),
        percent_completed_long_passes = jsonRatio(stats["completed long passes"], stats["attempted long passes"]),
        percent_completed_crosses = jsonRatio(stats["completed crosses"], stats["attempted crosses"]),
        percent_shots_on_goal = jsonRatio(stats["shots on target"], stats["shots attempted"]),
        percent_saves = jsonRatio(stats.saves, sumOf(opposingTeam.sums[0x26C])),
        minutes_played = math.max(0, minuteOff - minuteIn),
    }
    return derived
end

-- Goals scored by a team's kickers in the shootout, or JSON_NULL when there was no shootout.
local function shootoutScore(teamId)
    if #S.penalties == 0 then return JSON_NULL end
    local goals = 0
    for _, kick in ipairs(S.penalties) do
        if kick.is_goal and kick.taker_team_ID == teamId then goals = goals + 1 end
    end
    return goals
end

local function participated(player)
    return player.typedStats[0x1B68] > 0 or player.minuteIn < 128
end

local function jsonTeam(team, rival, teamId, side)
    local stats, players = {}, {}
    for _, stat in ipairs(JSON_TEAM_STATS) do
        stats[stat.name] = stat.type and (team.jsonTypedSums[stat.off] or 0) or sumOf(team.sums[stat.off])
    end
    local ownPoss, rivalPoss = possessionOf(team, rival, side)
    local ownPossession = percentOf(sumOf(ownPoss), sumOf(rivalPoss))
    local derived = {
        possession_percent = ownPossession or JSON_NULL,
        percent_completed_all_passes = jsonRatio(sumOf(team.sums[0x344]), sumOf(team.sums[0x320])),
        percent_completed_short_passes = jsonRatio(sumOf(team.sums[0x38C]), sumOf(team.sums[0x368])),
        percent_completed_through_balls = jsonRatio(sumOf(team.sums[0x3D4]), sumOf(team.sums[0x3B0])),
        percent_completed_long_passes = jsonRatio(sumOf(team.sums[0x41C]), sumOf(team.sums[0x3F8])),
        percent_completed_crosses = jsonRatio(sumOf(team.sums[0x464]), sumOf(team.sums[0x440])),
        percent_shots_on_goal = jsonRatio(sumOf(team.sums[0x26C]), sumOf(team.sums[0xE0])),
        percent_saves = jsonRatio(sumOf(team.sums[0x12BC]), sumOf(rival.sums[0x26C])),
    }
    for key, value in pairs(derived) do stats[key] = value end
    for _, player in ipairs(team.ratings) do
        if participated(player) then
            local playerStats = jsonPlayerStats(player)
            for key, value in pairs(playerDerivedStats(playerStats, rival)) do playerStats[key] = value end
            if player.keeper then
                playerStats.penalty_saves = S.pollLevel >= POLL_EVENT and (cpoll.penaltySaves[player.id] or 0) or JSON_NULL
            end
            if playerStats.rating == 0 then playerStats.rating = JSON_NULL end
            players[string.format("player_%s%02d", side == "home" and "H" or "A", player.slot)] = {
                name = player.name,
                playerID = player.id,
                motm = player.motm == true,
                is_starter = player.starter == true,
                stats = playerStats,
            }
        end
    end
    return {
        name = team.name,
        teamID = teamId,
        score = sumOf(team.sums[0x8]) + sumOf(rival.sums[0x2C]),
        shootout_score = shootoutScore(teamId),
        stats = stats,
        players = players,
    }
end

-- ---------- Match JSON entries and output ----------
-- Match JSON entries, built in one place so event and end-of-match paths write the same fields.
local function newEvent(minute, eventType, playerId, teamId)
    return { minute = minute, type = eventType, player = names[playerId] or "?", team = teamName(teamId) }
end

local function newCard(cardType, playerId, teamId)
    return {
        type = cardType, teamID = teamId, team_name = teamName(teamId),
        playerID = playerId, player_name = names[playerId] or "?",
    }
end

-- Own goals are credited to the other side, as in the score.
local function newGoal(minute, scorerId, scorerTeamId, ownGoal, penalty)
    local goalTeamId = ownGoal and (scorerTeamId == S.homeId and S.awayId or S.homeId) or scorerTeamId
    local concededTeamId = ownGoal and scorerTeamId or (scorerTeamId == S.homeId and S.awayId or S.homeId)
    return {
        teamID = goalTeamId, team_name = teamName(goalTeamId),
        team_conceded_ID = concededTeamId, team_conceded_name = teamName(concededTeamId),
        minute = minute, scorerID = scorerId, scorer_name = names[scorerId] or "?",
        assistID = JSON_NULL, assist_name = JSON_NULL, own_goal = ownGoal, penalty = penalty,
    }
end

-- Goals, cards, assists and penalty misses from end-of-match totals, with minutes only for substitutions.
local function eomMatchData(home, away)
    local data = { goals = jsonArray(), cards = jsonArray(), events = jsonArray() }
    local subs, others = {}, {}
    for _, side in ipairs({ { team = home, id = S.homeId }, { team = away, id = S.awayId } }) do
        for _, p in ipairs(side.team.players) do
            local t = p.totals
            for i = 1, t[0x8] do data.goals[#data.goals + 1] = newGoal(JSON_NULL, p.id, side.id, false, i <= t[0x74]) end
            for _ = 1, t[0x2C] do data.goals[#data.goals + 1] = newGoal(JSON_NULL, p.id, side.id, true, false) end
            for _ = 1, t[0x80C] do data.cards[#data.cards + 1] = newCard("yellow card", p.id, side.id) end
            for _ = 1, t[0x830] do data.cards[#data.cards + 1] = newCard("red card", p.id, side.id) end
            for _ = 1, t[0x98] do others[#others + 1] = newEvent(JSON_NULL, "assist", p.id, side.id) end
            for _ = 1, t[0x2FC] - math.min(t[0x2FC], t[0x74]) do
                others[#others + 1] = newEvent(JSON_NULL, "penalty failed", p.id, side.id)
            end
            if p.minuteIn > 0 then subs[#subs + 1] = newEvent(p.minuteIn, "sub in", p.id, side.id) end
            if p.minuteOff ~= EMPTY_SLOT and t[0x830] == 0 and t[0x80C] <= 1 then subs[#subs + 1] = newEvent(p.minuteOff, "sub off", p.id, side.id) end
        end
    end
    table.sort(subs, function(a, b) return a.minute < b.minute end)
    for _, e in ipairs(subs) do data.events[#data.events + 1] = e end
    for _, e in ipairs(others) do data.events[#data.events + 1] = e end
    return data
end

local function matchJsonObject()
    local home, away = S.snapshot.home, S.snapshot.away
    local settings = S.matchSettings or {}
    local data = S.pollLevel >= POLL_EVENT and S.matchData or eomMatchData(home, away)
    local stamp = S.matchStamp or ""
    local timestamp = tonumber((stamp:gsub("_", ""))) or JSON_NULL
    -- M, T = PERIOD + minutes/100 + seconds/10000, and 1-based IDX, as comma-separated strings.
    local mM, mT, mIdx = {}, {}, {}
    for i, s in ipairs(S.momentum and S.momentum.series or {}) do
        mM[i] = string.format("%g", s.M)
        mT[i] = string.format("%g", s.period + math.floor(s.clock / 60) / 100 + (s.clock % 60) / 10000)
        mIdx[i] = tostring(i)
    end
    local momentum = JSON_NULL
    if #mIdx > 0 then
        momentum = { M = table.concat(mM, ","), T = table.concat(mT, ","), IDX = table.concat(mIdx, ",") }
    end
    local homeGoals = sumOf(home.sums[0x8]) + sumOf(away.sums[0x2C])
    local awayGoals = sumOf(away.sums[0x8]) + sumOf(home.sums[0x2C])
    if homeGoals == awayGoals then
        for _, kick in ipairs(S.penalties) do
            if kick.is_goal then
                if kick.taker_team_ID == S.homeId then homeGoals = homeGoals + 1 else awayGoals = awayGoals + 1 end
            end
        end
    end
    local finalResult = homeGoals > awayGoals and "1" or homeGoals < awayGoals and "2" or "X"
    local shootout = {}
    for i, kick in ipairs(S.penalties) do
        shootout[string.format("pen%02d", i - 1)] = kick
    end
    return {
        match = {
            timestamp = timestamp,
            ["time of day"] = TIME_OF_DAY[(settings.timeofday or -1) + 1] or JSON_NULL,
            weather = weatherName(settings.weather, settings.weather_effects),
            stadium = settings.stadium or JSON_NULL,
            difficulty = DIFFICULTY[(settings.difficulty or -1) + 1] or JSON_NULL,
            home_team = jsonTeam(home, away, S.homeId, "home"),
            away_team = jsonTeam(away, home, S.awayId, "away"),
            goals = data.goals,
            cards = data.cards,
            events = data.events,
            momentum = momentum,
            final_result = finalResult,
            ["penalty-shootout"] = S.pollLevel >= POLL_EVENT and shootout or JSON_NULL,
        },
    }
end

local function saveMatchJson(ctx)
    if not S.snapshot then
        S.status = "no stats available for match JSON"
        log(S.status)
        return false
    end
    local payload = jsonEncode(matchJsonObject())
    local path = outputPath(ctx, matchPrefix() .. "match.json")
    local f, err = io.open(path, "wt")
    if not f then
        S.status = "cannot write " .. path .. ": " .. tostring(err)
        log(S.status)
        return false
    end
    local ok, writeErr = f:write(payload, "\n")
    local closed, closeErr = f:close()
    if not ok then
        S.status = "cannot write " .. path .. ": " .. tostring(writeErr)
        log(S.status)
        return false
    end
    if not closed then
        S.status = "cannot close " .. path .. ": " .. tostring(closeErr)
        log(S.status)
        return false
    end
    S.status = "saved match JSON " .. path
    log(S.status)
    return true
end

-- ---------- Overlay text ----------
local SEP = "   |   "

-- Returns one overlay cell: name, home value, away value.
local function cell(item)
    return string.format("%-34s %10s %10s", item[1]:sub(1, 34), item[2], item[3])
end

local function pctText(p)
    return p and string.format("%d%%", p) or "-"
end

local function teamTotal(team, off)
    return sumOf(team.sums[off])
end

-- Returns one completion row: completed stat as a share of attempted stat, per team.
local function completionRow(label, attemptedOff, completedOff, home, away)
    return { label,
        pctText(ratioOf(teamTotal(home, completedOff), teamTotal(home, attemptedOff))),
        pctText(ratioOf(teamTotal(away, completedOff), teamTotal(away, attemptedOff))) }
end

-- Possession row: each side's share of both, from the possession source of the poll level.
local function possessionRow(home, away)
    local own, rival = possessionOf(home, away, "home")
    local h, a = sumOf(own), sumOf(rival)
    return { "Possession", pctText(percentOf(h, a)), pctText(percentOf(a, h)) }
end

-- Returns the main page's derived rows: possession, completion, shots on goal and saves.
local function derivedItems(home, away)
    return {
        possessionRow(home, away),
        completionRow("% completed all passes", 0x320, 0x344, home, away),
        completionRow("% completed short passes", 0x368, 0x38C, home, away),
        completionRow("% completed through ball", 0x3B0, 0x3D4, home, away),
        completionRow("% completed long passes", 0x3F8, 0x41C, home, away),
        { "% shots on goal",
            pctText(ratioOf(teamTotal(home, 0x26C), teamTotal(home, 0xE0))),
            pctText(ratioOf(teamTotal(away, 0x26C), teamTotal(away, 0xE0))) },
        { "% saves (of opp. shots on target)",
            pctText(ratioOf(teamTotal(home, 0x12BC), teamTotal(away, 0x26C))),
            pctText(ratioOf(teamTotal(away, 0x12BC), teamTotal(home, 0x26C))) },
    }
end

-- main page: main column stats; extra page: full column stats only.
local function inMode(e)
    if S.mode == "main" then return e.team == "m" end
    return e.team == "x"
end

local function statRow(e, home, away)
    return { e.name,
        string.format("%d", teamTotal(home, e.off)), string.format("%d", teamTotal(away, e.off)) }
end

-- Returns the overlay rows for the current mode as { name, home, away } lists.
local function overlayItems(home, away)
    local items = S.mode == "main" and derivedItems(home, away) or {}
    for _, e in ipairs(STATS) do
        if inMode(e) then items[#items + 1] = statRow(e, home, away) end
    end
    return items
end

-- Lays the rows out in two columns, so the overlay fits on screen.
local function buildOverlayTable()
    local home, away = S.snapshot.home, S.snapshot.away
    local items = overlayItems(home, away)
    local half = math.ceil(#items / 2)
    local head = cell({ "stat", home.name:sub(1, 10), away.name:sub(1, 10) })
    local lines = { head .. SEP .. head }
    for i = 1, half do
        local line = cell(items[i])
        if items[i + half] then line = line .. SEP .. cell(items[i + half]) end
        lines[#lines + 1] = line
    end
    return table.concat(lines, "\n")
end

-- Scan page: the scan settings and the keys that change them.
local function scanPanel()
    local progress = S.scan and string.format("running, chunk %d of %d", S.scan.next, #CHUNKS)
        or (S.scanDoneClock and "completed at " .. S.scanDoneClock)
        or "idle"
    return table.concat({
        string.format("SCAN_INTERVAL  %d frames     [-] less  [=] more", SCAN_INTERVAL),
        string.format("SCAN_BUDGET    %d ms         [9] less  [0] more", SCAN_BUDGET_MS),
        "scan: " .. progress,
    }, "\n")
end

local function keyHint()
    local modeLabel = S.mode == "pitch" and "pitch area" or S.mode
    local lock = matchStarted() and " (locked)" or ""
    return "[F7] page: " .. modeLabel .. " | [F8] collect data | [F9] polling: " .. POLL_LABEL[S.pollLevel] .. lock .. " | [F10] save"
end

local function clockText(stats)
    if not stats then return "-" end
    local s = string.format("%02d:%02d", stats.clock_minutes, stats.clock_seconds)
    if stats.added_minutes then s = s .. string.format(" (+%d)", stats.added_minutes) end
    return s
end

-- Returns the match info line, or nil until a search has read the match settings.
local function matchInfo(stats)
    if not S.matchSettings then return nil end
    local s = S.matchSettings
    return table.concat({
        TIME_OF_DAY[(s.timeofday or -1) + 1] or "-",
        s.stadium or "-",
        weatherName(s.weather, s.weather_effects),
        DIFFICULTY[(s.difficulty or -1) + 1] or "-",        
    }, " | ")
end

-- Returns the score line: home - away | home score - away score | clock.
local function scoreLine(stats)
    local home = S.homeId and teamName(S.homeId) or "-"
    local away = S.awayId and teamName(S.awayId) or "-"
    local homeScore = stats and stats.home_score or "-"
    local awayScore = stats and stats.away_score or "-"
    return string.format("%s - %s | %s - %s | %s", home, away, homeScore, awayScore, clockText(stats))
end

-- ---------- Momentum ----------
-- Blocks 1 to 8 are 15-minute slices of the clock, block 9 is penalties; returns the block holding the clock and its nearer neighbour.
local function clockBlocks(clock)
    local span = 15 * 60
    local b = math.min(PERIODS - 1, math.floor(clock / span) + 1)
    local near = (clock - (b - 1) * span < b * span - clock) and b - 1 or b + 1
    if near < 1 or near > PERIODS - 1 then near = b == 1 and 2 or b - 1 end
    return math.min(b, near), math.max(b, near)
end

-- Reads one team's momentum totals for pitch slots and slots that left the pitch; per slot only blocks lo to hi are re-read, the rest come from the cache.
local function readMomentumTeam(base, ids, onPitch, prev, lo, hi)
    if not readable(base, TEAM_SIZE * STRIDE) then
        return nil, "block is outside readable memory"
    end
    local need = countIds(ids)
    local have, tracked, fresh = {}, {}, {}
    for i = 0, TEAM_SIZE - 1 do
        local slot = base + i * STRIDE
        local id = memory.unpack("u32", memory.read(slot + ID_OFFSET, 4))
        have[id] = (have[id] or 0) + 1
        local old = prev and prev.tracked[i]
        local pos = onPitch and onPitch[i]
        local wanted = not prev or not onPitch or pos ~= nil or (old ~= nil and old.live)
        if wanted and memory.read(slot + SLOT_STATE_OFFSET, 1):byte(1) ~= EMPTY_SLOT then
            local keeper = old and old.keeper or false
            if pos then keeper = pos == 0 end
            local e = { id = id, live = pos ~= nil, keeper = keeper, zone = {}, totals = {}, vals = {} }
            local raw = memory.read(slot + ZONE_OFF, CELL_COUNT * 4)
            for c = 1, CELL_COUNT do
                e.zone[c] = memory.unpack("u32", raw:sub(c * 4 - 3, c * 4))
            end
            local full = not old or old.id ~= id
            local first, last = lo, hi
            if full then first, last = 1, PERIODS end
            for _, off in ipairs(SNAP_OFFS) do
                local vals = {}
                for p = 1, PERIODS do vals[p] = full and 0 or old.vals[off][p] end
                local rec = memory.read(slot + off + (first - 1) * 4, (last - first + 1) * 4)
                for p = first, last do
                    vals[p] = memory.unpack("u32", rec:sub((p - first) * 4 + 1, (p - first) * 4 + 4))
                end
                local total = 0
                for p = 1, PERIODS do total = total + vals[p] end
                e.vals[off], e.totals[off] = vals, total
            end
            tracked[i], fresh[i] = e, e
        elseif not wanted then
            tracked[i] = old
        end
    end
    for id, n in pairs(need) do
        if (have[id] or 0) < n then
            return nil, "block no longer holds the roster"
        end
    end
    local team = { tracked = tracked, fresh = fresh }
    for _, off in ipairs(SNAP_OFFS) do
        local sum = 0
        for _, e in pairs(tracked) do sum = sum + e.totals[off] end
        team[off] = sum
    end
    return team
end

-- Reads both teams' momentum totals using the pitch sets from the event poll, or returns nil and the reason.
local function readMomentum(prev, clock)
    local lo, hi = clockBlocks(clock)
    local onPitch = {}
    for _, side in ipairs(cpoll.monitor or {}) do onPitch[side.teamId] = side.onPitch end
    local home, herr = readMomentumTeam(S.lastHome, S.rosters[S.homeId], onPitch[S.homeId], prev and prev.home, lo, hi)
    local away, aerr = readMomentumTeam(S.lastAway, S.rosters[S.awayId], onPitch[S.awayId], prev and prev.away, lo, hi)
    if not home or not away then return nil, herr or aerr end
    return { home = home, away = away }
end

-- Change in each stat between two snapshots.
local function momentumDelta(now, prev)
    local delta = { home = {}, away = {} }
    for _, off in ipairs(MOMENTUM_OFFS) do
        delta.home[off] = now.home[off] - prev.home[off]
        delta.away[off] = now.away[off] - prev.away[off]
    end
    return delta
end

-- Team scores from the stat deltas plus the final third counts, and the match score as home minus away.
local function matchScore(delta, finalThird)
    local home, away = 0, 0
    for _, e in ipairs(STATS) do
        if e.momentum then
            home = home + delta.home[e.off] * e.momentum
            away = away + delta.away[e.off] * e.momentum
        end
        if e.finalThird then
            home = home + finalThird.home[e.off] * e.finalThird
            away = away + finalThird.away[e.off] * e.finalThird
        end
    end
    return { home = home, away = away, match = home - away }
end

-- ---------- Match timeline ----------
-- Clock value that ends period p: the highest clock seen, or the nominal end before that.
local function periodEndOf(p)
    return S.periodEnd[p] or PERIOD_END[p]
end

-- Timeline seconds at which period p starts, with each earlier period at its real length.
local function periodOffset(p)
    local offset = 0
    for q = 1, p - 1 do offset = offset + periodEndOf(q) - PERIOD_START[q] end
    return offset
end

-- Timeline seconds for a period clock value, or nil for periods without a clock timeline.
local function timelineSeconds(period, clockSeconds)
    local start = PERIOD_START[period]
    if not start then return nil end
    return periodOffset(period) + clockSeconds - start
end

-- Keeps the highest clock seen in each period.
local function trackPeriod()
    local stats = match and match.stats and match.stats()
    if not stats or not PERIOD_START[stats.period] then return end
    local clock = stats.clock_minutes * 60 + stats.clock_seconds
    S.periodEnd[stats.period] = math.max(S.periodEnd[stats.period] or 0, clock)
end

-- ---------- Pitch attribution ----------
-- Zero zone counts per PITCH_OFFS stat; the side's first-snapshot total starts in the UNASSIGNED index.
local function newPitchTable(side)
    local t = {}
    for _, off in ipairs(PITCH_OFFS) do
        t[off] = {}
        for i = 1, UNASSIGNED do t[off][i] = 0 end
        t[off][UNASSIGNED] = side[off]
    end
    return t
end

-- Cell index of the largest rise between two ticker reads, or nil if no cell rose.
local function listRise(now, prev)
    local best, bestD = nil, 0
    for i = 1, CELL_COUNT do
        local d = now[i] - prev[i]
        if d > bestD then best, bestD = i, d end
    end
    return best
end

-- Cell index of the largest cell count, or nil if every count is zero.
local function listTop(counts)
    local best, bestV = nil, 0
    for i = 1, CELL_COUNT do
        if counts[i] > bestV then best, bestV = i, counts[i] end
    end
    return best
end

-- Each action goes to the player who made it: their last rising cell, else their top cell, else UNASSIGNED; GK is KEEPER_ZONE. Returns this step's final third counts per side.
local function addPitchActions(pitch, now, prev, tracking)
    local finalThird = { home = {}, away = {} }
    for _, side in ipairs({ "home", "away" }) do
        for _, off in ipairs(PITCH_OFFS) do finalThird[side][off] = 0 end
        local track, oldTracked = tracking[side], prev[side].tracked
        local attributed = {}
        for slot, p in pairs(now[side].fresh) do
            local q = oldTracked[slot]
            local st = track[slot]
            if not st or st.id ~= p.id then
                st = { id = p.id }
                track[slot] = st
            end
            if q and q.id == p.id then
                st.lastRise = listRise(p.zone, q.zone) or st.lastRise
                local cell = st.lastRise or listTop(p.zone)
                local zone = (p.keeper and KEEPER_ZONE) or (cell and CELL_ZONE[cell]) or UNASSIGNED
                for _, off in ipairs(PITCH_OFFS) do
                    local d = p.totals[off] - q.totals[off]
                    if d > 0 then
                        pitch[side][off][zone] = pitch[side][off][zone] + d
                        if zone >= FINAL_THIRD_FROM and zone <= ZONE_COUNT then finalThird[side][off] = finalThird[side][off] + d end
                        attributed[off] = (attributed[off] or 0) + d
                    end
                end
            end
        end
        for _, off in ipairs(PITCH_OFFS) do
            local missing = (now[side][off] - prev[side][off]) - (attributed[off] or 0)
            if missing > 0 then pitch[side][off][UNASSIGNED] = pitch[side][off][UNASSIGNED] + missing end
        end
    end
    return finalThird
end

-- ---------- Momentum ticker ----------
-- First sample time after the given clock value.
local function nextSample(clock)
    return POLLING_STEP * (math.floor(clock / POLLING_STEP) + 1)
end

-- Takes the first snapshot as soon as the team blocks are known, then one every POLLING_STEP match seconds.
local function momentumTick(ctx)
    if S.find then return end
    if S.pollLevel < POLL_FULL then return end
    if not (S.lastHome and S.lastAway and S.rosters[S.homeId] and S.rosters[S.awayId]) then return end
    if S.momentum and S.momentum.stopped then return end
    local stats = match and match.stats and match.stats()
    if not stats then return end
    if not PERIOD_START[stats.period] then return end
    local clock = stats.clock_minutes * 60 + stats.clock_seconds
    if not S.momentum then
        local first = readMomentum(nil, clock)
        if not first then return end
        S.momentum = {
            nextAt = nextSample(clock), clock = clock, period = stats.period, prev = first, snapT = timelineSeconds(stats.period, clock), prevM = 0, series = jsonArray(),
            pitch = { home = newPitchTable(first.home), away = newPitchTable(first.away) },
            tracking = { home = {}, away = {} },
        }
        return
    end
    if clock <= 0 then
        if S.momentum.clock > 0 then
            S.momentum.stopped = true
            log("momentum: clock unset or 0, logging stopped")
        end
        return
    end
    if stats.period ~= S.momentum.period or clock < S.momentum.clock then
        S.momentum.nextAt = nextSample(clock)
    end
    S.momentum.period = stats.period
    S.momentum.clock = clock
    if S.momentum.paused then
        local fresh = readMomentum(nil, clock)
        if not fresh then return end
        S.momentum.prev, S.momentum.paused = fresh, false
        S.momentum.snapT = timelineSeconds(S.momentum.period, clock)
        S.momentum.nextAt = nextSample(clock)
    end
    local at = S.momentum.nextAt
    if clock < at then return end
    S.momentum.nextAt = at + POLLING_STEP
    local totals, err = readMomentum(S.momentum.prev, clock)
    local M, homeScore, awayScore, sNow
    if totals then
        local delta = momentumDelta(totals, S.momentum.prev)
        local finalThird = addPitchActions(S.momentum.pitch, totals, S.momentum.prev, S.momentum.tracking)
        local score = matchScore(delta, finalThird)
        homeScore, awayScore, sNow = score.home, score.away, score.match
        M = MOMENTUM_ALPHA * sNow + (1 - MOMENTUM_ALPHA) * S.momentum.prevM
        local prev = S.momentum.prev
        local now = timelineSeconds(S.momentum.period, clock)
        creditPossession(possessionW("home", totals) - possessionW("home", prev),
            possessionW("away", totals) - possessionW("away", prev), now - S.momentum.snapT, S.momentum.period)
        S.momentum.prev, S.momentum.snapT = totals, now
    else
        log("momentum: " .. tostring(err) .. ", holding previous M")
        M = S.momentum.prevM
    end
    local t = timelineSeconds(S.momentum.period, at)
    S.momentum.now = t
    S.momentum.series[#S.momentum.series + 1] = {
        t = t / 60, period = S.momentum.period, home = homeScore or JSON_NULL, away = awayScore or JSON_NULL,
        S = sNow or JSON_NULL, M = M, clock = at,
    }
    S.momentum.prevM = M
end

-- ---------- Momentum panel ----------
-- Timeline minutes on the plot: the nominal 90, extended once the timeline runs past it.
local function axisMinutes()
    local now = S.momentum and S.momentum.now or 0
    return math.max(90, now / 60)
end

-- Plot column (1 to MOMENTUM_PLOT_W) for a timeline minute, clamped to the axis.
local function momentumColumn(minute)
    local c = math.floor(minute / (axisMinutes() / MOMENTUM_PLOT_W)) + 1
    return math.min(math.max(c, 1), MOMENTUM_PLOT_W)
end

-- Plot columns each snapshot covers: from its own column up to the next snapshot's column.
local function momentumSpans()
    local spans, series = {}, S.momentum.series
    local sign = 1
    for i, s in ipairs(series) do
        if s.M ~= 0 then sign = s.M < 0 and -1 or 1 end
        local nxt = series[i + 1]
        local from = momentumColumn(s.t)
        local to = nxt and math.max(momentumColumn(nxt.t) - 1, from) or from
        spans[i] = { from = from, to = to, t0 = s.t, t1 = nxt and nxt.t or s.t, M = s.M, sign = sign }
    end
    return spans
end

-- Value per plot column, held from each snapshot to the next, and the largest |M| so far.
local function momentumColumns(spans)
    local cols, maxAbs = {}, 0
    for _, sp in ipairs(spans) do
        for c = sp.from, sp.to do cols[c] = sp end
        maxAbs = math.max(maxAbs, math.abs(sp.M))
    end
    return cols, maxAbs
end

-- Middle plot column of the snapshot span that holds a timeline minute.
local function eventColumn(minute, spans)
    for i, sp in ipairs(spans) do
        if minute >= sp.t0 and (minute < sp.t1 or i == #spans) then
            return math.floor((sp.from + sp.to) / 2)
        end
    end
    return momentumColumn(minute)
end

-- Plot height in half rows, signed, at least one half row; maxAbs fills the full plot height.
local function halfRows(span, maxAbs)
    local units = math.max(1, math.floor(math.abs(span.M) / maxAbs * MOMENTUM_HALF_ROWS * 2 + 0.5))
    return span.sign * units
end

-- Returns the momentum plot (left) with the event list (right).
local function momentumPanel()
    if S.pollLevel < POLL_FULL then return "momentum: off at this poll level, press F9 for momentum polling" end
    if not S.momentum then return "momentum: waiting for team blocks and the match clock" end
    local spans = momentumSpans()
    local cols, maxAbs = momentumColumns(spans)
    if maxAbs == 0 then maxAbs = 1 end
    local rows = MOMENTUM_HALF_ROWS * 2
    local htCol = S.momentum.period >= 2 and momentumColumn(periodOffset(2) / 60) or nil
    local grid = {}
    for r = 1, rows do
        grid[r] = {}
        for c = 1, MOMENTUM_PLOT_W do grid[r][c] = " " end
    end
    if htCol then
        for r = 1, rows do grid[r][htCol] = "│" end
    end
    for c = 1, MOMENTUM_PLOT_W do
        if cols[c] then
            local L = halfRows(cols[c], maxAbs)
            local n = math.abs(L)
            for i = 0, MOMENTUM_HALF_ROWS - 1 do
                if n >= 2 * i + 1 then
                    local ch = n >= 2 * i + 2 and "█" or (L > 0 and "▄" or "▀")
                    grid[L > 0 and MOMENTUM_HALF_ROWS - i or MOMENTUM_HALF_ROWS + 1 + i][c] = ch
                end
            end
        end
    end
    local stacked = { home = {}, away = {} }
    for _, ev in ipairs(S.momentumEvents) do
        local c = eventColumn(ev.t, spans)
        local L = cols[c] and halfRows(cols[c], maxAbs) or 0
        local k = stacked[ev.side][c] or 0
        stacked[ev.side][c] = k + 1
        local bar = math.ceil(math.abs(L) / 2)
        local row
        if ev.side == "home" then
            row = MOMENTUM_HALF_ROWS - (L > 0 and bar or 0) - k
        else
            row = MOMENTUM_HALF_ROWS + 1 + (L < 0 and bar or 0) + k
        end
        grid[math.min(math.max(row, 1), rows)][c] = ev.symbol
    end
    local lines = { string.format("%-" .. MOMENTUM_PLOT_W .. "s", string.format("momentum  scale +/-%.2f  home above, away below", maxAbs)) }
    for r = 1, rows do lines[#lines + 1] = table.concat(grid[r]) end
    local axis = {}
    for c = 1, MOMENTUM_PLOT_W do axis[c] = " " end
    local function label(c, text)
        for i = 1, #text do axis[c + i - 1] = text:sub(i, i) end
    end
    label(1, "0")
    if htCol then label(htCol, "HT") end
    local endText = string.format("%d", math.floor(axisMinutes()))
    label(MOMENTUM_PLOT_W - #endText + 1, endText)
    lines[#lines + 1] = table.concat(axis)
    local panel = { "events" }
    for _, ev in ipairs(S.momentumEvents) do
        panel[#panel + 1] = string.format("%3d' %s %s", ev.minute, ev.tag, ev.text:sub(1, OVERLAY_CHARS - MOMENTUM_PLOT_W - 10))
    end
    if #panel == 1 then panel[2] = "none yet" end
    local out = {}
    for i = 1, math.max(#lines, #panel) do
        out[i] = (lines[i] or string.rep(" ", MOMENTUM_PLOT_W)) .. "│" .. (panel[i] or "")
    end
    return table.concat(out, "\n")
end

-- ---------- Pitch and ratings panels ----------
-- Width of the name column and each pitch-area or FT column on the per-pitch-area page.
local PITCH_NAME_W, PITCH_CELL_W = 15, 5

-- One table for both teams: a row per stat, a column per pitch area and FT; cells home/away.
local function pitchPanel()
    if S.pollLevel < POLL_FULL then return "pitch: needs momentum polling, press F9" end
    if not S.momentum then return "pitch: waiting for team blocks and the match clock" end
    local p = S.momentum.pitch
    local cell = "%" .. PITCH_CELL_W .. "s"
    local lines = { teamName(S.homeId) .. " / " .. teamName(S.awayId) }
    local head = string.format("%-" .. PITCH_NAME_W .. "s", "stat")
    for z = 1, ZONE_COUNT do head = head .. string.format(cell, PITCH_HEAD[z]) end
    lines[#lines + 1] = head .. string.format(cell, "Final 3rd")
    for _, off in ipairs(PITCH_OFFS) do
        local row = string.format("%-" .. PITCH_NAME_W .. "s", STAT_BY_OFF[off].name:sub(1, PITCH_NAME_W))
        local hFt, aFt = 0, 0
        for i = 1, ZONE_COUNT do
            row = row .. string.format(cell, string.format("%d/%d", p.home[off][i], p.away[off][i]))
            if i >= FINAL_THIRD_FROM then
                hFt = hFt + p.home[off][i]
                aFt = aFt + p.away[off][i]
            end
        end
        lines[#lines + 1] = row .. string.format(cell, string.format("%d/%d", hFt, aFt))
    end
    return table.concat(lines, "\n")
end

-- Width of the name column on the ratings page: the name bytes in Player.bin.
local RATING_NAME_W = PLAYER_LAYOUT.nameLen - 1

-- Rating rows for one team: name with * for the goalkeeper, then the rating.
local function ratingRows(team)
    local rows = {}
    for _, p in ipairs(team.ratings) do
        local label = (p.keeper and "*" or "") .. p.name
        rows[#rows + 1] = string.format("%-" .. RATING_NAME_W .. "s %4.1f%s",
            label:sub(1, RATING_NAME_W), p.rating, p.motm and "*" or "")
    end
    return rows
end

-- Two panels side by side, one per team, from the last F8 read.
local function ratingsPanel()
    if not S.ratings then return "ratings: press F8 to read the teams" end
    local colW = RATING_NAME_W + 6
    local left, right = ratingRows(S.ratings.home), ratingRows(S.ratings.away)
    local lines = { string.format("%-" .. colW .. "s", S.ratings.home.name) .. SEP .. S.ratings.away.name }
    for i = 1, math.max(#left, #right) do
        lines[#lines + 1] = string.format("%-" .. colW .. "s", left[i] or "") .. SEP .. (right[i] or "")
    end
    return table.concat(lines, "\n")
end

-- ---------- Game callbacks ----------
-- Chunks are copied at read time, because the game reuses the buffer.
local FILES = {
    [BIN_FILE.pa] = "PlayerAssignment.bin",
    [BIN_FILE.team] = "Team.bin",
    [BIN_FILE.player] = "Player.bin",
}
local RESULT_FILES = {
    ["common\\script\\flow\\Match\\MatchStatsResult.json"] = true,
    ["common\\script\\flow\\Match\\MatchResult.json"] = true,
}

-- Reads settings.ini; pass "scan" to read only the [scan] section. The [advanced] flag is always read.
local function readSettings(ctx, only)
    local f = io.open(outputPath(ctx, OUT.pollFile), "rt")
    if not f then return end
    local section = ""
    for line in f:lines() do
        section = line:match("^%[(%w+)%]") or section
        local key, value = line:match("^([%w_]+)%s*=%s*(%S+)")
        if section == "advanced" and key == "advanced_settings" then S.advanced = (value or ""):lower() == "true" end
        local v = tonumber(value or "")
        if v and (not only or section == only) then
            if section == "poll" and key == "level" and (v == POLL_EOM or v == POLL_EVENT or v == POLL_FULL) then S.pollLevel = v end
            if section == "poll" and key == "step" and v > 0 then POLLING_STEP = v end
            if section == "scan" and key == "interval" and v >= 1 and v <= SCAN_LIMITS.interval then SCAN_INTERVAL = math.floor(v) end
            if section == "scan" and key == "budget_ms" and v >= 1 and v <= SCAN_LIMITS.budgetMs then SCAN_BUDGET_MS = math.floor(v) end
            if section == "momentum" and key == "alpha" and v > 0 and v <= 1 then MOMENTUM_ALPHA = v end
        end
    end
    f:close()
end

function m.data_ready(ctx, filename, data, size, total_size, offset)
    if offset + size >= total_size and RESULT_FILES[filename] and S.matchStamp
        and S.lastHome and S.lastAway and not S.matchJsonSaved then
        S.matchJsonSaved = true
        S.matchEnded = true
        loadStats()
        saveMatchJson(ctx)
    end
    local key = string.lower(filename)
    local label = FILES[key]
    if not label then return end
    local buf = S.buffers[key]
    if offset == 0 or not buf then
        buf = {}
        S.buffers[key] = buf
    end
    buf[#buf + 1] = memory.read(data, size)
    if offset + size < total_size then return end
    S.buffers[key] = nil
    -- zlib.unpack strips the WESYS container; data that is not WESYS is returned unchanged
    local bytes, err = zlib.unpack(table.concat(buf))
    if not bytes then
        log(label .. ": unpack failed: " .. tostring(err))
        return
    end
    S.decoded[key] = bytes
    resolveTeams()
end

function m.set_teams(ctx, home, away)
    S.homeId, S.awayId = home, away
    S.matchStamp = nil
    S.autoSearched = false
    S.scanDoneClock = nil
    S.lastHome, S.lastAway = nil, nil
    S.momentum = nil
    S.cont = nil
    S.momentumEvents = {}
    S.matchData = nil
    S.matchJsonSaved = false
    S.matchEnded = false
    S.periodEnd = {}
    S.matchSettings = nil
    S.ratings = nil
    clearSnapshot()
    cpoll.monitor, cpoll.logged, cpoll.counts, cpoll.lastT = nil, nil, nil, nil
    cpoll.penaltySaves = {}
    cpoll.cache = {}
    cpoll.shootoutLogged = nil
    S.penalties, S.shootoutStarted = {}, nil
    log(string.format("set_teams: home %s, away %s", tostring(home), tostring(away)))
    if home and away then readSettings(ctx, "scan") end
    resolveTeams()
end

function m.overlay_on(ctx)
    local stats = match and match.stats and match.stats()
    local info = matchInfo(stats)
    local text = "Live match stats v" .. VERSION .. "\n" .. S.status .. "\n" .. keyHint() .. "\n" .. (info and info .. "\n" or "") .. scoreLine(stats)
    if S.mode == "momentum" then
        text = text .. "\n\n" .. momentumPanel()
    elseif S.mode == "pitch" then
        text = text .. "\n\n" .. pitchPanel()
    elseif S.mode == "ratings" then
        text = text .. "\n\n" .. ratingsPanel()
    elseif S.mode == "scan" and S.advanced then
        text = text .. "\n\n" .. scanPanel()
    elseif S.snapshot then
        S.overlayTable = S.overlayTable or buildOverlayTable()
        text = text .. "\n\n" .. S.overlayTable
    end
    return text
end

function m.show(ctx)
    S.overlayVisible = true
    if S.lastHome and S.lastAway then loadStats() end
end

function m.hide(ctx)
    S.overlayVisible = false
end

function m.get_stadium_name(ctx, name)
    if name and name ~= "" then S.stadiumName = name end
end

-- ---------- Poll level and key handling ----------
-- Restarts event sampling from a fresh baseline; momentum re-reads on resume.
local function setPollLevel(level)
    local old = S.pollLevel
    S.pollLevel = level
    if level == POLL_EVENT and old ~= POLL_EVENT then
        cpoll.counts, cpoll.cache, cpoll.lastT = nil, {}, nil
    end
    if level < POLL_FULL and S.momentum then S.momentum.paused = true end
    if level < POLL_FULL and S.mode == "momentum" then
        S.mode = NEXT_MODE.momentum
        if S.snapshot then S.overlayTable = buildOverlayTable() end
    end
end

-- Saves match JSON as if the match had ended, also during play.
local function manualSave(ctx)
    if not S.matchStamp then
        S.status = "no match clock yet, nothing to save"
        return
    end
    S.matchEnded = true
    loadStats()
    if S.snapshot then saveMatchJson(ctx) end
end

-- Writes the poll and scan settings to settings.ini, read back by readSettings.
local function saveSettings(ctx)
    local f = io.open(outputPath(ctx, OUT.pollFile), "wt")
    if not f then return end
    f:write("[poll]\nlevel=" .. S.pollLevel .. "\nstep=" .. POLLING_STEP .. "\n"
        .. "[scan]\ninterval=" .. SCAN_INTERVAL .. "\nbudget_ms=" .. SCAN_BUDGET_MS .. "\n"
        .. "[momentum]\nalpha=" .. MOMENTUM_ALPHA .. "\n"
        .. "[advanced]\nadvanced_settings=" .. tostring(S.advanced) .. "\n")
    f:close()
end

-- Scan page keys: steps SCAN_INTERVAL or SCAN_BUDGET_MS within its limits and saves settings.
local function stepScan(ctx, vkey)
    if vkey == KEYS.intervalDown then SCAN_INTERVAL = math.max(1, SCAN_INTERVAL - 1)
    elseif vkey == KEYS.intervalUp then SCAN_INTERVAL = math.min(SCAN_LIMITS.interval, SCAN_INTERVAL + 1)
    elseif vkey == KEYS.budgetDown then SCAN_BUDGET_MS = math.max(1, SCAN_BUDGET_MS - 1)
    elseif vkey == KEYS.budgetUp then SCAN_BUDGET_MS = math.min(SCAN_LIMITS.budgetMs, SCAN_BUDGET_MS + 1)
    else return false end
    saveSettings(ctx)
    return true
end

function m.key_down(ctx, vkey)
    if not S.overlayVisible then return end
    if S.mode == "scan" and S.advanced and stepScan(ctx, vkey) then return end
    if vkey == KEYS.load then
        loadStats()
        S.ratings = S.snapshot or S.ratings
    elseif vkey == KEYS.mode then
        local nxt = NEXT_MODE[S.mode]
        if nxt == "scan" and not S.advanced then nxt = NEXT_MODE[nxt] end
        if nxt == "momentum" and S.pollLevel < POLL_FULL then nxt = NEXT_MODE[nxt] end
        S.mode = nxt
        if S.snapshot then S.overlayTable = buildOverlayTable() end
    elseif vkey == KEYS.save then
        manualSave(ctx)
    elseif vkey == KEYS.poll and not matchStarted() then
        setPollLevel(S.pollLevel % POLL_FULL + 1)
        saveSettings(ctx)
    end
end

-- ---------- Match event log ----------
local function matchJsonData()
    if not S.matchData then
        S.matchData = { goals = jsonArray(), cards = jsonArray(), events = jsonArray(), pendingAssists = jsonArray() }
    end
    return S.matchData
end

local function addMatchJsonEvent(minute, eventType, playerId, playerTeamId)
    local data = matchJsonData()
    data.events[#data.events + 1] = newEvent(minute, eventType, playerId, playerTeamId)
end

local function addMatchJsonAssist(minute, playerId, teamId)
    local data = matchJsonData()
    for i = #data.goals, 1, -1 do
        local goal = data.goals[i]
        if not goal.own_goal and goal.teamID == teamId and goal.assistID == JSON_NULL
            and goal.scorerID ~= playerId and math.abs(goal.minute - minute) <= 1 then
            goal.assistID, goal.assist_name = playerId, names[playerId] or "?"
            return
        end
    end
    data.pendingAssists[#data.pendingAssists + 1] = { minute = minute, playerID = playerId, teamID = teamId }
end

local function addMatchJsonGoal(minute, scorerId, scorerTeamId, ownGoal, penalty)
    local data = matchJsonData()
    local goal = newGoal(minute, scorerId, scorerTeamId, ownGoal, penalty)
    data.goals[#data.goals + 1] = goal
    for i = #data.pendingAssists, 1, -1 do
        local assist = data.pendingAssists[i]
        if not ownGoal and assist.teamID == goal.teamID and assist.playerID ~= scorerId
            and math.abs(assist.minute - minute) <= 1 then
            goal.assistID, goal.assist_name = assist.playerID, names[assist.playerID] or "?"
            table.remove(data.pendingAssists, i)
            break
        end
    end
    addMatchJsonEvent(minute, ownGoal and "own goal" or "goal", scorerId, scorerTeamId)
end

local function addMatchJsonCard(minute, cardType, playerId, teamId)
    local data = matchJsonData()
    data.cards[#data.cards + 1] = newCard(cardType, playerId, teamId)
    addMatchJsonEvent(minute, cardType, playerId, teamId)
end

-- Match event log: substitutions, goals and cards written to the match log, plus momentum events.
do
    local SAMPLE_FRAMES = 15 -- frames between penalty samples, about 4 per second at 60 fps
    cpoll.frames = 0
    cpoll.EVENT_STATS = {
        { off = 0x8, event = "goal", symbol = "G", tag = "(G)" },
        { off = 0x2C, event = "own goal", symbol = "X", tag = "(X)" },
        { off = 0x80C, event = "yellow card", symbol = "Y", tag = "[Y]" },
        { off = 0x830, event = "red card", symbol = "R", tag = "[R]" },
    }

    -- Block 9 stats read on every sample once the shootout has started.
    cpoll.SHOOTOUT_OFFS = { 0x8, 0xE0, 0x26C, 0x2B4, 0x2FC, 0x74 }

    -- Refreshes blocks first to last of one stat in a player's cache and returns the match total and the penalty shootout (block 9) value.
    function cpoll.refreshStat(cached, slot, off, first, last)
        local vals = cached[off] or {}
        cached[off] = vals
        local rec = memory.read(slot + off + (first - 1) * 4, (last - first + 1) * 4)
        for p = first, last do
            vals[p] = memory.unpack("u32", rec:sub((p - first) * 4 + 1, (p - first) * 4 + 4))
        end
        local total = 0
        for p = 1, PERIODS do total = total + vals[p] end
        return total, vals[PERIODS]
    end

    -- Returns the match totals and penalty shootout (block 9) values of the event stats for one player, plus possession inputs when withPoss; blocks outside lo to hi come from cpoll.cache.
    function cpoll.readEvents(slot, id, lo, hi, withPoss)
        local cached, first, last = cpoll.cache[id], lo, hi
        if not cached then
            cached, first, last = {}, 1, PERIODS
            cpoll.cache[id] = cached
        end
        local totals, shootout = {}, {}
        for _, e in ipairs(cpoll.EVENT_STATS) do
            totals[e.off], shootout[e.off] = cpoll.refreshStat(cached, slot, e.off, first, last)
        end
        for _, off in ipairs({ 0x98, 0x74, 0xE0, 0x2FC, 0x26C, 0x12BC, 0x2B4 }) do
            totals[off], shootout[off] = cpoll.refreshStat(cached, slot, off, first, last)
        end
        for _, off in ipairs(withPoss and POSS_OFFS or {}) do
            totals[off] = cpoll.refreshStat(cached, slot, off, first, last)
        end
        -- Block 9 is zero until the shootout starts; after that it is read directly even when lo to hi leaves it out.
        for _, off in ipairs(cpoll.SHOOTOUT_OFFS) do
            shootout[off] = 0
            if S.shootoutStarted then
                local _, value = cpoll.refreshStat(cached, slot, off, PERIODS, PERIODS)
                shootout[off] = value
            end
        end
        return totals, shootout
    end

    -- Adds a goal or card to the momentum event list on the side of the team it belongs to.
    function cpoll.recordMomentumEvent(t, minute, e, teamId, label)
        local side = teamId == S.homeId and "home" or "away"
        S.momentumEvents[#S.momentumEvents + 1] = { t = t, minute = minute, symbol = e.symbol, tag = e.tag, side = side, text = label }
    end

    -- Returns "PLAYER NAME (TEAM NAME)" for a player ID on the given team.
    function cpoll.playerLabel(id, teamId)
        return string.format("%s (%s)", names[id] or "?", teamName(teamId))
    end

    -- Appends one line to match.log.
    function cpoll.writeLine(ctx, line)
        local path = outputPath(ctx, matchPrefix() .. "match.log")
        local f = io.open(path, "at")
        if not f then
            log("cannot write " .. path)
            return
        end
        f:write(line, "\n")
        f:close()
    end

    function cpoll.writeEvent(ctx, minute, eventType, label)
        cpoll.writeLine(ctx, string.format("%d\t%s\t%s", minute, eventType, label))
    end

    -- Returns on, off, team, keeper, totals and shootout per player ID, or nil if the block no longer holds its roster; sets side.onPitch to playing position per on-pitch slot.
    function cpoll.sampleBlock(side, lo, hi)
        if not readable(side.base, TEAM_SIZE * STRIDE) then return nil end
        local seen, out, onPitch = {}, {}, {}
        for i = 0, TEAM_SIZE - 1 do
            local slot = side.base + i * STRIDE
            local id = memory.unpack("u32", memory.read(slot + ID_OFFSET, 4))
            seen[id] = (seen[id] or 0) + 1
            local on, off = memory.read(slot + SLOT_STATE_OFFSET, 2):byte(1, 2) -- minute on, then minute off
            if on ~= EMPTY_SLOT then
                local pos = memory.read(slot + PLAYING_POS_OFFSET, 1):byte(1) -- 13 is the bench
                if pos <= 12 then onPitch[i] = pos end
                local totals, shootout = cpoll.readEvents(slot, id, lo, hi, S.pollLevel == POLL_EVENT)
                out[id] = { on = on, off = off, teamId = side.teamId, keeper = pos == 0, totals = totals, shootout = shootout }
            end
        end
        for id, n in pairs(side.need) do
            if (seen[id] or 0) < n then return nil end
        end
        side.onPitch = onPitch
        return out
    end

    -- Sub-ins have minute-in > 0; sub-outs have minute-off frozen 2+ minutes behind the clock, no red card and at most one yellow.
    local function pendingSubs(out, clockMinute)
        local ins, outs = {}, {}
        for id, sample in pairs(out) do
            local state = cpoll.logged[id] or {}
            if sample.on > 0 and not state.on then ins[#ins + 1] = { id = id, minute = sample.on } end
            if clockMinute - sample.off >= 2 and not state.off and sample.totals[0x830] == 0 and sample.totals[0x80C] <= 1 then outs[#outs + 1] = { id = id, minute = sample.off } end
        end
        local byMinute = function(a, b) return a.minute < b.minute end
        table.sort(ins, byMinute)
        table.sort(outs, byMinute)
        return ins, outs
    end

    -- Pairs each unpaired sub-in with a frozen sub-out; both are logged at the sub-in minute.
    local function flushSubs(ctx, out, clockMinute)
        local ins, outs = pendingSubs(out, clockMinute)
        for _, inRec in ipairs(ins) do
            local idx
            for i, outRec in ipairs(outs) do
                if outRec.id ~= inRec.id then
                    idx = i
                    break
                end
            end
            if not idx then return end
            local outRec = table.remove(outs, idx)
            cpoll.writeEvent(ctx, inRec.minute, "sub on", cpoll.playerLabel(inRec.id, out[inRec.id].teamId))
            cpoll.writeEvent(ctx, inRec.minute, "sub off", cpoll.playerLabel(outRec.id, out[outRec.id].teamId))
            addMatchJsonEvent(inRec.minute, "sub in", inRec.id, out[inRec.id].teamId)
            addMatchJsonEvent(inRec.minute, "sub off", outRec.id, out[outRec.id].teamId)
            cpoll.logged[inRec.id] = cpoll.logged[inRec.id] or {}
            cpoll.logged[inRec.id].on = true
            cpoll.logged[outRec.id] = cpoll.logged[outRec.id] or {}
            cpoll.logged[outRec.id].off = true
        end
    end

    -- A rise in shots attempted or shots from inside the box starts a kick; goals and shots on target set its outcome.
    function cpoll.recordPenalties(samples)
        local shot, scored, onTarget
        for id, sample in pairs(samples) do
            local before = cpoll.counts[id]
            if before then
                local s, b = sample.shootout, before.shootout
                if s[0xE0] > b[0xE0] or s[0x2B4] > b[0x2B4] then shot = shot or id end
                if s[0x8] > b[0x8] then scored = scored or id end
                if s[0x26C] > b[0x26C] then onTarget = onTarget or id end
            end
        end
        if not (shot or scored or onTarget) then return end
        local goal = scored ~= nil
        local kept = not goal and onTarget ~= nil
        local pending = cpoll.pendingKick
        if pending and S.penalties[#S.penalties] ~= pending then pending = nil end
        if pending and not shot then
            pending.is_goal, pending.is_saved, pending.is_off_target = goal, kept, not goal and not kept
            return
        end
        local takerId = shot or scored or onTarget
        local keeperId
        for otherId, other in pairs(samples) do
            if other.keeper and other.teamId ~= samples[takerId].teamId then keeperId = otherId end
        end
        local taker, keeper = samples[takerId], keeperId and samples[keeperId]
        local kick = {
            taker = names[takerId] or "?", takerID = takerId, taker_team_ID = taker.teamId,
            keeper = keeper and (names[keeperId] or "?") or JSON_NULL,
            keeperID = keeperId or JSON_NULL, keeper_team_ID = keeper and keeper.teamId or JSON_NULL,
            is_goal = goal, is_saved = kept, is_off_target = not goal and not kept,
        }
        S.penalties[#S.penalties + 1] = kick
        cpoll.pendingKick = kick
    end

    function cpoll.sample(ctx)
        if not cpoll.monitor then return end
        local clock = match and match.stats and match.stats()
        if not clock then return end
        -- Outside regular play (penalties) every block is read.
        local lo, hi = 1, PERIODS
        if PERIOD_START[clock.period] then lo, hi = clockBlocks(clock.clock_minutes * 60 + clock.clock_seconds) end
        local secs = timelineSeconds(clock.period, clock.clock_minutes * 60 + clock.clock_seconds)
        local sides, samples = {}, {}
        for i, side in ipairs(cpoll.monitor) do
            local out = cpoll.sampleBlock(side, lo, hi)
            if not out then return end
            sides[i] = out
            for id, sample in pairs(out) do samples[id] = sample end
        end
        cpoll.logged = cpoll.logged or {}
        for _, out in ipairs(sides) do flushSubs(ctx, out, clock.clock_minutes) end
        -- The shootout starts once the clock reaches 90:00 or the clock stops (penalties).
        if not S.shootoutStarted and (not PERIOD_START[clock.period] or clock.clock_minutes * 60 + clock.clock_seconds >= PERIOD_END[2]) then S.shootoutStarted = true end
        if S.shootoutStarted and cpoll.counts then cpoll.recordPenalties(samples) end
        if cpoll.counts then
            local minute = clock.clock_minutes + (clock.clock_seconds > 0 and 1 or 0)
            local t = secs and secs / 60 or axisMinutes()
            local events, assists, penaltyAttempts, penaltyGoals = {}, {}, {}, {}
            for id, sample in pairs(samples) do
                local before = cpoll.counts[id]
                if before then
                    local assistDelta = sample.totals[0x98] - before.totals[0x98]
                    for _ = 1, assistDelta do
                        assists[#assists + 1] = { id = id, teamId = sample.teamId }
                    end
                    local shootoutAttempts = sample.shootout[0x2FC] - before.shootout[0x2FC]
                    local attempts = sample.totals[0x2FC] - before.totals[0x2FC] - shootoutAttempts
                    local scored = sample.totals[0x74] - before.totals[0x74] - (sample.shootout[0x74] - before.shootout[0x74])
                    if attempts > 0 then penaltyAttempts[id] = { count = attempts, teamId = sample.teamId } end
                    if scored > 0 then penaltyGoals[id] = scored end
                    for _, e in ipairs(cpoll.EVENT_STATS) do
                        local delta = sample.totals[e.off] - before.totals[e.off]
                        local shootoutDelta = sample.shootout[e.off] - before.shootout[e.off]
                        for n = 1, delta do
                            events[#events + 1] = { stat = e, id = id, teamId = sample.teamId, shootout = n <= shootoutDelta }
                        end
                    end
                end
            end
            local keepers = {}
            for id, sample in pairs(samples) do
                local before = cpoll.counts[id]
                if before and sample.keeper then
                    keepers[#keepers + 1] = { id = id, teamId = sample.teamId, saves = sample.totals[0x12BC] - before.totals[0x12BC] }
                end
            end
            for shooterId, attempt in pairs(penaltyAttempts) do
                if not penaltyGoals[shooterId] then
                    for _ = 1, attempt.count do
                        for _, keeper in ipairs(keepers) do
                            if keeper.saves > 0 and keeper.teamId ~= attempt.teamId then
                                keeper.saves = keeper.saves - 1
                                cpoll.penaltySaves[keeper.id] = (cpoll.penaltySaves[keeper.id] or 0) + 1
                                break
                            end
                        end
                    end
                end
            end
            for _, assist in ipairs(assists) do addMatchJsonAssist(minute, assist.id, assist.teamId) end
            local penaltySuccesses = {}
            for id, attempt in pairs(penaltyAttempts) do
                penaltySuccesses[id] = math.min(attempt.count, penaltyGoals[id] or 0)
            end
            for _, shootout in ipairs({ false, true }) do
                for _, event in ipairs(events) do
                    if event.shootout == shootout then
                        if shootout and not cpoll.shootoutLogged then
                            cpoll.writeLine(ctx, "Penalty shootout")
                            cpoll.shootoutLogged = true
                        end
                        local label = cpoll.playerLabel(event.id, event.teamId)
                        cpoll.writeEvent(ctx, minute, event.stat.event, label)
                        cpoll.recordMomentumEvent(t, minute, event.stat, event.teamId, label)
                        if not event.shootout and (event.stat.off == 0x8 or event.stat.off == 0x2C) then
                            local isPenalty = event.stat.off == 0x8 and (penaltySuccesses[event.id] or 0) > 0
                            if isPenalty then penaltySuccesses[event.id] = penaltySuccesses[event.id] - 1 end
                            addMatchJsonGoal(minute, event.id, event.teamId, event.stat.off == 0x2C, isPenalty)
                        elseif event.stat.off == 0x80C or event.stat.off == 0x830 then
                            addMatchJsonCard(minute, event.stat.event, event.id, event.teamId)
                        end
                    end
                end
            end
            for id, attempt in pairs(penaltyAttempts) do
                local failed = attempt.count - math.min(attempt.count, penaltyGoals[id] or 0)
                for _ = 1, failed do
                    addMatchJsonEvent(minute, "penalty failed", id, attempt.teamId)
                end
            end
        end
        if S.pollLevel == POLL_EVENT and cpoll.counts and secs and cpoll.lastT then
            local dh, da = 0, 0
            for id, sample in pairs(samples) do
                local before = cpoll.counts[id]
                if before then
                    local d = 0
                    for _, off in ipairs(POSS_OFFS) do d = d + sample.totals[off] - before.totals[off] end
                    if sample.teamId == S.homeId then dh = dh + d else da = da + d end
                end
            end
            creditPossession(dh, da, secs - cpoll.lastT, clock.period)
        end
        cpoll.lastT = secs
        cpoll.counts = samples
    end

    function cpoll.tick(ctx)
        if S.pollLevel < POLL_EVENT then return end
        local stats = match and match.stats and match.stats()
        if stats and PERIOD_START[stats.period] then
            local clock = stats.clock_minutes * 60 + stats.clock_seconds
            if not cpoll.nextAt or stats.period ~= cpoll.period or clock < cpoll.clock then
                cpoll.nextAt = nextSample(clock)
            end
            cpoll.period, cpoll.clock = stats.period, clock
            if clock < cpoll.nextAt then return end
            cpoll.nextAt = nextSample(clock)
        else
            -- the clock does not run in penalties, so those are sampled on frames
            cpoll.frames = cpoll.frames + 1
            if cpoll.frames < SAMPLE_FRAMES then return end
            cpoll.frames = 0
        end
        cpoll.sample(ctx)
    end
end

-- ---------- Frame and module entry points ----------
-- Runs every frame: momentum and match event sampling are core.
function m.frame(ctx)
    scanStep()
    trackPeriod()
    autoSearch(ctx)
    momentumTick(ctx)
    cpoll.tick(ctx)
end

function m.init(ctx)
    readSettings(ctx)
    saveSettings(ctx)
    ctx.register("livecpk_data_ready", m.data_ready)
    ctx.register("set_teams", m.set_teams)
    ctx.register("overlay_on", m.overlay_on)
    ctx.register("key_down", m.key_down)
    ctx.register("show", m.show)
    ctx.register("hide", m.hide)
    ctx.register("get_stadium_name", m.get_stadium_name)
    ctx.register("display_frame", m.frame)
end

return m
