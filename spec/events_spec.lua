---@diagnostic disable

package.preload["mocks"] = function() return dofile("spec/mocks.lua") end

describe("Codex.events", function()
    local Mocks = require("mocks")
    Mocks.init_mocks()
    -- events.lua reads these at load time
    hs.eventtap.event.types.scrollWheel = "scrollWheel"
    hs.eventtap.event.types.flagsChanged = "flagsChanged"
    hs.eventtap.event.properties = {
        mouseEventDeltaX = "dx", mouseEventDeltaY = "dy", scrollWheelEventDeltaAxis1 = "axis1",
    }

    local Windows = dofile("windows.lua")
    local State = dofile("state.lua")
    local Tiling = dofile("tiling.lua")
    local Floating = dofile("floating.lua")
    local Events = dofile("events.lua")

    local mock_codex = Mocks.get_mock_codex({ Windows = Windows, State = State, Tiling = Tiling, Floating = Floating })
    local mock_window = Mocks.mock_window
    local focused_window

    local function fireTimers()
        local timers = Mocks._timer_callbacks
        Mocks._timer_callbacks = {}
        for _, t in ipairs(timers) do
            if not t._stopped then t._fn() end
        end
    end

    before_each(function()
        State.init(mock_codex)
        Windows.init(mock_codex)
        Floating.init(mock_codex)
        Tiling.init(mock_codex)
        Mocks._timer_callbacks = {}
        focused_window = nil
        hs.window.focusedWindow = function() return focused_window end
    end)

    describe("native tab close", function()
        it("tiles the revealed tab even though no visible or focused event fires for it", function()
            local frame = { x = 200, y = 0, w = 100, h = 100 }
            local other = mock_window(101, "Other", { x = 0, y = 0, w = 100, h = 100 })
            local tab1 = mock_window(102, "Tab 1", frame, "Ghostty", 5000)
            Windows.addWindow(other)
            Windows.addWindow(tab1)

            -- New tab takes over tab1's slot
            local tab2 = mock_window(103, "Tab 2", frame, "Ghostty", 5000)
            Windows.replaceTabWindow(tab2)

            -- Close tab2: macOS reveals tab1 silently, while another app's
            -- overlay (e.g. Homerow) holds system-wide focus
            focused_window = mock_window(900, "Overlay", nil, "Homerow", 9000)
            local app = tab2.application()
            app.focusedWindow = function() return tab1 end
            tab2.application = function() return app end
            Events.windowEventHandler(tab2, "windowNotVisible", mock_codex)
            fireTimers()

            assert.are.equal(tab1, State.windowList(1, 2, 1))
            assert.is_true(State.isTiled(102))
            assert.is_false(State.isTiled(103))
        end)

        it("leaves a revealed floating window untiled", function()
            local tab1 = mock_window(102, "Tab 1", nil, "Ghostty", 5000)
            local tab2 = mock_window(103, "Tab 2", nil, "Ghostty", 5000)
            Windows.addWindow(tab2)
            State.is_floating[102] = true

            local app = tab2.application()
            app.focusedWindow = function() return tab1 end
            tab2.application = function() return app end
            Events.windowEventHandler(tab2, "windowNotVisible", mock_codex)
            fireTimers()

            assert.is_false(State.isTiled(102))
        end)

        it("leaves a revealed parked window untiled", function()
            local tab1 = mock_window(102, "Tab 1", nil, "Ghostty", 5000)
            local tab2 = mock_window(103, "Tab 2", nil, "Ghostty", 5000)
            Windows.addWindow(tab2)
            State.setHidden(102, true)

            local app = tab2.application()
            app.focusedWindow = function() return tab1 end
            tab2.application = function() return app end
            Events.windowEventHandler(tab2, "windowNotVisible", mock_codex)
            fireTimers()

            assert.is_false(State.isTiled(102))
        end)

        for _, case in ipairs({
            { "hidden (app hidden with Cmd-H)", "isVisible", false },
            { "not a standard window (dialog, panel)", "isStandard", false },
            { "fullscreen", "isFullScreen", true },
        }) do
            it("leaves a revealed window untiled when it is " .. case[1], function()
                local tab1 = mock_window(102, "Tab 1", nil, "Ghostty", 5000)
                local tab2 = mock_window(103, "Tab 2", nil, "Ghostty", 5000)
                Windows.addWindow(tab2)
                tab1[case[2]] = function() return case[3] end
                local app = tab2.application()
                app.focusedWindow = function() return tab1 end
                tab2.application = function() return app end

                Events.windowEventHandler(tab2, "windowNotVisible", mock_codex)
                fireTimers()

                assert.is_false(State.isTiled(102))
            end)
        end

        it("registers the revealed tab with workspaces so it parks on switch", function()
            local tab1 = mock_window(102, "Tab 1", nil, "Ghostty", 5000)
            local tab2 = mock_window(103, "Tab 2", nil, "Ghostty", 5000)
            Windows.addWindow(tab2)
            local registered = {}
            mock_codex.workspaces = { onWindowCreated = function(w) registered[#registered + 1] = w:id() end }
            local app = tab2.application()
            app.focusedWindow = function() return tab1 end
            tab2.application = function() return app end

            Events.windowEventHandler(tab2, "windowNotVisible", mock_codex)
            fireTimers()
            mock_codex.workspaces = nil

            assert.are.same({ 102 }, registered)
        end)
    end)

    describe("window destroyed (seen by its own watcher)", function()
        it("removes a tiled window the window filter never tracked", function()
            local a = mock_window(101, "A")
            local b = mock_window(102, "B", { x = 200, y = 0, w = 100, h = 100 })
            Windows.addWindow(a)
            Windows.addWindow(b)

            Events.windowEventHandler(b, hs.uielement.watcher.elementDestroyed, mock_codex)

            assert.is_false(State.isTiled(102))
            assert.are.equal(a, State.windowList(1, 1, 1))
            assert.is_nil(State.windowList(1, 2))
        end)

        it("does not log an error when the filter already removed it", function()
            local a = mock_window(101, "A")
            Windows.addWindow(a)
            Windows.removeWindow(a, true)
            local errors = 0
            local e = mock_codex.logger.e
            mock_codex.logger.e = function() errors = errors + 1 end

            Events.windowEventHandler(a, hs.uielement.watcher.elementDestroyed, mock_codex)
            mock_codex.logger.e = e

            assert.are.equal(0, errors)
        end)
    end)
end)
