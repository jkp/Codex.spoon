local Fnutils <const> = hs.fnutils
local Geometry <const> = hs.geometry
local LeftMouseDown <const> = hs.eventtap.event.types.leftMouseDown
local LeftMouseDragged <const> = hs.eventtap.event.types.leftMouseDragged
local LeftMouseUp <const> = hs.eventtap.event.types.leftMouseUp
local MouseEventDeltaX <const> = hs.eventtap.event.properties.mouseEventDeltaX
local MouseEventDeltaY <const> = hs.eventtap.event.properties.mouseEventDeltaY
local ScrollWheel <const> = hs.eventtap.event.types.scrollWheel
local ScrollWheelEventDelta <const> = hs.eventtap.event.properties.scrollWheelEventDeltaAxis1
local FlagsChanged <const> = hs.eventtap.event.types.flagsChanged
local Screen <const> = hs.screen
local Spaces <const> = hs.spaces
local Timer <const> = hs.timer
local Window <const> = hs.window
local WindowFilter <const> = hs.window.filter
local Watcher <const> = hs.uielement.watcher

local Events = {}
Events.__index = Events

-- Spoon reference (set by init)
local codex = nil

---initialize module with reference to Codex
---@param spoon Codex
function Events.init(spoon)
    codex = spoon
    Events.Swipe = dofile(hs.spoons.resourcePath("swipe.lua"))
end

---refresh window layout on screen change
local screen_watcher = Screen.watcher.new((function()
    local pending_timer = nil
    return function()
        if not pending_timer then
            pending_timer = Timer.doAfter(Window.animationDuration, function()
                pending_timer = nil
                codex.logger.d("refreshing window layout on screen change")
                codex.windows.refreshWindows()
            end)
        end
    end
end)())

---callback for window events
---@param window Window
---@param event string name of the event
---@param self Codex
---set to true to temporarily ignore all window events during workspace switches
Events.paused = false

function Events.windowEventHandler(window, event, self)
    if Events.paused then return end
    if not window["id"] then
        self.logger.ef("no id method for window %s in windowEventHandler", window)
        return
    end
    if self.state.isHidden(window:id()) then return end

    self.logger.df("%s for [%s]: %d", event, window:title(), window:id())
    local space = nil

    --[[ When a new window is created, We first get a windowVisible event but
    without a Space. Next we receive a windowFocused event for the window, but
    this also sometimes lacks a Space. Our approach is to store the window
    pending a Space in the pending_window variable and set a timer to try to add
    the window again later. Also schedule the windowFocused handler to run later
    after the window was added ]]
    --

    if self.floating.isFloating(window) then
        -- this event is only meaningful for floating windows
        if event == "windowDestroyed" then
            self.floating.removeFloating(window)
        end
        -- no other events are meaningful for floating windows
        return
    end

    if event == "windowFocused" then
        if self.state.pending_window and window == self.state.pending_window then
            Timer.doAfter(Window.animationDuration,
                function()
                    self.logger.vf("pending window timer for %s", window)
                    Events.windowEventHandler(window, event, self)
                end)
            return
        end
        if self.state.prev_focused_window == window then
            self.logger.df("ignoring already focused window: [%s]: %d", window:title(), window:id())
            return
        end
        -- If the focused window isn't tracked, it may be a tab switch or a
        -- tab close. Try replacing the old tab in-place first; if that fails,
        -- add the window (handles the case where the tracked tab was destroyed
        -- and the app switched to an untracked tab).
        if not self.state.windowIndex(window) and not self.floating.isFloating(window) then
            space = self.windows.replaceTabWindow(window)
            if not space then
                space = self.windows.addWindow(window)
            end
            -- addWindow may fail if the window has no space yet — retry
            if not space and not self.state.windowIndex(window) then
                local w, s = window, self
                Timer.doAfter(Window.animationDuration, function()
                    if not s.state.windowIndex(w) then
                        local sp = s.windows.addWindow(w)
                        if sp then s:tileSpace(sp) end
                    end
                end)
            end
        end
        self.state.prev_prev_focused_window = self.state.prev_focused_window -- for sticky pair direction
        self.state.prev_focused_window = window -- for addWindow()
        if not space then space = Spaces.windowSpaces(window)[1] end
    elseif event == "windowVisible" or event == "windowUnfullscreened" then
        space = self.windows.addWindow(window)
        if self.state.pending_window and window == self.state.pending_window then
            self.state.pending_window = nil -- tried to add window for the second time
        elseif not space then
            self.state.pending_window = window
            Timer.doAfter(Window.animationDuration,
                function()
                    Events.windowEventHandler(window, event, self)
                end)
            return
        end
    elseif event == "windowNotVisible" then
        space = self.windows.removeWindow(window)
        -- Closing a native tab reveals a sibling tab without any visible or
        -- focused event (the window filter may never have seen it), so tile
        -- the app's own focused window once it settles. System-wide focus is
        -- unreliable here: overlays like Homerow can hold it.
        local app = window:application()
        Timer.doAfter(Window.animationDuration, function()
            local revealed = app and app:focusedWindow()
            if not revealed or not revealed:id() or revealed:id() == window:id() then return end
            -- the window filter's own tests: it hasn't seen this window, so check it directly
            if not revealed:isVisible() or not revealed:isStandard() or revealed:isFullScreen() then return end
            if self.state.windowIndex(revealed) then return end
            if self.workspaces then self.workspaces.onWindowCreated(revealed) end
            if self.state.isHidden(revealed:id()) or self.floating.isFloating(revealed) then return end
            local sp = self.windows.addWindow(revealed)
            if sp then self:tileSpace(sp) end
        end)
    elseif event == Watcher.elementDestroyed then
        -- From the window's own watcher: catches windows the filter never tracked
        if self.state.windowIndex(window) then space = self.windows.removeWindow(window) end
        if self.workspaces then self.workspaces.onWindowDestroyed(window) end
    elseif event == "windowFullscreened" then
        space = self.windows.removeWindow(window, true) -- don't focus new window if fullscreened
    elseif event == "AXWindowMoved" or event == "AXWindowResized" then
        space = Spaces.windowSpaces(window)[1]
    end

    if space then self:tileSpace(space) end
end

---coroutine to slide all windows in a space by dx
---@param self Codex
---@param space Space
---@param screen_frame Frame
local function slide_windows(self, space, screen_frame)
    local left_margin  = screen_frame.x + self.screen_margin
    local right_margin = screen_frame.x2 - self.screen_margin

    -- cache windows, frame, and virtual x positions because window lookup is expensive
    -- stop window watchers
    local windows      = {}
    for id, x in pairs(self.state.xPositions(space)) do
        local window = Window.get(id)
        if window then
            self.state.uiWatcherStop(id)
            local frame = window:frame()
            table.insert(windows, { window = window, frame = frame, x = x })
        end
    end

    while true do
        local dx = coroutine.yield()
        if not dx then break end

        if dx ~= 0 then
            for _, item in ipairs(windows) do
                item.x = item.x + dx                               -- scroll left or right
                item.frame.x = math.max(left_margin - item.frame.w, math.min(item.x, right_margin))
                item.window:setTopLeft(item.frame.x, item.frame.y) -- avoid the animationDuration
            end
        end
    end

    -- start window watchers
    for _, item in ipairs(windows) do self.state.uiWatcherStart(item.window:id()) end
    windows = nil -- force collection

    -- ensure a focused window is on screen
    local focused_window = Window.focusedWindow()
    if focused_window then
        local frame = focused_window:frame()
        local visible_window = (function()
            if frame.x < screen_frame.x then
                return self.windows.getFirstVisibleWindow(space, screen_frame,
                    self.windows.Direction.LEFT)
            elseif frame.x2 > screen_frame.x2 then
                return self.windows.getFirstVisibleWindow(space, screen_frame,
                    self.windows.Direction.RIGHT)
            end
        end)()
        if visible_window and visible_window ~= focused_window then
            visible_window:focus() -- switching focus will cause space to tile
        else
            self:tileSpace(space)  -- retile with same focused window
        end
    else
        self.logger.e("no focused window at end of swipe")
    end

    while true do
        self.logger.ef("resumed finished slide_windows coroutine with: %s", coroutine.yield())
    end
end

---generate callback function for touchpad swipe gesture event
---@param self Codex
function Events.swipeHandler(self)
    -- saved upvalues between callback function calls
    local swipe_coro, screen_frame = nil, nil

    ---callback for touchpad swipe gesture event
    ---@param id number unique id across callbacks for the same swipe
    ---@param type number one of Swipe.BEGIN, Swipe.MOVED, Swipe.END
    ---@param dx number change in horizonal position since last callback: between 0 and 1
    ---@param dy number change in vertical position since last callback: between 0 and 1
    return function(id, type, dx, dy)
        if type == Events.Swipe.BEGIN then
            self.logger.df("new swipe: %d", id)

            -- use focused window for space to scroll windows
            local focused_window, focused_index = self.windows.getFocusedIndex()
            if not focused_index then return end

            local screen = Screen(Spaces.spaceDisplay(focused_index.space))
            if not screen then
                self.logger.e("no screen for space")
                return
            end

            -- cache upvalues
            screen_frame = screen:frame()
            swipe_coro = coroutine.wrap(slide_windows)
            swipe_coro(self, focused_index.space, screen_frame)
        elseif swipe_coro and type == Events.Swipe.END then
            self.logger.df("swipe end: %d", id)
            swipe_coro(nil)
            swipe_coro = nil
        elseif swipe_coro and screen_frame and type == Events.Swipe.MOVED then
            if math.abs(dy) >= math.abs(dx) then return end -- horizontal swipes only
            dx = math.floor(self.swipe_gain * dx * screen_frame.w)
            swipe_coro(dx)
        end
    end
end

---generate callback function for mouse events
---@param self Codex
function Events.mouseHandler(self)
    local lift_window, drag_coro = nil, nil

    ---find a Window under the mouse cursor
    ---@param event userdata
    ---@return Window|nil
    local function windowUnderCursor(event)
        local cursor = Geometry.new(event:location())
        local screen = Fnutils.find(Screen.allScreens(), function(screen) return cursor:inside(screen:frame()) end)
        if not screen then return end
        local space = Spaces.activeSpaceOnScreen(screen)
        if not space then return end
        for id, _ in pairs(self.state.xPositions(space)) do
            local window = Window.get(id)
            if window and cursor:inside(window:frame()) then return window end
        end
    end

    ---callback for mouse event
    ---@param event userdata
    ---@return boolean delete or propagate event
    return function(event)
        local delete_event = false
        local type = event:getType()
        if type == LeftMouseDown then
            local flags = event:getFlags()
            if self.drag_window and flags:containExactly(self.drag_window) then
                local drag_window = windowUnderCursor(event)
                if drag_window then
                    local index = self.state.windowIndex(drag_window)
                    if not index then
                        self.logger.e("drag window index not found")
                        return delete_event
                    end
                    local screen = Screen(Spaces.spaceDisplay(index.space))
                    if not screen then
                        self.logger.e("no screen for space")
                        return delete_event
                    end
                    drag_coro = coroutine.wrap(slide_windows)
                    drag_coro(self, index.space, screen:frame())
                    self.logger.df("drag window start for: %s", drag_window)
                    delete_event = true
                end
            elseif self.lift_window and flags:containExactly(self.lift_window) then
                -- get window from cursor location, set window to floating, tile
                lift_window = windowUnderCursor(event)
                if lift_window then self.floating.toggleFloating(lift_window) end
                self.logger.df("lift window start for: %s", lift_window)
                delete_event = true
            end
        elseif type == LeftMouseDragged then
            if drag_coro then
                drag_coro(event:getProperty(MouseEventDeltaX))
                delete_event = true
            elseif lift_window then
                local frame = lift_window:frame()
                lift_window:setTopLeft(
                    frame.x + event:getProperty(MouseEventDeltaX),
                    frame.y + event:getProperty(MouseEventDeltaY)
                )
                delete_event = true
            end
        elseif type == LeftMouseUp then
            if drag_coro then
                self.logger.df("drag window stop")
                drag_coro(nil)
                drag_coro = nil
                delete_event = true
            elseif lift_window then
                -- set window to not floating, tile
                self.logger.d("lift window stop")
                self.floating.toggleFloating(lift_window)
                lift_window = nil
                delete_event = true
            end
        end
        return delete_event
    end
end

---generate callback for scroll wheel events
---@param self Codex
function Events.scrollHandler(self)
    local flags_watcher, scroll_coro = nil, nil

    ---callback for scroll wheel event
    ---@param event userdata
    ---@return boolean delete or propagate event
    return function(event)
        local delete_event = false
        if self.scroll_window and event:getType() == ScrollWheel
            and event:getFlags():containExactly(self.scroll_window or {}) then
            delete_event = true
            if not scroll_coro then
                self.logger.d("scroll window start")

                local focused_window, focused_index = self.windows.getFocusedIndex()
                if not focused_index then return delete_event end

                local screen = Screen(Spaces.spaceDisplay(focused_index.space))
                if not screen then
                    self.logger.e("no screen for space")
                    return delete_event
                end

                scroll_coro = coroutine.wrap(slide_windows)
                scroll_coro(self, focused_index.space, screen:frame())
            else
                scroll_coro(event:getProperty(ScrollWheelEventDelta) * (self.scroll_gain or 1))
            end
            if not flags_watcher then
                flags_watcher = hs.eventtap.new({ FlagsChanged },
                    function(event) ---@diagnostic disable-line:redefined-local
                        if not event:getFlags():contain(self.scroll_window or {}) then
                            self.logger.d("scroll window stop")
                            assert(scroll_coro)(nil)
                            assert(flags_watcher):stop()
                            scroll_coro = nil
                            flags_watcher = nil
                        end
                        return false -- forward event
                    end):start()
            end
        end
        return delete_event
    end
end

---start monitoring for window events
function Events.start()
    local function _ms(t) return math.floor((hs.timer.absoluteTime() - t) / 1e6) end

    -- listen for window events
    -- Retry loop to work around transient Hammerspoon window_filter bug where
    -- global.active:deactivated() fails on stale state after hs.reload().
    local _t = hs.timer.absoluteTime()
    local events_list = {
        WindowFilter.windowFocused, WindowFilter.windowVisible,
        WindowFilter.windowNotVisible, WindowFilter.windowFullscreened,
        WindowFilter.windowUnfullscreened, WindowFilter.windowDestroyed,
    }
    local handler = function(window, _, event) Events.windowEventHandler(window, event, codex) end
    local max_retries = 5
    local function trySubscribe(attempt)
        local ok, err = pcall(function() codex.window_filter:subscribe(events_list, handler) end)
        if ok then
            print(string.format("[events.start] subscribe ok (attempt %d): %dms", attempt, _ms(_t)))
            if attempt > 1 then
                print("[events.start] late subscribe recovery — refreshing windows")
                codex.windows.refreshWindows()
            end
        elseif attempt < max_retries then
            print(string.format("[events.start] subscribe failed (attempt %d): %s", attempt, err))
            Timer.doAfter(0.5, function() trySubscribe(attempt + 1) end)
        else
            print(string.format("[events.start] subscribe failed after %d attempts: %s", attempt, err))
        end
    end
    trySubscribe(1)

    -- watch for external monitor plug / unplug
    _t = hs.timer.absoluteTime()
    screen_watcher:start()
    print(string.format("[events.start] screen_watcher: %dms", _ms(_t)))

    -- recognize horizontal touchpad swipe gestures
    if codex.swipe_fingers > 1 then
        Events.Swipe:start(codex.swipe_fingers, Events.swipeHandler(codex))
    end

    -- register a mouse event watcher if the drag window or lift window hotkeys are set
    if codex.drag_window or codex.lift_window then
        Events.mouse_watcher = hs.eventtap.new({ LeftMouseDown, LeftMouseDragged, LeftMouseUp },
            Events.mouseHandler(codex)):start()
    end

    -- register a scroll wheel watcher if the scroll_window hotkey is set
    if codex.scroll_window then
        Events.scroll_watcher = hs.eventtap.new({ ScrollWheel },
            Events.scrollHandler(codex)):start()
    end
end

---stop monitoring for window events
function Events.stop()
    -- stop events
    codex.window_filter:unsubscribeAll()
    codex.state.uiWatcherStopAll()
    screen_watcher:stop()

    -- stop listening for touchpad swipes
    Events.Swipe:stop()

    -- stop listening for mouse events
    if Events.mouse_watcher then Events.mouse_watcher:stop() end

    -- stop listening for scroll events
    if Events.scroll_watcher then Events.scroll_watcher:stop() end
end

return Events
