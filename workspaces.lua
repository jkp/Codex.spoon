-- workspaces.lua — virtual workspaces via off-screen window parking
--
-- Each workspace is a separate horizontal scrolling strip managed by Codex.
-- Only the active workspace's windows are tiled on-screen. Inactive workspace
-- windows are parked off-screen (AeroSpace-style). Codex's event handler
-- ignores parked windows via State.isHidden().

local Spaces <const> = hs.spaces
local Screen <const> = hs.screen
local Timer <const> = hs.timer
local Window <const> = hs.window
local WindowFilter <const> = hs.window.filter

local Workspaces = {}

-- Spoon reference (set by init)
local codex = nil

-- Data structures
local ws_windows = {}    -- name -> { [window_id] = true }
local win_ws = {}        -- window_id -> workspace name
local win_pid = {}       -- window_id -> pid (cached to avoid AX lookups)
local ws_snapshots = {}  -- name -> Codex snapshot (window_list + x_positions)
local ws_frames = {}     -- window_id -> saved {x, y, w, h} frame
local ws_focused = {}    -- name -> last focused window id
local current = nil      -- active workspace name
local switching = false  -- re-entrancy guard for switchTo
local focus_timer = nil  -- debounce timer for onWindowFocused
local app_rules = {}     -- appName -> workspace name
local title_rules = {}   -- ordered list of { pattern=string, workspace=string }
local screen_changed = false  -- set by screen watcher, forces retile on next switch
local ws_pending = {}         -- name -> { {id=number, win=window_ref}, ... }
local screen_watcher = nil    -- hs.screen.watcher instance
local ws_layout = {}    -- name -> "scrolling" | "unmanaged"
local ws_columns = {}   -- name -> ordered list of jump categories (e.g., {"browser","terminal"})
local ws_names = {}     -- ordered list of workspace names (for prev/next cycling)
local ws_filter = nil    -- separate window filter for workspace lifecycle hooks
local toggle_back = false -- when true, pressing the same switch/jump key toggles back
local focus_follows = {} -- appName -> true (apps that trigger workspace switch on focus)
local jump_targets = {}  -- category -> { workspace -> appName | {app,title,launch} }
local jump_window = {}   -- "category:workspace" -> window ref (lazy-validated cache)
local prev_jump = nil    -- { workspace = name, window_id = id } for toggle-jump
local mark = nil         -- { workspace, window_id } — user-set anchor
local mark_return = nil  -- { workspace, window_id } — auto-saved on jump-to-mark
local saved_ws = {}      -- window_id -> { ws, pid, col, row } persisted by the previous load

---hs.settings key for persisting workspace membership, order and the active workspace
local PersistKey <const> = "Codex_workspaces"

---user callback, called with workspace name after switching
---@type fun(name: string)|nil
Workspaces.onSwitch = nil

---initialize workspaces module with reference to the Codex spoon
---@param spoon table Codex spoon instance
function Workspaces.init(spoon)
    codex = spoon
end

---strip invisible Unicode characters (LRM, RLM, ZWS, ZWNJ, ZWJ, BOM)
---macOS Catalyst/iOS apps embed these in their app names
---@param s string
---@return string
local function stripInvisible(s)
    if not s then return s end
    return s:gsub("\xe2\x80[\x8b-\x8f]", ""):gsub("\xef\xbb\xbf", "")
end

---saved entry for a window from the previous load, if it still applies
---@param win userdata hs.window
---@return table|nil
local function _savedEntry(win)
    local s = saved_ws[win:id()]
    if not s or not ws_windows[s.ws] then return nil end
    -- window ids are reused after a reboot; only trust the same process
    local app = win:application()
    if not app or app:pid() ~= s.pid then return nil end
    return s
end

---resolve the workspace for a window: where it was before reload, then title rules, then app rules
---@param win userdata hs.window
---@return string|nil workspace name, or nil to use default
local function resolveWorkspace(win)
    local saved = _savedEntry(win)
    if saved then return saved.ws end
    local title = win:title()
    if title then
        for _, rule in ipairs(title_rules) do
            if title:match(rule.pattern) then return rule.workspace end
        end
    end
    local app = win:application()
    if app then return app_rules[stripInvisible(app:title())] end
    return nil
end

---park coordinates at the bottom-right corner of the visible screen
---window top-left lands at the corner so the rest hangs off-screen,
---but macOS doesn't clamp because top-left is technically on-screen (by 1px).
---this is exactly how AeroSpace hides windows.
---@return number, number x, y
local function parkCoords()
    local screen = Screen.mainScreen()
    if not screen then return 9999, 9999 end
    local sf = screen:frame()
    return sf.x2 - 1, sf.y2 - 1
end

---remove a window from a stored snapshot (for cleanup on window destruction)
---@param name string workspace name
---@param dead_id number window id to remove
local function removeFromSnapshot(name, dead_id)
    local snap = ws_snapshots[name]
    if not snap or not snap.window_list then return end

    -- Walk the snapshot's window_list and remove the dead window
    for col = #snap.window_list, 1, -1 do
        local rows = snap.window_list[col]
        for row = #rows, 1, -1 do
            local win = rows[row]
            if win and win.id and win:id() == dead_id then
                table.remove(rows, row)
            end
        end
        if #rows == 0 then table.remove(snap.window_list, col) end
    end

    -- Remove from x_positions
    if snap.x_positions then
        snap.x_positions[dead_id] = nil
    end
end

---validate a snapshot, removing any stale window references
---checks against ws_windows tracking (no AX calls) instead of Window.get()
---@param snap table|nil snapshot to validate
---@param ws_name string workspace name to validate against
---@return table|nil cleaned snapshot
local function validateSnapshot(snap, ws_name)
    if not snap or not snap.window_list then return snap end

    local tracked = ws_windows[ws_name] or {}

    for col = #snap.window_list, 1, -1 do
        local rows = snap.window_list[col]
        for row = #rows, 1, -1 do
            local win = rows[row]
            local id = win and win.id and win:id()
            if not id or not tracked[id] then
                table.remove(rows, row)
                if id and snap.x_positions then
                    snap.x_positions[id] = nil
                end
            end
        end
        if #rows == 0 then table.remove(snap.window_list, col) end
    end

    return snap
end

---capture current position as jump point (workspace + focused window)
local function saveJumpPoint()
    local focused = Window.focusedWindow()
    if not focused then return end
    local id = focused:id()
    if not id then return end
    prev_jump = { workspace = current, window_id = id }
end

---remove a window id from ws_pending for a workspace, cleaning up empty tables
---@param ws string workspace name
---@param id number window id to remove
local function _removePendingEntry(ws, id)
    if not ws_pending[ws] then return end
    local p = ws_pending[ws]
    for i = #p, 1, -1 do
        if p[i].id == id then table.remove(p, i) end
    end
    if #p == 0 then ws_pending[ws] = nil end
end

---check if a window matches a jump target entry
---@param win userdata hs.window
---@param target string|table jump target (app name string or {app, title} table)
---@return boolean
local function _matchesTarget(win, target)
    if type(target) == "string" then
        local app = win:application()
        if not app then return false end
        return stripInvisible(app:title()) == target
    end
    if type(target) == "table" and target.title then
        local title = win:title()
        if title and title:match(target.title) then return true end
    elseif type(target) == "table" and target.app then
        local app = win:application()
        if not app then return false end
        return stripInvisible(app:title()) == target.app
    end
    return false
end

---reorder columns to match the workspace's column spec
---matched columns come first (in spec order), then remaining columns in original order
---@param window_list table array of columns (each column is an array of window refs)
---@param workspace_name string workspace name
---@return table reordered window_list
local function _reorderColumns(window_list, workspace_name)
    local columns = ws_columns[workspace_name]
    if not columns or #columns == 0 then return window_list end

    local result = {}
    local used = {}  -- set of original column indices already placed

    -- For each category in the spec, find the first matching column
    for _, category in ipairs(columns) do
        local targets = jump_targets[category]
        local target = targets and targets[workspace_name]
        if target then
            for col_idx, col in ipairs(window_list) do
                if not used[col_idx] then
                    -- Check if any window in this column matches the target
                    for _, win in ipairs(col) do
                        if _matchesTarget(win, target) then
                            result[#result + 1] = col
                            used[col_idx] = true
                            break
                        end
                    end
                    if used[col_idx] then break end
                end
            end
        end
    end

    -- Append remaining columns in original order
    for col_idx, col in ipairs(window_list) do
        if not used[col_idx] then
            result[#result + 1] = col
        end
    end

    return result
end

---put windows back in the columns and rows they held before reload;
---windows with no saved position keep their columns, after the restored ones
---@param window_list table|nil array of columns
---@return table|nil reordered window_list
local function _applySavedOrder(window_list)
    if not window_list then return window_list end
    local by_col, cols, rest = {}, {}, {}
    for _, col in ipairs(window_list) do
        local leftover = {}
        for _, win in ipairs(col) do
            local s = _savedEntry(win)
            if s and s.col and s.ws == win_ws[win:id()] then
                if not by_col[s.col] then by_col[s.col] = {}; cols[#cols + 1] = s.col end
                table.insert(by_col[s.col], { win = win, row = s.row or 0 })
            else
                leftover[#leftover + 1] = win
            end
        end
        if #leftover > 0 then rest[#rest + 1] = leftover end
    end
    table.sort(cols)
    local result = {}
    for _, c in ipairs(cols) do
        table.sort(by_col[c], function(a, b) return a.row < b.row end)
        local column = {}
        for _, e in ipairs(by_col[c]) do column[#column + 1] = e.win end
        result[#result + 1] = column
    end
    for _, column in ipairs(rest) do result[#result + 1] = column end
    return result
end

---record a window as pending insertion into its workspace's tiling state.
---Snapshots only cover windows that were tiled when the snapshot was taken, so
---a window parked before it was ever tiled is invisible to the restore path.
---@param id number window id
---@param win userdata hs.window ref
local function _recordPending(id, win)
    local ws = win_ws[id]
    if not ws then return end
    ws_pending[ws] = ws_pending[ws] or {}
    local p = ws_pending[ws]
    for i = #p, 1, -1 do
        if p[i].id == id then table.remove(p, i) end
    end
    p[#p + 1] = { id = id, win = win }
end

---park a single window off-screen: mark hidden, stop watcher, save frame, move
---@param id number window id
---@param win userdata hs.window ref (used to read frame)
local function _parkWindow(id, win)
    _recordPending(id, win)
    codex.state.setHidden(id, true)
    codex.state.uiWatcherStop(id)
    ws_frames[id] = win:frame()
    local park_x, park_y = parkCoords()
    codex.transport.moveWindows({
        { id = id, pid = win_pid[id], x = park_x, y = park_y, w = 0, h = 0 }
    })
end

---find adjacent window in tiling order (neighbor to focus after removing a window)
---@param space number macOS space id
---@param idx table { col, row } index of the window being removed
---@return userdata|nil neighbor window ref
local function _findNeighbor(space, idx)
    local col_wins = codex.state.windowList(space, idx.col)
    local neighbor = nil
    if col_wins then
        -- Try same column, adjacent row
        neighbor = codex.state.windowList(space, idx.col, idx.row - 1)
            or codex.state.windowList(space, idx.col, idx.row + 1)
    end
    if not neighbor then
        -- Try adjacent column
        local prev_col = codex.state.windowList(space, idx.col - 1)
        local next_col = codex.state.windowList(space, idx.col + 1)
        if prev_col then neighbor = prev_col[1] end
        if not neighbor and next_col then neighbor = next_col[1] end
    end
    return neighbor
end

---park non-current workspace windows during initial setup
---called synchronously from setup() after window filter is created
local function _initialPark()
    local screen = Screen.mainScreen()
    if not screen then switching = false; return end
    local space = Spaces.activeSpaces()[screen:getUUID()]
    if not space then switching = false; return end

    -- Ensure all windows are in the tiling state with correct on-screen
    -- frames. On reload, the window filter's async event delivery may not
    -- have completed yet — refreshWindows does the same work synchronously.
    codex.windows.refreshWindows()

    -- Ensure all visible windows are assigned to a workspace. The ws_filter
    -- subscription may not have fired for windows that were already visible
    -- at startup (especially after hs.reload with the deactivated bug).
    -- Only assign here — don't call onWindowCreated which would park windows
    -- before _initialPark can build snapshots from the tiling state.
    for _, win in ipairs(codex.window_filter:getWindows()) do
        local id = win:id()
        if id and not win_ws[id] then
            local app = win:application()
            if app then win_pid[id] = app:pid() end
            local wsName = resolveWorkspace(win) or current
            ws_windows[wsName] = ws_windows[wsName] or {}
            ws_windows[wsName][id] = true
            win_ws[id] = wsName
            if ws_layout[wsName] == "unmanaged" then
                codex.state.is_floating[id] = true
            end
        end
    end

    local park_x, park_y = parkCoords()

    -- Pause events to avoid per-window retiling
    codex.events.paused = true

    -- Build snapshots for non-current workspaces before removing their windows.
    -- All windows share one macOS space, so partition the tiling state by workspace.
    local full_snap = codex.state.snapshotSpace(space)
    if full_snap and full_snap.window_list then
        for _, col in ipairs(full_snap.window_list) do
            local by_ws = {}
            for _, win in ipairs(col) do
                local ws = win_ws[win:id()]
                if ws and ws ~= current then
                    by_ws[ws] = by_ws[ws] or {}
                    by_ws[ws][#by_ws[ws] + 1] = win
                end
            end
            for ws, wins in pairs(by_ws) do
                ws_snapshots[ws] = ws_snapshots[ws] or { window_list = {}, x_positions = {} }
                ws_snapshots[ws].window_list[#ws_snapshots[ws].window_list + 1] = wins
            end
        end
        if full_snap.x_positions then
            for _, snap in pairs(ws_snapshots) do
                for _, col in ipairs(snap.window_list) do
                    for _, win in ipairs(col) do
                        local x = full_snap.x_positions[win:id()]
                        if x then snap.x_positions[win:id()] = x end
                    end
                end
            end
        end
    end

    -- Reorder non-current workspace snapshots to match column specs
    for ws_name, snap in pairs(ws_snapshots) do
        if snap.window_list then
            snap.window_list = _applySavedOrder(_reorderColumns(snap.window_list, ws_name))
        end
    end

    -- Build id→ref lookup from filter (Window.get calls allWindows internally
    -- and can fail during hs.reload when AX hasn't caught up yet)
    local all_wins = codex.window_filter:getWindows()
    local win_by_id = {}
    for _, w in ipairs(all_wins) do
        local wid = w:id()
        if wid then win_by_id[wid] = w end
    end

    -- Remove non-current workspace windows from tiling and collect park ops
    -- (batched into one moveWindows call for initial setup performance)
    local park_ops = {}
    for name, ids in pairs(ws_windows) do
        if name ~= current then
            for id in pairs(ids) do
                local win = win_by_id[id]
                if win then
                    codex.windows.removeWindow(win, true)
                    codex.state.setHidden(id, true)
                    codex.state.uiWatcherStop(id)
                    ws_frames[id] = win:frame()
                    park_ops[#park_ops + 1] = {
                        id = id, pid = win_pid[id],
                        x = park_x, y = park_y, w = 0, h = 0,
                    }
                end
            end
        end
    end

    codex.transport.moveWindows(park_ops)

    -- Snapshot current workspace (which now only has current ws windows)
    ws_snapshots[current] = codex.state.snapshotSpace(space)

    codex.events.paused = false
    codex:tileSpace(space)

    -- Reorder current workspace columns to match spec and saved order, then retile
    local snap = codex.state.snapshotSpace(space)
    if snap and snap.window_list and #snap.window_list > 0 then
        snap.window_list = _applySavedOrder(_reorderColumns(snap.window_list, current))
        codex.state.restoreSpace(space, snap)
        codex:tileSpace(space)
    end

    switching = false
end

---expand app-centric config into internal tables
---@param apps table appName -> config | config[]
local function _expandApps(apps)
    for appName, config in pairs(apps) do
        -- Normalize: single config → iterate once, array → iterate each
        local entries = config
        if not config[1] then entries = { config } end

        for _, entry in ipairs(entries) do
            if entry.title then
                title_rules[#title_rules + 1] = {
                    pattern = entry.title,
                    workspace = entry.workspace,
                }
            else
                app_rules[appName] = entry.workspace
            end

            if entry.jump then
                jump_targets[entry.jump] = jump_targets[entry.jump] or {}
                if entry.title or entry.launch or entry.autoLaunch then
                    jump_targets[entry.jump][entry.workspace] = {
                        app = appName,
                        title = entry.title,
                        launch = entry.launch,
                        autoLaunch = entry.autoLaunch or false,
                    }
                else
                    jump_targets[entry.jump][entry.workspace] = appName
                end
            end

            if entry.focusFollows then
                focus_follows[appName] = true
            end
        end
    end
end

---initialize workspaces
---@param opts table { workspaces=string[], apps=table } or legacy { appRules=table, ... }
function Workspaces.setup(opts)
    local names_raw = opts.workspaces or {}
    toggle_back = opts.toggleBack or false

    -- Parse workspace list: string → scrolling, table → use .layout + .columns
    local names = {}
    for _, entry in ipairs(names_raw) do
        if type(entry) == "string" then
            names[#names + 1] = entry
            ws_layout[entry] = "scrolling"
        else
            names[#names + 1] = entry.name
            ws_layout[entry.name] = entry.layout or "scrolling"
            if entry.columns then
                ws_columns[entry.name] = entry.columns
            end
        end
    end

    ws_names = names

    -- App-centric config vs legacy
    if opts.apps then
        _expandApps(opts.apps)
    else
        -- Legacy format
        local rules = opts.appRules or {}
        title_rules = opts.titleRules or {}
        jump_targets = opts.jumpTargets or {}
        for appName, wsName in pairs(rules) do
            app_rules[appName] = wsName
        end
        for _, appName in ipairs(opts.focusFollows or {}) do
            focus_follows[appName] = true
        end
    end

    for _, name in ipairs(names) do
        ws_windows[name] = {}
    end

    -- Pick up where the previous load left off (see Workspaces.persist)
    local saved = hs.settings.get(PersistKey)
    saved_ws = {}
    if type(saved) == "table" then
        for _, e in ipairs(saved.windows or {}) do
            if e.id and e.pid and e.ws then saved_ws[e.id] = e end
        end
    end
    current = (type(saved) == "table" and ws_windows[saved.current] and saved.current) or names[1]

    local previous_shutdown = hs.shutdownCallback
    hs.shutdownCallback = function()
        Workspaces.persist()
        if previous_shutdown then previous_shutdown() end
    end

    -- Block focus-triggered workspace switches during setup
    switching = true

    -- Assign existing windows to workspaces based on title/app rules
    local all_windows = codex.window_filter:getWindows()
    for _, win in ipairs(all_windows) do
        local id = win:id()
        if id then
            local wsName = resolveWorkspace(win) or current
            ws_windows[wsName] = ws_windows[wsName] or {}
            ws_windows[wsName][id] = true
            win_ws[id] = wsName
            local app = win:application()
            if app then win_pid[id] = app:pid() end
            -- Cache jump target window refs
            local title = win:title()
            if title then
                for category, targets in pairs(jump_targets) do
                    local t = targets[wsName]
                    if type(t) == "table" and t.title and title:match(t.title) then
                        jump_window[category .. ":" .. wsName] = win
                    end
                end
            end
        end
    end

    -- Watch for screen geometry changes (resolution, display added/removed)
    screen_watcher = hs.screen.watcher.new(function()
        screen_changed = true
        codex.logger.d("screen geometry changed, re-parking hidden windows")
        -- Re-park all hidden windows at updated coordinates
        local park_x, park_y = parkCoords()
        local ops = {}
        for id, ws in pairs(win_ws) do
            if codex.state.isHidden(id) and ws ~= current then
                local pid = win_pid[id]
                if pid then
                    ops[#ops + 1] = { id = id, pid = pid, x = park_x, y = park_y, w = 0, h = 0 }
                end
            end
        end
        if #ops > 0 then
            codex.transport.moveWindowsAsync(ops)
        end
    end)
    screen_watcher:start()

    -- Window lifecycle hooks (separate filter to avoid double-firing with Codex's)
    ws_filter = WindowFilter.new():setDefaultFilter()
    ws_filter:subscribe(WindowFilter.windowVisible, function(win) Workspaces.onWindowCreated(win) end)
    ws_filter:subscribe(WindowFilter.windowDestroyed, function(win) Workspaces.onWindowDestroyed(win) end)
    ws_filter:subscribe(WindowFilter.windowFocused, function(win) Workspaces.onWindowFocused(win) end)

    -- Park non-current workspace windows synchronously (was Timer.doAfter(1.0))
    _initialPark()

    -- Auto-launch missing apps that have autoLaunch=true
    local all_wins = codex.window_filter:getWindows()
    local wins_by_id = {}
    for _, w in ipairs(all_wins) do
        local wid = w:id()
        if wid then wins_by_id[wid] = w end
    end
    for category, targets in pairs(jump_targets) do
        for wsName, target in pairs(targets) do
            if type(target) == "table" and target.autoLaunch then
                local found = false
                for id in pairs(ws_windows[wsName] or {}) do
                    local w = wins_by_id[id]
                    if w and _matchesTarget(w, target) then
                        found = true
                        break
                    end
                end
                if not found then
                    codex.logger.df("autoLaunch: launching %s for %s/%s", category, wsName, target.app)
                    if target.launch then
                        hs.task.new(target.launch[1], nil,
                            table.move(target.launch, 2, #target.launch, 1, {})):start()
                    else
                        hs.application.launchOrFocus(target.app)
                    end
                end
            end
        end
    end
end

---build restore and park move operations for a workspace switch
---@param old string source workspace name
---@param name string target workspace name
---@param park_x number park X coordinate
---@param park_y number park Y coordinate
---@return table restore_ops, table park_ops
local function _buildMoveOps(old, name, park_x, park_y)
    local restore_ops = {}
    for id in pairs(ws_windows[name] or {}) do
        local f = ws_frames[id]
        if f then
            restore_ops[#restore_ops + 1] = {
                id = id, pid = win_pid[id],
                x = f.x, y = f.y, w = f.w, h = f.h,
            }
            ws_frames[id] = nil
        end
    end
    local park_ops = {}
    for id in pairs(ws_windows[old] or {}) do
        park_ops[#park_ops + 1] = {
            id = id, pid = win_pid[id],
            x = park_x, y = park_y, w = 0, h = 0,
        }
    end
    return restore_ops, park_ops
end

---restore workspace state: validate snapshot, restore tiling, process pending windows
---@param name string workspace name
---@param space number macOS space id
---@return table|nil snap, table|nil pending, boolean did_tile
local function _restoreWorkspace(name, space)
    local snap = validateSnapshot(ws_snapshots[name], name)

    if snap and snap.window_list and #snap.window_list > 0 then
        codex.state.restoreSpace(space, snap)
    else
        codex.state.restoreSpace(space, nil)
    end

    codex.state.ensureWatchers(space)

    -- Add pending windows (moved here while inactive) to tiling state
    local pending = ws_pending[name]
    ws_pending[name] = nil

    if pending then
        for _, entry in ipairs(pending) do
            -- pcall guards against stale userdata if window was destroyed
            -- without triggering the windowDestroyed event
            local ok, id = pcall(function() return entry.win:id() end)
            if ok and id == entry.id
                and ws_windows[name][entry.id]
                and not codex.state.is_floating[entry.id]
                and not codex.state.windowIndex(entry.win) then
                codex.windows.addWindow(entry.win)
            end
        end
    end

    -- Retile if needed
    local did_tile = false
    if not snap or not snap.window_list or #snap.window_list == 0
        or screen_changed or pending then
        codex.events.paused = false
        codex:tileSpace(space)
        -- Only do expensive refreshWindows for screen changes (legacy path)
        if screen_changed then
            codex.windows.refreshWindows()
        end
        screen_changed = false
        did_tile = true
    end

    return snap, pending, did_tile
end

---find the window to focus after switching workspaces
---@param name string workspace name
---@param snap table|nil validated snapshot
---@param pending table|nil pending window entries
---@param focus_id number|nil last-focused window id for this workspace
---@return userdata|nil window ref to focus
local function _findFocusTarget(name, snap, pending, focus_id)
    if ws_layout[name] == "unmanaged" then
        -- Unmanaged windows aren't in the snapshot (they're floating), so look them up directly.
        -- Try the last-focused window first, then fall back to any window on this workspace.
        local focus_win = nil
        if focus_id and ws_windows[name][focus_id] then
            focus_win = Window.get(focus_id)
        end
        if not focus_win then
            for id in pairs(ws_windows[name] or {}) do
                focus_win = Window.get(id)
                if focus_win then break end
            end
        end
        return focus_win
    end

    -- Build pending lookup for direct ref access (no Window.get needed)
    local pending_wins = {}
    if pending then
        for _, entry in ipairs(pending) do
            pending_wins[entry.id] = entry.win
        end
    end

    if pending_wins[focus_id] then
        -- Moved window: use stored ref directly (no AX call)
        return pending_wins[focus_id]
    end

    if snap and snap.window_list then
        local fallback = nil
        for _, col in ipairs(snap.window_list) do
            for _, win in ipairs(col) do
                if win and win.id then
                    local id = win:id()
                    if id == focus_id then return win end
                    if not fallback then fallback = win end
                end
            end
        end
        return fallback
    end

    return nil
end

---internal workspace switch (no jump tracking)
---@param name string workspace to switch to
local function _doSwitch(name)
    if not ws_windows[name] or name == current or switching then return end
    switching = true

    local t0 = hs.timer.absoluteTime()

    local screen = Screen.mainScreen()
    if not screen then switching = false; return end
    local space = Spaces.activeSpaces()[screen:getUUID()]
    if not space then switching = false; return end

    local park_x, park_y = parkCoords()

    -- Pause events for atomic switch
    codex.events.paused = true

    local old = current
    current = name

    -- 1. Save last focused window for old workspace
    local focused = Window.focusedWindow()
    if focused and focused:id() then
        local fid = focused:id()
        local fapp = focused:application()
        local fname = fapp and fapp:title() or "?"
        local belongs = win_ws[fid] == old
        if belongs then
            ws_focused[old] = fid
            codex.logger.i("focus-save: %s -> %d (%s)", old, fid, fname)
        else
            codex.logger.i("focus-save: SKIP %s — focused window %d (%s) belongs to %s, keeping ws_focused=%s",
                old, fid, fname, tostring(win_ws[fid]), tostring(ws_focused[old]))
        end
    else
        codex.logger.i("focus-save: %s — no focused window, keeping ws_focused=%s", old, tostring(ws_focused[old]))
    end

    -- 2. Stop UI watchers for old workspace windows
    for id in pairs(ws_windows[old] or {}) do
        codex.state.uiWatcherStop(id)
    end

    -- 3. Save current window frames (parallel via winmove read_only)
    local read_ops = {}
    for id in pairs(ws_windows[old] or {}) do
        if win_pid[id] then
            read_ops[#read_ops + 1] = { id = id, pid = win_pid[id] }
        end
    end
    local read_frames = codex.transport.readFrames(read_ops)
    for wid, frame in pairs(read_frames) do
        ws_frames[wid] = frame
    end

    -- 4. Snapshot state for old workspace
    ws_snapshots[old] = codex.state.snapshotSpace(space)

    -- 5. Update hidden state
    for id in pairs(ws_windows[name] or {}) do
        codex.state.setHidden(id, nil)
    end
    for id in pairs(ws_windows[old] or {}) do
        codex.state.setHidden(id, true)
    end

    local t_prep = hs.timer.absoluteTime()

    -- 6. Build and execute move operations
    local restore_ops, park_ops = _buildMoveOps(old, name, park_x, park_y)
    codex.transport.moveWindows(restore_ops)

    local t_move = hs.timer.absoluteTime()

    codex.transport.moveWindowsAsync(park_ops)

    local t_async = hs.timer.absoluteTime()

    -- 7. Ensure all unmanaged workspace windows are floating
    if ws_layout[name] == "unmanaged" then
        for id in pairs(ws_windows[name] or {}) do
            codex.state.is_floating[id] = true
        end
    end

    -- 8. Restore state, watchers, tileSpace — skip for unmanaged
    local snap, pending, did_tile
    local t_validate = hs.timer.absoluteTime()
    local t_watchers = t_validate
    local t_tile = t_validate

    if ws_layout[name] ~= "unmanaged" then
        snap, pending, did_tile = _restoreWorkspace(name, space)
        t_tile = hs.timer.absoluteTime()
    end

    -- 9. Focus last-focused window (while events still paused to prevent tileSpace cascade)
    local focus_win = _findFocusTarget(name, snap, pending, ws_focused[name])

    local t_lookup = hs.timer.absoluteTime()

    if focus_win then
        local rapp = focus_win:application()
        local rname = rapp and rapp:title() or "?"
        codex.logger.i("focus-restore: %s -> %d (%s) [ws_focused=%s]",
            name, focus_win:id(), rname, tostring(ws_focused[name]))
        focus_win:focus()
    else
        codex.logger.i("focus-restore: %s — no target found [ws_focused=%s]", name, tostring(ws_focused[name]))
    end

    -- 10. Unpause events (keep paused on unmanaged) and clear switching guard
    if ws_layout[name] ~= "unmanaged" then
        codex.events.paused = false
    end
    switching = false

    -- 11. Notify via callback
    if Workspaces.onSwitch then Workspaces.onSwitch(name) end

    local t_end = hs.timer.absoluteTime()
    local function ms(a, b) return math.floor((b - a) / 1e6) end
    local tile_str = did_tile and "tile" or "skip"
    codex.logger.df("switchTo %s: prep=%dms restore=%dms validate=%dms %s=%dms lookup=%dms focus=%dms total=%dms ops=%d/%d",
        name, ms(t0, t_prep), ms(t_prep, t_move),
        ms(t_async, t_validate),
        tile_str, ms(t_validate, t_tile),
        ms(t_tile, t_lookup), ms(t_lookup, t_end),
        ms(t0, t_end), #restore_ops, #park_ops)
end

---switch to a workspace (saves jump point first)
---when toggle_back is enabled and already on target, switch to previous workspace
---@param name string workspace to switch to
function Workspaces.switchTo(name)
    if not ws_windows[name] or switching then return end
    if name == current then
        if not toggle_back or not prev_jump
            or prev_jump.workspace == current then return end
        _doSwitch(prev_jump.workspace)
        return
    end
    saveJumpPoint()
    _doSwitch(name)
end

---switch to the next workspace in order (wraps around)
function Workspaces.nextWorkspace()
    if #ws_names < 2 then return end
    for i, name in ipairs(ws_names) do
        if name == current then
            local target = ws_names[i % #ws_names + 1]
            Workspaces.switchTo(target)
            return
        end
    end
end

---switch to the previous workspace in order (wraps around)
function Workspaces.prevWorkspace()
    if #ws_names < 2 then return end
    for i, name in ipairs(ws_names) do
        if name == current then
            local target = ws_names[(i - 2) % #ws_names + 1]
            Workspaces.switchTo(target)
            return
        end
    end
end

---move the focused window to a different workspace
---@param name string target workspace
function Workspaces.moveWindowTo(name)
    codex.logger.df("moveWindowTo: %s", name)
    local win = Window.focusedWindow()
    if not win then codex.logger.d("moveWindowTo: no focused window"); return end
    if not ws_windows[name] then codex.logger.df("moveWindowTo: unknown workspace %s", name); return end
    local id = win:id()
    if not id then codex.logger.d("moveWindowTo: no window id"); return end

    local src = win_ws[id]
    codex.logger.df("moveWindowTo: window %d src=%s dst=%s", id, src or "untracked", name)
    if src == name then codex.logger.d("moveWindowTo: already on target"); return end

    -- Remove from source workspace
    if src and ws_windows[src] then
        ws_windows[src][id] = nil
    end
    -- Clean up stale pending entry on source workspace
    if src then _removePendingEntry(src, id) end

    -- Add to target workspace
    ws_windows[name][id] = true
    win_ws[id] = name

    -- Float/unfloat based on unmanaged workspace
    if ws_layout[name] == "unmanaged" then
        codex.state.is_floating[id] = true
    elseif src and ws_layout[src] == "unmanaged" then
        codex.state.is_floating[id] = nil
    end

    -- Track moved window for direct insertion on next switch. _parkWindow also
    -- records, but a move to the current workspace never parks.
    _recordPending(id, win)
    ws_focused[name] = id  -- focus the moved window when we switch to target

    -- If target is not current workspace, park the window
    if name ~= current then
        local screen = Screen.mainScreen()
        if screen then
            local space = Spaces.activeSpaces()[screen:getUUID()]

            -- Find adjacent window in tiling order BEFORE removing
            local idx = codex.state.windowIndex(win)
            local neighbor = idx and space and _findNeighbor(space, idx) or nil

            -- Remove from tiling (skip focus) and park off-screen
            codex.windows.removeWindow(win, true)
            _parkWindow(id, win)
            -- Focus the neighbor BEFORE tileSpace so the anchor window is valid
            if neighbor then
                neighbor:focus()
            end

            -- Update snapshot and retile current workspace
            if space then
                ws_snapshots[current] = codex.state.snapshotSpace(space)
                -- Only retile if there are remaining tiled windows
                local remaining = codex.state.windowList(space)
                if remaining and #remaining > 0 then
                    codex:tileSpace(space)
                end
            end
        end
    end
end

---reflow the current workspace's layout to match its column spec
---@param name string|nil workspace name, defaults to current
function Workspaces.reflowLayout(name)
    name = name or current
    if not ws_columns[name] then return end

    local screen = Screen.mainScreen()
    if not screen then return end
    local space = Spaces.activeSpaces()[screen:getUUID()]
    if not space then return end

    local snap = codex.state.snapshotSpace(space)
    if not snap or not snap.window_list or #snap.window_list == 0 then return end

    snap.window_list = _reorderColumns(snap.window_list, name)
    codex.state.restoreSpace(space, snap)
    codex:tileSpace(space)
end

---assign a window to the correct workspace (called on window creation)
---@param win userdata hs.window
function Workspaces.onWindowCreated(win)
    if not win or not win.id then return end
    local id = win:id()
    if not id or win_ws[id] then return end  -- already tracked

    local app = win:application()
    if app then win_pid[id] = app:pid() end
    local wsName = resolveWorkspace(win) or current

    ws_windows[wsName] = ws_windows[wsName] or {}
    ws_windows[wsName][id] = true
    win_ws[id] = wsName

    -- Cache window ref if it matches a jump target's title pattern
    local title = win:title()
    if title then
        for category, targets in pairs(jump_targets) do
            local target = targets[wsName]
            if type(target) == "table" and target.title and title:match(target.title) then
                jump_window[category .. ":" .. wsName] = win
            end
        end
    end

    -- Auto-float windows on unmanaged workspaces
    if ws_layout[wsName] == "unmanaged" then
        codex.state.is_floating[id] = true
    end

    -- If window belongs to a non-current workspace, park it immediately.
    -- _parkWindow sets isHidden first, so Codex's async windowVisible handler
    -- will skip this window when it fires (addWindow checks isHidden).
    if wsName ~= current then
        codex.windows.removeWindow(win, true)
        _parkWindow(id, win)
        local screen = Screen.mainScreen()
        if screen then
            local space = Spaces.activeSpaces()[screen:getUUID()]
            if space then codex:tileSpace(space) end
        end
    end
end

---clean up when a window is destroyed
---@param win userdata hs.window
function Workspaces.onWindowDestroyed(win)
    if not win or not win.id then return end
    local id = win:id()
    if not id then return end

    local wsName = win_ws[id]
    if wsName and ws_windows[wsName] then
        ws_windows[wsName][id] = nil
    end
    -- Clean up the snapshot for this workspace
    if wsName then removeFromSnapshot(wsName, id) end
    -- Clean up pending entries for destroyed window
    if wsName then _removePendingEntry(wsName, id) end
    win_ws[id] = nil
    win_pid[id] = nil
    ws_frames[id] = nil
    codex.state.setHidden(id, nil)
    -- Clear last-focused reference if it was this window
    if wsName and ws_focused[wsName] == id then
        ws_focused[wsName] = nil
    end
    -- Clear jump target if it pointed to this window
    if prev_jump and prev_jump.window_id == id then
        prev_jump = nil
    end
    -- Clear mark / mark_return if they pointed to this window
    if mark and mark.window_id == id then mark = nil end
    if mark_return and mark_return.window_id == id then mark_return = nil end
end

---handle window focus — switch workspace if focused window is on a different one
---@param win userdata hs.window
function Workspaces.onWindowFocused(win)
    if switching then return end
    if not win or not win.id then return end
    local id = win:id()
    if not id then return end
    if codex.state.isHidden(id) then
        local app = win:application()
        local appName = app and app:title()
        if not appName or not focus_follows[appName] then return end
    end

    -- Track last-focused on current workspace
    local wsName = win_ws[id]
    if wsName == current then
        ws_focused[current] = id
        return
    end

    -- Debounce: only switch if focus settles on a window from another workspace.
    if focus_timer then focus_timer:stop() end
    focus_timer = Timer.doAfter(0.3, function()
        focus_timer = nil
        local now_focused = Window.focusedWindow()
        if now_focused and now_focused:id() == id and win_ws[id] and win_ws[id] ~= current then
            ws_focused[win_ws[id]] = id
            _doSwitch(win_ws[id])
        end
    end)
end

---save workspace membership, column order and the active workspace so the
---next load (e.g. hs.reload) restores them; runs from hs.shutdownCallback
function Workspaces.persist()
    local entries, placed = {}, {}
    local function place(name, window_list)
        for col, rows in ipairs(window_list or {}) do
            for row, win in ipairs(rows) do
                local ok, id = pcall(function() return win:id() end)
                if ok and id and win_ws[id] == name and win_pid[id] and not placed[id] then
                    placed[id] = true
                    entries[#entries + 1] = { id = id, pid = win_pid[id], ws = name, col = col, row = row }
                end
            end
        end
    end

    local screen = Screen.mainScreen()
    local space = screen and Spaces.activeSpaces()[screen:getUUID()]
    if space and ws_layout[current] ~= "unmanaged" then
        place(current, codex.state.snapshotSpace(space).window_list)
    end
    for name in pairs(ws_windows) do
        if name ~= current then
            local snap = validateSnapshot(ws_snapshots[name], name)
            local cols = {}
            for _, col in ipairs(snap and snap.window_list or {}) do cols[#cols + 1] = col end
            for _, p in ipairs(ws_pending[name] or {}) do cols[#cols + 1] = { p.win } end
            place(name, cols)
        end
    end
    -- windows with no tiled position (floating, unmanaged) keep their workspace only
    for id, name in pairs(win_ws) do
        if not placed[id] and win_pid[id] then
            entries[#entries + 1] = { id = id, pid = win_pid[id], ws = name }
        end
    end

    hs.settings.set(PersistKey, { current = current, windows = entries })
end

---get current workspace name
---@return string
function Workspaces.currentSpace()
    return current
end

---check if a workspace uses unmanaged (floating) layout
---@param name string|nil workspace name, defaults to current
---@return boolean
function Workspaces.isUnmanaged(name)
    return ws_layout[name or current] == "unmanaged"
end

---get window ids for a workspace
---@param name string|nil workspace name, defaults to current
---@return table<number, true>
function Workspaces.windowIds(name)
    return ws_windows[name or current] or {}
end

---list windows on a workspace
---@param name string|nil workspace name, defaults to current
---@return string[]
function Workspaces.listWindows(name)
    name = name or current
    local result = {}
    for id in pairs(ws_windows[name] or {}) do
        local win = Window.get(id)
        if win then
            local app = win:application()
            local appName = app and app:title() or "?"
            result[#result + 1] = appName .. ": " .. win:title() .. " [" .. id .. "]"
        end
    end
    return result
end

---debug dump of all workspace state
function Workspaces.dump()
    local output = { "=== Workspaces ===" }
    table.insert(output, "current: " .. (current or "nil"))
    for name, ids in pairs(ws_windows) do
        local marker = name == current and " *" or ""
        local wins = {}
        for id in pairs(ids) do
            local win = Window.get(id)
            local title = win and win:title() or "gone"
            local hidden = codex.state.isHidden(id) and " [hidden]" or ""
            local focused = ws_focused[name] == id and " [focused]" or ""
            wins[#wins + 1] = string.format("%s(%d)%s%s", title, id, hidden, focused)
        end
        table.insert(output, string.format("  %s%s: %s", name, marker, table.concat(wins, ", ")))
    end
    if mark then
        table.insert(output, string.format("  mark: %s/%d", mark.workspace, mark.window_id))
    end
    if mark_return then
        table.insert(output, string.format("  mark_return: %s/%d", mark_return.workspace, mark_return.window_id))
    end
    codex.logger.i(table.concat(output, "\n"))
end

---adopt the focused window into the current workspace (rescue orphans)
function Workspaces.rescueWindow()
    local win = Window.focusedWindow()
    if not win then codex.logger.d("rescueWindow: no focused window"); return end
    local id = win:id()
    if not id then codex.logger.d("rescueWindow: no window id"); return end

    -- Constrain the window frame to the canvas so tileSpace doesn't overflow
    local function constrainToCanvas()
        local screen = Screen.mainScreen()
        if not screen then return end
        local canvas = codex.windows.getCanvas(screen)
        local frame = win:frame()
        if frame.w > canvas.w then frame.w = canvas.w end
        if frame.h > canvas.h then frame.h = canvas.h end
        codex.windows.moveWindow(win, frame)
    end

    local existing = win_ws[id]
    if existing == current then
        -- Already on this workspace — but maybe not in tiling state.
        -- Ensure it's not hidden and try to add it.
        codex.state.setHidden(id, nil)
        local screen = Screen.mainScreen()
        if screen then
            local space = Spaces.activeSpaces()[screen:getUUID()]
            if space and not codex.state.windowIndex(win) then
                constrainToCanvas()
                codex.windows.addWindow(win)
                codex:tileSpace(space)
            end
        end
        codex.logger.df("rescueWindow: re-added %d to current workspace %s", id, current)
        return
    end

    if existing then
        -- Tracked on a different workspace — move it here
        constrainToCanvas()
        Workspaces.moveWindowTo(current)
        codex.logger.df("rescueWindow: moved %d from %s to %s", id, existing, current)
        return
    end

    -- Completely untracked — adopt into current workspace
    local app = win:application()
    if app then win_pid[id] = app:pid() end
    ws_windows[current] = ws_windows[current] or {}
    ws_windows[current][id] = true
    win_ws[id] = current
    codex.state.setHidden(id, nil)

    if ws_layout[current] == "unmanaged" then
        codex.state.is_floating[id] = true
    end

    local screen = Screen.mainScreen()
    if screen then
        local space = Spaces.activeSpaces()[screen:getUUID()]
        if space then
            constrainToCanvas()
            codex.windows.addWindow(win)
            codex:tileSpace(space)
        end
    end
    codex.logger.df("rescueWindow: adopted untracked %d into %s", id, current)
end

---set the current focused window as a persistent mark
function Workspaces.setMark()
    local focused = Window.focusedWindow()
    if not focused then return end
    local id = focused:id()
    if not id then return end
    mark = { workspace = current, window_id = id }
end

---jump to the marked window, or toggle back if already there
function Workspaces.jumpToMark()
    if not mark then return end

    local focused = Window.focusedWindow()
    local fid = focused and focused:id()

    -- At the mark? Toggle back to mark_return
    if fid == mark.window_id then
        if not mark_return then return end
        local target_ws = mark_return.workspace
        local target_wid = mark_return.window_id
        -- Save current as new mark_return before jumping back
        mark_return = { workspace = current, window_id = fid }
        if target_ws ~= current then
            if target_wid then ws_focused[target_ws] = target_wid end
            _doSwitch(target_ws)
        else
            if target_wid and ws_windows[current] and ws_windows[current][target_wid] then
                local win = Window.get(target_wid)
                if win then win:focus() end
            end
        end
        return
    end

    -- Save current position as mark_return
    if fid then
        mark_return = { workspace = current, window_id = fid }
    end

    -- Jump to mark
    local target_ws = mark.workspace
    local target_wid = mark.window_id
    if target_ws ~= current then
        if target_wid then ws_focused[target_ws] = target_wid end
        _doSwitch(target_ws)
    else
        if target_wid and ws_windows[current] and ws_windows[current][target_wid] then
            local win = Window.get(target_wid)
            if win then win:focus() end
        end
    end
end

---toggle between current position and previous jump target
function Workspaces.toggleJump()
    if not prev_jump then return end

    -- Capture current position before jumping
    local focused = Window.focusedWindow()
    local cur = nil
    if focused and focused:id() then
        cur = { workspace = current, window_id = focused:id() }
    end

    local target_ws = prev_jump.workspace
    local target_wid = prev_jump.window_id

    -- Swap: current becomes prev_jump
    prev_jump = cur

    if target_ws ~= current then
        -- Cross-workspace jump: set target as the focus hint, then switch
        if target_wid then
            ws_focused[target_ws] = target_wid
        end
        _doSwitch(target_ws)
    else
        -- Same workspace: just focus the target window
        -- Validate target still exists on this workspace
        if target_wid and ws_windows[current] and ws_windows[current][target_wid] then
            local win = Window.get(target_wid)
            if win then win:focus() end
        end
    end
end

return Workspaces
