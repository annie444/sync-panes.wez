-- wezterm-synchronize-panes
-- ---------------------------------------------------------------------------
-- A WezTerm plugin that mimics tmux's `synchronize-panes`: while enabled, every
-- key you press in the active pane is mirrored to *all* panes in the active tab.
--
-- WezTerm exposes no generic "key pressed" event, so synchronization is
-- implemented with a key table that enumerates the keys to mirror. While the
-- table is active each binding writes the corresponding bytes to every pane in
-- the tab via `pane:send_text()` (this includes the active pane, so there is no
-- double input). Toggling the table off restores completely normal input.
--
-- Usage (in your wezterm.lua):
--   local wezterm = require("wezterm")
--   local config  = wezterm.config_builder()
--   local sync    = wezterm.plugin.require("https://github.com/annie444/sync-panes.wez")
--   sync.apply_to_config(config, {
--     toggle_key  = "E",
--     toggle_mods = "CTRL|SHIFT",
--   })
--   return config
--
-- ---------------------------------------------------------------------------
---@class SyncPanesConfig
---@field key_table_name string
---@field toggle_key string
---@field toggle_mods string
---@field indicator boolean
---@field status_text string
---@field indicator_color string
---@field backspace string
---@field border boolean
---@field border_color string
---@field needs_shift string[]

---@class SyncPanesConfigBuilder
---@field key_table_name string?
---@field toggle_key string?
---@field toggle_mods string?
---@field indicator boolean?
---@field status_text string?
---@field indicator_color string?
---@field backspace string?
---@field border boolean?
---@field border_color string?
---@field keyboard_layout string?
---@field needs_shift string[]?

---@type Wezterm
local wezterm = require("wezterm")
local act = wezterm.action

---@class SyncPanesPlugin
---@field _cfg SyncPanesConfig?
---@field _win_frame WindowFrameConfig?
---@field _split string?
---@field toggle { EmitEvent: string }
---@field is_synced fun(window: Window): boolean
---@field apply_to_config fun(config: Config, opts: SyncPanesConfigBuilder?): Config
---@field _needs_shift table<string, string[]>
local M = {}

-- M._cfg is populated by apply_to_config and read at runtime by the toggle
-- action and the status handler (both of which are created once at load time).
M._cfg = nil

-- M._win_frame is used to track the current window frame for status updates, so we
-- can trigger a refresh when the border color needs to change.
M._win_frame = nil

-- Per-window quick select state: { pane_id = integer, typed = string }.
-- Present only while a quick select that was started from sync mode is open.
---@type table<integer, { pane_id: integer, typed: string }>
M._qs = {}

--- M._split is used to track the current split color for status updates, so we can
--- trigger a refresh when the border color needs to change.
M._split = nil

M._needs_shift = {
	["us"] = {
		-- Row 1
		"~",
		"!",
		"@",
		"#",
		"$",
		"%",
		"^",
		"&",
		"*",
		"(",
		")",
		"_",
		"+",
		-- Row 2
		"{",
		"}",
		"|",
		-- Row 3
		":",
		'"',
		-- Row 4
		"<",
		">",
		"?",
	},
	["uk"] = {
		-- Row 1
		"¬",
		"|",
		"!",
		'"',
		"£",
		"$",
		"€",
		"%",
		"^",
		"&",
		"*",
		"(",
		")",
		"_",
		"+",
		-- Row 2
		"{",
		"}",
		-- Row 3
		":",
		"@",
		"~",
		-- Row 4
		"<",
		">",
		"?",
	},
	["de"] = {
		-- Row 1
		"!",
		'"',
		"$",
		"%",
		"&",
		"/",
		"(",
		")",
		"=",
		"?",
		"{",
		"[",
		"]",
		"}",
		"\\",
		-- Row 2
		"@",
		"€",
		"*",
		"~",
		-- Row 3
		"`",
		-- Row 4
		">",
		"|",
		":",
		";",
		"_",
	},
	["fr"] = {
		-- Row 1
		"1",
		"2",
		"3",
		"4",
		"5",
		"6",
		"7",
		"8",
		"9",
		"0",
		"+",
		"~",
		"#",
		"{",
		"[",
		"|",
		"`",
		"\\",
		"^",
		"@",
		"]",
		"}",
		-- Row 2
		"£",
		-- Row 3
		"%",
		-- Row 4
		">",
		"?",
		".",
		"/",
	},
	["jp"] = {
		-- Row 1
		"!",
		'"',
		"#",
		"$",
		"%",
		"&",
		"'",
		"(",
		")",
		"=",
		"~",
		"|",
		-- Row 2
		"`",
		"{",
		-- Row 3
		"+",
		"*",
		"}",
		-- Row 4
		"<",
		">",
		"?",
		"_",
	},
}

---@type SyncPanesConfig
local default_config = {
	-- Name of the generated key table.
	key_table_name = "sync_mode",
	-- Key + modifiers that toggle synchronization on/off. This combination must
	-- NOT be one of the mirrored keys (CTRL|SHIFT combos are never mirrored), so
	-- that it falls through to toggle even while the sync table is active.
	toggle_key = "E",
	toggle_mods = "CTRL|SHIFT",
	-- Show a right-status indicator while sync is active.
	indicator = false,
	status_text = "⟳ SYNC",
	indicator_color = "Red",
	-- Changed the boarder color of the panes while sync is active.
	border = false,
	border_color = "Red",
	-- Byte(s) sent for Backspace. 0x7f (DEL) is the common terminal default;
	-- set to "\8" if your environment expects ^H.
	backspace = "\127",
	needs_shift = M._needs_shift["us"],
}

-- ---------------------------------------------------------------------------
-- Per-GUI-window enabled state, persisted in wezterm.GLOBAL so it survives
-- config reloads. Keyed by stringified window id.
-- ---------------------------------------------------------------------------

---@return table<string, boolean>
local function get_state()
	return wezterm.GLOBAL.synchronize_panes or {} --[[@as table<string, boolean>]]
end

---@param window_id integer|string
---@return boolean
local function is_enabled(window_id)
	return get_state()[tostring(window_id)] == true
end

---@param window_id integer|string
---@param on boolean
local function set_enabled(window_id, on)
	local s = get_state()
	s[tostring(window_id)] = on or nil
	-- Reassign the whole table so the GLOBAL proxy persists the change.
	wezterm.GLOBAL.synchronize_panes = s
end

-- ---------------------------------------------------------------------------
-- Broadcasting
-- ---------------------------------------------------------------------------

-- Quick select is an overlay that aliases the pane id of the pane it covers, so
-- it cannot be detected directly. Instead sync mode starts it itself (see
-- M._start_quick_select) and tracks it here. While one is open, keys go only to
-- it (the overlay receives them via SendKey on the active pane).

-- Closes the quick select tracked in `qs` when it lives in a pane other than the
-- active `pane`, by focusing that pane, sending Escape, and focusing back.
---@param window Window
---@param pane Pane
---@param qs { pane_id: integer, typed: string }
local function close_other_quick_select(window, pane, qs)
	pcall(function()
		local other = wezterm.mux.get_pane(qs.pane_id)
		if other then
			other:activate()
			window:perform_action(act.SendKey({ key = "Escape" }), other)
			pane:activate()
		end
	end)
end

---@param window Window
---@param pane Pane
---@param key string
---@param mods string?
---@return boolean handled
local function quick_select_input(window, pane, key, mods)
	local wid = window:window_id()
	local qs = M._qs[wid]
	if not qs then
		return false
	end
	if qs.pane_id ~= pane:pane_id() then
		-- Another pane is in quick select: close it, then sync as usual.
		M._qs[wid] = nil
		close_other_quick_select(window, pane, qs)
		return false
	end
	if key == "Escape" then
		M._qs[wid] = nil
	elseif key == "Backspace" then
		qs.typed = qs.typed:sub(1, -2)
	elseif key == "u" and mods == "CTRL" then
		qs.typed = ""
	elseif #key == 1 and (mods == nil or mods == "SHIFT") then
		qs.typed = qs.typed .. key
	end
	window:perform_action(act.SendKey({ key = key, mods = mods }), pane)
	return true
end

-- Returns an action that writes `text` to every pane in the active tab.
---@param text string
---@param key string
---@param mods string?
---@return { EmitEvent: string }
local function broadcast(text, key, mods)
	return wezterm.action_callback(function(window, pane)
		if quick_select_input(window, pane, key, mods) then
			return
		end
		local tab = window:active_tab()
		if not tab then
			return
		end
		for _, p in ipairs(tab:panes()) do
			p:send_text(text)
		end
	end)
end

---@param source ClipboardPasteDestination
local function broadcast_paste(source)
	return wezterm.action_callback(function(window, _)
		local tab = window:active_tab()
		if not tab then
			return
		end
		for _, p in ipairs(tab:panes()) do
			window:perform_action(act.PasteFrom(source), p)
		end
	end)
end

-- ---------------------------------------------------------------------------
-- Key table generation
-- ---------------------------------------------------------------------------

---@param cfg SyncPanesConfig
---@param keys Key[]
---@return Key[]
local function build_key_table(cfg, keys)
	---@type Key[]
	local t = {}

	---@param key string
	---@param mods string?
	---@param text string
	local function add(key, mods, text)
		t[#t + 1] = { key = key, mods = mods, action = broadcast(text, key, mods) }
	end

	-- Printable ASCII (space .. '~'). With the default key_map_preference of
	-- "Mapped", we match on the literal produced character ("A", "!", "%", ...).
	--
	-- A SHIFT-modified binding is added ONLY for glyphs that require shift to type
	-- on a US layout (uppercase letters + shifted punctuation) -- those can appear
	-- with SHIFT still attached to the mapped character. A base glyph must NOT get
	-- one: SHIFT+";" is ":", never ";", so add(";", "SHIFT", ";") describes a
	-- keystroke that doesn't exist and it shadows the real ":" binding.
	local needs_shift = {}
	for _, c in ipairs(M._cfg.needs_shift) do
		needs_shift[c] = true
	end
	for code = 0x20, 0x7e do
		local ch = string.char(code)
		add(ch, nil, ch)
		if needs_shift[ch] or (code >= 0x41 and code <= 0x5a) then
			add(ch, "SHIFT", ch)
		end
	end

	-- Named keys outside the printable range.
	add("Space", nil, " ")
	add("Tab", nil, "\t")
	add("Tab", "SHIFT", "\27[Z") -- back-tab
	add("Enter", nil, "\r")
	add("Escape", nil, "\27")
	add("Backspace", nil, cfg.backspace)

	-- Ctrl + <letter>  ->  control byte 0x01 .. 0x1a (Ctrl+C interrupts all, etc.)
	for code = string.byte("a"), string.byte("z") do
		add(string.char(code), "CTRL", string.char(code - 0x60))
	end
	add(" ", "CTRL", "\0") -- Ctrl+Space -> NUL

	-- Alt/Meta + <letter>  ->  ESC-prefixed (readline meta bindings).
	for code = string.byte("a"), string.byte("z") do
		-- selene: allow(shadowing)
		local ch = string.char(code)
		add(ch, "ALT", "\27" .. ch)
	end

	-- Cursor / navigation keys. These are the *normal* (not application) cursor
	-- mode CSI sequences -- see the caveat in the README about app cursor mode.
	add("UpArrow", nil, "\27[A")
	add("DownArrow", nil, "\27[B")
	add("RightArrow", nil, "\27[C")
	add("LeftArrow", nil, "\27[D")
	add("Home", nil, "\27[H")
	add("End", nil, "\27[F")
	add("PageUp", nil, "\27[5~")
	add("PageDown", nil, "\27[6~")
	add("Insert", nil, "\27[2~")
	add("Delete", nil, "\27[3~")

	-- Function keys F1..F12 (xterm sequences).
	local fkeys = {
		F1 = "\27OP",
		F2 = "\27OQ",
		F3 = "\27OR",
		F4 = "\27OS",
		F5 = "\27[15~",
		F6 = "\27[17~",
		F7 = "\27[18~",
		F8 = "\27[19~",
		F9 = "\27[20~",
		F10 = "\27[21~",
		F11 = "\27[23~",
		F12 = "\27[24~",
	}
	for k, seq in pairs(fkeys) do
		add(k, nil, seq)
	end

	--- Track which of the default clipboard-related bindings are overridden by
	--- the user's config, so we can avoid overriding them with our own
	--- broadcast versions.
	---@type table<string, boolean>
	local default_clips_override = {
		super_c = true,
		super_v = true,
		ctrlsh_c = true,
		ctrlsh_v = true,
		Copy = true,
		Paste = true,
		ctrl_Insert = true,
		sh_Insert = true,
	}

	---@type table<string, Key>
	local clips_keys = {
		super_c = { key = "c", mods = "SUPER", action = act.CopyTo("Clipboard") },
		super_v = { key = "v", mods = "SUPER", action = broadcast_paste("Clipboard") },
		ctrlsh_c = { key = "c", mods = "CTRL|SHIFT", action = act.CopyTo("Clipboard") },
		ctrlsh_v = { key = "v", mods = "CTRL|SHIFT", action = broadcast_paste("Clipboard") },
		Copy = { key = "Copy", action = act.CopyTo("Clipboard") },
		Paste = { key = "Paste", action = broadcast_paste("Clipboard") },
		ctrl_Insert = { key = "Insert", mods = "CTRL", action = act.CopyTo("PrimarySelection") },
		sh_Insert = { key = "Insert", mods = "SHIFT", action = broadcast_paste("PrimarySelection") },
	}

	--- Lookup tables for keys that trigger clipboard actions, so we can detect when
	--- the user has overridden them in their config and avoid adding our own bindings
	--- that would conflict.
	local c_keys = {
		["c"] = true,
		["C"] = true,
		["mapped:c"] = true,
		["mapped:C"] = true,
		["phys:c"] = true,
		["phys:C"] = true,
		["raw:c"] = true,
		["raw:C"] = true,
	}
	local v_keys = {
		["v"] = true,
		["V"] = true,
		["mapped:v"] = true,
		["mapped:V"] = true,
		["phys:v"] = true,
		["phys:V"] = true,
		["raw:v"] = true,
		["raw:V"] = true,
	}
	local ctrlsh_keys = {
		["CTRL|SHIFT"] = true,
		["SHIFT|CTRL"] = true,
	}

	for _, k in ipairs(keys) do
		if k.action["PasteFrom"] ~= nil then
			-- Capture PasteFrom bindings to mirror the paste action, rather than the literal
			-- chars sent by the source key (e.g. Ctrl+Shift+V). This allows users to maintain a single
			-- paste binding in their config and have it work both inside and outside of synchronize-panes mode,
			-- without having to worry about the underlying byte sequences or key combinations.
			t[#t + 1] = { key = k.key, mods = k.mods, action = broadcast_paste(k.action.PasteFrom) }
		elseif k.action["CopyTo"] ~= nil then
			-- Allow passthrough of existing CopyTo bindings, which are common in
			-- user configs and should not be mirrored.
			t[#t + 1] = { key = k.key, mods = k.mods, action = act.CopyTo(k.action.CopyTo) }
		elseif c_keys[k.key] and k.mods == "SUPER" then
			default_clips_override.super_c = false
			t[#t + 1] = k
		elseif v_keys[k.key] and k.mods == "SUPER" then
			default_clips_override.super_v = false
			t[#t + 1] = k
		elseif c_keys[k.key] and ctrlsh_keys[k.mods] then
			default_clips_override.ctrlsh_c = false
			t[#t + 1] = k
		elseif v_keys[k.key] and ctrlsh_keys[k.mods] then
			default_clips_override.ctrlsh_v = false
			t[#t + 1] = k
		elseif k.key == "Copy" and (k.mods == nil or k.mods == "") then
			default_clips_override.Copy = false
			t[#t + 1] = k
		elseif k.key == "Paste" and (k.mods == nil or k.mods == "") then
			default_clips_override.Paste = false
			t[#t + 1] = k
		elseif k.key == "Insert" and k.mods == "CTRL" then
			default_clips_override.ctrl_Insert = false
			t[#t + 1] = k
		elseif k.key == "Insert" and k.mods == "SHIFT" then
			default_clips_override.sh_Insert = false
			t[#t + 1] = k
		end
	end

	-- Quick select takes over the keyboard through an overlay, but the sync key
	-- table sits in front of it and would swallow the hint keys. So launching
	-- quick select ends synchronization first (press the toggle to resume).
	local has_quick_select = false
	for _, k in ipairs(keys) do
		local a = k.action
		if a == "QuickSelect" or (type(a) == "table" and (a["QuickSelect"] ~= nil or a["QuickSelectArgs"] ~= nil)) then
			has_quick_select = true
			t[#t + 1] = { key = k.key, mods = k.mods, action = M._leave_sync_then(a) }
		end
	end
	if not has_quick_select then
		t[#t + 1] = { key = " ", mods = "CTRL|SHIFT", action = M._leave_sync_then(act.QuickSelect) }
	end

	-- Start quick select from sync mode so we can route its keys (see above).
	local has_quick_select = false
	for _, k in ipairs(keys) do
		local a = k.action
		if a == "QuickSelect" or (type(a) == "table" and (a["QuickSelect"] ~= nil or a["QuickSelectArgs"] ~= nil)) then
			has_quick_select = true
			t[#t + 1] = { key = k.key, mods = k.mods, action = M._start_quick_select(a) }
		end
	end
	if not has_quick_select then
		-- The default binding is matched on the physical Space key, so cover
		-- every way WezTerm may name it.
		for _, name in ipairs({ "Space", " ", "phys:Space", "raw:65" }) do
			t[#t + 1] = { key = name, mods = "CTRL|SHIFT", action = M._start_quick_select(nil) }
		end
	end

	for type, enabled in pairs(default_clips_override) do
		if enabled then
			t[#t + 1] = clips_keys[type]
		end
	end

	return t
end

-- ---------------------------------------------------------------------------
-- Status indicators
-- ---------------------------------------------------------------------------

---@param window Window
local function update_status_bar(window)
	local cfg = M._cfg
	if not cfg or not cfg.indicator then
		return
	end
	if is_enabled(window:window_id()) then
		window:set_right_status(wezterm.format({
			{ Foreground = { AnsiColor = cfg.indicator_color or "#ab4444" } },
			---@diagnostic disable-next-line: missing-fields
			{ Attribute = { Intensity = "Bold" } },
			{ Text = " " .. cfg.status_text .. " " },
		}))
	end
end

---@param window Window
local function update_status_border(window)
	local cfg = M._cfg
	if not cfg or not cfg.border then
		return
	end
	if is_enabled(window:window_id()) then
		local run_cfg = window:effective_config()
		M._win_frame = run_cfg.window_frame or {}
		local colors = run_cfg.colors or {}
		M._split = colors.split or nil
		window:set_config_overrides({
			colors = {
				split = cfg.border_color or "#ab4444",
			},
			window_frame = {
				border_left_color = cfg.border_color or "#ab4444",
				border_right_color = cfg.border_color or "#ab4444",
				border_bottom_color = cfg.border_color or "#ab4444",
				border_top_color = cfg.border_color or "#ab4444",
				border_left_width = M._win_frame.border_left_width or "0.5cell",
				border_right_width = M._win_frame.border_right_width or "0.5cell",
				border_bottom_height = M._win_frame.border_bottom_height or "0.25cell",
				border_top_height = M._win_frame.border_top_height or "0.25cell",
			},
		})
	else
		local overrides = { window_frame = M._win_frame }
		if M._split then
			overrides.colors = { split = M._split }
		end
		window:set_config_overrides(overrides)
	end
end

-- ---------------------------------------------------------------------------
-- Public actions / helpers
-- ---------------------------------------------------------------------------

-- Toggle synchronization for the current GUI window.
M.toggle = wezterm.action_callback(function(window, pane)
	local cfg = M._cfg or default_config
	local id = window:window_id()
	local now_on = not is_enabled(id)
	M._qs[id] = nil
	set_enabled(id, now_on)

	if now_on then
		window:perform_action(
			act.ActivateKeyTable({
				name = cfg.key_table_name,
				one_shot = false,
				until_unknown = false,
				prevent_fallback = false,
			}),
			pane
		)
		update_status_bar(window)
		update_status_border(window)
	else
		window:perform_action("PopKeyTable", pane)
		update_status_border(window)
	end

	wezterm.emit("update-status", window, pane)
end)

-- Turn sync off, then run `action` (used for quick select, see build_key_table).
---@param action any
function M._leave_sync_then(action)
	return wezterm.action_callback(function(window, pane)
		if is_enabled(window:window_id()) then
			set_enabled(window:window_id(), false)
			window:perform_action("PopKeyTable", pane)
			update_status_border(window)
			wezterm.emit("update-status", window, pane)
		end
		window:perform_action(action, pane)
	end)
end

-- Starts quick select in the active pane and tracks it. When a match is
-- selected, it is copied (as quick select does by default); if it was selected
-- with an uppercase hint (copy + paste), the text is also pasted into the other
-- panes of the tab.
---@param orig any
function M._start_quick_select(orig)
	local args = {}
	if type(orig) == "table" and type(orig.QuickSelectArgs) == "table" then
		for k, v in pairs(orig.QuickSelectArgs) do
			args[k] = v
		end
	end
	local user_action = args.action
	args.skip_action_on_paste = false
	args.action = wezterm.action_callback(function(window, pane)
		local wid = window:window_id()
		local qs = M._qs[wid]
		M._qs[wid] = nil
		local text = window:get_selection_text_for_pane(pane)
		window:perform_action(user_action or act.CopyTo("ClipboardAndPrimarySelection"), pane)
		if qs and text ~= "" and qs.typed ~= qs.typed:lower() then
			local tab = window:active_tab()
			for _, p in ipairs(tab and tab:panes() or {}) do
				if p:pane_id() ~= pane:pane_id() then
					p:send_paste(text)
				end
			end
		end
	end)
	return wezterm.action_callback(function(window, pane)
		local wid = window:window_id()
		local existing = M._qs[wid]
		if existing and existing.pane_id ~= pane:pane_id() then
			close_other_quick_select(window, pane, existing)
		end
		M._qs[wid] = { pane_id = pane:pane_id(), typed = "" }
		window:perform_action(act.QuickSelectArgs(args), pane)
	end)
end

-- True if sync is currently enabled for the given GUI window. Useful for
-- composing your own status bar when indicator = false.
---@param window Window
---@return boolean
function M.is_synced(window)
	return is_enabled(window:window_id())
end

-- ---------------------------------------------------------------------------
-- Wiring
-- ---------------------------------------------------------------------------

-- Registered once at module load time (the plugin module is cached, so this
-- does not accumulate duplicate handlers across config reloads).
wezterm.on("update-status", function(window, _)
	update_status_bar(window)
end)

---@param config Config
---@param opts SyncPanesConfigBuilder?
---@return Config
function M.apply_to_config(config, opts)
	---@cast opts SyncPanesConfigBuilder
	opts = opts or {}
	---@type SyncPanesConfigBuilder
	local cfg = {}
	for k, v in pairs(default_config) do
		cfg[k] = v
	end
	for k, v in pairs(opts) do
		cfg[k] = v
	end
	if opts.keyboard_layout then
		cfg.needs_shift = M._needs_shift[opts.keyboard_layout]
	end
	if opts.needs_shift ~= nil then
		cfg.needs_shift = opts.needs_shift
	end
	---@cast cfg SyncPanesConfig
	M._cfg = cfg

	config.key_tables = config.key_tables or {}
	config.keys = config.keys or {}
	config.key_tables[cfg.key_table_name] = build_key_table(cfg, config.keys)

	table.insert(config.keys, {
		key = cfg.toggle_key,
		mods = cfg.toggle_mods,
		action = M.toggle,
	})

	return config
end

return M
