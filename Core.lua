local addonName, ns = ...

local LCG = LibStub("LibCustomGlow-1.0")

-- ============================================================
-- Constants
-- ============================================================
local LIFEBLOOM_SPELL_ID = 33763
local UPDATE_THROTTLE = 0.1
local GLOW_KEY = "lbw"

-- Built-in alert sounds (always available). LibSharedMedia sounds are added to
-- the picker too when any loaded addon provides the library.
local BUILTIN_SOUNDS = {
    { id = 232418,                label = "Sonar Ping" },
    { id = 316525,                label = "Water Drop Synth" },
    { id = SOUNDKIT.RAID_WARNING, label = "Raid Warning" },
    { id = SOUNDKIT.READY_CHECK,  label = "Ready Check" },
}

-- Tracked HoTs, in display order (left -> right). Matched by spellID so that
-- Rejuvenation (774) and Rejuvenation (Germination) (155777) light separately.
-- knownVia: optional spellID used for the "do I know this?" check when it differs
-- from the aura's spellID. Germination's aura (155777) is granted by the talent
-- spell 155675, so we detect knowledge via the talent, not the aura.
local HOT_SPELLS = {
    { name = "Lifebloom",                  spellID = 33763,  fallbackIcon = 134206 },
    { name = "Regrowth",                   spellID = 8936,   fallbackIcon = 136085 },
    { name = "Rejuvenation",               spellID = 774,    fallbackIcon = 136081 },
    { name = "Rejuvenation (Germination)", spellID = 155777, fallbackIcon = 136081, knownVia = 155675 },
    { name = "Wild Growth",                spellID = 48438,  fallbackIcon = 236153 },
}

-- aura spellID -> spellID to test for knowledge (defaults to the aura's own ID).
local KNOWN_CHECK = {}
for _, info in ipairs(HOT_SPELLS) do
    KNOWN_CHECK[info.spellID] = info.knownVia or info.spellID
end

-- aura spellID -> index in HOT_SPELLS / frame.hots, for display-order lookups.
local SPELL_INDEX = {}
for i, info in ipairs(HOT_SPELLS) do
    SPELL_INDEX[info.spellID] = i
end

local ICON_SIZE      = 32
local ICON_SPACING   = 4
local FRAME_PADDING  = 6
local NAME_HEIGHT    = 16
local FRAME_WIDTH    = #HOT_SPELLS * ICON_SIZE + (#HOT_SPELLS - 1) * ICON_SPACING + FRAME_PADDING * 2
local FRAME_HEIGHT   = ICON_SIZE + NAME_HEIGHT + FRAME_PADDING * 2

local BACKDROP_TEXTURE = "Interface\\Buttons\\WHITE8X8"
local DEFAULT_FONT     = "Fonts\\FRIZQT__.TTF"

local DB_DEFAULTS = {
    watchName           = nil,    -- nil = self ("player")
    locked              = true,
    scale               = 1.0,    -- frame scale (keeps the aspect ratio)
    maxPerRow           = #HOT_SPELLS,  -- icons per row before wrapping (default: all in one row)
    glowWhenNoLifebloom = true,
    glowWhenExpiring    = true,   -- glow while Lifebloom is in its warning window
    warnSound           = true,           -- play a sound shortly before Lifebloom expires
    warnSeconds         = 4,              -- seconds before expiry to alert / Lifebloom red text
    redThreshold        = 4,              -- seconds before expiry the other HoTs' text turns red
    soundName           = "Sonar Ping",   -- display name / LSM key
    soundID             = 232418,         -- SoundKit id (used when soundIsLSM = false)
    soundIsLSM          = false,          -- true = play an LSM sound via its name
    pos                 = nil,             -- { point, relPoint, x, y }
}

-- ============================================================
-- State
-- ============================================================
local db
local frame          -- the secure unit button
local manager        -- non-secure event driver
local configFrame
local pendingUnit    -- set while in combat; applied on PLAYER_REGEN_ENABLED
local LSM            -- LibSharedMedia-3.0 handle, acquired lazily if present

-- Expire-sound tracking. Like LifebloomTracker, we read the live expirationTime
-- each tick and fire once when it drops within warnSeconds; reading the real
-- remaining time means stacks (no change) and refreshes (resets it) just work.
local lbAlerted      -- sound already played for the current Lifebloom window
local debugOn        -- /lbw debug: print when the alert fires

-- ============================================================
-- Helpers
-- ============================================================
local RESTO_DRUID_SPEC_ID = 105

local cachedUnits = {}
local function RebuildUnitsCache()
    wipe(cachedUnits)
    cachedUnits[1] = "player"
    if IsInRaid() then
        for i = 1, 40 do cachedUnits[#cachedUnits + 1] = "raid" .. i end
    elseif IsInGroup() then
        for i = 1, 4 do cachedUnits[#cachedUnits + 1] = "party" .. i end
    end
end

-- The addon only runs for a Restoration Druid.
local function IsRestoDruid()
    if select(2, UnitClass("player")) ~= "DRUID" then return false end
    local spec = GetSpecialization and GetSpecialization()
    return spec ~= nil and GetSpecializationInfo(spec) == RESTO_DRUID_SPEC_ID
end

-- spellID -> true for spells granted by a currently-selected talent. Germination
-- (155777) is a talent node, not a learnable spell, so IsPlayerSpell can't see it;
-- we scan the active trait config instead.
local talentedSpells = {}
local function RefreshTalentCache()
    wipe(talentedSpells)
    if not (C_ClassTalents and C_Traits) then return end
    local configID = C_ClassTalents.GetActiveConfigID()
    if not configID then return end
    local cfg = C_Traits.GetConfigInfo(configID)
    if not (cfg and cfg.treeIDs) then return end
    for _, treeID in ipairs(cfg.treeIDs) do
        for _, nodeID in ipairs(C_Traits.GetTreeNodes(treeID)) do
            local node = C_Traits.GetNodeInfo(configID, nodeID)
            if node and node.activeEntry and (node.activeRank or 0) > 0 then
                local entry = C_Traits.GetEntryInfo(configID, node.activeEntry.entryID)
                local def = entry and entry.definitionID
                    and C_Traits.GetDefinitionInfo(entry.definitionID)
                if def and def.spellID then
                    talentedSpells[def.spellID] = true
                end
            end
        end
    end
end

-- True if the player knows / is talented for a HoT (e.g. Germination, Wild Growth).
-- Some auras (Germination) are granted by a talent whose spellID differs from the
-- aura's; KNOWN_CHECK maps the aura ID to the spellID we actually test.
local function HotKnown(spellID)
    local checkID = KNOWN_CHECK[spellID] or spellID
    return (IsPlayerSpell(checkID) or IsSpellKnown(checkID) or talentedSpells[checkID]) and true or false
end

-- In 12.0, aura fields (spellId, duration, expirationTime, icon, sourceUnit, ...)
-- are "secret values" during combat: they cannot be used as table keys, compared,
-- or used in arithmetic in Lua. So we never read them. We match auras with
-- GetUnitAuraBySpellID (the spellID we pass is a constant, matched engine-side),
-- filter by the non-secret aura.isFromPlayerOrPlayerPet flag, and push the (secret)
-- expiration/duration straight into the Cooldown sink, which accepts secret values.
local function ResolveSpellData()
    for _, info in ipairs(HOT_SPELLS) do
        if not info.icon then
            info.icon = C_Spell.GetSpellTexture(info.spellID) or info.fallbackIcon
        end
    end
end

-- Resolve the configured watch target to a live unit token. Falls back to
-- "player" when the chosen member is absent/offline.
local function ResolveWatchUnit()
    local name = db.watchName
    if not name or name == "" or name == "player" or name == UnitName("player") then
        return "player"
    end
    RebuildUnitsCache()
    for _, unit in ipairs(cachedUnits) do
        if UnitExists(unit) and UnitName(unit) == name then
            return unit
        end
    end
    return "player"
end

-- ============================================================
-- Aura / glow scanning
-- ============================================================
-- True if the player has Lifebloom out on any group member. Matches by spellID
-- engine-side and filters with the non-secret isFromPlayerOrPlayerPet flag.
local function HasLifebloomSomewhere()
    for _, unit in ipairs(cachedUnits) do
        if UnitExists(unit) then
            local aura = C_UnitAuras.GetUnitAuraBySpellID(unit, LIFEBLOOM_SPELL_ID)
            if aura and aura.isFromPlayerOrPlayerPet then
                return true
            end
        end
    end
    return false
end

-- Remaining seconds on the player's Lifebloom on the watched unit, or nil.
-- Reads the live expirationTime like LifebloomTracker, so stacks (no change) and
-- refreshes (resets it) are handled automatically.
local function LifebloomRemaining()
    local unit = frame and frame:GetAttribute("unit")
    if not unit or not UnitExists(unit) then return nil end
    local aura = C_UnitAuras.GetUnitAuraBySpellID(unit, LIFEBLOOM_SPELL_ID)
    if not (aura and aura.isFromPlayerOrPlayerPet and aura.expirationTime) then return nil end
    return aura.expirationTime - GetTime()
end

-- True while the watched unit's Lifebloom is within its warning window.
local function LifebloomExpiring()
    local rem = LifebloomRemaining()
    return rem ~= nil and rem > 0 and rem <= (db.warnSeconds or 4)
end

local function UpdateGlow()
    if not frame then return end
    local expiring = db.glowWhenExpiring and LifebloomExpiring()
    local missing = db.glowWhenNoLifebloom and UnitAffectingCombat("player")
                    and not HasLifebloomSomewhere()
    if expiring or missing then
        LCG.PixelGlow_Start(frame, nil, nil, nil, nil, nil, nil, nil, false, GLOW_KEY)
    else
        LCG.PixelGlow_Stop(frame, GLOW_KEY)
    end
end

-- ============================================================
-- Pandemic sound (Lifebloom refresh reminder)
-- ============================================================
-- Play the currently selected alert sound (built-in SoundKit or LSM file).
local function PlayAlertSound()
    if not db then return end
    if db.soundIsLSM and LSM then
        local media = LSM:Fetch("sound", db.soundName, true)
        if media then
            if type(media) == "number" then
                PlaySound(media, "Master")
            else
                PlaySoundFile(media, "Master")
            end
            return
        end
    end
    if db.soundID then
        PlaySound(db.soundID, "Master")
    end
end

-- Called from the throttled loop: fire once when remaining drops within
-- warnSeconds; re-arm whenever it climbs back above (a refresh) or drops off.
local function CheckExpireSound()
    if not db.warnSound then return end
    local rem = LifebloomRemaining()
    if rem and rem > 0 and rem <= (db.warnSeconds or 4) then
        if not lbAlerted then
            lbAlerted = true
            if debugOn then print(string.format("|cff66ff66LBW|r expire alert (%.1fs) -> sound", rem)) end
            PlayAlertSound()
        end
    else
        lbAlerted = false
    end
end

-- ============================================================
-- Frame refresh
-- ============================================================
local function FormatDur(t)
    if t >= 60 then
        return string.format("%dm", math.floor(t / 60 + 0.5))
    elseif t >= 10 then
        return string.format("%d", math.floor(t + 0.5))
    else
        return string.format("%.1f", t)
    end
end

-- Seconds-remaining at which a HoT's duration text turns red. Lifebloom (index 1)
-- matches the sound threshold; the rest share redThreshold.
local function HotRedThreshold(index)
    if index == 1 then return db.warnSeconds or 4 end
    return db.redThreshold or 4
end

-- A HoT is tracked only if the player knows it. Lifebloom is always on once known;
-- the others default on unless toggled off in the pane.
local function IsTracked(spellID)
    if not HotKnown(spellID) then return false end
    if spellID == LIFEBLOOM_SPELL_ID then return true end
    return db.trackHot[spellID] ~= false
end

-- frame.hots indices in display order: Lifebloom is pinned first (always tracked,
-- not shown in the reorder pane), then the user-defined db.order, then any spells
-- not yet present in the order (e.g. added in a later version).
local function OrderedIndices()
    local result, seen = {}, {}
    local lb = SPELL_INDEX[LIFEBLOOM_SPELL_ID]
    if lb then result[#result + 1] = lb; seen[lb] = true end
    if db.order then
        for _, sid in ipairs(db.order) do
            local i = SPELL_INDEX[sid]
            if i and not seen[i] then result[#result + 1] = i; seen[i] = true end
        end
    end
    for i = 1, #HOT_SPELLS do
        if not seen[i] then result[#result + 1] = i end
    end
    return result
end

-- Show only the tracked HoT icons, wrapping into centered rows after maxPerRow
-- icons (e.g. 5 buffs at 3/row -> a row of 3 above a row of 2, each centered).
-- The frame width fits the widest row (or the unit name); the height grows with
-- the number of rows. Icons appear in the user's configured order (OrderedIndices).
local function LayoutHots()
    if not frame or not frame.hots then return end

    -- Collect tracked icons in display order; hide the rest.
    local tracked = {}
    for _, i in ipairs(OrderedIndices()) do
        local b = frame.hots[i]
        if IsTracked(HOT_SPELLS[i].spellID) then
            tracked[#tracked + 1] = b
        else
            b:Hide()
            b.active = false
        end
    end

    local n = #tracked
    local maxPerRow = db.maxPerRow or #HOT_SPELLS
    if maxPerRow < 1 then maxPerRow = 1 end

    -- Widest row = a full row (or fewer if there aren't that many icons).
    local perRow = math.min(maxPerRow, math.max(n, 1))
    local fullRowWidth = perRow * ICON_SIZE + (perRow - 1) * ICON_SPACING
    local nameInner = frame.nameText:GetStringWidth() or 0
    local inner = math.max(fullRowWidth, nameInner)
    local numRows = math.max(1, math.ceil(n / maxPerRow))

    for idx = 1, n do
        local b = tracked[idx]
        local row = math.floor((idx - 1) / maxPerRow)
        local col = (idx - 1) % maxPerRow
        local iconsThisRow = math.min(maxPerRow, n - row * maxPerRow)
        local thisRowWidth = iconsThisRow * ICON_SIZE + (iconsThisRow - 1) * ICON_SPACING
        local x = FRAME_PADDING + (inner - thisRowWidth) / 2 + col * (ICON_SIZE + ICON_SPACING)
        local y = FRAME_PADDING + NAME_HEIGHT + row * (ICON_SIZE + ICON_SPACING)
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", frame, "TOPLEFT", x, -y)
        b:Show()
    end

    if not InCombatLockdown() then
        local w = inner + FRAME_PADDING * 2
        local h = FRAME_PADDING + NAME_HEIGHT
            + numRows * ICON_SIZE + (numRows - 1) * ICON_SPACING + FRAME_PADDING
        frame:SetSize(w, h)
    end
end

-- Full refresh (on aura change): icon state, swipe, and stored expiry.
local function UpdateHots()
    local unit = frame:GetAttribute("unit")
    local name = (unit and UnitName(unit)) or ""
    frame.nameText:SetText(name)
    if name ~= frame.lastName then
        frame.lastName = name
        LayoutHots()  -- re-size so the name still fits
    end

    local valid = unit and UnitExists(unit)
    for i, info in ipairs(HOT_SPELLS) do
        local iconFrame = frame.hots[i]
        local aura = IsTracked(info.spellID) and valid
            and C_UnitAuras.GetUnitAuraBySpellID(unit, info.spellID) or nil
        if aura and aura.isFromPlayerOrPlayerPet then
            iconFrame.icon:SetDesaturated(false)
            iconFrame.icon:SetVertexColor(1, 1, 1)
            iconFrame.active = true
            iconFrame.expire = aura.expirationTime
            if iconFrame.cd.SetCooldownFromExpirationTime then
                iconFrame.cd:SetCooldownFromExpirationTime(aura.expirationTime, aura.duration)
            end
        else
            iconFrame.icon:SetDesaturated(true)
            iconFrame.icon:SetVertexColor(0.4, 0.4, 0.4)
            iconFrame.active = false
            iconFrame.expire = nil
            iconFrame.cd:Clear()
            iconFrame.timeText:SetText("")
        end
    end
end

-- Per-tick: update each active HoT's duration text and recolor it red when low.
local function UpdateHotTimers()
    local now = GetTime()
    for i = 1, #frame.hots do
        local iconFrame = frame.hots[i]
        if iconFrame.active and iconFrame.expire then
            local rem = iconFrame.expire - now
            if rem > 0 then
                iconFrame.timeText:SetText(FormatDur(rem))
                if rem <= HotRedThreshold(i) then
                    iconFrame.timeText:SetTextColor(1, 0.2, 0.2)
                else
                    iconFrame.timeText:SetTextColor(1, 1, 1)
                end
            else
                iconFrame.timeText:SetText("")
            end
        end
    end
end

-- ============================================================
-- Unit binding (combat-safe)
-- ============================================================
local function ApplyWatchedUnit()
    local unit = ResolveWatchUnit()
    if InCombatLockdown() then
        pendingUnit = unit
        return
    end
    pendingUnit = nil
    if frame:GetAttribute("unit") ~= unit then
        frame:SetAttribute("unit", unit)
    end
    frame.dirty = true
end

-- ============================================================
-- Movement / lock / scale
-- ============================================================
local function ApplyLock()
    if db.locked then
        frame:RegisterForDrag()
    else
        frame:RegisterForDrag("LeftButton")
    end
end

local function ApplyScale()
    frame:SetScale(db.scale or 1.0)
end

-- Enable (show + watch) only for a Resto Druid; otherwise hide entirely.
-- Spec/talent changes happen out of combat, so the secure calls are safe here.
local function UpdateEnabled()
    if not frame or InCombatLockdown() then return end
    if IsRestoDruid() then
        RegisterUnitWatch(frame)
    else
        UnregisterUnitWatch(frame)
        LCG.PixelGlow_Stop(frame, GLOW_KEY)
        frame:Hide()
    end
end

local function RestorePosition()
    frame:ClearAllPoints()
    local p = db.pos
    if p then
        frame:SetPoint(p.point, UIParent, p.relPoint, p.x, p.y)
    else
        frame:SetPoint("CENTER", UIParent, "CENTER", 0, -150)
    end
end

-- ============================================================
-- Config window
-- ============================================================
local function MakeCheck(parent, label, x, y, getter, onClick)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", x, y)
    cb:SetChecked(getter())
    local fs = cb:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    fs:SetPoint("LEFT", cb, "RIGHT", 4, 0)
    fs:SetText(label)
    cb:SetScript("OnClick", function(self) onClick(self:GetChecked() and true or false) end)
    return cb
end

-- Trackable-buffs pane: every buff is shown so any can be marked trackable, even
-- ones the player doesn't currently know. Click toggles tracking; drag to reorder
-- (the order defines how icons appear on the unit frame). Coloring conveys state:
--   not selected            -> desaturated, dark gray
--   selected and known      -> full color (will appear on the frame)
--   selected but not known  -> colored but dimmed (won't appear on the frame)
local trackButtons = {}
local draggingTrackBtn        -- the button currently being dragged, if any
local TRACK_SLOT_PITCH = 40   -- 30px button + 10px gap

-- Position the buttons into their array-order slots. The button being dragged
-- (if any) is skipped, so its slot is left empty as a drop gap while it follows
-- the cursor.
local function LayoutTrackButtons(skip)
    if not configFrame then return end
    local k = 0
    for _, btn in ipairs(trackButtons) do
        if btn ~= skip then
            btn:ClearAllPoints()
            btn:SetPoint("TOPLEFT", configFrame.trackAnchor, "BOTTOMLEFT", 4 + k * TRACK_SLOT_PITCH, -6)
        end
        k = k + 1
    end
end

local function RefreshTrackPane()
    if not configFrame then return end
    LayoutTrackButtons(nil)
    for _, btn in ipairs(trackButtons) do
        btn:Show()
        if db.trackHot[btn.spellID] == false then
            btn.tex:SetDesaturated(true); btn.tex:SetVertexColor(0.4, 0.4, 0.4)
        elseif HotKnown(btn.spellID) then
            btn.tex:SetDesaturated(false); btn.tex:SetVertexColor(1, 1, 1)
        else
            btn.tex:SetDesaturated(false); btn.tex:SetVertexColor(0.7, 0.7, 0.7)
        end
    end
end

-- Drag-to-reorder. While dragging, the button follows the cursor and the array is
-- reordered live (with a gap at the insertion point); on drop the order persists
-- to db.order and the unit frame re-lays out.
local function UpdateDragTrack(self)
    local anchor = configFrame and configFrame.trackAnchor
    local anchorLeft = anchor and anchor:GetLeft()
    if not anchorLeft then return end
    local relX = GetCursorPosition() / configFrame:GetEffectiveScale() - anchorLeft

    -- Nearest slot to the cursor (slot k center sits at 4 + k*pitch + 15).
    local idx = math.floor((relX - 19) / TRACK_SLOT_PITCH + 0.5)
    idx = math.max(0, math.min(#trackButtons - 1, idx))

    local cur
    for i, b in ipairs(trackButtons) do if b == self then cur = i; break end end
    if cur and cur ~= idx + 1 then
        table.remove(trackButtons, cur)
        table.insert(trackButtons, idx + 1, self)
    end

    LayoutTrackButtons(self)  -- reflow the others, leaving a gap for this one
    self:ClearAllPoints()
    self:SetPoint("CENTER", anchor, "BOTTOMLEFT", relX, -21)  -- follow cursor, row Y
end

local function BeginDragTrack(self)
    if not configFrame then return end
    draggingTrackBtn = self
    self:SetFrameLevel(configFrame:GetFrameLevel() + 10)  -- draw above siblings
    self:SetAlpha(0.85)
    self:SetScript("OnUpdate", UpdateDragTrack)
end

local function EndDragTrack(self)
    draggingTrackBtn = nil
    self:SetScript("OnUpdate", nil)
    self:SetAlpha(1)
    self:SetFrameLevel(configFrame:GetFrameLevel() + 1)
    db.order = {}
    for _, b in ipairs(trackButtons) do db.order[#db.order + 1] = b.spellID end
    RefreshTrackPane()
    LayoutHots()
    frame.dirty = true
end

local function BuildConfig()
    if configFrame then return configFrame end

    local f = CreateFrame("Frame", "LifebloomWheelchairConfig", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(300, 575)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    if f.TitleText then f.TitleText:SetText("Lifebloom Wheelchair") end

    local label = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    label:SetPoint("TOPLEFT", 14, -34)
    label:SetText("Watch unit:")

    local unitButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    unitButton:SetSize(180, 22)
    unitButton:SetPoint("TOPLEFT", label, "BOTTOMLEFT", 0, -4)
    local function RefreshUnitButtonText()
        unitButton:SetText(db.watchName or "Yourself")
    end
    unitButton:SetScript("OnClick", function(self)
        MenuUtil.CreateContextMenu(self, function(owner, root)
            root:CreateButton("Yourself", function()
                db.watchName = nil; ApplyWatchedUnit(); RefreshUnitButtonText()
            end)
            RebuildUnitsCache()
            for _, unit in ipairs(cachedUnits) do
                if unit ~= "player" and UnitExists(unit) then
                    local n = UnitName(unit)
                    if n then
                        root:CreateButton(n, function()
                            db.watchName = n; ApplyWatchedUnit(); RefreshUnitButtonText()
                        end)
                    end
                end
            end
        end)
    end)
    RefreshUnitButtonText()

    MakeCheck(f, "Lock frame", 16, -94, function() return db.locked end, function(v)
        db.locked = v; ApplyLock()
    end)
    MakeCheck(f, "Glow when no Lifebloom out", 16, -126, function() return db.glowWhenNoLifebloom end, function(v)
        db.glowWhenNoLifebloom = v; UpdateGlow()
    end)
    MakeCheck(f, "Glow when Lifebloom expiring", 16, -158, function() return db.glowWhenExpiring end, function(v)
        db.glowWhenExpiring = v; UpdateGlow()
    end)
    MakeCheck(f, "Sound before Lifebloom expires", 16, -190, function() return db.warnSound end, function(v)
        db.warnSound = v
        if v then PlayAlertSound() end
    end)

    -- Alert sound picker (built-in + LibSharedMedia sounds)
    local soundLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    soundLabel:SetPoint("TOPLEFT", 14, -222)
    soundLabel:SetText("Alert sound:")

    local soundButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    soundButton:SetSize(180, 22)
    soundButton:SetPoint("TOPLEFT", soundLabel, "BOTTOMLEFT", 0, -4)
    local function RefreshSoundButtonText()
        soundButton:SetText(db.soundName or "Sonar Ping")
    end
    soundButton:SetScript("OnClick", function(self)
        MenuUtil.CreateContextMenu(self, function(owner, root)
            local function pick(name, id, isLSM)
                db.soundName, db.soundID, db.soundIsLSM = name, id, isLSM
                RefreshSoundButtonText()
                PlayAlertSound()
            end
            for _, s in ipairs(BUILTIN_SOUNDS) do
                root:CreateButton(s.label, function() pick(s.label, s.id, false) end)
            end
            if LSM then
                local sub = root:CreateButton("Shared Media")
                for _, name in ipairs(LSM:List("sound")) do
                    sub:CreateButton(name, function() pick(name, nil, true) end)
                end
            end
        end)
    end)
    RefreshSoundButtonText()

    -- Warn-time slider: how many seconds before expiry to alert
    local slider = CreateFrame("Slider", "LifebloomWheelchairWarnSlider", f, "OptionsSliderTemplate")
    slider:SetPoint("TOPLEFT", soundButton, "BOTTOMLEFT", 4, -28)
    slider:SetWidth(170)
    slider:SetMinMaxValues(1, 10)
    slider:SetValueStep(1)
    slider:SetObeyStepOnDrag(true)
    local sName = slider:GetName()
    _G[sName .. "Low"]:SetText("1s")
    _G[sName .. "High"]:SetText("10s")
    local function SetSliderText(v) _G[sName .. "Text"]:SetText("Warn " .. v .. "s before expiry") end
    slider:SetValue(db.warnSeconds or 4)
    SetSliderText(db.warnSeconds or 4)
    slider:SetScript("OnValueChanged", function(self, value)
        value = math.floor(value + 0.5)
        db.warnSeconds = value
        SetSliderText(value)
    end)

    -- Red-text threshold for the other HoTs
    local redSlider = CreateFrame("Slider", "LifebloomWheelchairRedSlider", f, "OptionsSliderTemplate")
    redSlider:SetPoint("TOPLEFT", slider, "BOTTOMLEFT", 0, -32)
    redSlider:SetWidth(170)
    redSlider:SetMinMaxValues(1, 10)
    redSlider:SetValueStep(1)
    redSlider:SetObeyStepOnDrag(true)
    local rName = redSlider:GetName()
    _G[rName .. "Low"]:SetText("1s")
    _G[rName .. "High"]:SetText("10s")
    local function SetRedText(v) _G[rName .. "Text"]:SetText("Other HoTs red at " .. v .. "s") end
    redSlider:SetValue(db.redThreshold or 4)
    SetRedText(db.redThreshold or 4)
    redSlider:SetScript("OnValueChanged", function(self, value)
        value = math.floor(value + 0.5)
        db.redThreshold = value
        SetRedText(value)
    end)

    -- Frame scale (keeps the aspect ratio)
    local scaleSlider = CreateFrame("Slider", "LifebloomWheelchairScaleSlider", f, "OptionsSliderTemplate")
    scaleSlider:SetPoint("TOPLEFT", redSlider, "BOTTOMLEFT", 0, -32)
    scaleSlider:SetWidth(170)
    scaleSlider:SetMinMaxValues(0.5, 3.0)
    scaleSlider:SetValueStep(0.05)
    scaleSlider:SetObeyStepOnDrag(true)
    local scName = scaleSlider:GetName()
    _G[scName .. "Low"]:SetText("0.5x")
    _G[scName .. "High"]:SetText("3x")
    local function SetScaleText(v) _G[scName .. "Text"]:SetText(string.format("Scale %.2fx", v)) end
    scaleSlider:SetValue(db.scale or 1.0)
    SetScaleText(db.scale or 1.0)
    scaleSlider:SetScript("OnValueChanged", function(self, value)
        value = math.floor(value * 20 + 0.5) / 20  -- snap to 0.05
        db.scale = value
        SetScaleText(value)
        ApplyScale()
    end)

    -- Max icons per row (tracked buffs wrap into centered rows after this many)
    local rowSlider = CreateFrame("Slider", "LifebloomWheelchairRowSlider", f, "OptionsSliderTemplate")
    rowSlider:SetPoint("TOPLEFT", scaleSlider, "BOTTOMLEFT", 0, -32)
    rowSlider:SetWidth(170)
    rowSlider:SetMinMaxValues(1, #HOT_SPELLS)
    rowSlider:SetValueStep(1)
    rowSlider:SetObeyStepOnDrag(true)
    local rwName = rowSlider:GetName()
    _G[rwName .. "Low"]:SetText("1")
    _G[rwName .. "High"]:SetText(tostring(#HOT_SPELLS))
    local function SetRowText(v)
        _G[rwName .. "Text"]:SetText("Max " .. v .. (v == 1 and " buff per row" or " buffs per row"))
    end
    rowSlider:SetValue(db.maxPerRow or #HOT_SPELLS)
    SetRowText(db.maxPerRow or #HOT_SPELLS)
    rowSlider:SetScript("OnValueChanged", function(self, value)
        value = math.floor(value + 0.5)
        db.maxPerRow = value
        SetRowText(value)
        LayoutHots()
        frame.dirty = true
    end)

    -- Trackable buffs: all buffs appear; click to toggle (colored = on). Buffs you
    -- don't currently know can still be toggled, but won't show on the frame.
    local trackLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    trackLabel:SetPoint("TOPLEFT", rowSlider, "BOTTOMLEFT", -4, -24)
    trackLabel:SetText("Trackable buffs:")
    f.trackAnchor = trackLabel

    wipe(trackButtons)
    for i = 2, #HOT_SPELLS do  -- skip Lifebloom (always tracked)
        local info = HOT_SPELLS[i]
        local btn = CreateFrame("Button", nil, f)
        btn:SetSize(30, 30)
        btn.spellID = info.spellID
        btn.tex = btn:CreateTexture(nil, "ARTWORK")
        btn.tex:SetAllPoints()
        btn.tex:SetTexture(info.icon)
        btn.tex:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        btn:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
        btn:SetScript("OnClick", function()
            db.trackHot[info.spellID] = (db.trackHot[info.spellID] == false)
            RefreshTrackPane()
            LayoutHots()
            frame.dirty = true
        end)
        btn:RegisterForDrag("LeftButton")
        btn:SetScript("OnDragStart", BeginDragTrack)
        btn:SetScript("OnDragStop", EndDragTrack)
        btn:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(info.name)
            GameTooltip:AddLine("Click to toggle, drag to reorder", 0.7, 0.7, 0.7)
            GameTooltip:Show()
        end)
        btn:SetScript("OnLeave", function() GameTooltip:Hide() end)
        trackButtons[#trackButtons + 1] = btn
    end

    -- Apply the saved display order to the pane button array.
    if db.order then
        local rank = {}
        for i, sid in ipairs(db.order) do rank[sid] = i end
        table.sort(trackButtons, function(a, b)
            return (rank[a.spellID] or math.huge) < (rank[b.spellID] or math.huge)
        end)
    end

    configFrame = f
    f:SetScript("OnShow", RefreshTrackPane)
    f:SetScript("OnHide", function()
        -- if hidden mid-drag (e.g. combat), finalize so the button doesn't
        -- resume following the cursor the next time the pane opens
        if draggingTrackBtn then EndDragTrack(draggingTrackBtn) end
    end)
    RefreshTrackPane()
    f:Hide()
    return f
end

-- ============================================================
-- Frame construction
-- ============================================================
local function CreateHotIcon(parent, index)
    local b = CreateFrame("Frame", nil, parent, "BackdropTemplate")
    b:SetSize(ICON_SIZE, ICON_SIZE)
    b:SetBackdrop({ edgeFile = BACKDROP_TEXTURE, edgeSize = 1 })
    b:SetBackdropBorderColor(0, 0, 0, 1)

    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetPoint("TOPLEFT", 1, -1)
    b.icon:SetPoint("BOTTOMRIGHT", -1, 1)
    b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)

    b.cd = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
    b.cd:SetAllPoints(b.icon)
    b.cd:SetDrawEdge(false)
    b.cd:SetReverse(true)               -- inverted swipe
    b.cd:SetHideCountdownNumbers(true)  -- we draw our own (recolorable) text

    -- duration text, parented to the cooldown so it sits above the swipe
    b.timeText = b.cd:CreateFontString(nil, "OVERLAY")
    b.timeText:SetFont(DEFAULT_FONT, 13, "OUTLINE")
    b.timeText:SetPoint("CENTER", b, "CENTER", 0, 0)
    b.timeText:SetTextColor(1, 1, 1)

    if index == 1 then
        b:SetPoint("TOPLEFT", parent, "TOPLEFT", FRAME_PADDING, -(FRAME_PADDING + NAME_HEIGHT))
    else
        b:SetPoint("LEFT", parent.hots[index - 1], "RIGHT", ICON_SPACING, 0)
    end
    return b
end

local function CreateMainFrame()
    frame = CreateFrame("Button", "LifebloomWheelchairFrame", UIParent,
        "SecureUnitButtonTemplate, BackdropTemplate")
    frame:SetSize(FRAME_WIDTH, FRAME_HEIGHT)
    frame:SetMovable(true)
    frame:SetClampedToScreen(true)

    -- Secure targeting + unit menu
    frame:RegisterForClicks("AnyUp", "AnyDown")
    frame:SetAttribute("type1", "target")
    frame:SetAttribute("type2", "togglemenu")
    frame:SetAttribute("unit", "player")
    -- RegisterUnitWatch is handled by UpdateEnabled (spec-gated)

    -- Clique / click-cast registration
    ClickCastFrames = ClickCastFrames or {}
    ClickCastFrames[frame] = true

    -- Visuals
    frame.bg = frame:CreateTexture(nil, "BACKGROUND")
    frame.bg:SetAllPoints()
    frame.bg:SetColorTexture(0.05, 0.05, 0.05, 0.85)
    frame:SetBackdrop({ edgeFile = BACKDROP_TEXTURE, edgeSize = 1 })
    frame:SetBackdropBorderColor(0, 0, 0, 1)

    frame.nameText = frame:CreateFontString(nil, "OVERLAY")
    frame.nameText:SetFont(DEFAULT_FONT, 12, "OUTLINE")
    frame.nameText:SetPoint("TOP", frame, "TOP", 0, -4)

    frame.hots = {}
    for i = 1, #HOT_SPELLS do
        local iconFrame = CreateHotIcon(frame, i)
        iconFrame.icon:SetTexture(HOT_SPELLS[i].icon)
        iconFrame.icon:SetDesaturated(true)
        iconFrame.icon:SetVertexColor(0.4, 0.4, 0.4)
        frame.hots[i] = iconFrame
    end
    LayoutHots()  -- show only tracked icons and size the frame

    -- Movement (only active while unlocked)
    frame:SetScript("OnDragStart", function(self)
        if not db.locked and not InCombatLockdown() then self:StartMoving() end
    end)
    frame:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relPoint, x, y = self:GetPoint()
        db.pos = { point = point, relPoint = relPoint, x = x, y = y }
    end)

    frame:SetScript("OnAttributeChanged", function(self, name)
        if name == "unit" then
            self.dirty = true
            lbAlerted = false
        end
    end)

    -- Single throttled refresh loop
    frame:SetScript("OnUpdate", function(self, elapsed)
        self.accum = (self.accum or 0) + elapsed
        if self.accum < UPDATE_THROTTLE then return end
        self.accum = 0
        CheckExpireSound()  -- first, so a HoT/glow error can't suppress the alert
        if self.dirty then
            self.dirty = false
            UpdateHots()
        end
        UpdateGlow()        -- every tick: the expiring window is time-based
        UpdateHotTimers()
    end)
end

-- ============================================================
-- Initialization
-- ============================================================
local function Initialize()
    LifebloomWheelchairDB = LifebloomWheelchairDB or {}
    db = LifebloomWheelchairDB
    for k, v in pairs(DB_DEFAULTS) do
        if db[k] == nil then db[k] = v end
    end
    db.trackHot = db.trackHot or {}  -- spellID -> false when disabled (default tracked)

    ResolveSpellData()
    RefreshTalentCache()

    CreateMainFrame()
    RebuildUnitsCache()
    ApplyScale()
    RestorePosition()
    ApplyLock()
    ApplyWatchedUnit()
    UpdateEnabled()
    frame.dirty = true

    manager = CreateFrame("Frame")
    manager:RegisterEvent("GROUP_ROSTER_UPDATE")
    manager:RegisterEvent("PLAYER_ENTERING_WORLD")
    manager:RegisterEvent("PLAYER_REGEN_ENABLED")
    manager:RegisterEvent("PLAYER_REGEN_DISABLED")
    manager:RegisterEvent("UNIT_AURA")
    manager:RegisterEvent("PLAYER_SPECIALIZATION_CHANGED")
    manager:RegisterEvent("PLAYER_TALENT_UPDATE")
    manager:RegisterEvent("TRAIT_CONFIG_UPDATED")
    manager:SetScript("OnEvent", function(self, event)
        if event == "UNIT_AURA" or event == "PLAYER_REGEN_DISABLED" then
            frame.dirty = true
            if event == "PLAYER_REGEN_DISABLED" and configFrame and configFrame:IsShown() then
                configFrame:Hide()  -- the config pane is not usable in combat
            end
        elseif event == "PLAYER_REGEN_ENABLED" then
            if pendingUnit then ApplyWatchedUnit() end
            UpdateEnabled()
            LayoutHots()  -- apply any width change deferred during combat
            frame.dirty = true
        elseif event == "PLAYER_SPECIALIZATION_CHANGED" or event == "PLAYER_TALENT_UPDATE"
            or event == "TRAIT_CONFIG_UPDATED" then
            -- spec or talents changed: re-gate the addon and which buffs are known
            RefreshTalentCache()
            UpdateEnabled()
            LayoutHots()
            RefreshTrackPane()
            frame.dirty = true
        else -- GROUP_ROSTER_UPDATE / PLAYER_ENTERING_WORLD
            if not LSM then LSM = LibStub("LibSharedMedia-3.0", true) end
            ResolveSpellData() -- fill any names that weren't ready at load
            RefreshTalentCache()
            RebuildUnitsCache()
            ApplyWatchedUnit()
            UpdateEnabled()
            LayoutHots()
            frame.dirty = true
        end
    end)

    print("|cff66ff66Lifebloom Wheelchair|r loaded. Type /lbw to configure.")
end

local loader = CreateFrame("Frame")
loader:RegisterEvent("ADDON_LOADED")
loader:SetScript("OnEvent", function(self, _, name)
    if name == addonName then
        Initialize()
        self:UnregisterEvent("ADDON_LOADED")
    end
end)

-- ============================================================
-- Slash command
-- ============================================================
SLASH_LBW1 = "/lbw"
SlashCmdList["LBW"] = function(msg)
    local cmd, arg = strsplit(" ", msg or "", 2)
    cmd = (cmd or ""):lower()
    if cmd == "lock" then
        db.locked = not db.locked; ApplyLock()
        print("|cff66ff66LBW|r lock: " .. tostring(db.locked))
    elseif cmd == "glow" then
        db.glowWhenNoLifebloom = not db.glowWhenNoLifebloom; UpdateGlow()
        print("|cff66ff66LBW|r glow (no Lifebloom): " .. tostring(db.glowWhenNoLifebloom))
    elseif cmd == "glowexpire" then
        db.glowWhenExpiring = not db.glowWhenExpiring; UpdateGlow()
        print("|cff66ff66LBW|r glow (expiring): " .. tostring(db.glowWhenExpiring))
    elseif cmd == "sound" then
        db.warnSound = not db.warnSound
        if db.warnSound then PlayAlertSound() end
        print("|cff66ff66LBW|r expire sound: " .. tostring(db.warnSound) ..
              " (" .. tostring(db.soundName) .. ")")
    elseif cmd == "testsound" then
        print("|cff66ff66LBW|r playing: " .. tostring(db.soundName))
        PlayAlertSound()
    elseif cmd == "debug" then
        debugOn = not debugOn
        print("|cff66ff66LBW|r debug: " .. tostring(debugOn))
    elseif cmd == "warn" then
        local n = tonumber(arg)
        if n and n >= 1 and n <= 30 then
            db.warnSeconds = math.floor(n + 0.5)
            print("|cff66ff66LBW|r warn " .. db.warnSeconds .. "s before expiry")
        else
            print("|cff66ff66LBW|r usage: /lbw warn <seconds 1-30> (current: " ..
                  tostring(db.warnSeconds) .. ")")
        end
    elseif cmd == "red" then
        local n = tonumber(arg)
        if n and n >= 1 and n <= 30 then
            db.redThreshold = math.floor(n + 0.5)
            print("|cff66ff66LBW|r other HoTs red at " .. db.redThreshold .. "s")
        else
            print("|cff66ff66LBW|r usage: /lbw red <seconds 1-30> (current: " ..
                  tostring(db.redThreshold) .. ")")
        end
    elseif cmd == "scale" then
        local n = tonumber(arg)
        if n and n >= 0.5 and n <= 3.0 then
            db.scale = n
            ApplyScale()
            print(string.format("|cff66ff66LBW|r scale %.2fx", db.scale))
        else
            print(string.format("|cff66ff66LBW|r usage: /lbw scale <0.5-3.0> (current: %.2f)",
                  db.scale or 1.0))
        end
    elseif cmd == "unit" then
        if not arg or arg == "" or arg:lower() == "player" or arg:lower() == "self" then
            db.watchName = nil
        else
            db.watchName = arg
        end
        ApplyWatchedUnit()
        print("|cff66ff66LBW|r watching: " .. (db.watchName or "yourself"))
    elseif cmd == "reset" then
        db.pos = nil; RestorePosition()
        print("|cff66ff66LBW|r position reset.")
    elseif cmd == "status" then
        local unit = frame:GetAttribute("unit")
        print("|cff66ff66LBW status|r")
        print("  glow setting: " .. tostring(db.glowWhenNoLifebloom))
        print("  in combat: " .. tostring(UnitAffectingCombat("player")))
        print("  lifebloom out somewhere: " .. tostring(HasLifebloomSomewhere()))
        print("  watched unit: " .. tostring(unit) .. " (" .. tostring(unit and UnitName(unit)) .. ")")
        print("  units scanned: " .. #cachedUnits)
        print("  expire sound: " .. tostring(db.warnSound) ..
              " @ " .. tostring(db.warnSeconds) .. "s")
        local rem = LifebloomRemaining()
        print("  lifebloom remaining on watched: " ..
              (rem and string.format("%.1fs", rem) or "none"))
    elseif cmd == "glowtest" then
        if frame.glowTestOn then
            LCG.PixelGlow_Stop(frame, GLOW_KEY)
            frame.glowTestOn = false
            print("|cff66ff66LBW|r forced glow OFF")
        else
            LCG.PixelGlow_Start(frame, nil, nil, nil, nil, nil, nil, nil, false, GLOW_KEY)
            frame.glowTestOn = true
            print("|cff66ff66LBW|r forced glow ON (run again to turn off)")
        end
    else
        if InCombatLockdown() then
            print("|cff66ff66LBW|r config can't be opened in combat.")
            return
        end
        BuildConfig()
        configFrame:SetShown(not configFrame:IsShown())
    end
end
