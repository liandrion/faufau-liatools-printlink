require "string"
require "table"
require "math"
require "lib/lib_UserKeybinds"
require "lib/lib_Slash"
require "lib/lib_InterfaceOptions"
require "lib/lib_TextFormat"

local MainHUDFrame = Component.GetFrame("CraftingDebugMainHUD")

local ioEnabled = true
local ioAlign = "LEFT"
local ioVAlign = "TOP"
local ioFont = "Narrow_15B"
local CraftingText = Component.GetWidget("craftingText")
local DebugKey
local PollCallback
local StartupRetryCallback
local StartupRetryCount = 0
local g_StartupLoaded = false
local CountdownCallback
local g_HudVisible = false
local g_ActiveBenches = {}
local SinenvironmentRefreshCallback

local function Quote(value)
	value = tostring(value)
	value = string.gsub(value, "\\", "\\\\")
	value = string.gsub(value, "\"", "\\\"")
	value = string.gsub(value, "\n", "\\n")
	value = string.gsub(value, "\r", "\\r")
	return "\"" .. value .. "\""
end

local function KeyText(key)
	if type(key) == "string" then
		return "[" .. Quote(key) .. "]"
	end
	return "[" .. tostring(key) .. "]"
end

local FormatValue
FormatValue = function(value, indent, seen)
	local valueType = type(value)
	if valueType == "nil" then
		return "nil"
	elseif valueType == "boolean" or valueType == "number" then
		return tostring(value)
	elseif valueType == "string" then
		return Quote(value)
	elseif valueType ~= "table" then
		return tostring(value)
	end

	seen = seen or {}
	if seen[value] then
		return "<cycle>"
	end
	seen[value] = true

	local prefix = string.rep("  ", indent)
	local childPrefix = string.rep("  ", indent + 1)
	local parts = {"{"}

	local numericKeys = {}
	for key, _ in pairs(value) do
		if type(key) == "number" and math.floor(key) == key then
			numericKeys[#numericKeys + 1] = key
		end
	end
	table.sort(numericKeys)

	local used = {}
	for _, key in ipairs(numericKeys) do
		used[key] = true
		parts[#parts + 1] = childPrefix .. FormatValue(value[key], indent + 1, seen)
	end

	local namedKeys = {}
	for key, _ in pairs(value) do
		if not used[key] then
			namedKeys[#namedKeys + 1] = key
		end
	end
	table.sort(namedKeys, function(left, right)
		return tostring(left) < tostring(right)
	end)

	for _, key in ipairs(namedKeys) do
		parts[#parts + 1] = childPrefix .. KeyText(key) .. " = " .. FormatValue(value[key], indent + 1, seen)
	end

	parts[#parts + 1] = prefix .. "}"
	seen[value] = nil
	return table.concat(parts, "\n")
end


local function CancelCountdown()
	if CountdownCallback then
		cancel_callback(CountdownCallback)
		CountdownCallback = nil
	end
end

local HALIGN_VALUES = {LEFT = "left", CENTER = "center", RIGHT = "right"}
local VALIGN_VALUES = {TOP = "top", CENTER = "center", BOTTOM = "bottom"}

local function ApplyAlignment()
	local halign = HALIGN_VALUES[ioAlign] or "left"
	local valign = VALIGN_VALUES[ioVAlign] or "top"
	if CraftingText then
		CraftingText:SetAlignment("halign", halign)
		CraftingText:SetAlignment("valign", valign)
	end
end

local function ApplyFontChoice()
	if not CraftingText then
		return
	end
	local validFonts = {
		Narrow15B = "Narrow_15B",
		Narrow20B = "Narrow_20B",
		Narrow26B = "Narrow_26B",
		Narrow32B = "Narrow_32B",
	}
	CraftingText:SetFont(validFonts[ioFont] or "Narrow_15B")
end

local function FormatDuration(seconds)
	seconds = math.max(0, math.ceil(tonumber(seconds) or 0))
	local hours = math.floor(seconds / 3600)
	local minutes = math.floor((seconds % 3600) / 60)
	local secs = seconds % 60
	if hours > 0 then
		return string.format("%02d:%02d:%02d", hours, minutes, secs)
	end
	return string.format("%02d:%02d", minutes, secs)
end

local function CancelStartupRetry()
	if StartupRetryCallback then
		cancel_callback(StartupRetryCallback)
		StartupRetryCallback = nil
	end
	StartupRetryCount = 12
end

local function CancelPoll()
	if PollCallback then
		cancel_callback(PollCallback)
		PollCallback = nil
	end
end

local StartBoundedStartupRetry
StartBoundedStartupRetry = function()
	if StartupRetryCallback then
		cancel_callback(StartupRetryCallback)
		StartupRetryCallback = nil
	end
	StartupRetryCount = 0

	local function RetryStartup()
		StartupRetryCallback = nil
		if not g_HudVisible or StartupRetryCount >= 12 then
			return
		end
		StartupRetryCount = StartupRetryCount + 1

		if Player and Player.IsReady() then
			local name, faction, race, sex, charId = Player.GetInfo()
			if charId then
				RequestWorkbenchData()
				StartupRetryCallback = callback(function()
					StartupRetryCallback = nil
					if not g_StartupLoaded then
						RetryStartup()
					end
				end, nil, 1)
				return
			end
		end
		StartupRetryCallback = callback(RetryStartup, nil, 1)
	end

	RetryStartup()
end

function OnSinvironmentToggled(args)
	if not ioEnabled or not g_HudVisible or type(args) ~= "table" or args.active ~= false then
		return
	end
	RequestWorkbenchData()
end

local function UpdateActiveJobDisplay()
	if not CraftingText then
		return
	end
	local hasLines = false
	local textFormat = TextFormat.Create()
	for _, bench in ipairs(g_ActiveBenches) do
		local elapsed = System.GetElapsedTime(bench.timestamp)
		local remaining = bench.remaining - elapsed
		if remaining > 0 then
			if hasLines then
				textFormat:AppendText("\n")
			end
			textFormat:AppendColor(nil)
			textFormat:AppendText(bench.name)
			textFormat:AppendText("\n")
			textFormat:AppendText(FormatDuration(remaining))
			hasLines = true
		elseif remaining <= 0 or bench.remaining == 0 then
			if hasLines then
				textFormat:AppendText("\n")
			end
			textFormat:AppendColor(nil)
			textFormat:AppendText(bench.name)
			textFormat:AppendText("\n")
			textFormat:AppendColor("#40FF40")
			textFormat:AppendText("READY")
			hasLines = true
		end
	end
	if hasLines then
		textFormat:ApplyTo(CraftingText)
	else
		CraftingText:SetText("")
	end
end

local function WorkbenchResponse(args, err)
	log("PrintLink: WorkbenchResponse called; args=" .. tostring(args) .. " err=" .. tostring(err))
	if not err and args then
		g_StartupLoaded = true
	end
	if StartupRetryCallback then
		cancel_callback(StartupRetryCallback)
		StartupRetryCallback = nil
	end
	if err then
		if CraftingText then
			CraftingText:SetText("")
		end
		return
	end

	if not args then
		if CraftingText then
			CraftingText:SetText("")
		end
		return
	end

	local lines = {}
	local minRemaining = nil
	local workbenchTimestamp = System.GetClientTime()
	g_ActiveBenches = {}
	for _, bench in pairs(args) do
		if bench and bench.blueprint_id and tostring(bench.blueprint_id) ~= "0" then
			local remaining = tonumber(bench.seconds_remaining) or 0
			if remaining >= 0 then
				if not minRemaining or remaining < minRemaining then
					minRemaining = remaining
				end
				local itemInfo = Game.GetRootItemInfo(bench.blueprint_id)
				if not itemInfo then
					itemInfo = Game.GetItemInfoByType(bench.blueprint_id)
				end
				local itemName = (itemInfo and itemInfo.name) or tostring(bench.blueprint_id)
				g_ActiveBenches[#g_ActiveBenches + 1] = {
					name = itemName,
					remaining = remaining,
					timestamp = workbenchTimestamp,
				}
			end
		end
	end

	if #g_ActiveBenches == 0 then
		CancelCountdown()
		if CraftingText then
			CraftingText:SetText("Nothing crafting boss?\nPrinter's empty!")
		end
	else
		UpdateActiveJobDisplay()
	end

	CancelCountdown()
	if minRemaining and g_HudVisible then
		local function TickCountdown()
			CountdownCallback = nil
			if not g_HudVisible or #g_ActiveBenches == 0 then
				return
			end
			UpdateActiveJobDisplay()
			local anyRemaining = false
			for _, bench in ipairs(g_ActiveBenches) do
				if bench.remaining - System.GetElapsedTime(bench.timestamp) > 0 then
					anyRemaining = true
					break
				end
			end
			-- READY jobs stay in the bench list until the server removes their
			-- blueprint. Keep ticking while at least one pending timer remains.
			if anyRemaining then
				CountdownCallback = callback(TickCountdown, nil, 1)
			end
		end
		CountdownCallback = callback(TickCountdown, nil, 1)
	end

end

function RequestWorkbenchData()
	if not g_HudVisible then
		return
	end
	if not Player or not Player.IsReady() then
		return
	end

	local name, faction, race, sex, charId = Player.GetInfo()
	if not charId then
		return
	end

	local url = System.GetOperatorSetting("clientapi_host") ..
		"/api/v3/characters/" .. tostring(charId) .. "/manufacturing/workbenches"
	if HTTP.IsRequestPending(url) then
		return
	end

	HTTP.IssueRequest(url, "GET", nil, WorkbenchResponse)
end

function OnComponentLoad()
	log("PrintLink: component loaded")
	MainHUDFrame = Component.GetFrame("CraftingDebugMainHUD")
	InterfaceOptions.SaveVersion(1.0)
	InterfaceOptions.AddMovableFrame({
		frame = MainHUDFrame,
		label = "PrintLink",
		scalable = true,
	})
	InterfaceOptions.AddCheckBox({id="ENABLED", label="Enable PrintLink", default=true})
	InterfaceOptions.AddChoiceMenu({id="ALIGN", label="Horizontal alignment", button="listmenu", default="LEFT"})
	InterfaceOptions.AddChoiceEntry({menuId="ALIGN", val="LEFT", label="Left"})
	InterfaceOptions.AddChoiceEntry({menuId="ALIGN", val="CENTER", label="Center"})
	InterfaceOptions.AddChoiceEntry({menuId="ALIGN", val="RIGHT", label="Right"})
	InterfaceOptions.AddChoiceMenu({id="VALIGN", label="Vertical alignment", button="listmenu", default="TOP"})
	InterfaceOptions.AddChoiceEntry({menuId="VALIGN", val="TOP", label="Top"})
	InterfaceOptions.AddChoiceEntry({menuId="VALIGN", val="CENTER", label="Center"})
	InterfaceOptions.AddChoiceEntry({menuId="VALIGN", val="BOTTOM", label="Bottom"})
	InterfaceOptions.AddChoiceMenu({id="FONT_CHOICE", label="Font size", button="listmenu", default="Narrow15B"})
	InterfaceOptions.AddChoiceEntry({menuId="FONT_CHOICE", val="Narrow15B", label="15pt Bold"})
	InterfaceOptions.AddChoiceEntry({menuId="FONT_CHOICE", val="Narrow20B", label="20pt Bold"})
	InterfaceOptions.AddChoiceEntry({menuId="FONT_CHOICE", val="Narrow26B", label="26pt Bold"})
	InterfaceOptions.AddChoiceEntry({menuId="FONT_CHOICE", val="Narrow32B", label="32pt Bold"})
	InterfaceOptions.NotifyOnLoaded(true)
	InterfaceOptions.SetCallbackFunc(function(id, val)
		if id == "__LOADED" then
			ApplyAlignment()
			ApplyFontChoice()
		elseif id == "ALIGN" then
			ioAlign = HALIGN_VALUES[tostring(val)] and tostring(val) or "LEFT"
			ApplyAlignment()
		elseif id == "VALIGN" then
			ioVAlign = VALIGN_VALUES[tostring(val)] and tostring(val) or "TOP"
			ApplyAlignment()
		elseif id == "FONT_CHOICE" then
			ioFont = tostring(val)
			ApplyFontChoice()
		elseif id == "ENABLED" then
			ioEnabled = val == true or val == "true"
			if not ioEnabled then
				CancelStartupRetry()
				CancelPoll()
				CancelCountdown()
				g_HudVisible = false
				if MainHUDFrame then MainHUDFrame:Hide() end
			else
				if MainHUDFrame then MainHUDFrame:Show() end
				g_HudVisible = true
				RequestWorkbenchData()
			end
			InterfaceOptions.DisableFrameMobility(MainHUDFrame, not ioEnabled)
		end
	end, "PrintLink")
	CraftingText = Component.GetWidget("craftingText")
	ApplyAlignment()
	ApplyFontChoice()

	if not MainHUDFrame then
		warn("CraftingDebug: missing frame CraftingDebugMainHUD")
		return
	end

	if CraftingText then
		CraftingText:Show(true)
		CraftingText:SetText("PRINTLINK LOADED")
	else
		warn("CraftingDebug: missing widget craftingText")
	end


	DebugKey = UserKeybinds.Create()
	DebugKey:RegisterAction("CraftingDebug", ToggleCraftingDebug, "press")

	LIB_SLASH.BindCallback({
		slash_list = "printlink, craftdebug",
		description = "Toggle the PrintLink crafting HUD",
		func = ToggleCraftingDebug
	})

	g_StartupLoaded = false
	g_HudVisible = true
	StartBoundedStartupRetry()
	g_HudVisible = MainHUDFrame and MainHUDFrame:IsVisible() or false
end

function ToggleCraftingDebug()
	if not ioEnabled then
		return
	end
	if MainHUDFrame and MainHUDFrame:IsVisible() then
		g_HudVisible = false
		CancelStartupRetry()
		CancelPoll()
		CancelCountdown()
		MainHUDFrame:Hide()
	else
		if MainHUDFrame then
			g_HudVisible = true
			MainHUDFrame:Show()
			RequestWorkbenchData()
		end
	end
end

function OnOpen()
	if not ioEnabled then
		if MainHUDFrame then MainHUDFrame:Hide() end
		return
	end
	g_HudVisible = true
	if MainHUDFrame then
		MainHUDFrame:SetInteractable(true)
		MainHUDFrame:SetFocus()
	end
	Component.SetInputMode("cursor")
	g_StartupLoaded = false
	StartBoundedStartupRetry()
end

function OnClose()
	g_HudVisible = false
	CancelStartupRetry()
	CancelPoll()
	CancelCountdown()
	if MainHUDFrame then
		MainHUDFrame:SetInteractable(false)
	end
	Component.SetInputMode(nil)
end

function OnEscape()
	if MainHUDFrame and MainHUDFrame:IsVisible() then
		MainHUDFrame:Hide()
	end
end
