-- AdvisorUI.lua
-- Clean, 1-Second Glanceable Trading Playbook Tab:
--   * Bold color-coded Action Badges (BUY / FLIP / SELL / LADDER / HOLD) on every row.
--   * Crisp numeric columns (Qty/Spend, Entry -> Exit, Net ROI + 3-word signal) — zero walls of text.
--   * 1-click "What to Buy" auto-triggers a Fresh Full Scan at the AH when off cooldown,
--     then renders actionable rows with 1-click ToS-safe Auctionator Search / Post buttons.

local _, NS = ...

local AdvisorUI = {}
NS.AdvisorUI = AdvisorUI

local BADGE_STYLES = {
    CRAFT_ARB  = { pill = "BUY",    sub = "Craft Arb", bg = { 0.08, 0.34, 0.17, 0.95 }, border = { 0.22, 0.85, 0.45, 0.95 }, hex = "|cFF22EB70" },
    DIP_BUY    = { pill = "BUY",    sub = "Dip Buy",   bg = { 0.07, 0.26, 0.34, 0.95 }, border = { 0.32, 0.86, 1.00, 0.95 }, hex = "|cFF52E0FF" },
    QUICK_FLIP = { pill = "FLIP",   sub = "Wall Gap",  bg = { 0.36, 0.28, 0.06, 0.95 }, border = { 1.00, 0.82, 0.15, 0.95 }, hex = "|cFFFFD100" },
    WATCH      = { pill = "WATCH",  sub = "Low Cash",  bg = { 0.24, 0.20, 0.12, 0.95 }, border = { 0.85, 0.68, 0.30, 0.90 }, hex = "|cFFFFCC66" },
    SELL_NOW   = { pill = "SELL",   sub = "Sell Now",  bg = { 0.40, 0.10, 0.10, 0.95 }, border = { 0.96, 0.34, 0.32, 0.95 }, hex = "|cFFF55954" },
    LADDER     = { pill = "LADDER", sub = "24h Split", bg = { 0.10, 0.30, 0.22, 0.95 }, border = { 0.24, 0.84, 0.56, 0.95 }, hex = "|cFF38D972" },
    LISTED     = { pill = "ON AH",  sub = "Listed",    bg = { 0.08, 0.22, 0.32, 0.95 }, border = { 0.32, 0.78, 0.96, 0.95 }, hex = "|cFF52E0FF" },
    HOLD       = { pill = "HOLD",   sub = "Sit Tight", bg = { 0.20, 0.18, 0.16, 0.95 }, border = { 0.55, 0.50, 0.42, 0.85 }, hex = "|cFFC9B99B" },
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
    title:SetText("Copyable AI Market Brief  |cFF9E9280(Ctrl+C to copy)|r")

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
    local lastResult      = nil
    local pendingScanRun  = false

    local briefModal = CreateBriefModal(frame)

    ----------------------------------------------------------------------------
    -- 0. WORK IN PROGRESS (BETA) CAUTION STRIP
    ----------------------------------------------------------------------------
    local wipBanner = NS.CreatePanel(frame, nil, { 0.24, 0.15, 0.04, 0.92 }, { 0.92, 0.66, 0.18, 0.85 }, false)
    wipBanner:SetPoint("TOPLEFT", frame, "TOPLEFT", 0, 0)
    wipBanner:SetPoint("TOPRIGHT", frame, "TOPRIGHT", 0, 0)
    wipBanner:SetHeight(22)

    local wipTxt = wipBanner:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    wipTxt:SetPoint("CENTER", wipBanner, "CENTER", 0, 0)
    wipTxt:SetText("|cFFFFB84DWORK IN PROGRESS|r  |cFFE6D8BE— Experimental advisor signals; double-check charts & recent hotfixes before buying.|r")

    ----------------------------------------------------------------------------
    -- 1. COMPACT 1-LINE VERDICT & BANKROLL STRIP (Instant Glance!)
    ----------------------------------------------------------------------------
    local topBanner = NS.CreatePanel(frame, nil, NS.COLORS.BG_CARD, NS.COLORS.BORDER_ACCENT, false)
    topBanner:SetPoint("TOPLEFT", wipBanner, "BOTTOMLEFT", 0, -4)
    topBanner:SetPoint("TOPRIGHT", wipBanner, "BOTTOMRIGHT", 0, -4)
    topBanner:SetHeight(34)

    local verdictPill = NS.CreatePanel(topBanner, nil, { 0.16, 0.14, 0.10, 0.95 }, NS.COLORS.BORDER_ACCENT, false)
    verdictPill:SetSize(116, 22)
    verdictPill:SetPoint("LEFT", topBanner, "LEFT", 8, 0)
    local verdictTxt = verdictPill:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    verdictTxt:SetPoint("CENTER", verdictPill, "CENTER", 0, 0)
    verdictTxt:SetText("|cFFFFD100READY|r")

    local summaryLeft = topBanner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    summaryLeft:SetPoint("LEFT", verdictPill, "RIGHT", 10, 0)
    summaryLeft:SetPoint("RIGHT", topBanner, "RIGHT", -330, 0)
    summaryLeft:SetJustifyH("LEFT")
    summaryLeft:SetWordWrap(false)
    summaryLeft:SetText("Click |cFF38D972What to Buy|r to scan & rank plays.")

    local kpiRight = topBanner:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    kpiRight:SetPoint("RIGHT", topBanner, "RIGHT", -10, 0)
    kpiRight:SetWidth(316)
    kpiRight:SetJustifyH("RIGHT")
    kpiRight:SetWordWrap(false)
    kpiRight:SetText("Cash: --")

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
        { id = "BUY",      label = "Buy List", w = 66 },
        { id = "HOLDINGS", label = "Holdings", w = 78 },
        { id = "QUICK",    label = "Quick",    w = 54 },
        { id = "ALL",      label = "All",      w = 32 },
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

    local briefBtn = NS.CreateButton(ctrlBar, "Brief", 48, 22, false)
    briefBtn:SetPoint("RIGHT", ctrlBar, "RIGHT", -6, 0)
    briefBtn:SetScript("OnClick", function()
        if not lastResult then frame:RunAnalysis() end
        if NS.Advisor and NS.Advisor.BuildCopyableBrief then
            briefModal:ShowBrief(NS.Advisor:BuildCopyableBrief(lastResult))
        end
    end)

    local resBtn = NS.CreateButton(ctrlBar, "Reserve 20%", 80, 22, false)
    resBtn:SetPoint("RIGHT", briefBtn, "LEFT", -4, 0)

    local roiBtn = NS.CreateButton(ctrlBar, "ROI 25%", 62, 22, false)
    roiBtn:SetPoint("RIGHT", resBtn, "LEFT", -4, 0)

    local commBtn = NS.CreateButton(ctrlBar, "Commodities", 84, 22, false)
    commBtn:SetPoint("RIGHT", roiBtn, "LEFT", -4, 0)

    local function UpdateSettingButtons()
        commBtn:SetActiveState(commoditiesOnly)
        commBtn:SetTextLabel(commoditiesOnly and "|cFF38D972Commodities|r" or "All Items")
        roiBtn:SetTextLabel(string.format("ROI %d%%", minNetROI))
        resBtn:SetTextLabel(string.format("Reserve %d%%", reservePct))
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
    UpdateSettingButtons()

    ----------------------------------------------------------------------------
    -- 3. SCANNABLE ACTION TABLE (Badge | Item | Qty/Gold | Price Plan | Signal | Go)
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

    MakeHdrLabel("Action",       "CENTER", "LEFT",  "LEFT",    8,   56)
    MakeHdrLabel("Item",         "LEFT",   "LEFT",  "LEFT",   74,  210)
    MakeHdrLabel("Qty / Gold",   "RIGHT",  "RIGHT", "RIGHT", -396,  78)
    MakeHdrLabel("Entry -> Exit","LEFT",   "RIGHT", "RIGHT", -212, 174)
    MakeHdrLabel("Margin / Why", "RIGHT",  "RIGHT", "RIGHT",  -68, 138)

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
    emptyTxt:SetWidth(460)
    emptyTxt:SetJustifyH("CENTER")
    emptyTxt:SetTextColor(0.85, 0.78, 0.64, 1)
    emptyTxt:Hide()

    -- Click-through translucent "WORK IN PROGRESS" watermark across the Advisor table
    local watermarkOverlay = CreateFrame("Frame", nil, tablePanel)
    watermarkOverlay:SetAllPoints(tablePanel)
    watermarkOverlay:SetFrameLevel(tablePanel:GetFrameLevel() + 12)
    watermarkOverlay:EnableMouse(false)

    local wmTitle = watermarkOverlay:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge")
    wmTitle:SetPoint("CENTER", watermarkOverlay, "CENTER", 0, 10)
    local wmFont = wmTitle:GetFont()
    if wmFont then
        wmTitle:SetFont(wmFont, 38, "OUTLINE")
    end
    wmTitle:SetTextColor(1.00, 0.78, 0.25, 0.16)
    wmTitle:SetText("WORK IN PROGRESS")

    local wmSub = watermarkOverlay:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    wmSub:SetPoint("TOP", wmTitle, "BOTTOM", 0, -4)
    if wmFont then
        wmSub:SetFont(wmFont, 13, "OUTLINE")
    end
    wmSub:SetTextColor(1.00, 0.85, 0.45, 0.20)
    wmSub:SetText("EXPERIMENTAL — VERIFY CHARTS BEFORE BUYING")

    local rows = {}
    local ROW_H = 38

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

        -- 1. Bold Color-Coded Action Pill (far left)
        local badge = CreateFrame("Frame", nil, r)
        badge:SetSize(56, 22)
        badge:SetPoint("LEFT", r, "LEFT", 8, 0)
        local bFill = badge:CreateTexture(nil, "BACKGROUND")
        bFill:SetAllPoints()
        local bTop = badge:CreateTexture(nil, "BORDER")
        bTop:SetPoint("TOPLEFT", 0, 0); bTop:SetPoint("TOPRIGHT", 0, 0); bTop:SetHeight(1)
        local bBot = badge:CreateTexture(nil, "BORDER")
        bBot:SetPoint("BOTTOMLEFT", 0, 0); bBot:SetPoint("BOTTOMRIGHT", 0, 0); bBot:SetHeight(1)
        local bTxt = badge:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        bTxt:SetPoint("CENTER", badge, "CENTER", 0, 0)
        r.badgeFill = bFill
        r.badgeTop  = bTop
        r.badgeBot  = bBot
        r.badgeTxt  = bTxt

        -- 2. Item Icon + Name + tiny 2-word sub-tag
        local iconBg = r:CreateTexture(nil, "BORDER")
        iconBg:SetSize(28, 28)
        iconBg:SetPoint("LEFT", badge, "RIGHT", 8, 0)
        iconBg:SetColorTexture(0.45, 0.36, 0.22, 0.9)

        local ic = r:CreateTexture(nil, "ARTWORK")
        ic:SetSize(26, 26)
        ic:SetPoint("CENTER", iconBg, "CENTER", 0, 0)
        ic:SetTexCoord(0.08, 0.92, 0.08, 0.92)
        r.icon = ic

        local nameTxt = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        nameTxt:SetPoint("TOPLEFT", iconBg, "TOPRIGHT", 6, -1)
        nameTxt:SetPoint("RIGHT", r, "RIGHT", -480, 0)
        nameTxt:SetJustifyH("LEFT")
        nameTxt:SetWordWrap(false)
        r.nameTxt = nameTxt

        local subTxt = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        subTxt:SetPoint("BOTTOMLEFT", iconBg, "BOTTOMRIGHT", 6, 1)
        subTxt:SetPoint("RIGHT", r, "RIGHT", -480, 0)
        subTxt:SetJustifyH("LEFT")
        subTxt:SetWordWrap(false)
        r.subTxt = subTxt

        -- 3. Qty / Gold (RIGHT-aligned)
        local qtyTop = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        qtyTop:SetPoint("TOPRIGHT", r, "TOPRIGHT", -396, -5)
        qtyTop:SetWidth(78)
        qtyTop:SetJustifyH("RIGHT")
        qtyTop:SetWordWrap(false)
        r.qtyTop = qtyTop

        local qtySub = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        qtySub:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -396, 5)
        qtySub:SetWidth(78)
        qtySub:SetJustifyH("RIGHT")
        qtySub:SetWordWrap(false)
        r.qtySub = qtySub

        -- 4. Entry -> Exit Price Plan (LEFT-aligned, wide & clean)
        local priceTop = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        priceTop:SetPoint("TOPRIGHT", r, "TOPRIGHT", -212, -5)
        priceTop:SetWidth(174)
        priceTop:SetJustifyH("LEFT")
        priceTop:SetWordWrap(false)
        r.priceTop = priceTop

        local priceSub = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        priceSub:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -212, 5)
        priceSub:SetWidth(174)
        priceSub:SetJustifyH("LEFT")
        priceSub:SetWordWrap(false)
        r.priceSub = priceSub

        -- 5. Margin % + Crisp 3-Word Signal (RIGHT-aligned)
        local roiTxt = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        roiTxt:SetPoint("TOPRIGHT", r, "TOPRIGHT", -68, -5)
        roiTxt:SetWidth(138)
        roiTxt:SetJustifyH("RIGHT")
        roiTxt:SetWordWrap(false)
        r.roiTxt = roiTxt

        local whyTxt = r:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
        whyTxt:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -68, 5)
        whyTxt:SetWidth(138)
        whyTxt:SetJustifyH("RIGHT")
        whyTxt:SetWordWrap(false)
        r.whyTxt = whyTxt

        -- 6. 1-Click Search / Post Button
        local goBtn = NS.CreateButton(r, "Search", 56, 22, false)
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
            emptyTxt:SetText("Click |cFF38D972What to Buy|r to scan the AH & rank your best plays.")
            for i = 1, #rows do rows[i]:Hide() end
            return
        end

        viewBtns.BUY:SetTextLabel((#res.buyRows > 0) and string.format("Buy (%d)", #res.buyRows)
            or ((res.watchBuyRows and #res.watchBuyRows > 0) and string.format("|cFFFFCC66Watch (%d)|r", #res.watchBuyRows) or "Buy List"))
        if res.sellAlertCount and res.sellAlertCount > 0 then
            viewBtns.HOLDINGS:SetTextLabel(string.format("Holdings |cFFF55954(%d!)|r", res.sellAlertCount))
        elseif #res.holdingRows > 0 then
            viewBtns.HOLDINGS:SetTextLabel(string.format("Holdings (%d)", #res.holdingRows))
        else
            viewBtns.HOLDINGS:SetTextLabel("Holdings")
        end
        viewBtns.QUICK:SetTextLabel((#res.quickRows > 0) and string.format("Quick (%d)", #res.quickRows) or "Quick")

        -- Crisp 1-line Verdict Strip
        if pendingScanRun then
            verdictTxt:SetText("|cFFFFD100SCANNING|r")
            summaryLeft:SetText("Running fresh Full AH Scan — playbook will refresh automatically...")
        elseif res.stance == "HOLD_CASH" then
            verdictTxt:SetText("|cFFFFB84DHOLD CASH|r")
            if (res.totalCash or 0) < 100000 then
                local activeFilter = (NS.UI and NS.UI.GetCharFilter and NS.UI.GetCharFilter()) or "ALL"
                if activeFilter ~= "ALL" and (res.allAltsCash or 0) >= 100000 then
                    summaryLeft:SetText("Low cash — switch Top Bar to |cFFFFD100All Characters|r (" .. NS.FormatMoney(res.allAltsCash, true) .. ") to deploy.")
                else
                    summaryLeft:SetText("Low cash — save gold for AH deposits.")
                end
            elseif (res.blockedBySpikeCount or 0) > 0 then
                summaryLeft:SetText(string.format("Market spiked — |cFFFFD100%d|r setup(s) blocked by anti-chase guard. Wait for a dip.", res.blockedBySpikeCount))
            else
                summaryLeft:SetText(string.format("0 plays pass >=%d%% net ROI & safety checks.", minNetROI))
            end
        else
            verdictTxt:SetText("|cFF22EB70BUY PLAYS|r")
            local alertStr = (res.sellAlertCount and res.sellAlertCount > 0)
                and string.format("  ·  |cFFF55954%d Sell Alert(s)!|r", res.sellAlertCount)
                or ""
            summaryLeft:SetText(string.format("Deploy ~|cFF38D972%s|r across |cFFFFD100%d|r pick(s)%s", NS.FormatMoney(res.allocatedTotal or 0, true), #res.buyRows, alertStr))
        end

        local ageMin = math.floor(((res.scanAgeSec or 0) / 60) + 0.5)
        local ageText = (ageMin <= 1) and "|cFF38D972Fresh|r" or ((ageMin <= 20) and (ageMin .. "m") or ("|cFFFFA030" .. ageMin .. "m|r"))
        kpiRight:SetText(string.format(
            "Cash %s  ·  Budget |cFF38D972%s|r  ·  Scan %s",
            NS.FormatMoney(res.totalCash or 0, true),
            NS.FormatMoney(res.deployableCash or 0, true),
            ageText
        ))

        -- Filtered rows
        local list = {}
        if viewMode == "BUY" then
            if #res.buyRows > 0 then
                for i = 1, #res.buyRows do table.insert(list, res.buyRows[i]) end
            elseif (res.totalCash or 0) < 100000 and res.watchBuyRows and #res.watchBuyRows > 0 then
                for i = 1, #res.watchBuyRows do table.insert(list, res.watchBuyRows[i]) end
            end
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
                emptyTxt:SetText("No active inventory positions for this character.")
            elseif viewMode == "QUICK" then
                emptyTxt:SetText("No instant wall-gap flips right now — check |cFFFFD100Buy List|r or hold cash.")
            elseif (res.blockedBySpikeCount or 0) > 0 then
                emptyTxt:SetText(string.format("|cFFFFB84DHOLD CASH — MARKET SPIKED|r\n\n%d craft/dip setup(s) were blocked because prices or supply are currently spiked.\nWait for a dip instead of chasing the top.", res.blockedBySpikeCount))
            else
                emptyTxt:SetText("|cFFFFB84DHOLD CASH|r\n\nNo items meet your >= " .. tostring(minNetROI) .. "% ROI & safety filters right now.")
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

            local styleKey = d.watchOnly and "WATCH" or d.tag
            local st = BADGE_STYLES[styleKey] or BADGE_STYLES.HOLD
            row.badgeFill:SetColorTexture(st.bg[1], st.bg[2], st.bg[3], st.bg[4])
            row.badgeTop:SetColorTexture(st.border[1], st.border[2], st.border[3], st.border[4])
            row.badgeBot:SetColorTexture(st.border[1], st.border[2], st.border[3], st.border[4])
            row.badgeTxt:SetText(st.hex .. st.pill .. "|r")

            row.icon:SetTexture(d.icon or 134400)
            local qr, qg, qb = NS.Compat.GetQualityColor(d.quality)
            row.nameTxt:SetTextColor(qr, qg, qb, 1)
            row.nameTxt:SetText(d.name)

            if d.kind == "HOLDING" then
                local ahCount = d.ahQty or 0
                local locSub = (ahCount > 0) and string.format("%s  ·  x%d (AH %d)", st.sub, d.qty or 0, ahCount) or (st.sub .. "  ·  x" .. tostring(d.qty or 0))
                row.subTxt:SetText(locSub)

                local function FormatTargetROI()
                    local suffix = d.isFarmed and " vs Now" or " tgt"
                    if d.targetROI1 and d.targetROI2 and math.floor(d.targetROI2 + 0.5) > math.floor(d.targetROI1 + 0.5) then
                        local r1 = math.floor(d.targetROI1 + 0.5)
                        local r2 = math.floor(d.targetROI2 + 0.5)
                        return string.format("|cFF22EB70+%d%%..+%d%%%s|r", math.max(0, r1), math.max(0, r2), suffix)
                    elseif d.targetROI1 then
                        local r1 = math.floor(d.targetROI1 + 0.5)
                        return string.format("|cFF22EB70+%d%%%s|r", math.max(0, r1), suffix)
                    end
                    return NS.FormatSignedPct(d.netROI or 0, 0) .. " net"
                end

                local function FormatTimingPct()
                    if d.marketTimingPct ~= nil then
                        return NS.FormatSignedPct(d.marketTimingPct, 0) .. " " .. (d.marketTimingLabel or "vs Med")
                    end
                    return "|cFF38D972Farmed|r"
                end

                if d.tag == "SELL_NOW" then
                    row.qtyTop:SetText("|cFFF55954Sell " .. tostring(d.listQty or d.qty or 0) .. "|r")
                    row.qtySub:SetText((d.holdQty or 0) > 0 and ("Hold " .. tostring(d.holdQty)) or "Sell All")
                    row.priceTop:SetText("|cFFF55954@ " .. NS.FormatMoney(d.exit1 or d.livePrice or 0, true) .. "|r")
                    if d.isFarmed then
                        local medStr = (d.benchMed and d.benchMed > 0) and (" · Med " .. NS.FormatMoney(d.benchMed, true)) or ""
                        row.priceSub:SetText("Farmed" .. medStr)
                        row.roiTxt:SetText(FormatTimingPct())
                    else
                        row.priceSub:SetText("Avg " .. NS.FormatMoney(d.entryPrice or 0, true))
                        row.roiTxt:SetText(NS.FormatSignedPct(d.netROI or 0, 0) .. " net")
                    end
                elseif d.tag == "LISTED" then
                    row.qtyTop:SetText("|cFF52E0FFOn AH " .. tostring(ahCount) .. "|r")
                    row.qtySub:SetText((d.holdQty or 0) > 0 and ("Hold " .. tostring(d.holdQty)) or "All Listed")
                    local exitStr = (d.exit2 and d.exit2 > (d.exit1 or 0))
                        and (NS.FormatMoney(d.exit1, true) .. " / " .. NS.FormatMoney(d.exit2, true))
                        or NS.FormatMoney(d.exit1 or 0, true)
                    row.priceTop:SetText("|cFF52E0FF" .. exitStr .. "|r")
                    if d.isFarmed then
                        row.priceSub:SetText("Farmed · Now " .. NS.FormatMoney(d.livePrice or 0, true))
                    else
                        row.priceSub:SetText("Avg " .. NS.FormatMoney(d.entryPrice or 0, true) .. " · Now " .. NS.FormatMoney(d.livePrice or 0, true))
                    end
                    row.roiTxt:SetText(FormatTargetROI())
                elseif d.tag == "LADDER" then
                    row.qtyTop:SetText((ahCount > 0) and ("|cFF38D972List +" .. tostring(d.listQty or 0) .. "|r") or ("|cFF38D972List " .. tostring(d.listQty or 0) .. "|r"))
                    row.qtySub:SetText("Hold " .. tostring(d.holdQty or 0))
                    local exitStr = (d.exit2 and d.exit2 > (d.exit1 or 0))
                        and (NS.FormatMoney(d.exit1, true) .. " / " .. NS.FormatMoney(d.exit2, true))
                        or NS.FormatMoney(d.exit1 or 0, true)
                    row.priceTop:SetText("|cFF38D972" .. exitStr .. "|r")
                    if d.isFarmed then
                        row.priceSub:SetText("Farmed · Now " .. NS.FormatMoney(d.livePrice or 0, true))
                    else
                        row.priceSub:SetText("Avg " .. NS.FormatMoney(d.entryPrice or 0, true) .. " · Now " .. NS.FormatMoney(d.livePrice or 0, true))
                    end
                    row.roiTxt:SetText(FormatTargetROI())
                else
                    row.qtyTop:SetText("|cFFC9B99Bx" .. tostring(d.qty or 0) .. "|r")
                    row.qtySub:SetText((ahCount > 0) and ("AH " .. tostring(ahCount) .. " · Hold") or "Hold")
                    if d.isFarmed then
                        row.priceTop:SetText((d.exit1 and d.exit1 > 0) and ("Wait " .. NS.FormatMoney(d.exit1, true)) or "Wait Scan")
                        row.priceSub:SetText("Farmed · Now " .. ((d.livePrice and d.livePrice > 0) and NS.FormatMoney(d.livePrice, true) or "--"))
                        row.roiTxt:SetText(FormatTimingPct())
                    else
                        row.priceTop:SetText("BE " .. NS.FormatMoney(d.breakEven or 0, true))
                        row.priceSub:SetText("Now " .. ((d.livePrice and d.livePrice > 0) and NS.FormatMoney(d.livePrice, true) or "--"))
                        row.roiTxt:SetText(NS.FormatSignedPct(d.netROI or 0, 0) .. " net")
                    end
                end

                row.whyTxt:SetText(d.shortWhy or "")
                row.goBtn:SetTextLabel(d.tag == "SELL_NOW" and "|cFFF55954Post|r" or "Post")
                row.goBtn:SetScript("OnClick", function()
                    if NS.Scanner and NS.Scanner.JumpToSellItemInAH then
                        NS.Scanner:JumpToSellItemInAH(d.itemID, {
                            qty       = d.listQty and d.listQty > 0 and d.listQty or d.qty,
                            avgCost   = d.entryPrice,
                            breakEven = d.breakEven,
                            mktPrice  = d.exit1 or d.livePrice,
                        })
                    end
                end)
            else
                local origStyle = BADGE_STYLES[d.tag] or st
                row.subTxt:SetText(d.watchOnly and (origStyle.sub .. " · Watch") or st.sub)
                row.qtyTop:SetText("|cFFFFD100" .. tostring(d.suggestedQty or 0) .. "u|r")
                row.qtySub:SetText("~" .. NS.FormatMoney(d.suggestedBudget or 0, true))
                row.priceTop:SetText("<= " .. NS.FormatMoney(d.entryPrice or 0, true))
                if d.tag == "QUICK_FLIP" then
                    row.priceSub:SetText("|cFFFFD100Relist " .. NS.FormatMoney(d.exit1 or 0, true) .. "|r")
                else
                    row.priceSub:SetText("|cFF38D972Exit " .. NS.FormatMoney(d.exit1 or 0, true) .. " / " .. NS.FormatMoney(d.exit2 or d.exit1 or 0, true) .. "|r")
                end
                row.roiTxt:SetText("|cFF22EB70+" .. tostring(math.floor((d.netROI or 0) + 0.5)) .. "% net|r")
                row.whyTxt:SetText(d.shortWhy or "")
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

    local lastAnalyzedAt = 0

    function frame:RunAnalysis()
        if not NS.Advisor or not NS.Advisor.Analyze then return end
        local globalCharFilter = (NS.UI and NS.UI.GetCharFilter and NS.UI.GetCharFilter()) or "ALL"
        lastResult = NS.Advisor:Analyze({
            commoditiesOnly = commoditiesOnly,
            minNetROI       = minNetROI,
            reservePct      = reservePct,
            charFilter      = globalCharFilter,
            cashScope       = (globalCharFilter == "ALL") and "ALL" or "CURRENT",
        })
        lastAnalyzedAt = (time and time()) or 0
        self:RenderResult()
    end

    function frame:OnFullScanComplete()
        if pendingScanRun then
            pendingScanRun = false
            runBtn:SetTextLabel("What to Buy")
            self:RunAnalysis()
            if lastResult then
                NS.Print("Advisor updated: " .. (lastResult.stanceReason or "Ready"))
            end
        elseif self:IsShown() then
            self:RunAnalysis()
        else
            -- Mark stale so next time user opens Advisor tab it recomputes once
            lastAnalyzedAt = 0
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

    function frame:Refresh(forceAnalyze)
        if not self:IsShown() then return end
        UpdateSettingButtons()
        if pendingScanRun then
            self:RenderResult()
            return
        end
        local now = (time and time()) or 0
        -- Never re-scan all AH items on noisy background DATA_UPDATED events;
        -- only re-analyze on explicit user click, tab open when stale (>20s), or Full Scan complete.
        if forceAnalyze or (not lastResult) or ((now - lastAnalyzedAt) >= 20) then
            self:RunAnalysis()
        else
            self:RenderResult()
        end
    end

    return frame
end
