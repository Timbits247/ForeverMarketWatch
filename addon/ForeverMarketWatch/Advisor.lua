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

-- Additional non-Alchemy/Cooking raid consumables eligible for Craft Arb
-- (First Aid Major Healing Potion + Enchanting Oils + Blacksmithing/Eng Raid Consumables)
local CRAFT_ARB_EXTRA_IDS = {
    [13446] = true, -- Major Healing Potion (First Aid in WoW: Forever)
    [18262] = true, -- Elemental Sharpening Stone
    [10646] = true, -- Goblin Sapper Charge
    [20750] = true, -- Wizard Oil
    [20748] = true, -- Brilliant Mana Oil
    [20749] = true, -- Brilliant Wizard Oil
}

-- World-drop / leveling-spam consumables, intermediate oils & transmutes excluded from Craft Arb
local WORLD_DROP_CRAFT_EXCLUDED = {
    [1710]  = true, -- Greater Healing Potion
    [3928]  = true, -- Superior Healing Potion
    [6149]  = true, -- Greater Mana Potion
    [3827]  = true, -- Mana Potion
    [929]   = true, -- Healing Potion
    [6373]  = true, -- Elixir of Fire Power (low-level 4s-6s skill-up spam)
    [12360] = true, -- Arcanite Bar (2-day Transmute CD, not herb arb)
    [4592]  = true, -- Longjaw Mud Snapper (low-level food)
    [18045] = true, -- Tender Wolf Steak (low-demand stamina food)
    [8949]  = true, -- Elixir of Agility (leveling)
    [3825]  = true, -- Elixir of Fortitude (leveling)
    [3824]  = true, -- Shadow Oil (intermediate reagent, not direct raid consumable)
    [3829]  = true, -- Frost Oil (intermediate reagent)
    [6370]  = true, -- Blackmouth Oil (intermediate reagent)
    [6371]  = true, -- Fire Oil (intermediate reagent)
    [13423] = true, -- Stonescale Oil (intermediate reagent)
}

-- Tier-1 Endgame Raid Staples (Consumables, Essences, Herbs, Enchants & Raid Mats)
-- Used to prioritize high-velocity raid commodities over fringe/leveling trade goods
-- AND to enable low-deposit 24h ladder recommendations on raw raid mats (e.g. Essence of Water).
local RAID_CORE_IDS = {
    -- Endgame Raid Potions, Elixirs, Flasks, Food & Oils
    [13446] = true, -- Major Healing Potion
    [13444] = true, -- Major Mana Potion
    [3387]  = true, -- Limited Invulnerability Potion
    [9030]  = true, -- Restorative Potion
    [13455] = true, -- Greater Stoneshield Potion
    [13445] = true, -- Elixir of Greater Defense / Superior Defense
    [13447] = true, -- Elixir of the Sages
    [13452] = true, -- Elixir of the Mongoose
    [13453] = true, -- Elixir of Brute Force
    [13454] = true, -- Greater Arcane Elixir
    [9179]  = true, -- Elixir of Greater Intellect
    [9187]  = true, -- Elixir of Greater Agility
    [9264]  = true, -- Elixir of Shadow Power
    [17708] = true, -- Elixir of Frost Power
    [13442] = true, -- Mighty Rage Potion
    [13457] = true, -- Greater Fire Protection Potion
    [13458] = true, -- Greater Nature Protection Potion
    [13459] = true, -- Greater Shadow Protection Potion
    [13456] = true, -- Greater Frost Protection Potion
    [20007] = true, -- Mageblood Potion
    [20004] = true, -- Major Troll's Blood Potion
    [13510] = true, -- Flask of the Titans
    [13511] = true, -- Flask of Distilled Wisdom
    [13512] = true, -- Flask of Supreme Power
    [13513] = true, -- Flask of Chromatic Resistance
    -- WoW: Forever Custom Endgame "Natural" Flasks & Combat Potions
    [274273] = true, -- Flask of Natural Accuracy
    [274274] = true, -- Flask of Natural Aggression
    [274275] = true, -- Flask of Natural Precision
    [274276] = true, -- Flask of Natural Swiftness
    [250937] = true, -- Major Spellblasting Potion
    [250949] = true, -- Major Mender's Potion
    -- WoW: Forever Custom Endgame Raid Elixirs
    [250341] = true, -- Greater Mageblood Elixir
    [250329] = true, -- Elixir of the Phalanx
    [250350] = true, -- Elixir of Ferocity
    [250328] = true, -- Elixir of Cunning
    [250351] = true, -- Elixir of the Grizzly
    [250337] = true, -- Elixir of the Owl
    [250338] = true, -- Elixir of Sages
    [250348] = true, -- Elixir of the Whale
    [250335] = true, -- Elixir of Greater Fortitude
    [250347] = true, -- Elixir of Greater Spirit
    [250343] = true, -- Elixir of Nature Power
    [18254] = true, -- Runn Tum Tuber Surprise
    [13928] = true, -- Grilled Squid
    [13931] = true, -- Nightfin Soup
    [13934] = true, -- Mightfish Steak
    [20452] = true, -- Smoked Desert Dumplings
    [18262] = true, -- Elemental Sharpening Stone
    [10646] = true, -- Goblin Sapper Charge
    [20750] = true, -- Wizard Oil
    [20748] = true, -- Brilliant Mana Oil
    [20749] = true, -- Brilliant Wizard Oil
    [5634]  = true, -- Free Action Potion
    [20008] = true, -- Living Action Potion
    [9088]  = true, -- Gift of Arthas
    [9155]  = true, -- Arcane Elixir
    [9224]  = true, -- Elixir of Demonslaying
    -- Endgame Essences & Elementals
    [7080]  = true, -- Essence of Water
    [7082]  = true, -- Essence of Air
    [7076]  = true, -- Essence of Earth
    [7078]  = true, -- Essence of Fire
    [12808] = true, -- Essence of Undeath
    [12803] = true, -- Living Essence
    [7068]  = true, -- Elemental Fire
    [7067]  = true, -- Elemental Earth
    [7070]  = true, -- Elemental Water
    [7069]  = true, -- Elemental Air
    [7077]  = true, -- Heart of Fire
    [7079]  = true, -- Globe of Water
    -- Endgame Raid Herbs & Oils
    [13463] = true, -- Dreamfoil
    [13466] = true, -- Plaguebloom
    [13465] = true, -- Mountain Silversage
    [13464] = true, -- Golden Sansam
    [13467] = true, -- Icecap
    [13468] = true, -- Black Lotus
    [8846]  = true, -- Gromsblood
    [8845]  = true, -- Ghost Mushroom
    [8839]  = true, -- Blindweed
    [8838]  = true, -- Sungrass
    [13423] = true, -- Stonescale Oil
    [13422] = true, -- Stonescale Eel
    [3358]  = true, -- Khadgar's Whisker
    [3821]  = true, -- Goldthorn
    -- Endgame Enchanting, Gems, Cooking Mats & Raid Bars
    [12811] = true, -- Righteous Orb
    [14344] = true, -- Large Brilliant Shard
    [16203] = true, -- Greater Eternal Essence
    [16202] = true, -- Lesser Eternal Essence
    [12363] = true, -- Arcane Crystal
    [12361] = true, -- Blue Sapphire
    [12364] = true, -- Huge Emerald
    [12799] = true, -- Large Opal
    [12800] = true, -- Azerothian Diamond
    [11370] = true, -- Dark Iron Ore
    [11371] = true, -- Dark Iron Bar
    [18255] = true, -- Runn Tum Tuber
    [13755] = true, -- Winter Squid
    [13759] = true, -- Raw Nightfin Snapper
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
    local earliestIntraTs = nil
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
                    if not earliestIntraTs or (ts > 0 and ts < earliestIntraTs) then
                        earliestIntraTs = ts
                    end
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

    -- Supplement 7D median from rolled-up daily summaries for days 4-7 (so passive items
    -- compacted to 3D intraday + full daily history still compute accurate 7D medians).
    if type(daily) == "table" then
        local minDay7 = (NS.DayKeyFromTimestamp and cut7 > 0) and NS.DayKeyFromTimestamp(cut7) or 0
        local maxDailyDay = (earliestIntraTs and earliestIntraTs > 0 and NS.DayKeyFromTimestamp)
            and NS.DayKeyFromTimestamp(earliestIntraTs)
            or nil
        for dayKey, d in pairs(daily) do
            if type(d) == "table" and tonumber(d[1]) and tonumber(d[1]) > 0 then
                local dk = tonumber(dayKey) or 0
                if (#mins7 == 0) or (minDay7 > 0 and dk >= minDay7 and (not maxDailyDay or dk < maxDailyDay)) then
                    table.insert(mins7, tonumber(d[1]))
                end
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

-- Computes replacement craft cost using real buyable reagent floors,
-- smoothed against 3-day median reagent prices so 1-hour raid-night herb spikes
-- cannot fabricate fake craft-arbitrage buys.
function Advisor.ComputeRecipeCraftCost(productID, market, refTs, statsCache)
    if not NS.Arbitrage or type(NS.Arbitrage.BY_PRODUCT) ~= "table" then return nil, nil end
    local rec = NS.Arbitrage.BY_PRODUCT[productID]
    if type(rec) ~= "table" or type(rec.reagents) ~= "table" then return nil, nil end

    local totalLiveCost = 0
    local totalMed3Cost = 0
    local topReagentName, topReagentCost = nil, 0
    -- Alchemy Crystal Vial baseline (5s = 500c; 25s per 5 from vendor) when not explicitly in reagents
    if rec.profession == "Alchemy" and not rec.noVial then
        local hasVial = false
        for i = 1, #rec.reagents do
            local rid = rec.reagents[i][1]
            if rid == 8925 or rid == 3372 or rid == 3371 or rid == 18256 then
                hasVial = true
                break
            end
        end
        if not hasVial then
            local vialCost = (NS.DB and NS.DB.GetVendorPrice and NS.DB:GetVendorPrice(8925, market)) or 500
            totalLiveCost = totalLiveCost + vialCost
            totalMed3Cost = totalMed3Cost + vialCost
        end
    end

    for i = 1, #rec.reagents do
        local reg = rec.reagents[i]
        local rid = reg[1]
        local rqty = reg[2] or 1
        local fixedVendor = reg[3]
        local unitPrice = 0
        local med3Price = 0

        if fixedVendor and fixedVendor > 0 then
            unitPrice = (NS.DB and NS.DB.GetVendorPrice and NS.DB:GetVendorPrice(rid, market)) or fixedVendor
            med3Price = unitPrice
        else
            local rHist = market.history and market.history[rid]
            local rSt = statsCache and statsCache[rid]
            if not rSt and rHist then
                rSt = Advisor.ComputeHistoryStats(rHist, refTs)
                if statsCache then statsCache[rid] = rSt end
            end
            unitPrice = (rSt and rSt.realFloor) or 0
            med3Price = (rSt and rSt.med3 and rSt.med3 > 0) and rSt.med3 or unitPrice
        end

        if unitPrice <= 0 then
            return nil, nil
        end
        local lineCost = unitPrice * rqty
        totalLiveCost = totalLiveCost + lineCost
        totalMed3Cost = totalMed3Cost + (med3Price * rqty)
        if lineCost > topReagentCost and not fixedVendor then
            topReagentCost = lineCost
            local rHist = market.history and market.history[rid]
            topReagentName = (rHist and rHist.name) or (NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[rid] and NS.Catalog.BY_ID[rid][2]) or nil
        end
    end

    local outQty = math.max(1, tonumber(rec.productQty) or 1)
    local liveCraft = math.floor((totalLiveCost / outQty) + 0.5)
    local med3Craft = math.floor((totalMed3Cost / outQty) + 0.5)
    -- Cap craft valuation at +15% above 3D median reagent cost to smooth out brief raid-night spikes
    local unitCraft = (med3Craft > 0) and math.min(liveCraft, math.floor((med3Craft * 1.15) + 0.5)) or liveCraft
    return unitCraft, topReagentName, liveCraft, med3Craft
end

local function GetAvailableCash(market, cashScope, cashOverride, charFilter, isMock)
    if type(cashOverride) == "number" then
        return math.max(0, math.floor(cashOverride + 0.5))
    end
    local useLiveMoney = (not isMock) and (GetMoney ~= nil)
    local me = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
    local meLower = me:lower()

    -- Support global Character / Group filters (ALL, CHAR:<Name>, GRP:<Group>)
    local isAllScope = (cashScope == "ALL") or (charFilter == "ALL")
    local filterSet = nil
    if (not isAllScope) and type(charFilter) == "string" and charFilter ~= "" then
        if NS.DB and NS.DB.BuildCharacterFilterSet then
            filterSet = NS.DB:BuildCharacterFilterSet(charFilter)
        else
            local clean = (charFilter:sub(1, 5) == "CHAR:") and charFilter:sub(6) or charFilter
            filterSet = { [clean:lower()] = true }
        end
    end

    if isAllScope or filterSet then
        local sum = 0
        local countedMe = false
        for ch, rec in pairs(market.charGold or {}) do
            if type(rec) == "table" then
                local chLower = ch:lower()
                local include = isAllScope or (filterSet and filterSet[chLower] == true)
                if include then
                    if useLiveMoney and meLower ~= "" and chLower == meLower then
                        local liveM = tonumber(GetMoney()) or 0
                        sum = sum + ((liveM > 0) and liveM or (tonumber(rec.current) or 0))
                        countedMe = true
                    else
                        sum = sum + (tonumber(rec.current) or 0)
                    end
                end
            end
        end
        if useLiveMoney and not countedMe and meLower ~= "" and (isAllScope or (filterSet and filterSet[meLower] == true)) then
            sum = sum + (tonumber(GetMoney()) or 0)
        end
        return math.max(0, math.floor(sum + 0.5))
    end

    if useLiveMoney then
        local m = tonumber(GetMoney()) or 0
        if m > 0 then return math.floor(m + 0.5) end
    end
    if me ~= "" and type(market.charGold) == "table" then
        for ch, rec in pairs(market.charGold) do
            if ch:lower() == meLower and type(rec) == "table" then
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
    local meDefault = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
    local charFilter = opts.charFilter or ((cashScope == "ALL") and "ALL" or ((meDefault ~= "") and meDefault or "ALL"))
    if charFilter == "ALL" then
        cashScope = "ALL"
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
    local isMockMarket = (opts.marketOverride ~= nil)
    local totalCash = GetAvailableCash(market, cashScope, opts.cashOverride, charFilter, isMockMarket)
    local allAltsCash = (cashScope == "ALL") and totalCash or GetAvailableCash(market, "ALL", opts.cashOverride, "ALL", isMockMarket)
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
        local hasPhys = (phys and not phys.hasUnseenAlt and phys.total > 0)
        local realQty = hasPhys and phys.total or (inv.qty or 0)
        local ahQty = (phys and phys.ah) or 0
        local unlistedQty = hasPhys and ((phys.bag or 0) + (phys.bank or 0)) or math.max(0, realQty - ahQty)
        local avgCost = inv.avgCost or 0
        local isFarmed = (avgCost == 0 and (inv.totalCost or 0) == 0)
        local breakEven = (avgCost > 0) and math.ceil(avgCost / (1 - cutRate)) or 0
        local livePrice = (st and st.realFloor and st.realFloor > 0) and st.realFloor or 0
        local netPnLPct = (avgCost > 0 and livePrice > 0) and ((((livePrice * (1 - cutRate)) - avgCost) / avgCost) * 100) or nil
        local holdRec = NS.Arbitrage and NS.Arbitrage.BY_PRODUCT and NS.Arbitrage.BY_PRODUCT[itemID]
        local eligibleHoldCraft = holdRec and (CRAFT_ARB_PROFESSIONS[holdRec.profession] or CRAFT_ARB_EXTRA_IDS[itemID]) and (not WORLD_DROP_CRAFT_EXCLUDED[itemID])
        local craftCost = eligibleHoldCraft and Advisor.ComputeRecipeCraftCost(itemID, market, maxScanTs, statsCache) or nil
        local isRaidCore = (RAID_CORE_IDS[itemID] == true)

        local tag, actionShort, actionDetail, reason, shortWhy, priority
        local exit1, exit2 = 0, 0
        local listQty, holdQty = 0, realQty
        local targetROI1, targetROI2 = nil, nil
        local marketTimingPct, marketTimingLabel, benchMed = nil, nil, 0

        local rawMatLadderReady = (not isFarmed) and isRaidCore and (not craftCost)
            and netPnLPct and netPnLPct >= 0
            and st and st.med7 and st.med7 >= math.floor(math.max(livePrice, breakEven) * 1.18 + 0.5)

        if livePrice <= 0 then
            tag = "HOLD"
            actionShort = "HOLD (No Scan)"
            actionDetail = "Scan AH to value"
            reason = "No recent AH price found — run a Full Scan before listing."
            shortWhy = "No recent scan"
            priority = 30
        elseif isFarmed then
            -- Farmed loot (0c cost basis): maximize gold via pure Market Timing (Live vs 3D/7D medians & order-book wall)
            local med3 = (st and st.med3 and st.med3 > 0) and st.med3 or 0
            local med7 = (st and st.med7 and st.med7 > 0) and st.med7 or 0
            local vs3 = (med3 > 0) and (((livePrice - med3) / med3) * 100) or nil
            local vs7 = (med7 > 0) and (((livePrice - med7) / med7) * 100) or nil
            local bLabel = (vs3 ~= nil) and "3D" or "7D"
            benchMed = (vs3 ~= nil) and med3 or med7
            local vsBench = (vs3 ~= nil) and vs3 or vs7

            local isSpike = (vs3 and vs3 >= 15 and (not vs7 or vs7 >= 8))
                or (vs7 and vs7 >= 20 and (not vs3 or vs3 >= 8))
                or (vsBench and vsBench >= 12 and st and st.d24q and st.d24q >= 60)
            local isDip = (vs3 and vs3 <= -10)
                or (vs7 and vs7 <= -12 and (not vs3 or vs3 < 5))

            if isSpike then
                tag = "SELL_NOW"
                exit1 = math.max(1, livePrice - 1)
                listQty = (realQty >= 10) and math.floor(realQty * 0.75 + 0.5) or realQty
                holdQty = math.max(0, realQty - listQty)
                marketTimingPct = vsBench or 0
                marketTimingLabel = "vs " .. bLabel
                actionShort = "SELL NOW @ " .. NS.FormatMoney(exit1, true)
                actionDetail = string.format("Sell %d/%d into %s spike", listQty, realQty, NS.FormatSignedPct(marketTimingPct, 0))
                reason = string.format(
                    "Farmed spike: %s above %s median (%s) — sell into strength before undercuts hit!",
                    NS.FormatSignedPct(marketTimingPct, 1),
                    bLabel,
                    NS.FormatMoney(benchMed, true)
                )
                shortWhy = string.format("Spike %s vs %s", NS.FormatSignedPct(marketTimingPct, 0), bLabel)
                priority = 96
            elseif isDip then
                tag = "HOLD"
                local use7 = (vs7 ~= nil and (vs3 == nil or vs7 < vs3))
                local dipPct = use7 and vs7 or (vs3 or 0)
                local dipLabel = use7 and "7D" or "3D"
                local dipMed = use7 and med7 or med3
                benchMed = dipMed
                marketTimingPct = dipPct
                marketTimingLabel = "vs " .. dipLabel
                local rawRebound = math.max(med3, med7)
                local reboundTarget = (rawRebound > 0) and math.min(rawRebound, math.floor(livePrice * 1.40 + 0.5)) or math.floor(livePrice * 1.15 + 0.5)
                if reboundTarget <= livePrice then
                    reboundTarget = math.max(livePrice + 1, math.floor(livePrice * 1.15 + 0.5))
                end
                exit1 = reboundTarget
                listQty = 0
                holdQty = realQty
                actionShort = "HOLD -> Wait " .. NS.FormatMoney(reboundTarget, true)
                actionDetail = "Target rebound: " .. NS.FormatMoney(reboundTarget, true)
                reason = string.format(
                    "Farmed dip: %s below %s median (%s) — hold for rebound (~%s) instead of dumping!",
                    NS.FormatSignedPct(dipPct, 1),
                    dipLabel,
                    NS.FormatMoney(dipMed, true),
                    NS.FormatMoney(reboundTarget, true)
                )
                shortWhy = (ahQty > 0) and "On AH · Dipped" or "Dipped · Don't Dump"
                priority = 42
            else
                tag = "LADDER"
                marketTimingPct = vsBench
                marketTimingLabel = (vsBench ~= nil) and ("vs " .. bLabel) or "vs Now"
                local wallTarget = (st and st.nextPrice and st.nextPrice > math.floor(livePrice * 1.04) and st.nextPrice <= math.floor(livePrice * 1.30))
                    and (st.nextPrice - 1) or 0
                local medTarget = (benchMed > 0) and math.floor(math.max(med3, med7) * 1.08 + 0.5) or 0
                if wallTarget > 0 then
                    exit1 = wallTarget
                else
                    local capTarget = math.min(medTarget, math.floor(livePrice * 1.25 + 0.5))
                    exit1 = math.max(livePrice + 1, math.floor(livePrice * 1.10 + 0.5), capTarget)
                end
                exit2 = math.max(exit1 + 1, math.floor(exit1 * 1.12 + 0.5))
                listQty = math.max(1, math.floor(realQty * 0.50 + 0.5))
                local q1 = math.max(1, math.floor(listQty * 0.55 + 0.5))
                local q2 = math.max(0, listQty - q1)
                holdQty = math.max(0, realQty - listQty)
                targetROI1 = ((exit1 - livePrice) / livePrice) * 100
                targetROI2 = ((exit2 - livePrice) / livePrice) * 100
                if q2 > 0 then
                    actionShort = string.format("LADDER: %s / %s", NS.FormatMoney(exit1, true), NS.FormatMoney(exit2, true))
                    actionDetail = string.format("24h: %d@%s · %d@%s · Hold %d", q1, NS.FormatMoney(exit1, true), q2, NS.FormatMoney(exit2, true), holdQty)
                else
                    actionShort = "LADDER @ " .. NS.FormatMoney(exit1, true)
                    actionDetail = string.format("List %d @ %s (24h) · Hold %d", q1, NS.FormatMoney(exit1, true), holdQty)
                end
                shortWhy = (wallTarget > 0) and "Farmed · Wall Ladder" or "Farmed · 24h Ladder"
                reason = string.format(
                    "Farmed near median (%s) — ladder 50%% above floor (%s / %s) on 24h & hold half for raid spike.",
                    NS.FormatMoney(benchMed > 0 and benchMed or livePrice, true),
                    NS.FormatMoney(exit1, true),
                    NS.FormatMoney(exit2, true)
                )
                priority = 74
            end
        elseif craftCost and craftCost > 0 and livePrice >= math.floor(craftCost * 1.45) and (not netPnLPct or netPnLPct >= 10) then
            -- Blow-off top above craft cost (ONLY when actually in profit >= +10% net — never panic-sell underwater!)
            tag = "SELL_NOW"
            exit1 = math.max(1, livePrice - 1)
            listQty = math.max(1, math.floor(realQty * 0.8 + 0.5))
            holdQty = math.max(0, realQty - listQty)
            actionShort = "SELL NOW @ " .. NS.FormatMoney(exit1, true)
            actionDetail = string.format("Sell 75-100%% (%d/%d) tonight", listQty, realQty)
            reason = string.format("Blow-off top: %.1fx craft cost (%s) — sell before crafters undercut!", livePrice / craftCost, NS.FormatMoney(craftCost, true))
            shortWhy = string.format("%.1fx Craft (%s)", livePrice / craftCost, NS.FormatMoney(craftCost, true))
            priority = 100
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
        elseif (netPnLPct and netPnLPct >= 15) or (craftCost and craftCost > 0 and livePrice < craftCost * 0.85) or rawMatLadderReady then
            -- Profitable, undervalued craftable, OR high-velocity raw raid mat (e.g. Essence of Water):
            -- recommend a 2-tier 24h target ladder + hold core
            tag = "LADDER"
            local anchorHigh = math.max(livePrice, breakEven)
            if craftCost and craftCost > anchorHigh then
                exit1 = math.max(breakEven + 1, math.floor(livePrice + ((craftCost - livePrice) * 0.60) + 0.5))
                exit2 = math.max(exit1 + 1, math.floor((craftCost * 0.96) + 0.5))
            elseif rawMatLadderReady then
                exit1 = math.max(breakEven + 1, math.floor((anchorHigh * 1.18) + 0.5))
                exit2 = math.max(exit1 + 1, math.floor(math.max(st.med7 * 0.88, exit1 * 1.12) + 0.5))
            else
                local refHigh = math.max(st.med7 or 0, st.med3 or 0, math.floor(livePrice * 1.25))
                exit1 = math.max(breakEven + 1, math.floor(math.max(livePrice * 1.12, refHigh * 0.95) + 0.5))
                exit2 = math.max(exit1 + 1, math.floor(exit1 * 1.16 + 0.5))
            end
            if st.nextPrice and st.nextPrice > breakEven and st.nextPrice < exit1 and st.nextPrice >= math.floor(breakEven * 1.08) then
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
            elseif rawMatLadderReady then
                reason = string.format("Low-deposit raid mat below 7D Med (%s) — ladder 50%% on 24h & hold core.", NS.FormatMoney(st.med7, true))
                shortWhy = "7D Med " .. NS.FormatMoney(st.med7, true) .. " · 24h"
            else
                reason = string.format("In profit (%s net) — ladder 24h target exits without undercutting floor.", NS.FormatSignedPct(netPnLPct or 0, 1))
                shortWhy = "In Profit · 24h Ladder"
            end
            priority = 76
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
                shortWhy = (ahQty > 0) and "On AH · Wait Rebound" or "Dip · Wait Rebound"
            else
                reason = string.format("Near entry (%s avg) — wait for %s+ to clear 5%% AH cut cleanly.", NS.FormatMoney(avgCost, true), NS.FormatMoney(reboundTarget, true))
                shortWhy = (ahQty > 0) and "On AH · Wait Target" or "Near Entry · Wait"
            end
            priority = 40
        end

        -- Compute target ladder ROI (so LADDER/LISTED rows show real target profit, not red spot noise!)
        if avgCost > 0 and exit1 > 0 then
            targetROI1 = (((exit1 * (1 - cutRate)) - avgCost) / avgCost) * 100
            if exit2 and exit2 > exit1 then
                targetROI2 = (((exit2 * (1 - cutRate)) - avgCost) / avgCost) * 100
            end
        end

        -- AH-Awareness: reconcile recommended listQty against units ALREADY active on the AH!
        if tag == "SELL_NOW" or tag == "LADDER" then
            if ahQty >= listQty or (ahQty > 0 and unlistedQty == 0) then
                -- Target tranche is already listed on the AH — mark as ON AH (Done) so unlisted items float to top!
                tag = "LISTED"
                priority = 55
                listQty = ahQty
                holdQty = unlistedQty
                if craftCost and craftCost > livePrice * 1.15 then
                    shortWhy = "On AH · Craft " .. NS.FormatMoney(craftCost, true)
                else
                    shortWhy = "On AH · Don't Cancel"
                end
                actionShort = string.format("ON AH (%d) · Target %s", ahQty, NS.FormatMoney(exit1, true))
                reason = string.format("Already have %d listed on AH (holding %d in bags) — let target ladder cook.", ahQty, unlistedQty)
            elseif ahQty > 0 then
                -- Partially listed: only tell user how many MORE to post from bags
                local moreToList = math.min(unlistedQty, math.max(1, listQty - ahQty))
                listQty = moreToList
                holdQty = math.max(0, unlistedQty - moreToList)
                if tag == "SELL_NOW" then
                    sellAlertCount = sellAlertCount + 1
                else
                    shortWhy = string.format("AH %d · List +%d more", ahQty, moreToList)
                end
            else
                -- Nothing listed yet — full actionable call!
                listQty = math.min(unlistedQty > 0 and unlistedQty or listQty, listQty)
                if tag == "SELL_NOW" then
                    sellAlertCount = sellAlertCount + 1
                elseif rawMatLadderReady then
                    priority = 80
                end
            end
        end

        table.insert(holdingRows, {
            kind              = "HOLDING",
            tag               = tag,
            itemID            = itemID,
            name              = name,
            icon              = icon,
            quality           = quality,
            qty               = realQty,
            ahQty             = ahQty,
            unlistedQty       = unlistedQty,
            listQty           = listQty,
            holdQty           = holdQty,
            isFarmed          = isFarmed,
            entryPrice        = avgCost,
            livePrice         = livePrice,
            breakEven         = breakEven,
            benchMed          = benchMed,
            marketTimingPct   = marketTimingPct,
            marketTimingLabel = marketTimingLabel,
            exit1             = exit1,
            exit2             = exit2,
            netROI            = netPnLPct or 0,
            targetROI1        = targetROI1,
            targetROI2        = targetROI2,
            actionShort       = actionShort,
            actionDetail      = actionDetail,
            reason            = reason,
            shortWhy          = shortWhy,
            score             = priority + math.max(-20, math.min(50, (isFarmed and marketTimingPct) or netPnLPct or 0)),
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

    local scanCandidates = true -- Always rank market setups (even in low-cash Watch Mode so user can decide whether to mail alt gold!)
    local evalDeployable = canBuy and deployableCash or 400000 -- 40g reference ticket when browsing under low cash
    local blockedBySpikeCount = 0
    -- 300g+ bankroll scaling: skip low-ticket bag clutter (<35s) and prioritize high gold-per-slot staples (>=1g50s)
    local highBankroll = (totalCash >= 3000000)
    local minUnitCraft = highBankroll and 3500 or 1000
    local minUnitDip   = highBankroll and 3500 or 1500

    if scanCandidates then
        -- Strategy A: Craft-Cost Arbitrage (Finished raid consumables trading >= minNetROI below smoothed craft cost,
        -- strictly gated by anti-chase & anti-supply-flood checks so we never buy spiked tops!)
        if NS.Arbitrage and type(NS.Arbitrage.RECIPES) == "table" then
            for i = 1, #NS.Arbitrage.RECIPES do
                local rec = NS.Arbitrage.RECIPES[i]
                local id = rec.productID
                local eligibleProf = CRAFT_ARB_PROFESSIONS[rec.profession] or CRAFT_ARB_EXTRA_IDS[id]
                local hist = market.history and market.history[id]
                local st = eligibleProf and GetStats(id) or nil
                local isRaidCore = (RAID_CORE_IDS[id] == true)
                -- Exclude world-drop leveling pots & require real unit value (10s standard / 35s at 300g+ bankroll)
                -- Non-raid-core recipes need strong depth (>= 50u) so obscure crafts never crowd out raid staples.
                if eligibleProf and (not WORLD_DROP_CRAFT_EXCLUDED[id]) and st and st.realFloor >= minUnitCraft and st.qty >= (isRaidCore and 15 or 50) and (maxScanTs - st.lastScan) <= 86400 then
                    local craftCost, topMat = Advisor.ComputeRecipeCraftCost(id, market, maxScanTs, statsCache)
                    -- Mathematical world-drop guard: if 7D median has NEVER even traded within 35% of craft cost,
                    -- supply is mob-dropped / skill-up spam and will NOT converge to craft cost!
                    local realisticFloor = (not st.med7 or st.med7 <= 0) or (st.med7 >= craftCost * 0.35)
                    if craftCost and craftCost > st.realFloor and realisticFloor then
                        local netToCraft = (((craftCost * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                        if netToCraft >= minNetROI then
                            -- Hard Anti-Chase & Anti-Supply-Flood Gates:
                            -- Never buy a potion that is already above recent medians, surging in 24h price,
                            -- or getting flooded with +40% supply (e.g. Sunday raid-night peaks).
                            local notChasing3D   = (not st.med3 or st.med3 <= 0) or (st.realFloor <= st.med3 * 1.03)
                            local notChasing7D   = (not st.med7 or st.med7 <= 0) or (st.realFloor <= st.med7 * 1.08)
                            local notChasing24h  = (not st.d24p) or (st.d24p < 15)
                            local notSupplyFlood = (not st.d24q) or (st.d24q < 40)
                            local notGrowingWall = not (st.qty >= 2500 and st.d24q and st.d24q >= 10)
                            if not (notChasing3D and notChasing7D and notChasing24h and notSupplyFlood and notGrowingWall) then
                                blockedBySpikeCount = blockedBySpikeCount + 1
                            else
                                local name, icon, quality = ResolveItemMeta(id, hist, nil)
                                local entryMax = math.floor((st.realFloor * 1.04) + 0.5)
                                local realisticCap = math.max(st.realFloor * 2.0, (st.med7 or st.realFloor) * 2.1)
                                local exit2 = math.floor(math.min(craftCost * 0.95, realisticCap) + 0.5)
                                local exit1 = math.floor(st.realFloor + ((exit2 - st.realFloor) * 0.58) + 0.5)
                                local raidBonus = isRaidCore and 35 or 0
                                local ticketBonus = (highBankroll and st.realFloor >= 15000) and 18 or 0
                                local thinBookBonus = (st.qty <= 600) and 22 or ((st.qty >= 2500 and (not st.d24q or st.d24q > -15)) and -20 or 0)
                                local supBonus = (st.d24q and st.d24q <= -20) and 22 or 0
                                local vs7dPct = (st.med7 and st.med7 > 0) and math.floor((((st.realFloor - st.med7) / st.med7) * 100) + 0.5) or nil
                                local dipNote = (vs7dPct and vs7dPct <= -8) and string.format(" · %d%% vs 7D", vs7dPct) or ""
                                local supStr = (st.d24q and st.d24q <= -15) and string.format(" · Supply %d%% (24h)", math.floor(st.d24q + 0.5)) or ""
                                local matStr = topMat and (" (" .. topMat .. ")") or ""
                                local score = 105 + raidBonus + ticketBonus + math.min(65, netToCraft) + thinBookBonus + supBonus
                                local shortSup = (st.d24q and st.d24q <= -15)
                                    and string.format(" · %d%% qty", math.floor(st.d24q + 0.5))
                                    or ((vs7dPct and vs7dPct <= -8) and string.format(" · %d%% vs 7D", vs7dPct)
                                        or ((st.qty <= 600) and " · Thin" or ""))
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
                                    reason       = string.format("+%d%% net below craft cost (%s)%s%s%s.", math.floor(netToCraft + 0.5), NS.FormatMoney(craftCost, true), matStr, dipNote, supStr),
                                    shortWhy     = "Craft " .. NS.FormatMoney(craftCost, true) .. shortSup,
                                    score        = score,
                                })
                            end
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
                        local isRaidCore = (RAID_CORE_IDS[itemID] == true)
                        -- Strategy B: Mean-Reversion Dip Buy (with Falling-Knife, Tight Supply-Flood & Overpriced-Craft guards!)
                        if st.realFloor >= minUnitDip and st.qty >= 20 and st.med7 > 0 and st.med3 > 0 then
                            local notFallingKnife = (st.med3 / st.med7) >= 0.65
                            local notSupplyFlood = (not st.d24q) or (st.d24q < 50)
                            local dipCraft = Advisor.ComputeRecipeCraftCost(itemID, market, maxScanTs, statsCache)
                            local notWayOverCraft = (not dipCraft) or (dipCraft <= 0) or (st.realFloor <= dipCraft * 1.45)
                            if notFallingKnife and notWayOverCraft then
                                local net3 = (((st.med3 * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                                local net7 = (((st.med7 * (1 - cutRate)) - st.realFloor) / st.realFloor) * 100
                                if net3 >= minNetROI and net7 >= minNetROI then
                                    if not notSupplyFlood then
                                        blockedBySpikeCount = blockedBySpikeCount + 1
                                    else
                                        local entryMax = math.floor((st.realFloor * 1.04) + 0.5)
                                        local exit1 = math.floor((st.med3 * 0.92) + 0.5)
                                        local exit2 = math.floor((math.max(st.med3, st.med7) * 0.98) + 0.5)
                                        if exit2 <= exit1 then exit2 = math.floor((exit1 * 1.12) + 0.5) end
                                        local shockBonus = (st.d24q and st.d24q <= -20) and 24 or 0
                                        local raidBonus = isRaidCore and 48 or ((GetKnownCommodityIDs()[itemID]) and 20 or 0)
                                        local ticketBonus = (highBankroll and st.realFloor >= 15000) and 18 or 0
                                        local thinBookBonus = (st.qty <= 500) and 18 or ((st.qty >= 2500 and (not st.d24q or st.d24q > -15)) and -15 or 0)
                                        local supStr = (st.d24q and st.d24q <= -15) and string.format(" · Supply %d%% (24h)", math.floor(st.d24q + 0.5)) or ""
                                        local dipPct = math.floor((math.abs((st.realFloor - st.med7) / st.med7) * 100) + 0.5)
                                        local score = 75 + raidBonus + ticketBonus + math.min(55, math.min(net3, net7)) + thinBookBonus + shockBonus
                                        local shortWhyDip = (st.d24q and st.d24q <= -15)
                                            and string.format("-%d%% vs 7D · %d%% qty", dipPct, math.floor(st.d24q + 0.5))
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
                        end

                        -- Strategy C: Quick Wall-Gap Flip (fresh orderBook tiers <= 30m, clean gap)
                        if type(st.tiers) == "table" and #st.tiers >= 2 and st.med7 >= 800 and (maxScanTs - st.lastScan) <= 1800 then
                            local maxSpend = math.min(math.floor(evalDeployable * 0.40), 250000)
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
                                            local raidBonus = isRaidCore and 25 or 0
                                            local score = 80 + raidBonus + math.min(45, netRoi) + math.min(20, netProfit / 10000)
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
    local watchBuyRows = {}
    local remainingBudget = canBuy and deployableCash or 0
    local allocatedTotal = 0
    local totalOwnedCost = 0
    for _, cVal in pairs(ownedCostByItem) do
        totalOwnedCost = totalOwnedCost + (cVal or 0)
    end
    local totalEquity = totalCash + totalOwnedCost
    local perItemCap = math.max(50000, math.floor(deployableCash * 0.32))
    local maxExposure = math.max(100000, math.floor(totalEquity * 0.28))

    if canBuy then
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
                local maxByBags = (c.livePrice < 5000) and 60 or ((c.livePrice < 10000) and 80 or maxByBudget)
                local buyQty = math.min(maxByBudget, maxByDepth, maxByBags)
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
    else
        -- Low-cash reference Watch List (0 gold allocated, HOLD_CASH stays enforced!)
        -- Shows top 5 live deals so user can see what's on sale & decide whether to mail alt gold.
        for i = 1, math.min(5, #sortedCands) do
            local c = sortedCands[i]
            local refQty = c.fixedBuyQty or math.max(1, math.min(c.availQty or 10, math.floor(120000 / math.max(1, c.livePrice))))
            c.suggestedQty = refQty
            c.suggestedBudget = c.fixedBudget or math.floor((refQty * c.livePrice) + 0.5)
            c.watchOnly = true
            table.insert(watchBuyRows, c)
        end
    end

    ----------------------------------------------------------------------------
    -- 4. STANCE DECISION ("HOLD CASH" vs "DEPLOY")
    ----------------------------------------------------------------------------
    local stance, stanceReason
    if not canBuy then
        stance = "HOLD_CASH"
        if cashScope ~= "ALL" and allAltsCash >= DEFAULT_MIN_TOTAL_CASH then
            stanceReason = string.format("HOLD CASH — Only %s on hand. Switch Top Bar -> All Characters (%s) to deploy.", NS.FormatMoney(totalCash, true), NS.FormatMoney(allAltsCash, true))
        else
            stanceReason = string.format("HOLD CASH — Only %s on hand. Keep gold liquid for AH deposits & relisting.", NS.FormatMoney(totalCash, true))
        end
    elseif #buyRows == 0 then
        stance = "HOLD_CASH"
        if blockedBySpikeCount > 0 then
            stanceReason = string.format(
                "HOLD CASH — Market is spiked (%d setup(s) blocked by anti-chase/supply guards). Wait for a dip!",
                blockedBySpikeCount
            )
        else
            stanceReason = string.format("HOLD CASH — No items pass your >= %d%% net ROI & safety filters right now. Don't force a weak trade!", minNetROI)
        end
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
        analyzedAt          = nowTs,
        scanTs              = maxScanTs,
        scanAgeSec          = scanAgeSec,
        totalCash           = totalCash,
        allAltsCash         = allAltsCash,
        reserveCash         = reserveCash,
        deployableCash      = deployableCash,
        allocatedTotal      = allocatedTotal,
        stance              = stance,
        stanceReason        = stanceReason,
        buyRows             = buyRows,
        watchBuyRows        = watchBuyRows,
        quickRows           = quickRows,
        holdingRows         = holdingRows,
        sellAlertCount      = sellAlertCount,
        blockedBySpikeCount = blockedBySpikeCount,
        options             = {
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
        if (result.blockedBySpikeCount or 0) > 0 then
            table.insert(lines, string.format("  None — %d setup(s) blocked by anti-chase/supply guards (HOLD CASH).", result.blockedBySpikeCount))
        else
            table.insert(lines, "  None passed strict filters (HOLD CASH).")
        end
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
            local costLbl = h.isFarmed and "Farmed" or ("avg " .. NS.FormatMoney(h.entryPrice or 0, true))
            table.insert(lines, string.format(
                "  - [%s] %s (x%d, %s, live %s) -> %s | %s",
                h.tag, h.name, h.qty or 0,
                costLbl,
                NS.FormatMoney(h.livePrice or 0, true),
                h.actionShort or "",
                h.reason or ""
            ))
        end
    end

    return table.concat(lines, "\n")
end
