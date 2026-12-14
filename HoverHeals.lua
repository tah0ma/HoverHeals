-- Hover Heals
-- Limits the default UI's "Enable Mouseover Cast" option to unit frames.
--
-- The default UI decides the cast target in SecureButton_GetModifiedUnit
-- (Blizzard_FrameXML/SecureTemplates.lua): when an action button fires and its
-- "checkmouseovercast" attribute is set, the cast goes to the "mouseover" unit
-- if one exists. "mouseover" does not say where the cursor is, so nameplates
-- and characters in the world count as well as unit frames.
--
-- The enableMouseoverCast CVar is secure and cannot be changed in combat, so
-- this addon leaves it alone and drives the per-button attribute instead:
-- false normally, true only while the cursor is on a unit frame. Action
-- buttons are protected, so in combat they can only be changed from secure
-- handler snippets. That is why the hover logic below is written as strings.

local header = CreateFrame("Frame", "HoverHealsHeader", UIParent, "SecureHandlerStateTemplate")

---------------------------------------------------------------------------
-- Secure side. The word for a Lua closure must not appear inside a snippet,
-- comments included: the restricted compiler rejects any body containing it.

header:Execute([[
	buttons = newtable()    -- action buttons this addon controls
	exact = newtable()      -- unit frames whose clickable area is their whole rect
	contained = newtable()  -- [frame] = true if the clickable area fits inside the rect
	hovered = nil           -- unit frame the cursor is on
	active = false          -- value last written to the buttons
	bypass = false          -- true while the addon is switched off
]])

-- Writes the current answer to every button, only when it changes.
header:SetAttribute("Apply", [[
	local want = bypass or hovered ~= nil
	if want ~= active then
		active = want
		for _, button in ipairs(buttons) do
			button:SetAttribute("checkmouseovercast", want)
		end
	end
]])

-- Run before a unit frame's own OnEnter / OnLeave / OnHide. Here "self" is the
-- unit frame and "control" is the header. The wrapper only runs these for real
-- cursor movement, which is why OnHide is wrapped too: a frame that vanishes
-- under the cursor would otherwise leave mouseover casting switched on.
local ON_ENTER = [[
	hovered = self
	control:RunAttribute("Apply")
]]
local ON_LEAVE = [[
	if hovered == self then
		hovered = nil
		control:RunAttribute("Apply")
	end
]]
local WRAPS = { OnEnter = ON_ENTER, OnLeave = ON_LEAVE, OnHide = ON_LEAVE }

-- Safety net for what enter/leave cannot see, such as a frame moving or
-- appearing under a cursor that is standing still. It runs whenever the
-- mouseover unit appears or disappears (the state driver polls 5 times a
-- second) and rechecks the cursor against frame rectangles. A rectangle is
-- only trusted to clear the state when the clickable area fits inside it, and
-- only trusted to set the state when the two are identical.
header:SetAttribute("_onstate-mouseover", [[
	if hovered and contained[hovered] and not (hovered:IsVisible() and hovered:IsUnderMouse()) then
		hovered = nil
	end
	if not hovered and newstate == 1 then
		for _, frame in ipairs(exact) do
			if frame:IsVisible() and frame:IsUnderMouse() then
				hovered = frame
				break
			end
		end
	end
	self:RunAttribute("Apply")
]])
RegisterStateDriver(header, "mouseover", "[@mouseover,exists] 1; 0")

---------------------------------------------------------------------------
-- Insecure side: finds buttons and unit frames and hands them to the header.
-- None of this is allowed in combat, so it waits for combat to end.

local managedButtons, numButtons = {}, 0
local unitFrames, numUnitFrames = {}, 0
local scanQueued, scanAfterCombat = false, false

local function Print(message)
	print("|cff33ff99Hover Heals:|r " .. message)
end

local function RegisterButton(button)
	if managedButtons[button] or not button:IsProtected() then
		return
	end
	managedButtons[button] = true
	numButtons = numButtons + 1
	header:SetFrameRef("button", button)
	header:Execute([[
		local button = self:GetFrameRef("button")
		tinsert(buttons, button)
		button:SetAttribute("checkmouseovercast", active)
	]])
end

-- A unit frame is any explicitly protected frame with a "unit" attribute. That
-- covers the default frames and third-party ones. Wrapped snippets only run
-- for explicitly protected frames, which nameplate frames are not.
local function IsUnitFrame(frame)
	if frame:IsForbidden() then
		return false
	end
	local _, explicitlyProtected = frame:IsProtected()
	if not explicitlyProtected then
		return false
	end
	-- Nameplate frames get a unit attribute from the same code raid frames
	-- use. They must never qualify, whatever their protection status.
	local unit = frame:GetAttribute("unit")
	return type(unit) == "string" and unit ~= "" and not strfind(strlower(unit), "^nameplate")
end

local function RegisterUnitFrame(frame)
	local wrapped = unitFrames[frame]
	if not wrapped then
		wrapped = {}
		unitFrames[frame] = wrapped
		numUnitFrames = numUnitFrames + 1

		local left, right, top, bottom = frame:GetHitRectInsets()
		header:SetFrameRef("frame", frame)
		header:SetAttribute("frame-exact", left == 0 and right == 0 and top == 0 and bottom == 0)
		header:SetAttribute("frame-contained", left >= 0 and right >= 0 and top >= 0 and bottom >= 0)
		header:Execute([[
			local frame = self:GetFrameRef("frame")
			if self:GetAttribute("frame-exact") then
				tinsert(exact, frame)
			end
			if self:GetAttribute("frame-contained") then
				contained[frame] = true
			end
		]])
	end

	-- Wrap again if something replaced a script with SetScript since last time.
	for script, body in pairs(WRAPS) do
		local current = frame:GetScript(script)
		if current == nil or current ~= wrapped[script] then
			header:WrapScript(frame, script, body)
			wrapped[script] = frame:GetScript(script)
		end
	end
end

local function Scan()
	scanQueued = false
	if InCombatLockdown() then
		scanAfterCombat = true
		return
	end
	scanAfterCombat = false

	-- One pass over every frame in the UI. Action buttons are the frames that
	-- carry "checkmouseovercast"; ActionBarActionButtonMixin:OnLoad sets it.
	local frame = EnumerateFrames()
	while frame do
		if not frame:IsForbidden() then
			if frame:GetAttribute("checkmouseovercast") then
				RegisterButton(frame)
			elseif not managedButtons[frame] and IsUnitFrame(frame) then
				RegisterUnitFrame(frame)
			end
		end
		frame = EnumerateFrames(frame)
	end
end

local function QueueScan()
	if not scanQueued then
		scanQueued = true
		C_Timer.After(0.5, Scan)
	end
end

local function SetBypass(off)
	if off then
		header:Execute([[ bypass = true; self:RunAttribute("Apply") ]])
	else
		header:Execute([[ bypass = false; self:RunAttribute("Apply") ]])
	end
end

-- The game's own option is off by default and stored per character. Turn it
-- on once per character so the addon works straight after install. After
-- that the player's choice is left alone, and a reminder is printed instead.
local optionAfterCombat = false
local OPTION_REMINDER = "\"Enable Mouseover Cast\" is off for this character, so there is nothing to limit. Turn it on under Options > Gameplay > Combat."

local function EnsureGameOption()
	if GetCVarBool("enableMouseoverCast") then
		HoverHealsCharDB.optionHandled = true
	elseif HoverHealsCharDB.optionHandled then
		Print(OPTION_REMINDER)
	elseif InCombatLockdown() then
		-- The CVar is secure and cannot be set in combat.
		optionAfterCombat = true
	else
		C_CVar.SetCVar("enableMouseoverCast", "1")
		if GetCVarBool("enableMouseoverCast") then
			HoverHealsCharDB.optionHandled = true
			Print("Turned on the game's \"Enable Mouseover Cast\" option for this character. Mouseover casting now works on unit frames only.")
		else
			Print(OPTION_REMINDER)
		end
	end
end

---------------------------------------------------------------------------

local events = CreateFrame("Frame")
events:RegisterEvent("PLAYER_LOGIN")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("GROUP_ROSTER_UPDATE")
events:RegisterEvent("PLAYER_REGEN_ENABLED")
events:SetScript("OnEvent", function(_, event, ...)
	if event == "PLAYER_LOGIN" then
		HoverHealsDB = HoverHealsDB or {}
		HoverHealsCharDB = HoverHealsCharDB or {}
		if HoverHealsDB.disabled then
			SetBypass(true)
		end
		-- Raid, party and arena frames are created and assigned on demand.
		-- Nameplates pass through here too, so this has to stay cheap.
		if CompactUnitFrame_SetUnit then
			hooksecurefunc("CompactUnitFrame_SetUnit", function(frame, unit)
				if unit and not unitFrames[frame] and IsUnitFrame(frame) then
					if InCombatLockdown() then
						scanAfterCombat = true
					else
						RegisterUnitFrame(frame)
					end
				end
			end)
		end
		Scan()
	elseif event == "PLAYER_REGEN_ENABLED" then
		if scanAfterCombat then
			Scan()
		end
		if optionAfterCombat then
			optionAfterCombat = false
			EnsureGameOption()
		end
	else
		QueueScan()
		local isInitialLogin, isReloadingUi = ...
		if event == "PLAYER_ENTERING_WORLD" and (isInitialLogin or isReloadingUi) then
			-- The option arrives from the server, so give it a moment to load.
			C_Timer.After(5, EnsureGameOption)
		end
	end
end)

SLASH_HOVERHEALS1 = "/hoverheals"
SlashCmdList.HOVERHEALS = function(message)
	message = strlower(strtrim(message or ""))
	if message == "on" or message == "off" then
		if InCombatLockdown() then
			Print("Can't switch on or off in combat.")
			return
		end
		HoverHealsDB.disabled = (message == "off")
		SetBypass(HoverHealsDB.disabled)
	elseif message == "scan" then
		Scan()
	end

	local armed = false
	for button in pairs(managedButtons) do
		armed = button:GetAttribute("checkmouseovercast") and true or false
		break
	end
	local modifier = GetModifiedClick("MOUSEOVERCAST") or "NONE"
	Print(HoverHealsDB.disabled
		and "OFF. Mouseover casting behaves as the default UI does."
		or "ON. Mouseover casting is limited to unit frames.")
	Print(format("Game option \"Enable Mouseover Cast\": %s (key: %s).",
		GetCVarBool("enableMouseoverCast") and "on" or "OFF", modifier))
	Print(format("Watching %d unit frames, controlling %d action buttons. Cursor on a unit frame right now: %s.",
		numUnitFrames, numButtons, armed and "yes" or "no"))
	Print("Commands: /hoverheals on, /hoverheals off, /hoverheals scan")
end
