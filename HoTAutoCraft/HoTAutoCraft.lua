-- HoT AutoCraft
-- Repeats a forge recipe a set number of times and re-adds the catalysts that
-- were in the catalyst slots when the batch was started.
-- Requires the Hour of Twilight client (Crafting API).

local ADDON_NAME = ... or "HoTAutoCraft"
local IS_HOT = type(CraftingIsOpen) == "function"

local PREFIX = "|cff33ff99HoT AutoCraft:|r "
local TICK_INTERVAL = 0.15
local MONITOR_INTERVAL = 0.50
local MAX_COUNT = 10000
local LIST_ROWS = 8
local ROW_HEIGHT = 18

local db
local frame, statusText, startButton, stopButton, countBox, searchBox, selectedText
local rows = {}

local recipes = {}
local filtered = {}
local filterText = ""
local recipe

local running = false
local state = "idle" -- idle | select | prepare | waiting
local remaining = 0
local totalDone = 0
local waitTimer = 0
local windowSuppressed = false
local catalysts = {}
local catalystUnavailable = {}

local UpdateStatus, ShowWindow, HideWindow, StartAutomation, FinishAutomation
local RebuildRows, UpdateSelectedLabel, SelectRecipe, RefreshRecipes

local autoFrame = CreateFrame("Frame")
autoFrame:Hide()

local monitor = CreateFrame("Frame")
local eventFrame = CreateFrame("Frame")

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function Msg(text)
	print(PREFIX .. text)
end

local function ShortText(text, maxLength)
	text = tostring(text or "")
	if string.len(text) > maxLength then
		return string.sub(text, 1, maxLength - 3) .. "..."
	end
	return text
end

local function ItemName(entry, fallback)
	local name = entry and GetItemInfo(entry)
	if name then
		return name
	end
	return fallback .. " " .. tostring(entry)
end

local function NormalizeEntry(entry)
	if type(entry) == "number" then
		return entry
	end
	if type(entry) == "string" then
		return tonumber(entry) or tonumber(string.match(entry, "item:(%d+)"))
	end
	return nil
end

local function InitDB()
	HoTAutoCraftDB = HoTAutoCraftDB or {}
	db = HoTAutoCraftDB
	if db.count == nil then
		db.count = 1
	end
	if db.pos and (not db.pos.point or not db.pos.relPoint) then
		db.pos = nil
	end
	if db.recipe and (not db.recipe.pattern or not db.recipe.material) then
		db.recipe = nil
	end
	windowSuppressed = false
end

---------------------------------------------------------------------------
-- Recipe data
---------------------------------------------------------------------------

local function MakeRecipe(pattern, material, result, cost)
	local rname = ItemName(result, "Item")
	local pname = ItemName(pattern, "Pattern")
	local mname = ItemName(material, "Material")
	return {
		pattern = pattern,
		material = material,
		result = result,
		scrapCost = cost,
		rname = rname,
		pname = pname,
		mname = mname,
		search = string.lower(rname .. " " .. pname .. " " .. mname .. " " ..
			tostring(result) .. " " .. tostring(pattern) .. " " .. tostring(material)),
	}
end

local function SortRecipes()
	table.sort(recipes, function(a, b)
		if a.rname ~= b.rname then
			return a.rname < b.rname
		end
		if a.mname ~= b.mname then
			return a.mname < b.mname
		end
		return tostring(a.pattern) < tostring(b.pattern)
	end)
end

function RefreshRecipes()
	recipes = {}
	if IS_HOT and CraftingGetNumRecipes and CraftingGetRecipeInfo then
		local count = CraftingGetNumRecipes() or 0
		for index = 1, count do
			local pattern, material, result, cost = CraftingGetRecipeInfo(index)
			if pattern and material then
				recipes[#recipes + 1] = MakeRecipe(pattern, material, result, cost)
			end
		end
	end
	SortRecipes()

	-- Keep the current choice in sync with the refreshed data, or restore the
	-- saved one once the recipe data is available.
	recipe = nil
	if db and db.recipe then
		for _, entry in ipairs(recipes) do
			if entry.pattern == db.recipe.pattern and entry.material == db.recipe.material then
				recipe = entry
				break
			end
		end
	end

	RebuildRows()
	UpdateSelectedLabel()
	UpdateStatus()
end

---------------------------------------------------------------------------
-- Recipe list and selection
---------------------------------------------------------------------------

function RebuildRows()
	filtered = {}
	for _, entry in ipairs(recipes) do
		if filterText == "" or string.find(entry.search, filterText, 1, true) then
			filtered[#filtered + 1] = entry
		end
	end

	for index = 1, LIST_ROWS do
		local row = rows[index]
		local entry = filtered[index]
		row.recipe = entry
		if entry then
			row.label:SetText(ShortText(entry.rname .. "  (" .. entry.mname .. ")", 48))
			local selected = recipe and recipe.pattern == entry.pattern and recipe.material == entry.material
			if selected then
				row.label:SetTextColor(1, 0.82, 0)
			else
				row.label:SetTextColor(1, 1, 1)
			end
			row:Show()
		else
			row.label:SetText("")
			row:Hide()
		end
	end
end

function UpdateSelectedLabel()
	if not selectedText then
		return
	end
	if recipe then
		selectedText:SetText("Selected: " .. ShortText(recipe.rname .. " (" .. recipe.mname .. ")", 54))
	elseif db and db.recipe and db.recipe.rname then
		selectedText:SetText("Selected: " .. ShortText(db.recipe.rname, 40) .. " (open the forge to load it)")
	else
		selectedText:SetText("Selected: none")
	end
end

function SelectRecipe(entry)
	recipe = entry
	if db then
		db.recipe = {
			pattern = entry.pattern,
			material = entry.material,
			result = entry.result,
			rname = entry.rname,
			mname = entry.mname,
		}
	end
	RebuildRows()
	UpdateSelectedLabel()
	UpdateStatus()
end

local function UseCurrentSelection()
	if not (IS_HOT and CraftingIsOpen and CraftingIsOpen()) then
		Msg("Please open the forge first.")
		return
	end
	if not CraftingGetSelection then
		return
	end
	local pattern, material = CraftingGetSelection()
	if not pattern or not material then
		Msg("Select a pattern and a material in the forge window first.")
		return
	end

	local entry
	for _, candidate in ipairs(recipes) do
		if candidate.pattern == pattern and candidate.material == material then
			entry = candidate
			break
		end
	end
	if not entry then
		local result, cost = CraftingGetRecipe(pattern, material)
		if not result then
			Msg("The current pattern and material are not a valid recipe.")
			return
		end
		entry = MakeRecipe(pattern, material, result, cost)
	end
	SelectRecipe(entry)
end

---------------------------------------------------------------------------
-- Automation
---------------------------------------------------------------------------

function FinishAutomation(message)
	if not running then
		return
	end
	running = false
	state = "idle"
	autoFrame:Hide()
	if message then
		Msg(message)
	end
	UpdateStatus()
end

local function CaptureCatalysts()
	catalysts = {}
	catalystUnavailable = {}
	if not (IS_HOT and CraftingGetCatalyst) then
		return
	end
	for slot = 1, 2 do
		local entry = NormalizeEntry(CraftingGetCatalyst(slot))
		if entry then
			catalysts[#catalysts + 1] = entry
		end
	end
end

local function FindItemInBags(itemID)
	local maxBag = NUM_BAG_SLOTS or 4
	for bag = 0, maxBag do
		local slots = GetContainerNumSlots(bag) or 0
		for slot = 1, slots do
			local _, count, locked, _, _, _, link = GetContainerItemInfo(bag, slot)
			if link and count and count > 0 and not locked then
				local id = tonumber(string.match(link, "item:(%d+)"))
				if id == itemID then
					return bag, slot
				end
			end
		end
	end
end

-- Adds the remembered catalysts one per tick. Returns true when it needs
-- another tick to continue.
local function EnsureCatalysts()
	if #catalysts == 0 then
		return false
	end

	local slotted = {}
	for slot = 1, 2 do
		local entry = NormalizeEntry(CraftingGetCatalyst(slot))
		if entry then
			slotted[entry] = (slotted[entry] or 0) + 1
		end
	end

	for _, entry in ipairs(catalysts) do
		if not catalystUnavailable[entry] then
			if (slotted[entry] or 0) > 0 then
				slotted[entry] = slotted[entry] - 1
			else
				local bag, slot = FindItemInBags(entry)
				if bag then
					PickupContainerItem(bag, slot)
					if CursorHasItem() then
						local added = CraftingAddCursorCatalyst()
						if CursorHasItem() then
							ClearCursor()
						end
						if not added then
							catalystUnavailable[entry] = true
						end
					else
						-- Could not pick the item up; do not retry it forever.
						catalystUnavailable[entry] = true
					end
					return true
				end
			end
		end
	end
	return false
end

function StartAutomation()
	if not IS_HOT then
		Msg("This addon requires the HoT client.")
		return
	end
	if not db or running then
		return
	end
	if not (CraftingIsOpen and CraftingIsOpen()) then
		Msg("Please open the forge first.")
		ShowWindow(true)
		return
	end
	if CursorHasItem() then
		Msg("Please drop the item on your cursor first.")
		return
	end
	if not recipe then
		Msg("Please select a recipe first.")
		return
	end
	if not CraftingGetRecipe(recipe.pattern, recipe.material) then
		Msg("That recipe is no longer available. Please select it again.")
		RefreshRecipes()
		return
	end

	local count = tonumber(countBox and countBox:GetText() or "")
	count = math.floor(count or 0)
	if count < 1 then
		count = 1
	end
	if count > MAX_COUNT then
		count = MAX_COUNT
	end
	if countBox then
		countBox:SetText(tostring(count))
	end
	db.count = count

	if CraftingGetMode() ~= 0 then
		CraftingSetMode(0)
	end
	if not (CraftingCanCraft and CraftingCanCraft()) then
		Msg("Crafting is not allowed at this forge.")
		return
	end

	CaptureCatalysts()
	remaining = count
	totalDone = 0
	state = "select"
	running = true
	waitTimer = 0
	autoFrame:Show()
	Msg("Starting: " .. recipe.rname .. " x" .. count .. ".")
	UpdateStatus()
end

local function Tick()
	if not running then
		return
	end
	if not CraftingIsOpen() then
		FinishAutomation("Forge closed.")
		return
	end
	if CraftingGetMode() ~= 0 then
		CraftingSetMode(0)
		return
	end
	if CursorHasItem() then
		ClearCursor()
		return
	end
	if CraftingIsBusy() then
		return
	end

	if remaining <= 0 then
		FinishAutomation("Done! Crafted " .. totalDone .. " item(s).")
		return
	end
	if not (CraftingCanCraft and CraftingCanCraft()) then
		FinishAutomation("Crafting is not allowed at this forge.")
		return
	end

	if state == "waiting" then
		state = "prepare"
	end

	if state == "select" then
		CraftingSetPattern(recipe.pattern)
		CraftingSetMaterial(recipe.material)
		state = "prepare"
		return
	end

	if state == "prepare" then
		local pattern, material = CraftingGetSelection()
		if pattern ~= recipe.pattern or material ~= recipe.material then
			CraftingSetPattern(recipe.pattern)
			CraftingSetMaterial(recipe.material)
			return
		end
		if EnsureCatalysts() then
			return
		end
		if CursorHasItem() then
			ClearCursor()
			return
		end
		if not CraftingGetRecipe(recipe.pattern, recipe.material) then
			FinishAutomation("That recipe is no longer available.")
			RefreshRecipes()
			return
		end
		if CraftingCraft() then
			state = "waiting"
			UpdateStatus()
		else
			FinishAutomation("Could not start the craft.")
		end
		return
	end

	state = "prepare"
end

autoFrame:SetScript("OnUpdate", function(_, elapsed)
	if not running then
		return
	end
	waitTimer = waitTimer + elapsed
	if waitTimer < TICK_INTERVAL then
		return
	end
	waitTimer = 0
	Tick()
end)

local function DropCatalystsAndRetry(reason)
	catalysts = {}
	catalystUnavailable = {}
	if IS_HOT and CraftingIsOpen() then
		if CraftingRemoveCatalyst then
			CraftingRemoveCatalyst(1)
			CraftingRemoveCatalyst(2)
		end
	end
	Msg(reason .. " Continuing without catalysts.")
	state = "select"
end

local function OnCraftResult(code, resultEntry)
	if not running then
		return
	end
	code = tonumber(code) or -1

	if code == 0 then
		totalDone = totalDone + 1
		remaining = remaining - 1
		if remaining <= 0 then
			FinishAutomation("Done! Crafted " .. totalDone .. " item(s).")
		else
			state = "select"
			UpdateStatus()
		end
		return
	end

	if code == 7 then
		-- Busy: try again on the next tick.
		state = "select"
		return
	end

	if code == 5 or code == 10 or code == 11 then
		if #catalysts > 0 then
			DropCatalystsAndRetry("The catalysts were not accepted.")
			return
		end
	end

	if code == 1 then
		FinishAutomation("You are not at the forge.")
	elseif code == 2 then
		FinishAutomation("Wrong game mode for this recipe.")
	elseif code == 3 then
		FinishAutomation("That recipe is no longer available.")
		RefreshRecipes()
	elseif code == 4 then
		FinishAutomation("Not enough scrap.")
	elseif code == 6 then
		FinishAutomation("Your bags are full.")
	elseif code == 255 then
		FinishAutomation("The server did not respond.")
	else
		FinishAutomation("Craft error (code " .. code .. ").")
	end
end

local function OnCraftingError(code)
	if not running then
		return
	end
	code = tonumber(code) or -1
	if code == 6 then
		-- Busy: retry on the next tick.
		return
	elseif code == 3 or code == 7 then
		-- Refused catalyst or catalyst conflict.
		if #catalysts > 0 then
			DropCatalystsAndRetry("A catalyst was refused.")
		end
	elseif code == 5 then
		-- Item locked: retry on the next tick.
		return
	end
end

---------------------------------------------------------------------------
-- User interface
---------------------------------------------------------------------------

function UpdateStatus()
	if not statusText then
		return
	end

	if not IS_HOT then
		statusText:SetText("This addon requires the HoT client.")
		if startButton then startButton:Disable() end
		if stopButton then stopButton:Disable() end
		return
	end

	if running then
		local planned = totalDone + remaining
		if state == "waiting" then
			statusText:SetText("Crafting ... " .. (totalDone + 1) .. "/" .. planned)
		else
			statusText:SetText("Preparing ... " .. (totalDone + 1) .. "/" .. planned)
		end
		if startButton then startButton:Disable() end
		if stopButton then stopButton:Enable() end
		return
	end

	if startButton then startButton:Enable() end
	if stopButton then stopButton:Disable() end

	if not (CraftingIsOpen and CraftingIsOpen()) then
		if db and db.recipe and db.recipe.rname then
			statusText:SetText("Open the forge to craft " .. ShortText(db.recipe.rname, 36) .. ".")
		else
			statusText:SetText("Open the forge to choose a recipe.")
		end
		return
	end

	if not recipe then
		if #filtered > LIST_ROWS then
			statusText:SetText(#filtered .. " recipes found. Refine the search to see more.")
		else
			statusText:SetText("Search for a recipe above, then click it in the list.")
		end
		return
	end

	statusText:SetText("Ready: " .. ShortText(recipe.rname, 40) .. ". Enter how many and click Start.")
end

function ShowWindow(force)
	if not frame then
		return
	end
	if force then
		windowSuppressed = false
	end
	frame:Show()
	UpdateStatus()
end

function HideWindow(suppress)
	if not frame then
		return
	end
	frame:Hide()
	if suppress then
		windowSuppressed = true
	end
end

local function CreateUI()
	if frame or not db then
		return
	end

	frame = CreateFrame("Frame", "HoTAutoCraftFrame", UIParent)
	frame:SetWidth(340)
	frame:SetHeight(400)
	frame:SetFrameStrata("FULLSCREEN_DIALOG")
	frame:SetToplevel(true)
	frame:SetClampedToScreen(true)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetBackdrop({
		bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
		edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
		tile = true,
		tileSize = 32,
		edgeSize = 32,
		insets = { left = 11, right = 12, top = 12, bottom = 11 },
	})
	frame:SetScript("OnDragStart", frame.StartMoving)
	frame:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		db.pos = { point = point, relPoint = relPoint, x = x, y = y }
	end)

	if db.pos then
		frame:SetPoint(db.pos.point, UIParent, db.pos.relPoint, db.pos.x, db.pos.y)
	else
		frame:SetPoint("TOPLEFT", UIParent, "TOPLEFT", 40, -160)
	end

	local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
	title:SetPoint("TOP", 0, -16)
	title:SetText("HoT AutoCraft")

	local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", -6, -6)
	close:SetScript("OnClick", function()
		HideWindow(true)
	end)

	local help = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	help:SetPoint("TOPLEFT", 18, -38)
	help:SetWidth(304)
	help:SetJustifyH("LEFT")
	help:SetText("Pick a recipe, enter how many, and click Start. Your catalysts are put back for every craft while you still have some.")

	local searchLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	searchLabel:SetPoint("TOPLEFT", 20, -78)
	searchLabel:SetText("Search recipe:")

	searchBox = CreateFrame("EditBox", "HoTAutoCraftSearchBox", frame, "InputBoxTemplate")
	searchBox:SetPoint("TOPLEFT", 20, -96)
	searchBox:SetSize(300, 20)
	searchBox:SetAutoFocus(false)
	searchBox:SetMaxLetters(40)

	local listFrame = CreateFrame("Frame", nil, frame)
	listFrame:SetPoint("TOPLEFT", 18, -120)
	listFrame:SetSize(304, LIST_ROWS * ROW_HEIGHT + 4)
	listFrame:SetBackdrop({
		bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true,
		tileSize = 16,
		edgeSize = 8,
		insets = { left = 3, right = 3, top = 3, bottom = 3 },
	})
	listFrame:SetBackdropColor(0, 0, 0, 0.45)

	for index = 1, LIST_ROWS do
		local row = CreateFrame("Button", nil, listFrame)
		row:SetPoint("TOPLEFT", 4, -((index - 1) * ROW_HEIGHT) - 2)
		row:SetSize(294, ROW_HEIGHT)
		row.label = row:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
		row.label:SetPoint("LEFT", 2, 0)
		row.label:SetWidth(286)
		row.label:SetJustifyH("LEFT")
		row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
		row:SetScript("OnClick", function(self)
			if self.recipe then
				SelectRecipe(self.recipe)
			end
		end)
		row:SetScript("OnEnter", function(self)
			if self.recipe then
				GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
				GameTooltip:AddLine(self.recipe.rname, 1, 1, 1)
				GameTooltip:AddLine(self.recipe.pname .. " + " .. self.recipe.mname, 0.7, 0.7, 0.7)
				if self.recipe.scrapCost then
					GameTooltip:AddLine("Scrap cost: " .. tostring(self.recipe.scrapCost), 1, 1, 1)
				end
				GameTooltip:Show()
			end
		end)
		row:SetScript("OnLeave", function()
			GameTooltip:Hide()
		end)
		rows[index] = row
	end

	searchBox:SetScript("OnTextChanged", function(self)
		filterText = string.lower(self:GetText() or "")
		RebuildRows()
		UpdateStatus()
	end)
	searchBox:SetScript("OnEscapePressed", function(self)
		self:ClearFocus()
	end)
	searchBox:SetScript("OnEnterPressed", function(self)
		self:ClearFocus()
	end)

	selectedText = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	selectedText:SetPoint("TOPLEFT", 20, -274)
	selectedText:SetWidth(214)
	selectedText:SetJustifyH("LEFT")
	selectedText:SetText("Selected: none")

	local useCurrent = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	useCurrent:SetSize(86, 20)
	useCurrent:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -18, -270)
	useCurrent:SetText("Use current")
	useCurrent:SetScript("OnClick", function()
		UseCurrentSelection()
	end)

	local countLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	countLabel:SetPoint("TOPLEFT", 20, -304)
	countLabel:SetText("How many:")

	countBox = CreateFrame("EditBox", "HoTAutoCraftCountBox", frame, "InputBoxTemplate")
	countBox:SetPoint("LEFT", countLabel, "RIGHT", 8, 0)
	countBox:SetSize(70, 20)
	countBox:SetAutoFocus(false)
	countBox:SetNumeric(true)
	countBox:SetMaxLetters(5)
	countBox:SetText(tostring(db.count or 1))
	countBox:SetScript("OnEnterPressed", function(self)
		self:ClearFocus()
		local value = tonumber(self:GetText() or "")
		value = math.floor(value or 1)
		if value < 1 then value = 1 end
		if value > MAX_COUNT then value = MAX_COUNT end
		self:SetText(tostring(value))
		db.count = value
		UpdateStatus()
	end)
	countBox:SetScript("OnEscapePressed", function(self)
		self:ClearFocus()
	end)

	statusText = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	statusText:SetPoint("TOPLEFT", 18, -330)
	statusText:SetWidth(304)
	statusText:SetJustifyH("LEFT")
	statusText:SetText("Ready.")

	startButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	startButton:SetSize(104, 22)
	startButton:SetPoint("BOTTOMLEFT", 18, 16)
	startButton:SetText("Start")
	startButton:SetScript("OnClick", function()
		StartAutomation()
	end)

	stopButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	stopButton:SetSize(104, 22)
	stopButton:SetPoint("BOTTOMRIGHT", -18, 16)
	stopButton:SetText("Stop")
	stopButton:SetScript("OnClick", function()
		FinishAutomation("Stopped manually.")
	end)

	frame:Hide()
	RebuildRows()
	UpdateSelectedLabel()
	UpdateStatus()
end

---------------------------------------------------------------------------
-- Auto-show the window when the forge is in craft mode
---------------------------------------------------------------------------

monitor:SetScript("OnUpdate", function(_, elapsed)
	monitor.elapsed = (monitor.elapsed or 0) + elapsed
	if monitor.elapsed < MONITOR_INTERVAL then
		return
	end
	monitor.elapsed = 0

	if not IS_HOT or not frame then
		return
	end

	if not CraftingIsOpen() then
		if not running then
			windowSuppressed = false
		end
		return
	end

	if CraftingGetMode() ~= 0 then
		return
	end

	if not windowSuppressed and not frame:IsShown() then
		frame:Show()
	end
	if frame:IsShown() and not running then
		UpdateStatus()
	end
end)

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

eventFrame:SetScript("OnEvent", function(_, event, ...)
	if event == "ADDON_LOADED" then
		local name = ...
		if name == ADDON_NAME then
			InitDB()
			CreateUI()
			RefreshRecipes()
		end
		return
	end

	if event == "PLAYER_ENTERING_WORLD" then
		RefreshRecipes()
		return
	end

	if event == "PLAYER_LEAVING_WORLD" then
		running = false
		state = "idle"
		autoFrame:Hide()
		if frame then
			frame:Hide()
		end
		return
	end

	if event == "HOT_CRAFTING_OPEN" then
		windowSuppressed = false
		RefreshRecipes()
		if frame then
			frame:Show()
			UpdateStatus()
		end
		return
	end

	if event == "HOT_CRAFTING_CLOSE" then
		windowSuppressed = false
		if running then
			FinishAutomation("Forge closed.")
		end
		if frame then
			frame:Hide()
		end
		return
	end

	if event == "HOT_CRAFTING_DATA_UPDATE" then
		RefreshRecipes()
		return
	end

	if event == "HOT_CRAFTING_RESULT" then
		local code, resultEntry = ...
		OnCraftResult(code, resultEntry)
		return
	end

	if event == "HOT_CRAFTING_ERROR" then
		local code = ...
		OnCraftingError(code)
		return
	end
end)

eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("PLAYER_LEAVING_WORLD")
if IS_HOT then
	eventFrame:RegisterEvent("HOT_CRAFTING_OPEN")
	eventFrame:RegisterEvent("HOT_CRAFTING_CLOSE")
	eventFrame:RegisterEvent("HOT_CRAFTING_DATA_UPDATE")
	eventFrame:RegisterEvent("HOT_CRAFTING_RESULT")
	eventFrame:RegisterEvent("HOT_CRAFTING_ERROR")
end

---------------------------------------------------------------------------
-- Slash command
---------------------------------------------------------------------------

SLASH_HOTAUTOCRAFT1 = "/autocraft"
SlashCmdList["HOTAUTOCRAFT"] = function(message)
	message = string.lower(message or "")
	if message == "start" then
		StartAutomation()
	elseif message == "stop" then
		FinishAutomation("Stopped manually.")
	else
		ShowWindow(true)
	end
end
