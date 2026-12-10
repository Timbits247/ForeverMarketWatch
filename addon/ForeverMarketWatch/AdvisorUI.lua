-- AdvisorUI.lua
-- In-Game Trading Playbook & Capital-Preservation Advisor Tab:
--   * 1-click "What to Buy" button: auto-runs a fresh Full AH Scan if at the AH & off cooldown,
--     then analyzes AH orderBook tiers, craft costs, 3D/7D medians, live Cash & Inventory.
--   * Displays exact Target Entry, Suggested Action (Buy + Ladder Exits, Quick Relist, Sell Now,
--     Ladder List, Hold), Reason Why, and 1-click ToS-safe Auctionator Search / Post jump.
--   * Includes "HOLD CASH" protection banner whenever no setups meet strict margin/safety rules
--     and a 1-click "Brief" copyable export popup for macro chat/LLM checks.

local _, NS = ...

local AdvisorUI = {}
NS.AdvisorUI = AdvisorUI

local TAG_STYLES = {
    CRAFT_ARB  = { label = "CRAFT ARB",  hex = "|cFF22EB70" },
    DIP_BUY    = { label = "DIP BUY",    hex = "|cFF52E0FF" },
    QUICK_FLIP = { label = "QUICK FLIP", hex = "|cFFFFD100" },
    SELL_NOW   = { label = "SELL NOW",   hex = "|cFFF55954" },
    LADDER     = { label = "LADDER",     hex = "|cFF38D972" },
    HOLD       = { label = "HOLD",       hex = "|cFFC9B99B" },
}

local ROI_CYCLE = { 15, 25, 35 }
local RES_CYCLE = { 10, 20, 30 }

local function NextCycleVal(list, current)
    for i = 1, #list do
        if list[i] == current then
            return list[(i % #list) + 1]
        end
    end
    return list[2] or list[1]
end

local function CreateBriefModal(parent)
    local modal = NS.CreateDialogFrame(parent, nil)
    modal:SetSize(560, 380)
    modal:SetPoint("CENTER", parent, "CENTER", 0, 0)
    modal:SetFrameStrata("DIALOG")
    modal:Hide()

    local title = modal:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", modal, "TOPLEFT", 14, -12)
    title:SetText("Copyable AI Market Brief  |cFF9E9280(Press Ctrl+C to copy)|r")

    local closeBtn = CreateFrame("Button", nil, modal, "UIPanelCloseButton")
    closeBtn:SetPoint("TOPRIGHT", modal, "TOPRIGHT", -4, -4)
    closeBtn:SetScript("OnClick", function() modal:Hide() end)

    local boxPanel = NS.CreatePanel(modal, nil, NS.COLORS.BG_DARK, NS.COLORS.BORDER, false)
    boxPanel:SetPoint("TOPLEFT", modal, "TOPLEFT", 12, -34)
    boxPanel:SetPoint("BOTTOMRIGHT", modal, "BOTTOMRIGHT", -12, 40)

    local sf = CreateFrame("ScrollFrame", "ForeverMarketWatchAdvisorBriefScroll", boxPanel, "UIPanelScrollFrameTemplate")
    sf:SetPoint("TOPLEFT", boxPanel, "TOPLEFT", 6, -6)
    sf:SetPoint("BOTTOMRIGHT", boxPanel, "BOTTOMRIGHT", -26, 6)

    local eb = CreateFrame("EditBox", nil, sf)
    eb:SetMultiLine(true)
    eb:SetAutoFocus(false)
    eb:SetFontObject("GameFontHighlightSmall")
    eb:SetWidth(500)
    eb:SetScript("OnEscapePressed", function() modal:Hide() end)
    sf:SetScrollChild(eb)
    modal._eb = eb

    local selectBtn = NS.CreateButton(modal, "Select All", 84, 22, false)
    selectBtn:SetPoint("BOTTOMLEFT", modal, "BOTTOMLEFT", 12, 10)
    selectBtn:SetScript("OnClick", function()
        eb:SetFocus()
        eb:HighlightText()
    end)

    local doneBtn = NS.CreateButton(modal, "Close", 72, 22, true)
    doneBtn:SetPoint("BOTTOMRIGHT", modal, "BOTTOMRIGHT", -12, 10)
    doneBtn:SetScript("OnClick", function() modal:Hide() end)

    function modal:ShowBrief(text)
        eb:SetText(text or "")
        eb:SetCursorPosition(0)
        self:Show()
        eb:SetFocus()
        eb:HighlightText()
    end

    return modal
end

function AdvisorUI.Create(parent, onOpenItem)
    local frame = CreateFrame("Frame", nil, parent)
    frame:SetAllPoints(parent)
    frame:Hide()

    local viewMode        = "BUY"     -- "BUY", "HOLDINGS", "QUICK", "ALL"
    local commoditiesOnly = true
    local minNetROI       = 25
    local reservePct      = 20
    local cashScope       = "CURRENT" -- "CURRENT", "ALL"
    local lastResult      = nil
    local pendingScanRun  = false

    local briefModal = CreateBriefModal(frame)

    ----------------------------------------------------------------------------
    -- 1. TOP STANCE & KPI BANNER
    ----------------------------------------------------------------------------
    local topBanner = NS.CreatePanel(frame, nil, NS.COLORS.BG_CARD, NS.COLORS.BORDER_ACCENT, false)
    topBanner:SetPoint("TOPLEFT", frame, "TOPLEFT", 0, 0)
    topBanner:SetPoint("TOPRIGHT", frame, "TOPRIGHT", 0, 0)
    topBanner:SetHeight(54)

    local stanceTitle = topBanner:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    stanceTitle:SetPoint("TOPLEFT", topBanner, "TOPLEFT", 10, -8)
    stanceTitle:SetPoint("RIGHT", topBanner, "RIGHT", -290, 0)
    stanceTitle:SetJustifyH("LEFT")
    stanceTitle:SetWordWrap(false)
    stanceTitle:SetText("|cFFFFD100Ready|r — Click |cFF38D972What to Buy|r to scan & generate your playbook.")

    local stanceSub = topBanner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    stanceSub:SetPoint("BOTTOMLEFT", topBanner, "BOTTOMLEFT", 10, 8)
    stanceSub:SetPoint("RIGHT", topBanner, "RIGHT", -290, 0)
    stanceSub:SetJustifyH("LEFT")
    stanceSub:SetWordWrap(false)
    stanceSub:SetTextColor(0.82, 0.76, 0.66, 1)
    stanceSub:SetText("Enforces >=25% net ROI, anti-bait depth, falling-knife block & cash reserve.")

    local kpiRight = topBanner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    kpiRight:SetPoint("TOPRIGHT", topBanner, "TOPRIGHT", -10, -9)
    kpiRight:SetWidth(276)
    kpiRight:SetJustifyH("RIGHT")
    kpiRight:SetWordWrap(false)
    kpiRight:SetText("Cash: --")

    local kpiRightSub = topBanner:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    kpiRightSub:SetPoint("BOTTOMRIGHT", topBanner, "BOTTOMRIGHT", -10, 9)
    kpiRightSub:SetWidth(276)
    kpiRightSub:SetJustifyH("RIGHT")
    kpiRightSub:SetWordWrap(false)
    kpiRightSub:SetText("Reserve: 20%  ·  Scan: --")

    ----------------------------------------------------------------------------
    -- 2. CONTROLS & FILTER BAR
    ----------------------------------------------------------------------------
    local ctrlBar = NS.CreatePanel(frame, nil, NS.COLORS.BG_PANEL, NS.COLORS.BORDER, false)
    ctrlBar:SetPoint("TOPLEFT", topBanner, "BOTTOMLEFT", 0, -5)
    ctrlBar:SetPoint("TOPRIGHT", topBanner, "BOTTOMRIGHT", 0, -5)
    ctrlBar:SetHeight(32)

    local runBtn = NS.CreateButton(ctrlBar, "What to Buy", 92, 22, true)
    runBtn:SetPoint("LEFT", ctrlBar, "LEFT", 6, 0)

    local viewBtns = {}
    local viewDefs = {
        { id = "BUY",      label = "Buy List", w = 62 },
        { id = "HOLDINGS", label = "Holdings", w = 72 },
        { id = "QUICK",    label = "Quick",    w = 48 },
        { id = "ALL",      label = "All",      w = 30 },
    }
    local prevBtn = runBtn
    for i = 1, #viewDefs do
        local def = viewDefs[i]
        local b = NS.CreateButton(ctrlBar, def.label, def.w, 22, false)
        b:SetPoint("LEFT", prevBtn, "RIGHT", (i == 1) and 8 or 3, 0)
        b:SetScript("OnClick", function()
            viewMode = def.id
            frame:RenderResult()
        end)
        viewBtns[def.id] = b
        prevBtn = b
    end

    local briefBtn = NS.CreateButton(ctrlBar, "Brief", 44, 22, false)
    briefBtn:SetPoint("RIGHT", ctrlBar, "RIGHT", -6, 0)
    briefBtn:SetScript("OnClick", function()
        if not lastResult then frame:RunAnalysis() end
        if NS.Advisor and NS.Advisor.BuildCopyableBrief then
            briefModal:ShowBrief(NS.Advisor:BuildCopyableBrief(lastResult))
        end
    end)

    local scopeBtn = NS.CreateButton(ctrlBar, "Char", 48, 22, false)
    scopeBtn:SetPoint("RIGHT", briefBtn, "LEFT", -3, 0)

    local resBtn = NS.CreateButton(ctrlBar, "Res 20%", 58, 22, false)
    resBtn:SetPoint("RIGHT", scopeBtn, "LEFT", -3, 0)

    local roiBtn = NS.CreateButton(ctrlBar, "ROI 25%", 58, 22, false)
    roiBtn:SetPoint("RIGHT", resBtn, "LEFT", -3, 0)

    local commBtn = NS.CreateButton(ctrlBar, "Commodities", 80, 22, false)
    commBtn:SetPoint("RIGHT", roiBtn, "LEFT", -3, 0)

    local function UpdateSettingButtons()
        commBtn:SetActiveState(commoditiesOnly)
        commBtn:SetTextLabel(commoditiesOnly and "|cFF38D972Commodities|r" or "All Items")
        roiBtn:SetTextLabel(string.format("ROI %d%%", minNetROI))
        resBtn:SetTextLabel(string.format("Res %d%%", reservePct))
        scopeBtn:SetTextLabel((cashScope == "ALL") and "All Alts" or "Char")
        scopeBtn:SetActiveState(cashScope == "ALL")
    end

    commBtn:SetScript("OnClick", function()
        commoditiesOnly = not commoditiesOnly
        UpdateSettingButtons()
        frame:RunAnalysis()
    end)
    roiBtn:SetScript("OnClick", function()
        minNetROI = NextCycleVal(ROI_CYCLE, minNetROI)
        UpdateSettingButtons()
        frame:RunAnalysis()
    end)
    resBtn:SetScript("OnClick", function()
        reservePct = NextCycleVal(RES_CYCLE, reservePct)
        UpdateSettingButtons()
        frame:RunAnalysis()
    end)
    scopeBtn:SetScript("OnClick", function()
        cashScope = (cashScope == "CURRENT") and "ALL" or "CURRENT"
        UpdateSettingButtons()
        frame:RunAnalysis()
    end)
    UpdateSettingButtons()

    ----------------------------------------------------------------------------
    -- 3. PLAYBOOK RECOMMENDATION TABLE
    ----------------------------------------------------------------------------
    local tablePanel = NS.CreatePanel(frame, nil, NS.COLORS.BG_PANEL, NS.COLORS.BORDER, false)
    tablePanel:SetPoint("TOPLEFT", ctrlBar, "BOTTOMLEFT", 0, -6)
    tablePanel:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", 0, 0)

    local hdr = NS.CreatePanel(tablePanel, nil, NS.COLORS.BG_HEADER, NS.COLORS.BORDER, true)
    hdr:SetPoint("TOPLEFT", tablePanel, "TOPLEFT", 6, -6)
    hdr:SetPoint("TOPRIGHT", tablePanel, "TOPRIGHT", -26, -6)
    hdr:SetHeight(22)

    local function MakeHdrLabel(text, align, anchorPt, relPt, xOff, w)
        local fs = hdr:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        fs:SetPoint(anchorPt, hdr, relPt, xOff, 0)
        if w then fs:SetWidth(w) end
        fs:SetJustifyH(align)
        fs:SetText(text)
        return fs
    end

    MakeHdrLabel("Item / Strategy",          "LEFT",  "LEFT",  "LEFT",    8,   196)
    MakeHdrLabel("Target Entry / Size",      "LEFT",  "LEFT",  "LEFT",  210,   126)
    MakeHdrLabel("Suggested Action & Exits", "LEFT",  "LEFT",  "LEFT",  342,   196)
    local reasonHdr = MakeHdrLabel("Reason Why", "LEFT", "LEFT", "LEFT", 544, nil)
    reasonHdr:SetPoint("RIGHT", hdr, "RIGHT", -68, 0)

    local scroll = CreateFrame("ScrollFrame", "ForeverMarketWatchAdvisorScroll", tablePanel, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", hdr, "BOTTOMLEFT", 0, -4)
    scroll:SetPoint("BOTTOMRIGHT", tablePanel, "BOTTOMRIGHT", -26, 6)

    local child = CreateFrame("Frame", nil, scroll)
    child:SetWidth(760)
    child:SetHeight(1)
    scroll:SetScrollChild(child)

    scroll:SetScript("OnSizeChanged", function(self, w)
        if w and w > 120 then
            child:SetWidth(w)
        end
    end)

    local emptyTxt = tablePanel:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    emptyTxt:SetPoint("CENTER", tablePanel, "CENTER", 0, 0)
    emptyTxt:SetWidth(520)
    emptyTxt:SetJustifyH("CENTER")
    emptyTxt:SetTextColor(0.85, 0.78, 0.64, 1)
    emptyTxt:Hide()

    local rows = {}
    local ROW_H = 44

    local function GetOrCreateRow(idx)
        if rows[idx] then return rows[idx] end
        local r = CreateFrame("Button", nil, child)
        r:SetHeight(ROW_H - 1)
        r:RegisterForClicks("LeftButtonUp")

        local bg = r:CreateTexture(nil, "BACKGROUND")
        bg:SetAllPoints()
        r.bg = bg

        local hl = r:CreateTexture(nil, "ARTWORK")
        hl:SetAllPoints()
        hl:SetTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
        hl:SetBlendMode("ADD")
        hl:SetAlpha(0)
        r.hl = hl

        local iconBg = r:CreateTexture(nil, "BORDER")
        iconBg:SetSize(30, 30)
        iconBg:SetPoint("LEFT", r, "LEFT", 6, 0)
        iconBg:SetColorTexture(0.45, 0.36, 0.22, 0.9)

        local ic = r:CreateTexture(nil, "ARTWORK")
        ic:SetSize(28, 28)
        ic:SetPoint("CENTER", iconBg, "CENTER", 0, 0)
        ic:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        r.icon = ic

        local nameTxt = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nameTxt:SetPoint("TOPLEFT", iconBg, "TOPRIGHT", 6, -1)
        nameTxt:SetWidth(160)
        nameTxt:SetJustifyH("LEFT")
        nameTxt:SetWordWrap(false)
        r.nameTxt = nameTxt

        local tagTxt = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        tagTxt:SetPoint("BOTTOMLEFT", iconBg, "BOTTOMRIGHT", 6, 1)
        tagTxt:SetWidth(160)
        tagTxt:SetJustifyH("LEFT")
        tagTxt:SetWordWrap(false)
        r.tagTxt = tagTxt

        local entryTxt = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        entryTxt:SetPoint("TOPLEFT", r, "TOPLEFT", 210, -6)
        entryTxt:SetWidth(126)
        entryTxt:SetJustifyH("LEFT")
        entryTxt:SetWordWrap(false)
        r.entryTxt = entryTxt

        local sizeTxt = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        sizeTxt:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 210, 6)
        sizeTxt:SetWidth(126)
        sizeTxt:SetJustifyH("LEFT")
        sizeTxt:SetWordWrap(false)
        r.sizeTxt = sizeTxt

        local actTxt = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        actTxt:SetPoint("TOPLEFT", r, "TOPLEFT", 342, -6)
        actTxt:SetWidth(196)
        actTxt:SetJustifyH("LEFT")
        actTxt:SetWordWrap(false)
        r.actTxt = actTxt

        local actSub = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        actSub:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 342, 6)
        actSub:SetWidth(196)
        actSub:SetJustifyH("LEFT")
        actSub:SetWordWrap(false)
        r.actSub = actSub

        local reasonTxt = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        reasonTxt:SetPoint("TOPLEFT", r, "TOPLEFT", 544, -4)
        reasonTxt:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -68, 4)
        reasonTxt:SetJustifyH("LEFT")
        reasonTxt:SetJustifyV("MIDDLE")
        reasonTxt:SetWordWrap(true)
        reasonTxt:SetTextColor(0.84, 0.79, 0.70, 1)
        r.reasonTxt = reasonTxt

        local goBtn = NS.CreateButton(r, "Search", 56, 24, false)
        goBtn:SetPoint("RIGHT", r, "RIGHT", -6, 0)
        r.goBtn = goBtn

        r:SetScript("OnEnter", function(s) s.hl:SetAlpha(0.45) end)
        r:SetScript("OnLeave", function(s) s.hl:SetAlpha(0) end)

        rows[idx] = r
        return r
    end

    ----------------------------------------------------------------------------
    -- 4. RUN & RENDER ENGINE
    ----------------------------------------------------------------------------
    function frame:RenderResult()
        for id, btn in pairs(viewBtns) do
            btn:SetActiveState(id == viewMode)
        end

        local res = lastResult
        if not res then
            emptyTxt:Show()
            emptyTxt:SetText("Click |cFF38D972What to Buy|r above to analyze the Auction House,\nyour bags/bank, and your available gold.")
            for i = 1, #rows do rows[i]:Hide() end
            return
        end

        -- Update view pill badges
        viewBtns.BUY:SetTextLabel((#res.buyRows > 0) and string.format("Buy (%d)", #res.buyRows) or "Buy List")
        if res.sellAlertCount and res.sellAlertCount > 0 then
            viewBtns.HOLDINGS:SetTextLabel(string.format("Holdings |cFFF55954(%d!)|r", res.sellAlertCount))
        elseif #res.holdingRows > 0 then
            viewBtns.HOLDINGS:SetTextLabel(string.format("Holdings (%d)", #res.holdingRows))
        else
            viewBtns.HOLDINGS:SetTextLabel("Holdings")
        end
        viewBtns.QUICK:SetTextLabel((#res.quickRows > 0) and string.format("Quick (%d)", #res.quickRows) or "Quick")

        -- Top Stance Banner
        if pendingScanRun then
            stanceTitle:SetText("|cFFFFD100Running Fresh Full AH Scan...|r Playbook will auto-populate when complete.")
            stanceSub:SetText("Evaluating craft costs, 3D/7D medians, order-book walls & your portfolio...")
        elseif res.stance == "HOLD_CASH" then
            stanceTitle:SetText("|cFFFFB84D" .. (res.stanceReason or "HOLD CASH") .. "|r")
            stanceSub:SetText("Capital protection active: never forces marginal trades below your ROI/safety bar.")
        else
            stanceTitle:SetText("|cFF38D972" .. (res.stanceReason or "READY TO DEPLOY") .. "|r")
            stanceSub:SetText(string.format(
                "Commodities: %s  ·  Min Net ROI: %d%%  ·  Sell Alerts: %d  ·  Click row for Chart or Search/Post",
                commoditiesOnly and "Only" or "All",
                minNetROI,
                res.sellAlertCount or 0
            ))
        end

        local ageMin = math.floor(((res.scanAgeSec or 0) / 60) + 0.5)
        local ageText = (ageMin <= 1) and "|cFF38D972Fresh|r" or ((ageMin <= 20) and (ageMin .. "m ago") or ("|cFFFFA030" .. ageMin .. "m old|r"))
        kpiRight:SetText(string.format("Cash: %s  |  Budget: |cFF38D972%s|r", NS.FormatMoney(res.totalCash or 0, true), NS.FormatMoney(res.deployableCash or 0, true)))
        kpiRightSub:SetText(string.format("Reserve: %s  ·  Scan: %s", NS.FormatMoney(res.reserveCash or 0, true), ageText))

        -- Build filtered display list
        local list = {}
        if viewMode == "BUY" then
            for i = 1, #res.buyRows do table.insert(list, res.buyRows[i]) end
        elseif viewMode == "HOLDINGS" then
            for i = 1, #res.holdingRows do table.insert(list, res.holdingRows[i]) end
        elseif viewMode == "QUICK" then
            for i = 1, #res.quickRows do table.insert(list, res.quickRows[i]) end
        else
            for i = 1, #res.buyRows do table.insert(list, res.buyRows[i]) end
            for i = 1, #res.holdingRows do table.insert(list, res.holdingRows[i]) end
        end

        emptyTxt:SetShown(#list == 0)
        if #list == 0 then
            if viewMode == "HOLDINGS" then
                emptyTxt:SetText("No active inventory positions tracked for this character filter.")
            elseif viewMode == "QUICK" then
                emptyTxt:SetText("No clean instant wall-gap flips under your budget right now.\n\nTry |cFFFFD100Buy List|r for craft-cost & dip plays, or hold cash for better spreads.")
            else
                emptyTxt:SetText("|cFFFFB84DHOLD CASH|r\n\n" .. (res.stanceReason or "No items currently pass your >=25% net ROI and safety guardrails.") .. "\n\nTip: Check |cFFFFD100Holdings|r for sell/ladder alerts, or run a fresh Full AH Scan.")
            end
        end

        local w = scroll:GetWidth()
        if w and w > 120 then child:SetWidth(w) end

        for i = 1, #list do
            local d = list[i]
            local row = GetOrCreateRow(i)
            row:ClearAllPoints()
            row:SetPoint("TOPLEFT", child, "TOPLEFT", 0, -((i - 1) * ROW_H))
            row:SetPoint("TOPRIGHT", child, "TOPRIGHT", 0, -((i - 1) * ROW_H))

            local bgC = ((i % 2) == 0) and NS.COLORS.BG_ROW_ALT or NS.COLORS.BG_ROW
            row.bg:SetColorTexture(bgC[1], bgC[2], bgC[3], bgC[4])

            row.icon:SetTexture(d.icon or 134400)
            local qr, qg, qb = NS.Compat.GetQualityColor(d.quality)
            row.nameTxt:SetTextColor(qr, qg, qb, 1)
            row.nameTxt:SetText(d.name)

            local st = TAG_STYLES[d.tag] or { label = d.tag or "PLAY", hex = "|cFFFFD100" }
            local roiBadge = (d.netROI and d.netROI ~= 0) and ("  " .. NS.FormatSignedPct(d.netROI, 0)) or ""
            row.tagTxt:SetText(st.hex .. "[" .. st.label .. "]|r" .. roiBadge)

            if d.kind == "HOLDING" then
                row.entryTxt:SetText("Avg " .. NS.FormatMoney(d.entryPrice or 0, true))
                row.sizeTxt:SetText(string.format("x%d  ·  AH %s", d.qty or 0, (d.livePrice and d.livePrice > 0) and NS.FormatMoney(d.livePrice, true) or "--"))
                row.actTxt:SetText(st.hex .. (d.actionShort or "") .. "|r")
                row.actSub:SetText(d.actionDetail or "")
                row.goBtn:SetTextLabel(d.tag == "SELL_NOW" and "|cFFF55954Post|r" or "Post")
                row.goBtn:SetScript("OnClick", function()
                    if NS.Scanner and NS.Scanner.JumpToSellItemInAH then
                        NS.Scanner:JumpToSellItemInAH(d.itemID, {
                            qty       = d.qty,
                            avgCost   = d.entryPrice,
                            breakEven = d.breakEven,
                            mktPrice  = d.exit1 or d.livePrice,
                        })
                    end
                end)
            else
                row.entryTxt:SetText("<= " .. NS.FormatMoney(d.entryPrice or 0, true))
                row.sizeTxt:SetText(string.format("|cFFFFD100%du|r  (~%s)", d.suggestedQty or 0, NS.FormatMoney(d.suggestedBudget or 0, true)))
                row.actTxt:SetText(st.hex .. (d.actionShort or "") .. "|r")
                row.actSub:SetText(d.actionDetail or "")
                row.goBtn:SetTextLabel("|cFF38D972Search|r")
                row.goBtn:SetScript("OnClick", function()
                    if NS.Scanner and NS.Scanner.JumpToItemInAH then
                        NS.Scanner:JumpToItemInAH(d.itemID, {
                            buyTarget = d.entryPrice,
                            qty       = d.suggestedQty,
                        })
                    end
                end)
            end

            row.reasonTxt:SetText(d.reason or "")

            row:SetScript("OnClick", function()
                if d.itemID and d.itemID > 0 and onOpenItem then
                    onOpenItem(d.itemID)
                end
            end)

            row:Show()
        end

        for i = #list + 1, #rows do
            rows[i]:Hide()
        end
        child:SetHeight(math.max(1, #list * ROW_H))
    end

    function frame:RunAnalysis()
        if not NS.Advisor or not NS.Advisor.Analyze then return end
        lastResult = NS.Advisor:Analyze({
            commoditiesOnly = commoditiesOnly,
            minNetROI       = minNetROI,
            reservePct      = reservePct,
            cashScope       = cashScope,
        })
        self:RenderResult()
    end

    function frame:OnFullScanComplete()
        if pendingScanRun then
            pendingScanRun = false
            runBtn:SetTextLabel("What to Buy")
            self:RunAnalysis()
            if lastResult then
                NS.Print("Advisor Playbook updated: " .. (lastResult.stanceReason or "Ready"))
            end
        elseif self:IsShown() then
            self:RunAnalysis()
        end
    end

    function frame:OnFullScanStateChanged(active, _, label)
        if pendingScanRun and active then
            runBtn:SetTextLabel(label or "Scanning...")
        elseif not active and pendingScanRun then
            pendingScanRun = false
            runBtn:SetTextLabel("What to Buy")
            self:RunAnalysis()
        end
    end

    runBtn:SetScript("OnClick", function()
        -- If at the Auction House and Full Scan is off cooldown, auto-run a fresh Full Scan first!
        if NS.Scanner and NS.Scanner.CanFullScan and NS.Scanner:CanFullScan() then
            pendingScanRun = true
            runBtn:SetTextLabel("Scanning...")
            frame:RenderResult()
            NS.Scanner:StartFullScan()
        else
            pendingScanRun = false
            runBtn:SetTextLabel("What to Buy")
            frame:RunAnalysis()
        end
    end)

    function frame:Refresh()
        UpdateSettingButtons()
        if not pendingScanRun then
            self:RunAnalysis()
        else
            self:RenderResult()
        end
    end

    return frame
end
