-- Advisor.lua
-- In-Game Trading Playbook & Capital-Preservation Advisor Engine:
--   * Strictly read-only, 100% Blizzard ToS compliant, zero external API needed.
--   * Evaluates live AH scans + orderBook tiers + craft costs + 3D/7D medians +
--     your live Cash & Inventory (Bag/Bank/AH/Mail) in <200ms.
--   * Produces ranked Buy recommendations (Craft Arbitrage, Commodity Dips, Quick Wall-Gap Flips)
--     AND actionable Portfolio advice (SELL NOW, LADDER LIST, HOLD) with exact target exits.
--   * Enforces hard capital-preservation guardrails: returns HOLD CASH whenever no setups
--     meet strict margin, liquidity, anti-bait, falling-knife, and cash-floor rules.

local _, NS = ...

local Advisor = {}
NS.Advisor = Advisor

local NON_COMMODITY_PREFIXES = {
    "^formula:",
    "^recipe:",
    "^pattern:",
    "^plans:",
    "^schematic:",
    "^design:",
    "^manual:",
    "^book:",
    "^scroll of ",
    "^scroll:",
    "^libram of ",
    "^craftsman's writ",
    "^sealed ",
    "^waylaid crate",
    "^cat carrier",
    "^blueprint:",
    "^ace of ",
    "^two of ",
    "^three of ",
    "^four of ",
    "^five of ",
    "^six of ",
    "^seven of ",
    "^eight of ",
}

-- Professions whose finished goods are true raid consumables that must be replenished at live mat cost
-- (excludes raw-leather 6:1 upgrades, Engineering leveling spam like Thorium Grenade, and 3-day CD hides/cloth).
local CRAFT_ARB_PROFESSIONS = {
    ["Alchemy"]           = true,
    ["Cooking & Fishing"] = true,
}

-- Additional non-Alchemy/Cooking raid consumables eligible for Craft Arb (e.g. Brilliant Wizard/Mana Oils)
local CRAFT_ARB_EXTRA_IDS = {
    [20748] = true, -- Brilliant Mana Oil
    [20749] = true, -- Brilliant Wizard Oil
}

-- World-drop / leveling-spam consumables & transmutes excluded from Craft Arb
local WORLD_DROP_CRAFT_EXCLUDED = {
    [1710]  = true, -- Greater Healing Potion
    [3928]  = true, -- Superior Healing Potion
    [6149]  = true, -- Greater Mana Potion
    [3827]  = true, -- Mana Potion
    [929]   = true, -- Healing Potion
    [6373]  = true, -- Elixir of Fire Power (low-level 4s-6s skill-up spam)
    [12360] = true, -- Arcanite Bar (2-day Transmute CD, not herb arb)
}

local DEFAULT_MIN_CASH_FLOOR = 50000  -- 5g hard deposit reserve floor
local DEFAULT_MIN_TOTAL_CASH = 100000 -- 10g minimum total cash before recommending new buys
local DEFAULT_MIN_DEPLOYABLE = 30000  -- 3g minimum deployable cash after reserve

-- Build fast lookup of known recipe product & reagent IDs (guaranteed trade commodities)
local knownCommodityIDs = nil
local function GetKnownCommodityIDs()
    if knownCommodityIDs then return knownCommodityIDs end
    knownCommodityIDs = {}
    if NS.Arbitrage and type(NS.Arbitrage.RECIPES) == "table" then
        for i = 1, #NS.Arbitrage.RECIPES do
            local r = NS.Arbitrage.RECIPES[i]
            if r.productID then knownCommodityIDs[r.productID] = true end
            if type(r.reagents) == "table" then
                for j = 1, #r.reagents do
                    local rid = r.reagents[j][1]
                    if rid then knownCommodityIDs[rid] = true end
                end
            end
        end
    end
    if NS.Catalog and type(NS.Catalog.BY_ID) == "table" then
        for id in pairs(NS.Catalog.BY_ID) do
            knownCommodityIDs[id] = true
        end
    end
    return knownCommodityIDs
end

local function ComputeMedian(values)
    local n = #values
    if n == 0 then return 0 end
    table.sort(values)
    local mid = math.floor(n / 2)
    if (n % 2) == 1 then
        return values[mid + 1]
    end
    return math.floor(((values[mid] + values[mid + 1]) / 2) + 0.5)
end

local function ResolveItemMeta(itemID, hist, inv, allowServerRequest)
    local watch = NS.DB and NS.DB.GetWatchItem and NS.DB:GetWatchItem(itemID) or nil
    local cat   = NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[itemID] or nil
    local liveName, _, liveQual, _, _, _, _, liveMaxStack, _, liveIcon = NS.Compat and NS.Compat.GetItemInfo and NS.Compat.GetItemInfo(itemID)
    -- NEVER fire RequestLoadItemDataByID across 7,500 AH items! Only request metadata for final displayed rows.
    if allowServerRequest and not liveName and NS.Compat and NS.Compat.RequestLoadItemDataByID then
        NS.Compat.RequestLoadItemDataByID(itemID)
    end
    local name = liveName or (watch and watch.name) or (inv and inv.name) or (hist and hist.name) or (cat and cat[2]) or ("Item #" .. tostring(itemID))
    local icon = liveIcon or (watch and watch.icon) or (inv and inv.icon) or (hist and hist.icon) or (NS.Compat and NS.Compat.GetItemIconByID and NS.Compat.GetItemIconByID(itemID)) or 134400
    local quality = (liveQual ~= nil) and liveQual
        or (watch and watch.quality)
        or (inv and inv.quality)
        or (hist and hist.quality)
        or (cat and cat[4])
        or 1
    local maxStack = tonumber(liveMaxStack)
    if (not maxStack or maxStack <= 0) and C_Item and C_Item.GetItemMaxStackSizeByID then
        maxStack = tonumber(C_Item.GetItemMaxStackSizeByID(itemID))
    end
    return name, icon, quality, maxStack
end

function Advisor.IsPureCommodity(itemID, name, maxStack, qty)
    local known = GetKnownCommodityIDs()
    if known[itemID] then return true end
    -- Watchlisted items are explicitly trusted by the user
    if NS.DB and NS.DB.GetWatchItem and NS.DB:GetWatchItem(itemID) then
        if type(name) == "string" and name ~= "" then
            local lo = name:lower()
            for i = 1, #NON_COMMODITY_PREFIXES do
                if lo:find(NON_COMMODITY_PREFIXES[i]) then return false end
            end
        end
        return true
    end
    if type(name) == "string" and name ~= "" then
        local lo = name:lower()
        for i = 1, #NON_COMMODITY_PREFIXES do
            if lo:find(NON_COMMODITY_PREFIXES[i]) then
                return false
            end
        end
    end
    if maxStack and maxStack == 1 then
        return false
    end
    -- Require WoW item class to be Trade Goods (7) or Consumable (0) when available
    -- (blocks quest junk like Magic Candle, holiday candy, custom housing props, and BoE gear!)
    local classID = nil
    if C_Item and C_Item.GetItemInfoInstant then
        local _, _, _, _, _, cid = C_Item.GetItemInfoInstant(itemID)
        classID = tonumber(cid)
    elseif GetItemInfoInstant then
        local _, _, _, _, _, cid = GetItemInfoInstant(itemID)
        classID = tonumber(cid)
    end
    if classID ~= nil then
        if classID ~= 0 and classID ~= 7 then
            return false
        end
    else
        -- Offline/unit-test fallback: require healthy stackable market depth
        if (not maxStack) and (qty or 0) < 25 then
            return false
        end
    end
    -- For non-catalog items, require strong liquidity so thin fringe items never crowd out real raid mats
    if (qty or 0) < 40 then
        return false
    end
    return true
end

-- Anti-bait real floor price extraction from orderBook.tiers:
-- Skips 1-2 unit lowball bait listings when cumulative depth < 5g and qty < 10 before a jump.
function Advisor.ExtractOrderBookFloor(hist, refTs)
    if type(hist) ~= "table" then
        return 0, 0, 0, 0, 0, 0, nil
    end
    local ob = hist.orderBook
    local latest = NS.Analytics and NS.Analytics.GetLatestPoint and NS.Analytics.GetLatestPoint(hist) or nil
    local fallbackMin = (latest and latest.min and latest.min > 0) and latest.min or 0

    if type(ob) ~= "table" or type(ob.tiers) ~= "table" or #ob.tiers == 0 then
        return fallbackMin, 0, 0, (ob and tonumber(ob.wallQty)) or 0, (ob and tonumber(ob.wallCost)) or 0, (ob and tonumber(ob.nextPrice)) or 0, nil
    end

    local obAge = (refTs and ob.updatedAt and ob.updatedAt > 0) and math.abs(refTs - ob.updatedAt) or 0
    if obAge > 7200 and fallbackMin > 0 then
        return fallbackMin, 0, 0, 0, 0, 0, nil
    end

    local tiers = ob.tiers
    local realFloor = tonumber(tiers[1][1]) or fallbackMin
    local accCost, accQty = 0, 0
    local foundReal = false
    for i = 1, #tiers do
        local tp = tonumber(tiers[i][1]) or 0
        local tq = math.max(1, tonumber(tiers[i][2]) or 1)
        if tp > 0 then
            accQty = accQty + tq
            accCost = accCost + (tp * tq)
            if not foundReal and (accCost >= 50000 or accQty >= 10) then
                realFloor = tp
                foundReal = true
            end
        end
    end

    -- Count buyable units within +8% of the real floor
    local cheapQty, cheapCost = 0, 0
    local capPrice = math.floor((realFloor * 1.08) + 0.5)
    for i = 1, #tiers do
        local tp = tonumber(tiers[i][1]) or 0
        local tq = math.max(1, tonumber(tiers[i][2]) or 1)
        if tp > 0 and tp <= capPrice then
            cheapQty = cheapQty + tq
            cheapCost = cheapCost + (tp * tq)
        end
    end

    return realFloor, cheapQty, cheapCost, tonumber(ob.wallQty) or 0, tonumber(ob.wallCost) or 0, tonumber(ob.nextPrice) or 0, tiers
end

-- Computes 3D median, 7D median, 24h price/supply deltas, and latest scan point.
function Advisor.ComputeHistoryStats(hist, refTs)
    if type(hist) ~= "table" then return nil end
    local intra = hist.intraday
    local daily = hist.daily
    local cut7 = refTs - (7 * 86400)
    local cut3 = refTs - (3 * 86400)
    local target24 = refTs - 86400

    local mins7, mins3 = {}, {}
    local latestTs, latestMin, latestQty = 0, 0, 0
    local p24, q24 = nil, nil
    local bestDiff24 = 999999999
    local ptsCount = 0

    if type(intra) == "table" then
        for i = 1, #intra do
            local pt = intra[i]
            if type(pt) == "table" then
                local ts = tonumber(pt[1]) or 0
                local mn = tonumber(pt[2]) or 0
                local qt = tonumber(pt[5]) or 0
                if mn > 0 then
                    ptsCount = ptsCount + 1
                    if ts >= latestTs then
                        latestTs = ts
                        latestMin = mn
                        latestQty = qt
                    end
                    if ts >= cut7 then table.insert(mins7, mn) end
                    if ts >= cut3 then table.insert(mins3, mn) end
                    local df = math.abs(ts - target24)
                    if df < bestDiff24 and df <= 21600 then
                        bestDiff24 = df
                        p24 = mn
                        q24 = qt
                    end
                end
            end
        end
    end

    if #mins7 == 0 and type(daily) == "table" then
        for _, d in pairs(daily) do
            if type(d) == "table" and tonumber(d[1]) and tonumber(d[1]) > 0 then
                table.insert(mins7, tonumber(d[1]))
            end
        end
    end

    local med7 = ComputeMedian(mins7)
    local med3 = (#mins3 > 0) and ComputeMedian(mins3) or med7
    local lastScan = math.max(latestTs, tonumber(hist.lastScan) or 0)
    local realFloor, cheapQty, cheapCost, wallQty, wallCost, nextPrice, tiers = Advisor.ExtractOrderBookFloor(hist, refTs)
    if realFloor <= 0 then realFloor = latestMin end

    local d24p = (p24 and p24 > 0 and realFloor > 0) and (((realFloor - p24) / p24) * 100) or nil
    local d24q = (q24 and q24 > 0) and (((latestQty - q24) / q24) * 100) or nil

    return {
        latestTs  = latestTs,
        lastScan  = lastScan,
        min       = latestMin,
        realFloor = realFloor,
        qty       = latestQty,
        cheapQty  = cheapQty,
        cheapCost = cheapCost,
        wallQty   = wallQty,
        wallCost  = wallCost,
        nextPrice = nextPrice,
        tiers     = tiers,
        med3      = med3,
        med7      = med7,
        ptsCount  = ptsCount,
        p24       = p24,
        q24       = q24,
        d24p      = d24p,
        d24q      = d24q,
    }
end

-- Computes live replacement craft cost using real buyable reagent floors.
function Advisor.ComputeRecipeCraftCost(productID, market, refTs, statsCache)
    if not NS.Arbitrage or type(NS.Arbitrage.BY_PRODUCT) ~= "table" then return nil, nil end
    local rec = NS.Arbitrage.BY_PRODUCT[productID]
    if type(rec) ~= "table" or type(rec.reagents) ~= "table" then return nil, nil end

    local totalCost = 0
    local topReagentName, topReagentCost = nil, 0
    -- Alchemy crystal vial baseline (50c) when not explicitly in reagents
    if rec.profession == "Alchemy" then
        totalCost = totalCost + 50
    end

    for i = 1, #rec.reagents do
        local reg = rec.reagents[i]
        local rid = reg[1]
        local rqty = reg[2] or 1
        local fixedVendor = reg[3]
        local unitPrice = 0

        if fixedVendor and fixedVendor > 0 then
            unitPrice = (NS.DB and NS.DB.GetVendorPrice and NS.DB:GetVendorPrice(rid, market)) or fixedVendor
        else
            local rHist = market.history and market.history[rid]
            local rSt = statsCache and statsCache[rid]
            if not rSt and rHist then
                rSt = Advisor.ComputeHistoryStats(rHist, refTs)
                if statsCache then statsCache[rid] = rSt end
            end
            unitPrice = (rSt and rSt.realFloor) or 0
        end

        if unitPrice <= 0 then
            return nil, nil
        end
        local lineCost = unitPrice * rqty
        totalCost = totalCost + lineCost
        if lineCost > topReagentCost and not fixedVendor then
            topReagentCost = lineCost
            local rHist = market.history and market.history[rid]
            topReagentName = (rHist and rHist.name) or (NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[rid] and NS.Catalog.BY_ID[rid][2]) or nil
        end
    end

    local outQty = math.max(1, tonumber(rec.productQty) or 1)
    local unitCraft = math.floor((totalCost / outQty) + 0.5)
    return unitCraft, topReagentName
end

local function GetAvailableCash(market, cashScope, cashOverride)
    if type(cashOverride) == "number" then
        return math.max(0, math.floor(cashOverride + 0.5))
    end
    if cashScope == "ALL" then
        local sum = 0
        local me = (UnitName and UnitName("player")) or ""
        local meLower = me:lower()
        local countedMe = false
        for ch, rec in pairs(market.charGold or {}) do
            if type(rec) == "table" then
                if meLower ~= "" and ch:lower() == meLower and GetMoney then
                    local liveM = tonumber(GetMoney()) or 0
                    sum = sum + ((liveM > 0) and liveM or (tonumber(rec.current) or 0))
                    countedMe = true
                else
                    sum = sum + (tonumber(rec.current) or 0)
                end
            end
        end
        if not countedMe and GetMoney then
            sum = sum + (tonumber(GetMoney()) or 0)
        end
        return math.max(0, math.floor(sum + 0.5))
    end
    if GetMoney then
        local m = tonumber(GetMoney()) or 0
        if m > 0 then return math.floor(m + 0.5) end
    end
    local me = (UnitName and UnitName("player")) or ""
    if me ~= "" and type(market.charGold) == "table" then
        for ch, rec in pairs(market.charGold) do
            if ch:lower() == me:lower() and type(rec) == "table" then
                return math.max(0, math.floor((tonumber(rec.current) or 0) + 0.5))
            end
        end
    end
    return 0
end

-- Master Advisor Engine: scans AH history + live orderBook + live Cash + active Inventory
-- and produces structured, capital-preserving Buy & Holdings recommendations.
function Advisor:Analyze(opts)
    opts = type(opts) == "table" and opts or {}
    local market = opts.marketOverride or (NS.DB and NS.DB:GetActiveMarket()) or {}
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate and NS.Analytics.GetAHCutRate()) or 0.05
    local commoditiesOnly = (opts.commoditiesOnly ~= false)
    local minNetROI = tonumber(opts.minNetROI) or 25
    local reservePct = tonumber(opts.reservePct) or 20
    local cashScope = opts.cashScope or "CURRENT"
    local charFilter = opts.charFilter or ((UnitName and UnitName("player")) or "ALL")
    if cashScope == "ALL" and not opts.charFilter then
        charFilter = "ALL"
    end

    -- Determine latest scan reference timestamp
    local maxScanTs = tonumber(opts.nowOverride) or 0
    if maxScanTs <= 0 then
        maxScanTs = tonumber(market.lastFullScan) or 0
        for _, h in pairs(market.history or {}) do
            if type(h) == "table" then
                local ls = tonumber(h.lastScan) or 0
                if ls > maxScanTs then maxScanTs = ls end
            end
        end
        if maxScanTs <= 0 then
            maxScanTs = (time and time()) or 0
        end
    end
    local nowTs = tonumber(opts.nowOverride) or (time and time()) or maxScanTs
    local scanAgeSec = math.max(0, nowTs - maxScanTs)

    -- Cash & capital-preservation budget math
    local totalCash = GetAvailableCash(market, cashScope, opts.cashOverride)
    local reserveCash = math.max(DEFAULT_MIN_CASH_FLOOR, math.floor((totalCash * (reservePct / 100)) + 0.5))
    if reserveCash > totalCash then reserveCash = totalCash end
    local deployableCash = math.max(0, totalCash - reserveCash)
    local canBuy = (totalCash >= DEFAULT_MIN_TOTAL_CASH) and (deployableCash >= DEFAULT_MIN_DEPLOYABLE)

    -- Existing inventory lookup (for over-concentration caps & Holdings Advisor)
    local ownedCostByItem = {}
    local activeHoldings = {}
    local statsCache = {}

    local function GetStats(itemID)
        if statsCache[itemID] ~= nil then return statsCache[itemID] end
        local h = market.history and market.history[itemID]
        if type(h) ~= "table" then
            statsCache[itemID] = false
            return nil
        end
        local st = Advisor.ComputeHistoryStats(h, maxScanTs)
        statsCache[itemID] = st or false
        return st
    end

    -- Build current holdings view respecting charFilter
    for itemID, rawInv in pairs(market.investments or {}) do
        if type(rawInv) == "table" then
            local inv = (not opts.marketOverride and NS.DB and NS.DB.GetInvestmentView)
                and NS.DB:GetInvestmentView(itemID, charFilter)
                or rawInv
            if type(inv) == "table" and (inv.qty or 0) > 0 then
                local cost = inv.totalCost or ((inv.qty or 0) * (inv.avgCost or 0))
                ownedCostByItem[itemID] = cost
                table.insert(activeHoldings, { itemID = itemID, inv = inv })
            end
        end
    end

    ----------------------------------------------------------------------------
    -- 1. PORTFOLIO HOLDINGS ADVISOR (SELL NOW / LADDER LIST / HOLD)
    ----------------------------------------------------------------------------
    local holdingRows = {}
    local sellAlertCount = 0

    for i = 1, #activeHoldings do
        local itemID = activeHoldings[i].itemID
        local inv = activeHoldings[i].inv
        local hist = market.history and market.history[itemID]
        local st = GetStats(itemID)
        local name, icon, quality = ResolveItemMeta(itemID, hist, inv)
        local phys = (NS.DB and NS.DB.GetPhysicalItemBreakdown)
            and NS.DB:GetPhysicalItemBreakdown(itemID, charFilter, opts.marketOverride)
            or nil
        local realQty = (phys and not phys.hasUnseenAlt and phys.total > 0) and phys.total or (inv.qty or 0)
        local avgCost = inv.avgCost or 0
        local breakEven = (avgCost > 0) and math.ceil(avgCost / (1 - cutRate)) or 0
        local livePrice = (st and st.realFloor and st.realFloor > 0) and st.realFloor or 0
        local netPnLPct = (avgCost > 0 and livePrice > 0) and ((((livePrice * (1 - cutRate)) - avgCost) / avgCost) * 100) or nil
        local craftCost = Advisor.ComputeRecipeCraftCost(itemID, market, maxScanTs, statsCache)

        local tag, actionShort, actionDetail, reason, shortWhy, priority
        local exit1, exit2 = 0, 0
        local listQty, holdQty = 0, realQty

        if livePrice <= 0 then
            tag = "HOLD"
            actionShort = "HOLD (No Scan)"
            actionDetail = "Scan AH to value"
            reason = "No recent AH price found — run a Full Scan before listing."
            shortWhy = "No recent scan"
            priority = 30
        elseif craftCost and craftCost > 0 and livePrice >= math.floor(craftCost * 1.45) then
            -- Blow-off top above craft cost (e.g. Elixir of the Sages at 3g vs 1g 10s craft cost!)
            tag = "SELL_NOW"
            exit1 = math.max(1, livePrice - 1)
            listQty = math.max(1, math.floor(realQty * 0.8 + 0.5))
            holdQty = math.max(0, realQty - listQty)
            actionShort = "SELL NOW @ " .. NS.FormatMoney(exit1, true)
            actionDetail = string.format("Sell 75-100%% (%d/%d) tonight", listQty, realQty)
            reason = string.format("Blow-off top: %.1fx craft cost (%s) — sell before crafters undercut!", livePrice / craftCost, NS.FormatMoney(craftCost, true))
            shortWhy = string.format("%.1fx Craft (%s)", livePrice / craftCost, NS.FormatMoney(craftCost, true))
            priority = 100
            sellAlertCount = sellAlertCount + 1
        elseif netPnLPct and netPnLPct >= 55 and ((st.d24q and st.d24q >= 100) or (st.med7 > 0 and livePrice >= st.med7 * 1.35)) then
            tag = "SELL_NOW"
            exit1 = math.max(1, livePrice - 1)
            listQty = realQty
            holdQty = 0
            actionShort = "SELL NOW @ " .. NS.FormatMoney(exit1, true)
            actionDetail = string.format("Lock in %s profit (%du)", NS.FormatSignedPct(netPnLPct, 0), realQty)
            local supNote = (st.d24q and st.d24q >= 100) and string.format(" · Supply +%d%% (24h)", math.floor(st.d24q + 0.5)) or ""
            reason = string.format("Up %s net above avg buy (%s)%s — take profits into strength.", NS.FormatSignedPct(netPnLPct, 1), NS.FormatMoney(avgCost, true), supNote)
            shortWhy = (st.d24q and st.d24q >= 100) and string.format("Spike · Qty +%d%%", math.floor(st.d24q + 0.5)) or "Take Profit Spike"
            priority = 95
            sellAlertCount = sellAlertCount + 1
        elseif (netPnLPct and netPnLPct >= 15) or (craftCost and craftCost > 0 and livePrice < craftCost * 0.85) then
            -- Profitable OR undervalued craftable: recommend a 2-tier 24h ladder + hold core
            tag = "LADDER"
            local anchorHigh = math.max(livePrice, breakEven)
            if craftCost and craftCost > anchorHigh then
                exit1 = math.floor(livePrice + ((craftCost - livePrice) * 0.60) + 0.5)
                exit2 = math.floor((craftCost * 0.96) + 0.5)
            else
                local refHigh = math.max(st.med7 or 0, st.med3 or 0, math.floor(livePrice * 1.25))
                exit1 = math.max(breakEven + 1, math.floor(math.max(livePrice * 1.12, refHigh * 0.95) + 0.5))
                exit2 = math.max(exit1 + 1, math.floor(exit1 * 1.16 + 0.5))
            end
            if st.nextPrice and st.nextPrice > breakEven and st.nextPrice < exit1 then
                exit1 = math.max(breakEven + 1, st.nextPrice - 1)
            end
            listQty = math.max(1, math.floor(realQty * 0.50))
            local q1 = math.max(1, math.floor(listQty * 0.55 + 0.5))
            local q2 = math.max(0, listQty - q1)
            holdQty = math.max(0, realQty - listQty)
            if q2 > 0 then
                actionShort = string.format("LADDER: %s / %s", NS.FormatMoney(exit1, true), NS.FormatMoney(exit2, true))
                actionDetail = string.format("24h: %d@%s · %d@%s · Hold %d", q1, NS.FormatMoney(exit1, true), q2, NS.FormatMoney(exit2, true), holdQty)
            else
                actionShort = "LADDER @ " .. NS.FormatMoney(exit1, true)
                actionDetail = string.format("List %d @ %s (24h) · Hold %d", q1, NS.FormatMoney(exit1, true), holdQty)
            end
            if craftCost and craftCost > livePrice * 1.15 then
                reason = string.format("Still below craft cost (%s) — ladder 50%% at target exits & hold core.", NS.FormatMoney(craftCost, true))
                shortWhy = "Below Craft " .. NS.FormatMoney(craftCost, true)
            else
                reason = string.format("In profit (%s net) — ladder 24h target exits without undercutting floor.", NS.FormatSignedPct(netPnLPct or 0, 1))
                shortWhy = "In Profit · 24h Ladder"
            end
            priority = 70
        else
            tag = "HOLD"
            local reboundTarget = math.max(breakEven, (st.med7 and st.med7 > 0) and st.med7 or breakEven)
            exit1 = reboundTarget
            listQty = 0
            holdQty = realQty
            actionShort = "HOLD (BE " .. NS.FormatMoney(breakEven, true) .. ")"
            actionDetail = "Target rebound: " .. NS.FormatMoney(reboundTarget, true)
            if netPnLPct and netPnLPct < 0 then
                reason = string.format("Temporarily %s below break-even (%s) — don't panic sell into dip.", NS.FormatSignedPct(netPnLPct, 1), NS.FormatMoney(breakEven, true))
                shortWhy = "Dip · Wait Rebound"
            else
                reason = string.format("Near entry (%s avg) — wait for %s+ to clear 5%% AH cut cleanly.", NS.FormatMoney(avgCost, true), NS.FormatMoney(reboundTarget, true))
                shortWhy = "Near Entry · Wait"
            end
            priority = 40
        end

        table.insert(holdingRows, {
            kind         = "HOLDING",
            tag          = tag,
            itemID       = itemID,
            name         = name,
            icon         = icon,
            quality      = quality,
            qty          = realQty,
            listQty      = listQty,
            holdQty      = holdQty,
            entryPrice   = avgCost,
            livePrice    = livePrice,
            breakEven    = breakEven,
            exit1        = exit1,
            exit2        = exit2,
            netROI       = netPnLPct or 0,
            actionShort  = actionShort,
            actionDetail = actionDetail,
            reason       = reason,
            shortWhy     = shortWhy,
            score        = priority + math.max(-20, math.min(50, netPnLPct or 0)),
        })
    end

    table.sort(holdingRows, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return (a.name or "") < (b.name or "")
    end)

    ----------------------------------------------------------------------------
    -- 2. BUY CANDIDATES (CRAFT ARB + COMMODITY DIPS + QUICK WALL-GAP FLIPS)
    ----------------------------------------------------------------------------
    local candidatesByID = {}
    local function RegisterCandidate(cand)
        local prev = candidatesByID[cand.itemID]
        if not prev or cand.score > prev.score then
            candidatesByID[cand.itemID] = cand
        end
    end

    if canBuy then
        -- Strategy A: Craft-Cost Arbitrage (Finished raid consumables trading >= minNetROI below craft cost)
        if NS.Arbitrage and type(NS.Arbitrage.RECIPES) == "table" then
            for i = 1, #NS.Arbitrage.RECIPES do
                local rec = NS.Arbitrage.RECIPES[i]
                local id = rec.productID
                local eligibleProf = CRAFT_ARB_PROFESSIONS[rec.profession] or CRAFT_ARB_EXTRA_IDS[id]
                local hist = market.history and market.history[id]
                local st = eligibleProf and GetStats(id) or nil
                -- Exclude world-drop leveling pots & require real >= 10s unit value (no 4s stack-bloat clutter!)
                if eligibleProf and (not WORLD_DROP_CRAFT_EXCLUDED[id]) and st and st.realFloor >= 1000 and st.qty >= 15 and (maxScanTs - st.lastScan) <= 86400 then
                    local craftCost, topMat = Advisor.ComputeRecipeCraftCost(id, market, maxScanTs, statsCache)
                    -- Mathematical world-drop guard: if 7D median has NEVER even traded within 35% of craft cost,
                    -- supply is mob-dropped / skill-up spam and will NOT converge to craft cost!
                    local realisticFloor = (not st.med7 or st.med7 <= 0) or (st.med7 >= craftCost * 0.35)
                    if craftCost and craftCost > st.realFloor and realisticFloor then
                        local netToCraft = (((craftCost * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                        if netToCraft >= minNetROI then
                            local name, icon, quality = ResolveItemMeta(id, hist, nil)
                            local entryMax = math.floor((st.realFloor * 1.04) + 0.5)
                            local realisticCap = math.max(st.realFloor * 2.0, (st.med7 or st.realFloor) * 2.1)
                            local exit2 = math.floor(math.min(craftCost * 0.95, realisticCap) + 0.5)
                            local exit1 = math.floor(st.realFloor + ((exit2 - st.realFloor) * 0.58) + 0.5)
                            local supBonus = (st.d24q and st.d24q <= -20) and 15 or 0
                            local supStr = (st.d24q and st.d24q <= -15) and string.format(" · Supply %d%% (24h)", math.floor(st.d24q + 0.5)) or ""
                            local matStr = topMat and (" (" .. topMat .. " spiked)") or ""
                            local score = 120 + math.min(75, netToCraft) + supBonus
                            local shortSup = (st.d24q and st.d24q <= -15) and string.format(" · %d%%", math.floor(st.d24q + 0.5)) or ""
                            RegisterCandidate({
                                kind         = "BUY",
                                tag          = "CRAFT_ARB",
                                itemID       = id,
                                name         = name,
                                icon         = icon,
                                quality      = quality,
                                entryPrice   = entryMax,
                                livePrice    = st.realFloor,
                                exit1        = exit1,
                                exit2        = exit2,
                                netROI       = netToCraft,
                                availQty     = math.max(st.cheapQty or 0, math.min(st.qty, 40)),
                                actionShort  = string.format("BUY -> Ladder %s / %s", NS.FormatMoney(exit1, true), NS.FormatMoney(exit2, true)),
                                actionDetail = string.format("Buy <= %s · Hold/Ladder 24h", NS.FormatMoney(entryMax, true)),
                                reason       = string.format("+%d%% net below craft cost (%s)%s%s.", math.floor(netToCraft + 0.5), NS.FormatMoney(craftCost, true), matStr, supStr),
                                shortWhy     = "Craft " .. NS.FormatMoney(craftCost, true) .. shortSup,
                                score        = score,
                            })
                        end
                    end
                end
            end
        end

        -- Strategy B & C: Broad Market Commodity Dips + Quick Wall-Gap Flips
        -- Fast O(1) pre-filters run BEFORE GetStats() so we skip ~90% of non-commodity/stale items
        -- without allocating tables, sorting arrays, or touching GetItemInfo().
        for itemID, hist in pairs(market.history or {}) do
            if type(hist) == "table" then
                local quickLastScan = tonumber(hist.lastScan) or 0
                local intra = hist.intraday
                local intraCount = (type(intra) == "table") and #intra or 0
                local lastPt = (intraCount >= 15) and intra[intraCount] or nil
                local quickTs = (type(lastPt) == "table" and tonumber(lastPt[1])) or quickLastScan
                local effectiveScan = (quickTs > quickLastScan) and quickTs or quickLastScan
                local quickQty = (type(lastPt) == "table" and tonumber(lastPt[5])) or 0
                local quickMin = (type(lastPt) == "table" and tonumber(lastPt[2])) or 0

                if intraCount >= 15 and quickQty >= 15 and quickMin >= 500 and (maxScanTs - effectiveScan) <= 7200 then
                    local fastName = hist.name or ""
                    local okCommodity = (not commoditiesOnly) or Advisor.IsPureCommodity(itemID, fastName, nil, quickQty)
                    if okCommodity then
                        local st = GetStats(itemID)
                        if st and st.realFloor >= 800 and st.qty >= 15 and st.ptsCount >= 15 and (maxScanTs - st.lastScan) <= 7200 then
                            local name, icon, quality, maxStack = ResolveItemMeta(itemID, hist, nil, false)
                            if (not commoditiesOnly) or Advisor.IsPureCommodity(itemID, name, maxStack, st.qty) then
                        -- Strategy B: Mean-Reversion Dip Buy (with Falling-Knife, Supply-Flood & Overpriced-Craft guards!)
                        if st.realFloor >= 1500 and st.qty >= 20 and st.med7 > 0 and st.med3 > 0 then
                            local notFallingKnife = (st.med3 / st.med7) >= 0.65
                            local notSupplyFlood = not (st.d24q and st.d24q >= 150 and st.d24p and st.d24p <= -10)
                            local dipCraft = Advisor.ComputeRecipeCraftCost(itemID, market, maxScanTs, statsCache)
                            local notWayOverCraft = (not dipCraft) or (dipCraft <= 0) or (st.realFloor <= dipCraft * 1.45)
                            if notFallingKnife and notSupplyFlood and notWayOverCraft then
                                local net3 = (((st.med3 * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                                local net7 = (((st.med7 * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                                if net3 >= minNetROI and net7 >= minNetROI then
                                    local entryMax = math.floor((st.realFloor * 1.04) + 0.5)
                                    local exit1 = math.floor((st.med3 * 0.92) + 0.5)
                                    local exit2 = math.floor((math.max(st.med3, st.med7) * 0.98) + 0.5)
                                    if exit2 <= exit1 then exit2 = math.floor((exit1 * 1.12) + 0.5) end
                                    local shockBonus = (st.d24q and st.d24q <= -25) and 20 or 0
                                    local catalogBonus = (GetKnownCommodityIDs()[itemID]) and 35 or 0
                                    local supStr = (st.d24q and st.d24q <= -15) and string.format(" · Supply %d%% (24h)", math.floor(st.d24q + 0.5)) or ""
                                    local dipPct = math.floor((math.abs((st.realFloor - st.med7) / st.med7) * 100) + 0.5)
                                    local score = 85 + catalogBonus + math.min(60, math.min(net3, net7)) + shockBonus
                                    local shortWhyDip = (st.d24q and st.d24q <= -15)
                                        and string.format("-%d%% vs 7D · Qty %d%%", dipPct, math.floor(st.d24q + 0.5))
                                        or string.format("-%d%% vs 7D (%s)", dipPct, NS.FormatMoney(st.med7, true))
                                    RegisterCandidate({
                                        kind         = "BUY",
                                        tag          = "DIP_BUY",
                                        itemID       = itemID,
                                        name         = name,
                                        icon         = icon,
                                        quality      = quality,
                                        entryPrice   = entryMax,
                                        livePrice    = st.realFloor,
                                        exit1        = exit1,
                                        exit2        = exit2,
                                        netROI       = math.min(net3, net7),
                                        availQty     = math.max(st.cheapQty or 0, math.min(st.qty, 30)),
                                        actionShort  = string.format("BUY -> Ladder %s / %s", NS.FormatMoney(exit1, true), NS.FormatMoney(exit2, true)),
                                        actionDetail = string.format("Buy <= %s · Target 3D/7D rebound", NS.FormatMoney(entryMax, true)),
                                        reason       = string.format("-%d%% below 7D Med (%s) · 3D stable (%s)%s.", dipPct, NS.FormatMoney(st.med7, true), NS.FormatMoney(st.med3, true), supStr),
                                        shortWhy     = shortWhyDip,
                                        score        = score,
                                    })
                                end
                            end
                        end

                        -- Strategy C: Quick Wall-Gap Flip (fresh orderBook tiers <= 30m, clean gap)
                        if type(st.tiers) == "table" and #st.tiers >= 2 and st.med7 >= 800 and (maxScanTs - st.lastScan) <= 1800 then
                            local maxSpend = math.min(math.floor(deployableCash * 0.40), 250000)
                            local quickMinROI = math.max(20, minNetROI - 3)
                            local cumCost, cumQty = 0, 0
                            for k = 1, (#st.tiers - 1) do
                                local tp = tonumber(st.tiers[k][1]) or 0
                                local tq = math.max(1, tonumber(st.tiers[k][2]) or 1)
                                if tp <= 0 then break end
                                cumCost = cumCost + (tp * tq)
                                cumQty = cumQty + tq
                                if cumCost > maxSpend or cumQty > 200 then break end
                                if cumCost >= 15000 then
                                    local nextP = tonumber(st.tiers[k + 1][1]) or 0
                                    if nextP > 0 and nextP <= (st.med7 * 1.38) then
                                        local relistP = math.max(1, nextP - 1)
                                        local netProfit = (relistP * (1 - cutRate) * cumQty) - cumCost
                                        local netRoi = (netProfit / cumCost) * 100
                                        if netRoi >= quickMinROI and netProfit >= 15000 then
                                            local score = 95 + math.min(60, netRoi) + math.min(30, netProfit / 10000)
                                            RegisterCandidate({
                                                kind         = "QUICK",
                                                tag          = "QUICK_FLIP",
                                                itemID       = itemID,
                                                name         = name,
                                                icon         = icon,
                                                quality      = quality,
                                                entryPrice   = tp,
                                                livePrice    = tonumber(st.tiers[1][1]) or st.realFloor,
                                                exit1        = relistP,
                                                exit2        = relistP,
                                                netROI       = netRoi,
                                                fixedBuyQty  = cumQty,
                                                fixedBudget  = math.floor(cumCost + 0.5),
                                                availQty     = cumQty,
                                                actionShort  = "RELIST NOW @ " .. NS.FormatMoney(relistP, true),
                                                actionDetail = string.format("Sweep %du (%s) -> Relist 24h", cumQty, NS.FormatMoney(cumCost, true)),
                                                reason       = string.format("Wall gap: %du (%s) -> next tier %s (+%s / +%d%% net).", cumQty, NS.FormatMoney(cumCost, true), NS.FormatMoney(nextP, true), NS.FormatMoney(netProfit, true), math.floor(netRoi + 0.5)),
                                                shortWhy     = "Wall Gap -> " .. NS.FormatMoney(nextP, true),
                                                score        = score,
                                            })
                                            break
                                        end
                                    end
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    end
    end

    ----------------------------------------------------------------------------
    -- 3. BUDGET ALLOCATION & OVER-CONCENTRATION GUARDRAILS
    ----------------------------------------------------------------------------
    local sortedCands = {}
    for _, c in pairs(candidatesByID) do
        table.insert(sortedCands, c)
    end
    table.sort(sortedCands, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return (a.name or "") < (b.name or "")
    end)

    local buyRows = {}
    local quickRows = {}
    local remainingBudget = deployableCash
    local allocatedTotal = 0
    local totalOwnedCost = 0
    for _, cVal in pairs(ownedCostByItem) do
        totalOwnedCost = totalOwnedCost + (cVal or 0)
    end
    local totalEquity = totalCash + totalOwnedCost
    local perItemCap = math.max(50000, math.floor(deployableCash * 0.32))
    local maxExposure = math.max(100000, math.floor(totalEquity * 0.28))

    for i = 1, #sortedCands do
        local c = sortedCands[i]
        if #buyRows >= 8 or remainingBudget < 20000 then break end

        local existingCost = ownedCostByItem[c.itemID] or 0
        local roomExposure = math.max(0, maxExposure - existingCost)
        local itemBudget = math.min(remainingBudget, perItemCap, roomExposure)

        if c.fixedBudget then
            if c.fixedBudget <= itemBudget and c.fixedBudget <= remainingBudget then
                c.suggestedQty = c.fixedBuyQty
                c.suggestedBudget = c.fixedBudget
                remainingBudget = remainingBudget - c.fixedBudget
                allocatedTotal = allocatedTotal + c.fixedBudget
                table.insert(buyRows, c)
                table.insert(quickRows, c)
            end
        elseif itemBudget >= math.max(20000, c.livePrice) and c.livePrice > 0 then
            local maxByBudget = math.floor(itemBudget / c.livePrice)
            local maxByDepth = math.max(1, c.availQty or maxByBudget)
            local buyQty = math.min(maxByBudget, maxByDepth)
            if buyQty >= 1 then
                local estSpend = math.floor((buyQty * c.livePrice) + 0.5)
                if estSpend >= 15000 or c.livePrice >= 15000 then
                    c.suggestedQty = buyQty
                    c.suggestedBudget = estSpend
                    remainingBudget = remainingBudget - estSpend
                    allocatedTotal = allocatedTotal + estSpend
                    if existingCost > 0 then
                        c.reason = c.reason .. " (Capped for existing stock)"
                    end
                    table.insert(buyRows, c)
                end
            end
        end
    end

    ----------------------------------------------------------------------------
    -- 4. STANCE DECISION ("HOLD CASH" vs "DEPLOY")
    ----------------------------------------------------------------------------
    local stance, stanceReason
    if not canBuy then
        stance = "HOLD_CASH"
        stanceReason = string.format("HOLD CASH — Only %s on hand. Keep gold liquid for AH deposits & relisting.", NS.FormatMoney(totalCash, true))
    elseif #buyRows == 0 then
        stance = "HOLD_CASH"
        stanceReason = string.format("HOLD CASH — No items pass your >= %d%% net ROI & safety filters right now. Don't force a weak trade!", minNetROI)
    else
        stance = "DEPLOY"
        stanceReason = string.format(
            "Deploy ~%s across %d play(s) · Keep %s cash reserve (%d%%).",
            NS.FormatMoney(allocatedTotal, true),
            #buyRows,
            NS.FormatMoney(totalCash - allocatedTotal, true),
            math.floor((((totalCash - allocatedTotal) / math.max(1, totalCash)) * 100) + 0.5)
        )
    end

    return {
        analyzedAt      = nowTs,
        scanTs          = maxScanTs,
        scanAgeSec      = scanAgeSec,
        totalCash       = totalCash,
        reserveCash     = reserveCash,
        deployableCash  = deployableCash,
        allocatedTotal  = allocatedTotal,
        stance          = stance,
        stanceReason    = stanceReason,
        buyRows         = buyRows,
        quickRows       = quickRows,
        holdingRows     = holdingRows,
        sellAlertCount  = sellAlertCount,
        options         = {
            commoditiesOnly = commoditiesOnly,
            minNetROI       = minNetROI,
            reservePct      = reservePct,
            cashScope       = cashScope,
            charFilter      = charFilter,
        },
    }
end

-- Formats a compact plain-text snapshot for optional 1-click "Copy AI Brief" pasting into chat/LLM.
function Advisor:BuildCopyableBrief(result)
    if type(result) ~= "table" then
        result = self:Analyze()
    end
    local lines = {}
    table.insert(lines, string.format(
        "=== ForeverMarketWatch Brief | Cash: %s (Deployable: %s) | Scan Age: %dm ===",
        NS.FormatMoney(result.totalCash or 0, true),
        NS.FormatMoney(result.deployableCash or 0, true),
        math.floor(((result.scanAgeSec or 0) / 60) + 0.5)
    ))
    table.insert(lines, "Stance: " .. (result.stanceReason or ""))

    table.insert(lines, "\n[BUY PLAYS]")
    if #(result.buyRows or {}) == 0 then
        table.insert(lines, "  None passed strict filters (HOLD CASH).")
    else
        for i = 1, #result.buyRows do
            local r = result.buyRows[i]
            table.insert(lines, string.format(
                "  %d. [%s] %s | Buy <= %s (%du ~%s) | %s | %s",
                i, r.tag, r.name,
                NS.FormatMoney(r.entryPrice or 0, true),
                r.suggestedQty or 0,
                NS.FormatMoney(r.suggestedBudget or 0, true),
                r.actionShort or "",
                r.reason or ""
            ))
        end
    end

    table.insert(lines, "\n[MY HOLDINGS]")
    if #(result.holdingRows or {}) == 0 then
        table.insert(lines, "  No active inventory positions.")
    else
        for i = 1, math.min(12, #result.holdingRows) do
            local h = result.holdingRows[i]
            table.insert(lines, string.format(
                "  - [%s] %s (x%d, avg %s, live %s) -> %s | %s",
                h.tag, h.name, h.qty or 0,
                NS.FormatMoney(h.entryPrice or 0, true),
                NS.FormatMoney(h.livePrice or 0, true),
                h.actionShort or "",
                h.reason or ""
            ))
        end
    end

    return table.concat(lines, "\n")
end
