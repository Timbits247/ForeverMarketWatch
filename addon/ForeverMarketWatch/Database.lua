-- Database.lua
-- SavedVariables persistence (ForeverMarketWatchDB), automatic pre-population
-- of all profession materials, watchlist & group CRUD, intraday snapshot storage,
-- >7-day daily rollup compaction, and isolated Demo Mode.

local _, NS = ...

local DB = {}
NS.DB = DB

local INTRADAY_RETENTION_SECONDS         = 7 * 86400 -- Keep full 7-day intraday points for watched/catalog/tracked items
local PASSIVE_INTRADAY_RETENTION_SECONDS = 3 * 86400 -- Compact unwatched passive items to 3D intraday + full daily history (cuts Lua GC heap ~75%)
local PASSIVE_THIN_AGE_SECONDS           = 86400     -- Thin passive intraday points older than 24h to 1 per 4h
local PASSIVE_THIN_BUCKET_SECONDS        = 14400     -- 4-hour bucket for passive points aged 24h..72h
local ORDERBOOK_TIERS_TTL_SECONDS        = 7200      -- Prune stale orderBook.tiers sub-tables after 2h (keeps wallQty/wallCost/nextPrice)
local INTRADAY_MERGE_WINDOW              = 300       -- Merge points <5 minutes apart
local PASSIVE_PRUNE_DAYS                 = 30        -- Prune unwatched passive history older than 30 days

local DEFAULT_SETTINGS = {
    autoScanOnOpen          = false, -- Opt-in only (15m+ cooldown, skipped when Cloud API feed is fresh)
    autoScanCooldownMinutes = 15,
    passiveCapture          = true,
    autoTrackLedger         = true,  -- Auto-populate Inventory & Ledger from AH purchases & mailbox sales
    announceAutoLedger      = true,  -- Print subtle chat confirmation on auto-logged AH buys/sales
    defaultTimeframe        = "30D",
    defaultChartMode        = 2,     -- Start on Price + Bottom Volume so classic stock chart shines immediately
    defaultSort             = "name_asc",
    dashboardSubTab         = "ALL", -- Active sub-tab on Dashboard ("ALL", "Herbalism", "Mining", "Fishing", "HOLDINGS", etc.)
    minimapAngle            = 225,
    window                  = { point = "CENTER", x = 0, y = 0, width = 920, height = 580 },
}

local demoModeActive = false
local demoMarket = nil
local activeMarketOverride = nil

local function GetPlayerName(fallback)
    local name = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
    if name == "" and UnitName then
        name = UnitName("player") or ""
    end
    if name == "" then
        return fallback or ""
    end
    return name
end

local function DeepCopy(tbl)
    if type(tbl) ~= "table" then return tbl end
    local copy = {}
    for k, v in pairs(tbl) do
        copy[k] = DeepCopy(v)
    end
    return copy
end

local function GetDefaultGroups()
    if NS.Catalog and NS.Catalog.PROFESSION_GROUPS then
        return DeepCopy(NS.Catalog.PROFESSION_GROUPS)
    end
    return { "Herbalism", "Mining", "Skinning", "Tailoring", "Enchanting", "Alchemy", "Flipping" }
end

--------------------------------------------------------------------------------
-- Initialization & Market Access
--------------------------------------------------------------------------------

function DB:Init()
    if type(ForeverMarketWatchDB) ~= "table" then
        ForeverMarketWatchDB = {}
    end
    local prevSchema = tonumber(ForeverMarketWatchDB.schemaVersion) or 0
    ForeverMarketWatchDB.schemaVersion = NS.SCHEMA_VERSION

    if type(ForeverMarketWatchDB.settings) ~= "table" then
        ForeverMarketWatchDB.settings = DeepCopy(DEFAULT_SETTINGS)
    else
        for k, v in pairs(DEFAULT_SETTINGS) do
            if ForeverMarketWatchDB.settings[k] == nil then
                ForeverMarketWatchDB.settings[k] = DeepCopy(v)
            end
        end
        if type(ForeverMarketWatchDB.settings.window) ~= "table" then
            ForeverMarketWatchDB.settings.window = DeepCopy(DEFAULT_SETTINGS.window)
        end
        -- Blizzard ToS hardening: purge legacy unattended periodic AH scan setting
        ForeverMarketWatchDB.settings.autoScanIntervalMinutes = nil
        if (tonumber(ForeverMarketWatchDB.settings.autoScanCooldownMinutes) or 0) < 15 then
            ForeverMarketWatchDB.settings.autoScanCooldownMinutes = 15
        end
    end

    if type(ForeverMarketWatchDB.markets) ~= "table" then
        ForeverMarketWatchDB.markets = {}
    end

    -- One-time v5 accounting repair: purges duplicate commodity MAIL BUY entries
    -- and duplicate Open-All MAIL SELL entries from earlier builds, then replays
    -- all real trades chronologically to rebuild exact cost bases, profits & per-char splits.
    if prevSchema > 0 and prevSchema < 5 then
        local totalPurged = 0
        for _, m in pairs(ForeverMarketWatchDB.markets) do
            if type(m) == "table" and type(m.ledger) == "table" and #m.ledger > 0 then
                local stats = self:RebuildAccountingFromLedger(true, m, true)
                totalPurged = totalPurged + (stats and stats.purged or 0)
            end
        end
        if totalPurged > 0 then
            NS.Print(string.format("Accounting auto-repair: removed %d duplicate mail rows & recalculated exact cost bases and profits.", totalPurged))
        end
    end

    -- One-time v6 watchlist classification repair: fixes items previously dumped into
    -- "Herbalism" (when added while viewing "All") and updates reclassified catalog items.
    if prevSchema > 0 and prevSchema < 6 and NS.Catalog and NS.Catalog.GuessGroupForItem then
        local fixedCount = 0
        local knownReclass = {
            [12360] = { old = "Mining",              new = "Alchemy" },    -- Arcanite Bar
            [12655] = { old = "Blacksmithing & Eng", new = "Enchanting" }, -- Enchanted Thorium Bar
            [12810] = { old = "Skinning",            new = "Enchanting" }, -- Enchanted Leather
        }
        for _, m in pairs(ForeverMarketWatchDB.markets) do
            if type(m) == "table" and type(m.watchlist) == "table" then
                local gSet = {}
                if type(m.groups) == "table" then
                    for i = 1, #m.groups do gSet[m.groups[i]] = true end
                end
                for id, entry in pairs(m.watchlist) do
                    if type(entry) == "table" then
                        local rc = knownReclass[id]
                        if rc and entry.group == rc.old and gSet[rc.new] then
                            entry.group = rc.new
                            fixedCount = fixedCount + 1
                        elseif entry.group == "Herbalism" then
                            local guessed = NS.Catalog.GuessGroupForItem(id, entry.name)
                            if guessed and guessed ~= "Herbalism" and gSet[guessed] then
                                entry.group = guessed
                                fixedCount = fixedCount + 1
                            end
                        end
                    end
                end
            end
        end
        if fixedCount > 0 then
            NS.Print(string.format("Watchlist cleanup: reclassified %d misplaced item(s) into their proper profession group.", fixedCount))
        end
    end

    -- One-time v7 gold history repair: strips fake 0c snapshots previously written during
    -- PLAYER_LOGOUT (where WoW's GetMoney() returns 0) and restores last real balances.
    if prevSchema > 0 and prevSchema < 7 then
        local totalRemoved, totalRestored = 0, 0
        for _, m in pairs(ForeverMarketWatchDB.markets) do
            if type(m) == "table" and type(m.charGold) == "table" then
                local r, c = self:CleanGoldLogoutZeros(m)
                totalRemoved = totalRemoved + (r or 0)
                totalRestored = totalRestored + (c or 0)
            end
        end
        if totalRemoved > 0 or totalRestored > 0 then
            NS.Print(string.format("Net Worth repair: removed %d fake logout 0c spike(s) and restored %d alt gold balance(s).", totalRemoved, totalRestored))
        end
    end

    -- One-time v8 accounting & Net Worth anomaly repair:
    --   * Clamps non-stackable AH buys that logged bogus stack counts (e.g. 32-slot bag logged as qty=32)
    --   * Purges duplicate Open-All non-commodity MAIL buys matching a live AH buy within 15m
    --   * Clears stale pendingMailMatches & refreshes per-character invValue + removes phantom chart spikes
    --   * Preserves any items the user manually deleted from Inventory!
    if prevSchema > 0 and prevSchema < 8 then
        local totalClamped, totalDupBuys, totalChartFixed = 0, 0, 0
        for _, m in pairs(ForeverMarketWatchDB.markets) do
            if type(m) == "table" then
                local st = self:SanitizeAccountingAnomalies(m)
                if st then
                    totalClamped = totalClamped + (st.clampedBuys or 0)
                    totalDupBuys = totalDupBuys + (st.purgedDupBuys or 0)
                    totalChartFixed = totalChartFixed + (st.fixedHistoryPoints or 0)
                end
            end
        end
        if totalClamped > 0 or totalDupBuys > 0 or totalChartFixed > 0 then
            NS.Print(string.format(
                "Net Worth & Ledger repair: fixed %d bad non-stackable qty, purged %d duplicate mail buy(s), cleaned %d chart spike(s).",
                totalClamped, totalDupBuys, totalChartFixed
            ))
        end
    end

    -- One-time v9 investment byChar/holder reconciliation:
    --   * Repairs legacy inv.qty / inv.totalCost drift vs sum(inv.byChar) (e.g. pre-byChar manual buys)
    --   * Rebuilds stale inv.holder labels so filtered alt views always match aggregate totals
    if prevSchema > 0 and prevSchema < 9 then
        local totalFixed = 0
        for _, m in pairs(ForeverMarketWatchDB.markets) do
            if type(m) == "table" then
                totalFixed = totalFixed + (self:ReconcileInvestmentByCharDrift(m) or 0)
            end
        end
        if totalFixed > 0 then
            NS.Print(string.format("Inventory audit repair: reconciled %d item(s) with per-character drift or stale holder labels.", totalFixed))
        end
    end

    -- Ensure current market exists, seed profession mats if not yet seeded,
    -- merge any synced Blizzard API feed data, release raw ExternalFeed tables,
    -- compact history, and reclaim login-only garbage before entering the world.
    local market = self:GetActiveMarket()
    self:MigrateLegacyFirstNameToFullName(nil, market)
    if not market.professionsSeeded then
        self:SeedProfessionMaterials(false)
    end
    self:MergeExternalFeed()
    -- Free the multi-megabyte MarketFeedData house tables immediately after merge
    -- (only syncedAt/source metadata are needed afterward). Prevents ~100MB+ of dead
    -- Lua tables from triggering WoW incremental GC micro-stutters during gameplay!
    if NS.ExternalFeed and type(NS.ExternalFeed) == "table" then
        NS.ExternalFeed.houses = nil
    end
    self:CompactAll()
    if collectgarbage then
        collectgarbage("collect")
    end
end

-- One-time WoW: Forever two-word name migration (v2.9.7 / schema v10):
-- Earlier builds used `UnitName("player")` alone, which dropped the surname on WoW: Forever
-- and collapsed alts sharing a first name (e.g. "Timbits Glazedover", "Timbits Crustader",
-- "Timbits Bearclaw") into a single "Timbits" key.
-- The FIRST time a character with surname logs in, migrates legacy single-word "<FirstName>"
-- history cleanly to "<FirstName> <Surname>" once (preventing gold double-counting and
-- orphaned ghost keys), while leaving subsequent alts with the same first name 100% separate!
function DB:MigrateLegacyFirstNameToFullName(fullNameOverride, marketOverride)
    if demoModeActive and not marketOverride then return false end
    local fullName = fullNameOverride or GetPlayerName("")
    if type(fullName) ~= "string" or fullName == "" then return false end

    local sep = (NS.GetSurnameSeparator and NS.GetSurnameSeparator()) or " "
    local sepIdx = fullName:find(sep, 1, true)
    if not sepIdx or sepIdx <= 1 then return false end
    local firstName = fullName:sub(1, sepIdx - 1)
    if firstName == "" or firstName == fullName then return false end

    local market = marketOverride or self:GetActiveMarket()
    if type(market) ~= "table" then return false end
    if type(market.migratedFirstNames) ~= "table" then
        market.migratedFirstNames = {}
    end

    local firstLower = firstName:lower()
    if market.migratedFirstNames[firstLower] then
        return false
    end

    local function FindLegacyKey(tbl)
        if type(tbl) ~= "table" then return nil end
        if tbl[firstName] ~= nil then return firstName end
        for k in pairs(tbl) do
            if type(k) == "string" and k:lower() == firstLower then
                return k
            end
        end
        return nil
    end

    local touched = false

    -- 1. charGold (preserve gold history graph; live GetMoney() immediately updates .current)
    if type(market.charGold) == "table" then
        local lk = FindLegacyKey(market.charGold)
        if lk then
            if market.charGold[fullName] == nil then
                market.charGold[fullName] = market.charGold[lk]
            end
            market.charGold[lk] = nil
            touched = true
        end
    end

    -- 2. charInventory & ownedAuctions: clear stale single-word keys so live Bags/Bank/AH
    --    re-snapshot accurately per full character name without cross-alt contamination.
    if type(market.charInventory) == "table" then
        local lk = FindLegacyKey(market.charInventory)
        if lk then
            market.charInventory[lk] = nil
            touched = true
        end
    end
    if type(market.ownedAuctions) == "table" then
        local lk = FindLegacyKey(market.ownedAuctions)
        if lk then
            market.ownedAuctions[lk] = nil
            touched = true
        end
    end

    -- 3. charMeta (seed capital)
    if type(market.charMeta) == "table" then
        local lk = FindLegacyKey(market.charMeta)
        if lk then
            if market.charMeta[fullName] == nil then
                market.charMeta[fullName] = market.charMeta[lk]
            end
            market.charMeta[lk] = nil
            touched = true
        end
    end

    -- 4. charGroups
    if type(market.charGroups) == "table" then
        for _, members in pairs(market.charGroups) do
            if type(members) == "table" then
                local lk = FindLegacyKey(members)
                if lk then
                    members[fullName] = true
                    members[lk] = nil
                    touched = true
                end
            end
        end
    end

    -- 5. investments (byChar + holder)
    if type(market.investments) == "table" then
        for _, inv in pairs(market.investments) do
            if type(inv) == "table" then
                local invChanged = false
                if type(inv.byChar) == "table" then
                    local lk = FindLegacyKey(inv.byChar)
                    if lk then
                        local oldEntry = inv.byChar[lk]
                        local curEntry = inv.byChar[fullName]
                        if type(curEntry) == "table" and type(oldEntry) == "table" then
                            curEntry.qty = (curEntry.qty or 0) + (oldEntry.qty or 0)
                            curEntry.totalCost = (curEntry.totalCost or 0) + (oldEntry.totalCost or 0)
                            curEntry.avgCost = (curEntry.qty > 0) and math.floor((curEntry.totalCost / curEntry.qty) + 0.5) or 0
                        else
                            inv.byChar[fullName] = oldEntry
                        end
                        inv.byChar[lk] = nil
                        invChanged = true
                        touched = true
                    end
                end
                if type(inv.holder) == "string" and inv.holder ~= "" then
                    local parts = {}
                    local seenP = {}
                    local replacedHolder = false
                    for part in inv.holder:gmatch("[^,]+") do
                        local p = part:match("^%s*(.-)%s*$")
                        if p ~= "" then
                            if p:lower() == firstLower then
                                p = fullName
                                replacedHolder = true
                            end
                            if not seenP[p:lower()] then
                                seenP[p:lower()] = true
                                table.insert(parts, p)
                            end
                        end
                    end
                    if replacedHolder then
                        inv.holder = table.concat(parts, ", ")
                        touched = true
                    end
                elseif invChanged and type(inv.byChar) == "table" then
                    local names = {}
                    for ch, b in pairs(inv.byChar) do
                        if type(b) == "table" and (b.qty or 0) > 0 then
                            table.insert(names, ch)
                        end
                    end
                    table.sort(names)
                    if #names > 0 then
                        inv.holder = table.concat(names, ", ")
                    end
                end
            end
        end
    end

    -- 6. ledger entries
    if type(market.ledger) == "table" then
        for i = 1, #market.ledger do
            local e = market.ledger[i]
            if type(e) == "table" and type(e.character) == "string" and e.character:lower() == firstLower then
                e.character = fullName
                touched = true
            end
        end
    end

    -- 7. goldTransfers
    if type(market.goldTransfers) == "table" then
        for i = 1, #market.goldTransfers do
            local tr = market.goldTransfers[i]
            if type(tr) == "table" then
                if type(tr.from) == "string" and tr.from:lower() == firstLower then
                    tr.from = fullName
                    touched = true
                end
                if type(tr.to) == "string" and tr.to:lower() == firstLower then
                    tr.to = fullName
                    touched = true
                end
            end
        end
    end

    if touched then
        market.migratedFirstNames[firstLower] = fullName
        if not marketOverride then
            NS.Print(string.format("Full-name update: migrated legacy '%s' -> '%s'. Log into your other alts once to register their full names.", firstName, fullName))
            NS.FireCallback("DATA_UPDATED")
        end
    end
    return touched
end

--------------------------------------------------------------------------------
-- External Blizzard API Feed Merge (MarketFeedData.lua)
--------------------------------------------------------------------------------

function DB:GetExternalSyncTimestamp()
    if NS.ExternalFeed and type(NS.ExternalFeed.syncedAt) == "number" and NS.ExternalFeed.syncedAt > 0 then
        return NS.ExternalFeed.syncedAt
    end
    return 0
end

function DB:GetLatestSyncInfo()
    local apiTs = self:GetExternalSyncTimestamp()
    local market = self:GetActiveMarket()
    local scanTs = (market and tonumber(market.lastFullScan)) or 0
    if scanTs >= apiTs and scanTs > 0 then
        return scanTs, "Live Scan"
    elseif apiTs > 0 then
        return apiTs, "Synced"
    end
    return 0, "Local"
end

function DB:MergeExternalFeed(feedOverride, marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    local feed = feedOverride or NS.ExternalFeed
    if type(feed) ~= "table" or type(feed.houses) ~= "table" then
        return 0
    end

    local marketKey = self:GetActiveMarketKey()
    local market = marketOverride or self:GetActiveMarket()

    -- Fast-path on /reload: skip redundant 8,000-item merge if this exact Cloud API snapshot
    -- was already merged into this market on a prior login.
    local isLiveFeed = (feedOverride == nil and marketOverride == nil)
    if isLiveFeed and type(feed.syncedAt) == "number" and feed.syncedAt > 0 and market.lastExternalFeedMergedAt == feed.syncedAt then
        return 0
    end

    -- Match active market faction ("Horde", "Alliance", or "Neutral")
    local factionKey = marketKey:match("%-([^-]+)$") or "Neutral"
    local houseData = feed.houses[factionKey]
    if type(houseData) ~= "table" then
        return 0
    end

    local now = (feedOverride and feedOverride.syncedAt) or (time and time()) or feed.syncedAt or 0
    local mergedItems = 0

    for itemID, extHist in pairs(houseData) do
        local idNum = tonumber(itemID)
        if idNum and NS.IsFiniteNumber(idNum) and idNum > 0 and idNum <= 99999999 and type(extHist) == "table" then
            idNum = math.floor(idNum)
            local hist = market.history[idNum]
            if type(hist) ~= "table" then
                hist = { intraday = {}, daily = {}, lastScan = 0 }
                market.history[idNum] = hist
            end
            if type(hist.intraday) ~= "table" then hist.intraday = {} end
            if type(hist.daily) ~= "table" then hist.daily = {} end

            -- Merge intraday points (deduplicate points within INTRADAY_MERGE_WINDOW seconds)
            if type(extHist.intraday) == "table" then
                for i = 1, #extHist.intraday do
                    local ep = extHist.intraday[i]
                    if type(ep) == "table"
                        and NS.IsFiniteNumber(ep[1]) and ep[1] > 0 and ep[1] <= NS.MAX_VALID_TS
                        and NS.IsFiniteNumber(ep[2]) and ep[2] > 0 and ep[2] <= NS.MAX_COPPER
                    then
                        local pTs  = math.floor(ep[1])
                        local pMin = math.floor(ep[2])
                        local pAvg = (NS.IsFiniteNumber(ep[3]) and ep[3] > 0) and math.min(NS.MAX_COPPER, math.floor(ep[3])) or pMin
                        local pMax = (NS.IsFiniteNumber(ep[4]) and ep[4] > 0) and math.min(NS.MAX_COPPER, math.floor(ep[4])) or pMin
                        local pQty = (NS.IsFiniteNumber(ep[5]) and ep[5] >= 0) and math.min(NS.MAX_QTY, math.floor(ep[5])) or 0
                        local duplicate = false
                        for j = 1, #hist.intraday do
                            if math.abs(hist.intraday[j][1] - pTs) < INTRADAY_MERGE_WINDOW then
                                -- Refresh existing bucket with API point if timestamps match closely
                                if pTs >= hist.intraday[j][1] then
                                    hist.intraday[j][1] = pTs
                                    hist.intraday[j][2] = pMin
                                    hist.intraday[j][3] = pAvg
                                    hist.intraday[j][4] = math.max(hist.intraday[j][4] or pMin, pMax)
                                    hist.intraday[j][5] = pQty
                                end
                                duplicate = true
                                break
                            end
                        end
                        if not duplicate then
                            table.insert(hist.intraday, { pTs, pMin, pAvg, pMax, pQty })
                        end
                    end
                end
                table.sort(hist.intraday, function(a, b) return a[1] < b[1] end)
            end

            -- Merge rolled-up daily summaries
            if type(extHist.daily) == "table" then
                for dayKey, ed in pairs(extHist.daily) do
                    if type(ed) == "table" and ed[1] and ed[1] > 0 then
                        local existing = hist.daily[dayKey]
                        if not existing then
                            hist.daily[dayKey] = { ed[1], ed[2] or ed[1], ed[3] or ed[1], ed[4] or ed[1], ed[5] or 0, ed[6] or 1 }
                        else
                            -- Prefer richer sample count for avg/close while preserving true min/max envelope
                            existing[1] = math.min(existing[1], ed[1])
                            existing[3] = math.max(existing[3], ed[3] or ed[1])
                            if (ed[6] or 1) >= (existing[6] or 1) then
                                existing[2] = ed[2] or existing[2]
                                existing[4] = ed[4] or existing[4]
                                existing[5] = ed[5] or existing[5]
                                existing[6] = ed[6] or existing[6]
                            end
                        end
                    end
                end
            end

            if extHist.lastScan and extHist.lastScan > (hist.lastScan or 0) then
                hist.lastScan = extHist.lastScan
            end

            -- Merge Order-Book Dip Wall (+10% reset wall) if newer
            if type(extHist.wall) == "table" and extHist.wall[1] then
                if not hist.orderBook or (extHist.lastScan or 0) >= (hist.orderBook.updatedAt or 0) then
                    hist.orderBook = {
                        wallQty   = extHist.wall[1] or 0,
                        wallCost  = extHist.wall[2] or 0,
                        nextPrice = extHist.wall[3] or 0,
                        updatedAt = extHist.lastScan or now,
                    }
                end
            end

            local isPriority = self:IsPriorityHistoryItem(idNum, market)
            self:CompactItemHistory(hist, now, isPriority)
            mergedItems = mergedItems + 1
        end
    end

    if isLiveFeed and type(feed.syncedAt) == "number" and feed.syncedAt > 0 then
        market.lastExternalFeedMergedAt = feed.syncedAt
    end

    return mergedItems
end

function DB:GetSettings()
    if not ForeverMarketWatchDB or not ForeverMarketWatchDB.settings then
        self:Init()
    end
    return ForeverMarketWatchDB.settings
end

function DB:SetMarketOverride(marketKey)
    activeMarketOverride = marketKey
end

function DB:GetActiveMarketKey()
    if demoModeActive then
        return "DemoMarket-Preview"
    end
    if activeMarketOverride then
        return activeMarketOverride
    end
    return NS.GetCurrentMarketKey(false)
end

function DB:IsDemoMode()
    return demoModeActive
end

function DB:SetDemoMode(enabled, marketTable)
    demoModeActive = enabled and true or false
    if demoModeActive and marketTable then
        demoMarket = marketTable
    elseif not demoModeActive then
        demoMarket = nil
    end
    NS:FireCallback("DATA_UPDATED", nil, "DEMO_TOGGLE")
end

function DB:GetMarket(marketKey)
    if demoModeActive and demoMarket then
        return demoMarket
    end
    if not ForeverMarketWatchDB or not ForeverMarketWatchDB.markets then
        self:Init()
    end
    local key = marketKey or self:GetActiveMarketKey()
    local market = ForeverMarketWatchDB.markets[key]
    if type(market) ~= "table" then
        market = {
            groups             = GetDefaultGroups(),
            watchlist          = {},
            history            = {},
            investments        = {},
            ledger             = {},
            ledgerNextId       = 1,
            pendingMailMatches = {},
            charGroups         = {},
            charGold           = {},
            charMeta           = {},
            transfers          = {},
            postedDeposits     = {},
            ownedAuctions      = {},
            charInventory      = {},
            pinned             = {},
            pinnedOrder        = {},
            vendorPrices       = {},
            categoryOverrides  = {},
            lastAutoScan       = 0,
            professionsSeeded  = false,
        }
        ForeverMarketWatchDB.markets[key] = market
    end
    if type(market.groups) ~= "table" or #market.groups == 0 then
        market.groups = GetDefaultGroups()
    end
    if type(market.watchlist) ~= "table" then
        market.watchlist = {}
    end
    if type(market.history) ~= "table" then
        market.history = {}
    end
    if type(market.investments) ~= "table" then
        market.investments = {}
    end
    if type(market.ledger) ~= "table" then
        market.ledger = {}
    end
    if type(market.ledgerNextId) ~= "number" or market.ledgerNextId < 1 then
        market.ledgerNextId = (#market.ledger) + 1
    end
    if type(market.pendingMailMatches) ~= "table" then
        market.pendingMailMatches = {}
    end
    if type(market.charGroups) ~= "table" then
        market.charGroups = {}
    end
    if type(market.charGold) ~= "table" then
        market.charGold = {}
    end
    if type(market.charMeta) ~= "table" then
        market.charMeta = {}
    end
    if type(market.transfers) ~= "table" then
        market.transfers = {}
    end
    if type(market.vendorPrices) ~= "table" then
        market.vendorPrices = {}
    end
    if type(market.categoryOverrides) ~= "table" then
        market.categoryOverrides = {}
    end
    if type(market.postedDeposits) ~= "table" then
        market.postedDeposits = {}
    end
    if type(market.ownedAuctions) ~= "table" then
        market.ownedAuctions = {}
    end
    if type(market.charInventory) ~= "table" then
        market.charInventory = {}
    end
    if type(market.pinned) ~= "table" then
        market.pinned = {}
    end
    if type(market.pinnedOrder) ~= "table" then
        market.pinnedOrder = {}
    end
    return market
end

--------------------------------------------------------------------------------
-- Account-Wide Pinned Dashboard Items (Google Finance Style + Drag Order)
--------------------------------------------------------------------------------

function DB:IsPinned(itemID)
    local market = self:GetActiveMarket()
    return market.pinned and market.pinned[itemID] == true
end

function DB:SetPinned(itemID, isPinned)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return false end
    local market = self:GetActiveMarket()
    if type(market.pinnedOrder) ~= "table" then market.pinnedOrder = {} end

    if isPinned then
        market.pinned[itemID] = true
        local found = false
        for i = 1, #market.pinnedOrder do
            if market.pinnedOrder[i] == itemID then
                found = true
                break
            end
        end
        if not found then
            table.insert(market.pinnedOrder, itemID)
        end
    else
        market.pinned[itemID] = nil
        for i = #market.pinnedOrder, 1, -1 do
            if market.pinnedOrder[i] == itemID then
                table.remove(market.pinnedOrder, i)
            end
        end
    end
    NS:FireCallback("DATA_UPDATED", itemID, "PIN_CHANGED")
    return true
end

function DB:TogglePin(itemID)
    local nowPinned = not self:IsPinned(itemID)
    self:SetPinned(itemID, nowPinned)
    return nowPinned
end

-- Returns pinned itemIDs (& active investments unless pinnedOnly=true) in the user's persisted custom drag order.
function DB:GetDashboardPinnedIDs(pinnedOnly)
    local market = self:GetActiveMarket()
    local pinned = market.pinned or {}
    local investments = market.investments or {}
    if type(market.pinnedOrder) ~= "table" then
        market.pinnedOrder = {}
    end

    local eligible = {}
    for itemID, inv in pairs(investments) do
        if inv and inv.qty and inv.qty > 0 then
            eligible[itemID] = true
        end
    end
    for itemID, flag in pairs(pinned) do
        if flag then
            eligible[itemID] = true
        end
    end

    -- Keep existing custom order for still-eligible items
    local list = {}
    local seen = {}
    for i = 1, #market.pinnedOrder do
        local id = market.pinnedOrder[i]
        if eligible[id] and not seen[id] then
            seen[id] = true
            table.insert(list, id)
        end
    end

    -- Append any newly added investments/pins alphabetically
    local extras = {}
    for id in pairs(eligible) do
        if not seen[id] then
            table.insert(extras, id)
        end
    end
    table.sort(extras, function(a, b)
        local wa = market.watchlist and market.watchlist[a]
        local wb = market.watchlist and market.watchlist[b]
        local na = (wa and wa.name) or tostring(a)
        local nb = (wb and wb.name) or tostring(b)
        return na < nb
    end)
    for i = 1, #extras do
        table.insert(list, extras[i])
    end

    market.pinnedOrder = list

    if pinnedOnly then
        local onlyPins = {}
        for i = 1, #list do
            if pinned[list[i]] then
                table.insert(onlyPins, list[i])
            end
        end
        return onlyPins
    end
    return list
end

-- Returns active held investment itemIDs that are NOT explicitly pinned (shown in Dashboard's Holdings sub-tab).
function DB:GetUnpinnedHoldingIDs()
    local full = self:GetDashboardPinnedIDs(false)
    local market = self:GetActiveMarket()
    local pinned = market.pinned or {}
    local investments = market.investments or {}
    local out = {}
    for i = 1, #full do
        local id = full[i]
        local inv = investments[id]
        if not pinned[id] and inv and inv.qty and inv.qty > 0 then
            table.insert(out, id)
        end
    end
    return out
end

function DB:MovePinnedItem(fromItemID, toItemID)
    if not fromItemID or not toItemID or fromItemID == toItemID then
        return false
    end
    local order = self:GetDashboardPinnedIDs()
    local fromIdx, toIdx = nil, nil
    for i = 1, #order do
        if order[i] == fromItemID then fromIdx = i end
        if order[i] == toItemID then toIdx = i end
    end
    if not fromIdx or not toIdx then
        return false
    end

    table.remove(order, fromIdx)
    table.insert(order, toIdx, fromItemID)

    local market = self:GetActiveMarket()
    market.pinnedOrder = order
    NS:FireCallback("DATA_UPDATED", fromItemID, "PIN_REORDERED")
    return true
end

--------------------------------------------------------------------------------
-- Account-Wide Explicit Investment Portfolio (Shared Across All Alts)
--------------------------------------------------------------------------------

function DB:GetInvestment(itemID)
    local market = self:GetActiveMarket()
    return market.investments and market.investments[itemID] or nil
end

function DB:GetAllInvestments()
    local market = self:GetActiveMarket()
    return market.investments or {}
end

-- Read-only helpers returning exact Bag vs Bank counts on the currently logged-in character.
-- Uses GetItemCount(itemID, false) for Bags-only and GetItemCount(itemID, true) for Bags+Bank
-- (WoW returns accurate Bank counts even when the Bank window is closed).
function DB:CountItemBagAndBankOnCurrentCharacter(itemID)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return 0, 0 end
    local bagQty, totalQty = 0, 0
    if C_Item and C_Item.GetItemCount then
        bagQty = tonumber(C_Item.GetItemCount(itemID, false)) or 0
        totalQty = tonumber(C_Item.GetItemCount(itemID, true)) or bagQty
    elseif GetItemCount then
        bagQty = tonumber(GetItemCount(itemID, false)) or 0
        totalQty = tonumber(GetItemCount(itemID, true)) or bagQty
    end
    bagQty = math.max(0, math.floor(bagQty + 0.5))
    totalQty = math.max(bagQty, math.floor(totalQty + 0.5))
    return bagQty, (totalQty - bagQty)
end

-- Backwards-compatible combined Bag + Bank count on the current character.
function DB:CountItemOnCurrentCharacter(itemID)
    local bagQty, bankQty = self:CountItemBagAndBankOnCurrentCharacter(itemID)
    return bagQty + bankQty
end

local function FindCharKeyCaseInsensitive(tbl, charName)
    if type(tbl) ~= "table" or type(charName) ~= "string" or charName == "" then return nil end
    if tbl[charName] ~= nil then return charName end
    local target = charName:lower()
    for k in pairs(tbl) do
        if type(k) == "string" and k:lower() == target then
            return k
        end
    end
    return nil
end

-- Snapshots exact Bag and Bank counts for all tracked investments on the currently logged-in
-- character so alt-filtered views always show each character's real Bag/Bank split.
function DB:SnapshotCurrentCharBagsAndBank(marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    local me = GetPlayerName("")
    if me == "" then return 0 end

    if type(market.charInventory) ~= "table" then
        market.charInventory = {}
    end
    local existingKey = FindCharKeyCaseInsensitive(market.charInventory, me) or me
    local existing = market.charInventory[existingKey]
    local prevMail = (type(existing) == "table" and type(existing.mail) == "table") and existing.mail or {}
    local prevMailTs = (type(existing) == "table" and tonumber(existing.mailUpdatedAt)) or 0

    local bagMap = {}
    local bankMap = {}
    local count = 0
    for itemID in pairs(market.investments or {}) do
        local idNum = tonumber(itemID)
        if idNum and idNum > 0 then
            local bagQty, bankQty = self:CountItemBagAndBankOnCurrentCharacter(idNum)
            if bagQty > 0 then bagMap[idNum] = bagQty end
            if bankQty > 0 then bankMap[idNum] = bankQty end
            if bagQty > 0 or bankQty > 0 then count = count + 1 end
        end
    end

    market.charInventory[existingKey] = {
        bag           = bagMap,
        bank          = bankMap,
        mail          = prevMail,
        updatedAt     = (time and time()) or 0,
        mailUpdatedAt = prevMailTs,
    }
    return count
end

-- Stores exact Mailbox attachment counts captured whenever the player opens their Mailbox.
function DB:UpdateMailInventorySnapshot(mailCounts, character, marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    local ch = (type(character) == "string" and character ~= "") and character or GetPlayerName("")
    if ch == "" then return 0 end

    if type(market.charInventory) ~= "table" then
        market.charInventory = {}
    end
    local key = FindCharKeyCaseInsensitive(market.charInventory, ch) or ch
    local rec = market.charInventory[key]
    if type(rec) ~= "table" then
        rec = { bag = {}, bank = {}, mail = {}, updatedAt = 0, mailUpdatedAt = 0 }
        market.charInventory[key] = rec
    end

    local cleanMail = {}
    local items = 0
    if type(mailCounts) == "table" then
        for id, qty in pairs(mailCounts) do
            local idNum = tonumber(id)
            local qNum = math.max(0, math.floor((tonumber(qty) or 0) + 0.5))
            if idNum and idNum > 0 and qNum > 0 then
                cleanMail[idNum] = qNum
                items = items + 1
            end
        end
    end
    rec.mail = cleanMail
    rec.mailUpdatedAt = (time and time()) or 0
    return items
end

-- Returns exact physical location breakdown (Bag, Bank, AH, Mail) for itemID scoped to charFilter.
-- Uses live WoW API for the currently logged-in character and cached per-alt snapshots for other alts.
function DB:GetPhysicalItemBreakdown(itemID, charFilter, marketOverride)
    itemID = tonumber(itemID)
    local out = {
        bag               = 0,
        bank              = 0,
        ah                = 0,
        mail              = 0,
        total             = 0,
        isCurrentCharLive = false,
        hasUnseenAlt      = false,
        canSyncCurrent    = false,
    }
    if not itemID or itemID <= 0 then return out end

    local market = marketOverride or self:GetActiveMarket()
    local me = (not marketOverride) and GetPlayerName("") or ""
    local meLower = me:lower()
    local filterSet = self:BuildCharacterFilterSet(charFilter)

    local charNames = {}
    local seenLower = {}
    local function AddChar(name)
        if type(name) ~= "string" or name == "" then return end
        local lo = name:lower()
        if filterSet and not filterSet[lo] then return end
        if not seenLower[lo] then
            seenLower[lo] = true
            table.insert(charNames, name)
        end
    end

    if me ~= "" then AddChar(me) end
    local inv = market.investments and market.investments[itemID]
    if type(inv) == "table" and type(inv.byChar) == "table" then
        for ch in pairs(inv.byChar) do AddChar(ch) end
    end
    if type(market.charInventory) == "table" then
        for ch in pairs(market.charInventory) do AddChar(ch) end
    end
    if type(market.ownedAuctions) == "table" then
        for ch in pairs(market.ownedAuctions) do AddChar(ch) end
    end
    if filterSet then
        for lo in pairs(filterSet) do
            if not seenLower[lo] then
                seenLower[lo] = true
                table.insert(charNames, lo)
            end
        end
    end

    local charInv = (type(market.charInventory) == "table") and market.charInventory or {}
    local owned   = (type(market.ownedAuctions) == "table") and market.ownedAuctions or {}

    local function GetOwnedAHCount(chName)
        local oKey = FindCharKeyCaseInsensitive(owned, chName)
        local oRec = oKey and owned[oKey] or nil
        if type(oRec) ~= "table" or type(oRec.list) ~= "table" then return 0 end
        local sum = 0
        for i = 1, #oRec.list do
            local a = oRec.list[i]
            if type(a) == "table" and tonumber(a.itemID) == itemID then
                sum = sum + math.max(1, math.floor((tonumber(a.qty) or 1) + 0.5))
            end
        end
        return sum
    end

    for i = 1, #charNames do
        local ch = charNames[i]
        local lo = ch:lower()
        local isMe = (meLower ~= "" and lo == meLower)
        local cKey = FindCharKeyCaseInsensitive(charInv, ch)
        local cRec = cKey and charInv[cKey] or nil

        if isMe then
            local bagQty, bankQty = self:CountItemBagAndBankOnCurrentCharacter(itemID)
            out.bag = out.bag + bagQty
            out.bank = out.bank + bankQty
            out.isCurrentCharLive = true
            out.canSyncCurrent = true
        else
            if type(cRec) == "table" and (tonumber(cRec.updatedAt) or 0) > 0 then
                out.bag = out.bag + (type(cRec.bag) == "table" and (tonumber(cRec.bag[itemID]) or 0) or 0)
                out.bank = out.bank + (type(cRec.bank) == "table" and (tonumber(cRec.bank[itemID]) or 0) or 0)
            else
                -- Only mark unseen if this alt actually holds tracked stock for this item
                local altTracked = 0
                if type(inv) == "table" and type(inv.byChar) == "table" then
                    local bKey = FindCharKeyCaseInsensitive(inv.byChar, ch)
                    if bKey and type(inv.byChar[bKey]) == "table" then
                        altTracked = inv.byChar[bKey].qty or 0
                    end
                end
                if altTracked > 0 then
                    out.hasUnseenAlt = true
                end
            end
        end

        if type(cRec) == "table" and type(cRec.mail) == "table" then
            out.mail = out.mail + (tonumber(cRec.mail[itemID]) or 0)
        end
        out.ah = out.ah + GetOwnedAHCount(ch)
    end

    out.total = out.bag + out.bank + out.ah + out.mail
    return out
end

function DB:LogInvestmentBuy(itemID, addQty, unitCostCopper, holderAlt, notes, skipLedger)
    itemID = tonumber(itemID)
    local rawQty = tonumber(addQty)
    local rawCost = tonumber(unitCostCopper)
    if not NS.IsFiniteNumber(itemID) or not NS.IsFiniteNumber(rawQty) or not NS.IsFiniteNumber(rawCost) then
        return false, "Enter a valid quantity and unit cost."
    end
    addQty = math.floor(rawQty)
    unitCostCopper = math.floor(rawCost + 0.5)
    if itemID <= 0 or addQty <= 0 or addQty > NS.MAX_QTY or unitCostCopper <= 0 or unitCostCopper > NS.MAX_COPPER then
        return false, "Enter a valid quantity and unit cost."
    end

    local market = self:GetActiveMarket()
    local existing = market.investments[itemID]
    local defaultHolder = GetPlayerName("Alt")
    local cleanHolder = NS.SanitizeText(holderAlt or "", 32)
    local holder = (cleanHolder ~= "") and cleanHolder or nil
    local cleanNotes = NS.SanitizeText(notes or "", 120)
    local liveName, _, liveQual, _, _, _, _, _, _, liveIcon = NS.Compat.GetItemInfo(itemID)
    local now = (time and time()) or 0

    if not existing then
        market.investments[itemID] = {
            qty            = addQty,
            avgCost        = unitCostCopper,
            totalCost      = addQty * unitCostCopper,
            realizedProfit = 0,
            holder         = holder or defaultHolder,
            notes          = cleanNotes,
            name           = liveName,
            icon           = liveIcon,
            quality        = liveQual,
            lastBuyTs      = now,
            updatedAt      = now,
        }
    else
        local newQty = (existing.qty or 0) + addQty
        local newTotal = (existing.totalCost or ((existing.qty or 0) * (existing.avgCost or 0))) + (addQty * unitCostCopper)
        existing.qty       = newQty
        existing.totalCost = newTotal
        existing.avgCost   = (newQty > 0) and math.floor((newTotal / newQty) + 0.5) or unitCostCopper
        if liveName then
            existing.name    = liveName
            existing.icon    = liveIcon or existing.icon
            existing.quality = (liveQual ~= nil) and liveQual or existing.quality
        end
        if holder then
            if existing.holder and existing.holder ~= "" and not existing.holder:find(holder, 1, true) then
                existing.holder = existing.holder .. ", " .. holder
            else
                existing.holder = holder
            end
        end
        if type(notes) == "string" and notes:match("^%s*(.-)%s*$") ~= "" then
            existing.notes = notes:match("^%s*(.-)%s*$")
        end
        existing.lastBuyTs = now
        existing.updatedAt = now
    end

    if not skipLedger then
        self:RecordLedgerBuy(itemID, addQty, addQty * unitCostCopper, {
            character     = holder or defaultHolder,
            source        = "MANUAL",
            ts            = now,
            skipInventory = true,
        })
    else
        NS:FireCallback("DATA_UPDATED", itemID, "INVESTMENT_UPDATED")
    end
    return true, market.investments[itemID]
end

function DB:LogInvestmentSale(itemID, soldQty, unitSaleCopper, skipLedger)
    itemID = tonumber(itemID)
    soldQty = math.floor(tonumber(soldQty) or 0)
    unitSaleCopper = math.floor((tonumber(unitSaleCopper) or 0) + 0.5)
    if not itemID or soldQty <= 0 or unitSaleCopper <= 0 then
        return false, "Enter a valid quantity sold and sale price."
    end

    local market = self:GetActiveMarket()
    local inv = market.investments[itemID]
    if not inv or (inv.qty or 0) <= 0 then
        return false, "No active investment position for this item."
    end

    local actualSold = math.min(soldQty, inv.qty)
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05
    local gross = actualSold * unitSaleCopper
    local ahCut = math.floor((gross * cutRate) + 0.5)
    local netProceeds = gross - ahCut
    local costBasis = actualSold * (inv.avgCost or 0)
    local netProfit = netProceeds - costBasis
    local now = (time and time()) or 0

    inv.qty = inv.qty - actualSold
    inv.totalCost = inv.qty * (inv.avgCost or 0)
    inv.realizedProfit = (inv.realizedProfit or 0) + netProfit
    inv.lastSellTs = now
    inv.updatedAt = now

    if not skipLedger then
        self:RecordLedgerSale(itemID, actualSold, gross, ahCut, {
            source             = "MANUAL",
            ts                 = now,
            skipInventory      = true,
            explicitCostBasis  = costBasis,
            explicitMatchedQty = actualSold,
        })
    else
        NS:FireCallback("DATA_UPDATED", itemID, "INVESTMENT_UPDATED")
    end
    return true, netProfit, inv
end

local function RebuildInvHolderString(inv)
    if type(inv) ~= "table" or type(inv.byChar) ~= "table" then return end
    local names = {}
    for ch, cd in pairs(inv.byChar) do
        if type(cd) == "table" and (cd.qty or 0) > 0 then
            table.insert(names, ch)
        end
    end
    table.sort(names)
    if #names > 0 then
        inv.holder = table.concat(names, ", ")
    end
end

function DB:RefreshAllCharGoldInvValues(marketOverride)
    local market = marketOverride or self:GetActiveMarket()
    if type(market) ~= "table" or type(market.charGold) ~= "table" then return end
    local now = (time and time()) or 0
    for ch, rec in pairs(market.charGold) do
        if type(rec) == "table" then
            local iv = self:GetCharacterInventoryNetValue(ch, market)
            rec.invValue = iv
            if type(rec.history) == "table" and #rec.history > 0 then
                local last = rec.history[#rec.history]
                if type(last) == "table" and last[1] and math.abs(now - last[1]) < 600 then
                    last[3] = iv
                end
            end
        end
    end
end

function DB:ClearInvestment(itemID)
    local market = self:GetActiveMarket()
    if market.investments and market.investments[itemID] then
        market.investments[itemID] = nil
        self:RefreshAllCharGoldInvValues(market)
        NS:FireCallback("DATA_UPDATED", itemID, "INVESTMENT_CLEARED")
        return true
    end
    return false
end

function DB:UpdateInvestmentPosition(itemID, newQty, newAvgCost)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return false end
    local market = self:GetActiveMarket()
    local inv = market.investments and market.investments[itemID]
    if not inv then return false end

    local q = math.max(0, math.floor((tonumber(newQty) or 0) + 0.5))
    local avg = (newAvgCost and newAvgCost > 0) and math.floor(newAvgCost + 0.5) or (inv.avgCost or 0)
    inv.qty = q
    inv.avgCost = avg
    inv.totalCost = q * avg
    inv.updatedAt = (time and time()) or 0

    -- Keep per-character byChar splits synchronized so Net Worth updates accurately
    if type(inv.byChar) == "table" then
        if q == 0 then
            for _, cb in pairs(inv.byChar) do
                if type(cb) == "table" then
                    cb.qty = 0
                    cb.totalCost = 0
                    cb.avgCost = avg
                end
            end
        else
            local sumCharQty = 0
            local activeChars = {}
            for ch, cb in pairs(inv.byChar) do
                if type(cb) == "table" and (cb.qty or 0) > 0 then
                    sumCharQty = sumCharQty + cb.qty
                    table.insert(activeChars, ch)
                end
            end
            table.sort(activeChars)
            if sumCharQty > 0 and #activeChars > 0 then
                local assigned = 0
                for i = 1, #activeChars do
                    local ch = activeChars[i]
                    local cb = inv.byChar[ch]
                    local share
                    if i == #activeChars then
                        share = math.max(0, q - assigned)
                    else
                        share = math.floor((cb.qty / sumCharQty) * q + 0.5)
                        share = math.min(share, math.max(0, q - assigned))
                    end
                    assigned = assigned + share
                    cb.qty = share
                    cb.avgCost = avg
                    cb.totalCost = share * avg
                end
            else
                local me = GetPlayerName("Alt")
                local cb = inv.byChar[me] or { realizedProfit = 0 }
                cb.qty = q
                cb.avgCost = avg
                cb.totalCost = q * avg
                inv.byChar[me] = cb
            end
        end
        RebuildInvHolderString(inv)
    end

    self:RefreshAllCharGoldInvValues(market)
    NS:FireCallback("DATA_UPDATED", itemID, "INVESTMENT_UPDATED")
    return true
end

-- Moves tracked inventory quantity and proportional cost basis between two same-realm alts
-- when items are mailed via SendMail (prevents stale per-alt Net Worth attribution).
function DB:TransferInvestmentBetweenChars(itemID, qty, fromChar, toChar, marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    itemID = tonumber(itemID)
    qty = math.max(0, math.floor((tonumber(qty) or 0) + 0.5))
    if not itemID or itemID <= 0 or qty <= 0 then return 0 end
    if type(fromChar) ~= "string" or fromChar == "" or type(toChar) ~= "string" or toChar == "" then return 0 end
    if fromChar:lower() == toChar:lower() then return 0 end

    local market = marketOverride or self:GetActiveMarket()
    local inv = market.investments and market.investments[itemID]
    if type(inv) ~= "table" or (inv.qty or 0) <= 0 then return 0 end

    if type(inv.byChar) ~= "table" then
        inv.byChar = {
            [fromChar] = {
                qty            = inv.qty or 0,
                avgCost        = inv.avgCost or 0,
                totalCost      = inv.totalCost or ((inv.qty or 0) * (inv.avgCost or 0)),
                realizedProfit = inv.realizedProfit or 0,
            },
        }
    end

    local fromKey = nil
    local toKey = nil
    local fromLower = fromChar:lower()
    local toLower = toChar:lower()
    for ch in pairs(inv.byChar) do
        if ch:lower() == fromLower then fromKey = ch end
        if ch:lower() == toLower then toKey = ch end
    end

    local fromData = fromKey and inv.byChar[fromKey] or nil
    if not fromData or (fromData.qty or 0) <= 0 then return 0 end

    local take = math.min(qty, fromData.qty)
    if take <= 0 then return 0 end

    local unitCost = (fromData.qty > 0 and fromData.totalCost and fromData.totalCost > 0)
        and (fromData.totalCost / fromData.qty)
        or (fromData.avgCost or inv.avgCost or 0)
    local movedCost = math.floor((take * unitCost) + 0.5)
    if take == fromData.qty and fromData.totalCost then
        movedCost = fromData.totalCost
    end

    fromData.qty = fromData.qty - take
    fromData.totalCost = math.max(0, (fromData.totalCost or 0) - movedCost)
    if fromData.qty > 0 then
        fromData.avgCost = math.floor((fromData.totalCost / fromData.qty) + 0.5)
    else
        fromData.totalCost = 0
    end

    toKey = toKey or toChar
    local toData = inv.byChar[toKey]
    if not toData then
        toData = { qty = 0, avgCost = 0, totalCost = 0, realizedProfit = 0 }
        inv.byChar[toKey] = toData
    end
    toData.qty = (toData.qty or 0) + take
    toData.totalCost = (toData.totalCost or 0) + movedCost
    toData.avgCost = (toData.qty > 0) and math.floor((toData.totalCost / toData.qty) + 0.5) or 0

    inv.updatedAt = (time and time()) or 0
    RebuildInvHolderString(inv)
    self:RefreshAllCharGoldInvValues(market)
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", itemID, "INVESTMENT_UPDATED")
    end
    return take
end

-- Reconciles any legacy drift where inv.qty / inv.totalCost != sum(inv.byChar)
-- or where inv.holder lists an alt with 0 remaining stock (e.g. pre-byChar manual buys).
function DB:ReconcileInvestmentByCharDrift(marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    if type(market) ~= "table" or type(market.investments) ~= "table" then return 0 end

    local fixed = 0
    for _, inv in pairs(market.investments) do
        if type(inv) == "table" and type(inv.byChar) == "table" then
            local hasCharEntries = false
            local sumQty, sumCost = 0, 0
            for _, cb in pairs(inv.byChar) do
                if type(cb) == "table" then
                    hasCharEntries = true
                    local q = math.max(0, math.floor((tonumber(cb.qty) or 0) + 0.5))
                    cb.qty = q
                    if q > 0 then
                        local c = math.max(0, math.floor((tonumber(cb.totalCost) or (q * (cb.avgCost or inv.avgCost or 0))) + 0.5))
                        cb.totalCost = c
                        sumQty = sumQty + q
                        sumCost = sumCost + c
                    else
                        cb.totalCost = 0
                    end
                end
            end

            if hasCharEntries then
                local prevHolder = inv.holder or ""
                local qtyDiff = (inv.qty or 0) ~= sumQty
                local costDiff = math.abs((inv.totalCost or 0) - sumCost) > math.max(2, sumQty)
                if qtyDiff or costDiff then
                    inv.qty = sumQty
                    inv.totalCost = math.floor(sumCost + 0.5)
                    if sumQty > 0 then
                        inv.avgCost = math.floor((inv.totalCost / sumQty) + 0.5)
                    end
                    if type(inv.byCategory) == "table" then
                        local sh = inv.byCategory.SHUFFLE
                        local shQty = (type(sh) == "table" and math.min(sumQty, math.max(0, math.floor((sh.qty or 0) + 0.5)))) or 0
                        local flQty = math.max(0, sumQty - shQty)
                        local shCost = (shQty > 0 and type(sh) == "table") and math.min(inv.totalCost, math.max(0, math.floor((sh.totalCost or (shQty * (sh.avgCost or inv.avgCost or 0))) + 0.5))) or 0
                        local flCost = math.max(0, inv.totalCost - shCost)
                        inv.byCategory.SHUFFLE = {
                            qty       = shQty,
                            totalCost = shCost,
                            avgCost   = (shQty > 0) and math.floor((shCost / shQty) + 0.5) or (type(sh) == "table" and sh.avgCost or 0),
                        }
                        inv.byCategory.FLIP = {
                            qty       = flQty,
                            totalCost = flCost,
                            avgCost   = (flQty > 0) and math.floor((flCost / flQty) + 0.5) or (inv.avgCost or 0),
                        }
                    end
                    fixed = fixed + 1
                end
                RebuildInvHolderString(inv)
                if not qtyDiff and not costDiff and (inv.holder or "") ~= prevHolder then
                    fixed = fixed + 1
                end
            end
        end
    end

    if fixed > 0 then
        self:RefreshAllCharGoldInvValues(market)
    end
    return fixed
end

-- Trims tracked inventory on the specified character (default: logged-in character) down to
-- what is physically present in Bags + Bank (even when Bank is closed!) + Active AH + Cached Mail.
-- Optional singleItemID restricts the sync to a single item row (1-click per-row Audit Fix).
function DB:SyncStockWithBagsAndAH(character, marketOverride, physicalOverride, singleItemID)
    if demoModeActive and not marketOverride then
        return { trimmedItems = 0, trimmedUnits = 0, trimmedValue = 0 }
    end
    local market = marketOverride or self:GetActiveMarket()
    local ch = (type(character) == "string" and character ~= "") and character or GetPlayerName("")
    if ch == "" then
        return { trimmedItems = 0, trimmedUnits = 0, trimmedValue = 0 }
    end
    local onlyID = tonumber(singleItemID)

    local actualCounts = {}
    if type(physicalOverride) == "table" then
        for id, cnt in pairs(physicalOverride) do
            actualCounts[tonumber(id)] = math.max(0, math.floor(tonumber(cnt) or 0))
        end
    else
        -- Refresh snapshot so Bank counts are always captured accurately (even with Bank closed!)
        if not marketOverride then
            self:SnapshotCurrentCharBagsAndBank(market)
        end

        local charInv = (type(market.charInventory) == "table") and market.charInventory or {}
        local cKey = FindCharKeyCaseInsensitive(charInv, ch)
        local cRec = cKey and charInv[cKey] or nil
        local me = (not marketOverride) and GetPlayerName("") or ""
        local isCurrentChar = (me ~= "" and me:lower() == ch:lower())

        -- 1. Bags + Bank (via GetItemCount(id, true) for current char, or cached charInventory) + Cached Mail
        for itemID in pairs(market.investments or {}) do
            if not onlyID or itemID == onlyID then
                local bagQty, bankQty = 0, 0
                if isCurrentChar then
                    bagQty, bankQty = self:CountItemBagAndBankOnCurrentCharacter(itemID)
                elseif type(cRec) == "table" then
                    bagQty = (type(cRec.bag) == "table" and tonumber(cRec.bag[itemID])) or 0
                    bankQty = (type(cRec.bank) == "table" and tonumber(cRec.bank[itemID])) or 0
                end
                local mailQty = (type(cRec) == "table" and type(cRec.mail) == "table" and tonumber(cRec.mail[itemID])) or 0
                local sum = bagQty + bankQty + mailQty
                if sum > 0 then
                    actualCounts[itemID] = sum
                end
            end
        end

        -- 2. Add Active Owned Auctions on this character
        local owned = market.ownedAuctions
        if type(owned) == "table" then
            local chLower = ch:lower()
            for oCh, oRec in pairs(owned) do
                if type(oCh) == "string" and oCh:lower() == chLower and type(oRec) == "table" and type(oRec.list) == "table" then
                    for i = 1, #oRec.list do
                        local a = oRec.list[i]
                        if type(a) == "table" and a.itemID and a.itemID > 0 and (not onlyID or a.itemID == onlyID) then
                            actualCounts[a.itemID] = (actualCounts[a.itemID] or 0) + math.max(1, tonumber(a.qty) or 1)
                        end
                    end
                end
            end
        end
    end

    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05
    local chLower = ch:lower()
    local trimmedItems = 0
    local trimmedUnits = 0
    local trimmedValue = 0
    local toDelete = {}

    for itemID, inv in pairs(market.investments or {}) do
        if (not onlyID or itemID == onlyID) and type(inv) == "table" and type(inv.byChar) == "table" then
            local matchedKey = nil
            for cName in pairs(inv.byChar) do
                if cName:lower() == chLower then
                    matchedKey = cName
                    break
                end
            end
            local cb = matchedKey and inv.byChar[matchedKey] or nil
            if cb and (cb.qty or 0) > 0 then
                local realQty = actualCounts[itemID] or 0
                if cb.qty > realQty then
                    local diff = cb.qty - realQty
                    local unitCost = (cb.qty > 0 and cb.totalCost and cb.totalCost > 0)
                        and (cb.totalCost / cb.qty)
                        or (cb.avgCost or inv.avgCost or 0)
                    local hist = market.history and market.history[itemID] or nil
                    local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                    local estUnit = (latest and latest.min and latest.min > 0)
                        and math.floor((latest.min * (1 - cutRate)) + 0.5)
                        or math.floor(unitCost + 0.5)

                    cb.qty = realQty
                    cb.totalCost = math.floor((realQty * unitCost) + 0.5)
                    if realQty == 0 then cb.totalCost = 0 end

                    -- Recompute aggregate inv.qty & inv.totalCost from all chars
                    local newTotQty, newTotCost = 0, 0
                    for _, other in pairs(inv.byChar) do
                        if type(other) == "table" and (other.qty or 0) > 0 then
                            newTotQty = newTotQty + other.qty
                            newTotCost = newTotCost + (other.totalCost or (other.qty * (other.avgCost or inv.avgCost or 0)))
                        end
                    end
                    inv.qty = newTotQty
                    inv.totalCost = math.floor(newTotCost + 0.5)
                    if newTotQty > 0 then
                        inv.avgCost = math.floor((inv.totalCost / newTotQty) + 0.5)
                    end
                    -- Keep byCategory lots aligned with new aggregate qty
                    if type(inv.byCategory) == "table" then
                        local sh = inv.byCategory.SHUFFLE
                        local fm = inv.byCategory.FARMED
                        local shQty = (type(sh) == "table" and math.min(newTotQty, math.max(0, math.floor((sh.qty or 0) + 0.5)))) or 0
                        local remAfterSh = math.max(0, newTotQty - shQty)
                        local fmQty = (type(fm) == "table" and math.min(remAfterSh, math.max(0, math.floor((fm.qty or 0) + 0.5)))) or 0
                        local flQty = math.max(0, remAfterSh - fmQty)
                        if inv.totalCost == 0 and newTotQty > 0 and flQty > 0 and (type(fm) == "table" or inv.source == "FARMED") then
                            fmQty = fmQty + flQty
                            flQty = 0
                        end
                        local shCost = (shQty > 0 and type(sh) == "table") and math.min(inv.totalCost, math.max(0, math.floor((sh.totalCost or (shQty * (sh.avgCost or inv.avgCost or 0))) + 0.5))) or 0
                        local flCost = math.max(0, inv.totalCost - shCost)
                        inv.byCategory.SHUFFLE = {
                            qty       = shQty,
                            totalCost = shCost,
                            avgCost   = (shQty > 0) and math.floor((shCost / shQty) + 0.5) or (type(sh) == "table" and sh.avgCost or 0),
                        }
                        inv.byCategory.FLIP = {
                            qty       = flQty,
                            totalCost = flCost,
                            avgCost   = (flQty > 0) and math.floor((flCost / flQty) + 0.5) or (inv.avgCost or 0),
                        }
                        inv.byCategory.FARMED = {
                            qty       = fmQty,
                            totalCost = 0,
                            avgCost   = 0,
                        }
                    end
                    inv.updatedAt = (time and time()) or 0
                    RebuildInvHolderString(inv)

                    if inv.qty == 0 and (inv.realizedProfit or 0) == 0 then
                        table.insert(toDelete, itemID)
                    end

                    trimmedItems = trimmedItems + 1
                    trimmedUnits = trimmedUnits + diff
                    trimmedValue = trimmedValue + (diff * estUnit)
                end
            end
        end
    end

    for i = 1, #toDelete do
        market.investments[toDelete[i]] = nil
    end

    if trimmedItems > 0 then
        self:RefreshAllCharGoldInvValues(market)
        if not marketOverride then
            NS:FireCallback("DATA_UPDATED", onlyID, "INVESTMENT_UPDATED")
        end
    end

    return {
        trimmedItems = trimmedItems,
        trimmedUnits = trimmedUnits,
        trimmedValue = trimmedValue,
    }
end

-- Helper: returns true when itemID is a tradeable auctionable commodity (Trade Goods, Gems,
-- Reagents, or curated stackable Profession/Raid consumables — never soulbound/grey/gear).
local function IsImportableFarmedCommodity(itemID, classIDOverride, qualityOverride, maxStackOverride)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 or itemID == 6948 then return false end -- skip Hearthstone

    local quality = qualityOverride
    local maxStack = maxStackOverride
    local classID = classIDOverride

    if classID == nil and C_Item and C_Item.GetItemInfoInstant then
        local _, _, _, _, _, instClassID = C_Item.GetItemInfoInstant(itemID)
        classID = instClassID
    end
    if quality == nil or maxStack == nil or classID == nil then
        local _, _, q, _, _, _, _, st, _, _, _, cID = NS.Compat.GetItemInfo(itemID)
        if quality == nil then quality = q end
        if maxStack == nil then maxStack = st end
        if classID == nil then classID = cID end
    end

    if quality ~= nil and quality == 0 then
        return false -- Never import poor/grey vendor trash
    end
    if classID == 12 then
        return false -- Never import quest items
    end
    if classID == 7 or classID == 3 or classID == 5 then
        return true -- Trade Goods (herbs, ores, bars, stone, gems, essences, leather, cloth), Gems, Reagents
    end
    local isCurated = (NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[itemID] ~= nil)
        or (NS.Arbitrage and NS.Arbitrage.BY_PRODUCT and NS.Arbitrage.BY_PRODUCT[itemID] ~= nil)
    if isCurated and (maxStack == nil or maxStack > 1) and (classID == nil or classID == 0) then
        return true -- Curated stackable raid consumables / potions / elixirs / food
    end
    return false
end

-- Imports untracked farmed trade goods & commodities from the current character's Bags
-- (plus any untracked active AH listings on this character) into Inventory with 0c (Farmed)
-- cost basis so Advisor can provide market-timing SELL NOW / LADDER / HOLD recommendations
-- without distorting Flip cost basis or Ledger expenses.
function DB:ImportFarmedFromBags(opts)
    opts = type(opts) == "table" and opts or {}
    if demoModeActive and not opts.marketOverride then
        return { importedItems = 0, importedUnits = 0, skippedTracked = 0, items = {} }
    end

    local market = opts.marketOverride or self:GetActiveMarket()
    local me = (type(opts.character) == "string" and opts.character ~= "") and opts.character or GetPlayerName("")
    if me == "" then
        return { importedItems = 0, importedUnits = 0, skippedTracked = 0, items = {} }
    end

    local candidateQty = {}
    local candidateMeta = {}

    if type(opts.bagItemsOverride) == "table" then
        for id, rec in pairs(opts.bagItemsOverride) do
            local idNum = tonumber(id)
            if idNum and idNum > 0 then
                local qty, isBound, classID, quality, maxStack, name, icon
                if type(rec) == "table" then
                    qty      = math.floor((tonumber(rec.qty) or 0) + 0.5)
                    isBound  = rec.isBound == true
                    classID  = rec.classID
                    quality  = rec.quality
                    maxStack = rec.maxStack
                    name     = rec.name
                    icon     = rec.icon
                else
                    qty = math.floor((tonumber(rec) or 0) + 0.5)
                end
                if qty > 0 and not isBound and IsImportableFarmedCommodity(idNum, classID, quality, maxStack) then
                    candidateQty[idNum] = (candidateQty[idNum] or 0) + qty
                    candidateMeta[idNum] = { name = name, icon = icon, quality = quality }
                end
            end
        end
    else
        local maxBag = NUM_BAG_SLOTS or 4
        for bag = 0, maxBag do
            local numSlots = (C_Container and C_Container.GetContainerNumSlots and C_Container.GetContainerNumSlots(bag))
                or (GetContainerNumSlots and GetContainerNumSlots(bag))
                or 0
            for slot = 1, numSlots do
                local itemID, stack, isBound, icon, quality = nil, 0, false, nil, nil
                if C_Container and C_Container.GetContainerItemInfo then
                    local info = C_Container.GetContainerItemInfo(bag, slot)
                    if type(info) == "table" and info.itemID and info.itemID > 0 then
                        itemID  = info.itemID
                        stack   = math.max(1, math.floor((tonumber(info.stackCount) or 1) + 0.5))
                        isBound = (info.isBound == true)
                        icon    = info.iconFileID
                        quality = info.quality
                    end
                elseif GetContainerItemInfo then
                    local tex, cnt, _, q, _, _, link, _, _, id = GetContainerItemInfo(bag, slot)
                    itemID = tonumber(id) or (link and NS.Compat and NS.Compat.ParseItemID(link))
                    if itemID and itemID > 0 then
                        stack   = math.max(1, math.floor((tonumber(cnt) or 1) + 0.5))
                        icon    = tex
                        quality = q
                    end
                end

                if itemID and itemID > 0 and not isBound and C_Item and C_Item.IsBound and ItemLocation and ItemLocation.CreateFromBagAndSlot then
                    local okB, bnd = pcall(function()
                        local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
                        return loc and C_Item.IsBound(loc)
                    end)
                    if okB and bnd then
                        isBound = true
                    end
                end

                if itemID and itemID > 0 and stack > 0 and not isBound and IsImportableFarmedCommodity(itemID, nil, quality, nil) then
                    candidateQty[itemID] = (candidateQty[itemID] or 0) + stack
                    if not candidateMeta[itemID] then
                        candidateMeta[itemID] = { icon = icon, quality = quality }
                    end
                end
            end
        end
    end

    -- Also include untracked trade goods currently listed on AH by this character (when cached)
    if opts.includeOwnedAH ~= false then
        local owned = market.ownedAuctions
        local oKey = type(owned) == "table" and FindCharKeyCaseInsensitive(owned, me) or nil
        local oRec = oKey and owned[oKey] or nil
        if type(oRec) == "table" and type(oRec.list) == "table" then
            for i = 1, #oRec.list do
                local a = oRec.list[i]
                local idNum = type(a) == "table" and tonumber(a.itemID) or nil
                local q = type(a) == "table" and math.max(1, math.floor((tonumber(a.qty) or 1) + 0.5)) or 0
                if idNum and idNum > 0 and q > 0 and IsImportableFarmedCommodity(idNum, nil, a.quality, nil) then
                    candidateQty[idNum] = (candidateQty[idNum] or 0) + q
                    if not candidateMeta[idNum] then
                        candidateMeta[idNum] = { name = a.name, icon = a.icon, quality = a.quality }
                    end
                end
            end
        end
    end

    if type(market.investments) ~= "table" then
        market.investments = {}
    end

    local now = (time and time()) or 0
    local importedItems = 0
    local importedUnits = 0
    local skippedTracked = 0
    local importedList = {}

    for itemID, physQty in pairs(candidateQty) do
        local inv = market.investments[itemID]
        local charTracked = 0
        local charKey = me
        if type(inv) == "table" then
            if type(inv.byChar) == "table" then
                local existingCKey = FindCharKeyCaseInsensitive(inv.byChar, me)
                if existingCKey and type(inv.byChar[existingCKey]) == "table" then
                    charKey = existingCKey
                    charTracked = math.max(0, math.floor((tonumber(inv.byChar[existingCKey].qty) or 0) + 0.5))
                end
            elseif (inv.qty or 0) > 0 and type(inv.holder) == "string" and inv.holder:lower():find(me:lower(), 1, true) then
                charTracked = math.max(0, math.floor((tonumber(inv.qty) or 0) + 0.5))
            end
        end

        local delta = physQty - charTracked
        if delta > 0 then
            local meta = candidateMeta[itemID] or {}
            local liveName, _, liveQual, _, _, _, _, _, _, liveIcon = NS.Compat.GetItemInfo(itemID)
            local hist = market.history and market.history[itemID] or nil
            local cat = NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[itemID] or nil
            local resolvedName = liveName or meta.name or (hist and hist.name) or (cat and cat[2]) or ("Item #" .. tostring(itemID))
            local resolvedIcon = liveIcon or meta.icon or (hist and hist.icon) or NS.Compat.GetItemIconByID(itemID) or 134400
            local resolvedQual = (liveQual ~= nil) and liveQual
                or (meta.quality ~= nil and meta.quality)
                or (hist and hist.quality)
                or (cat and cat[4])
                or 1

            if not inv then
                inv = {
                    qty            = delta,
                    avgCost        = 0,
                    totalCost      = 0,
                    realizedProfit = 0,
                    source         = "FARMED",
                    holder         = me,
                    name           = resolvedName,
                    icon           = resolvedIcon,
                    quality        = resolvedQual,
                    lastBuyTs      = now,
                    updatedAt      = now,
                    byChar         = {
                        [me] = {
                            qty            = delta,
                            avgCost        = 0,
                            totalCost      = 0,
                            realizedProfit = 0,
                        },
                    },
                    byCategory     = {
                        FLIP    = { qty = 0, totalCost = 0, avgCost = 0 },
                        SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 },
                        FARMED  = { qty = delta, totalCost = 0, avgCost = 0 },
                    },
                }
                market.investments[itemID] = inv
            else
                local cats = EnsureInvCategories(inv)
                if type(inv.byChar) ~= "table" then
                    inv.byChar = {}
                    if (inv.qty or 0) > 0 then
                        local oldHolder = (type(inv.holder) == "string" and inv.holder ~= "") and inv.holder or me
                        inv.byChar[oldHolder] = {
                            qty            = inv.qty or 0,
                            avgCost        = inv.avgCost or 0,
                            totalCost      = inv.totalCost or ((inv.qty or 0) * (inv.avgCost or 0)),
                            realizedProfit = inv.realizedProfit or 0,
                        }
                    end
                end
                local cb = inv.byChar[charKey]
                if type(cb) ~= "table" then
                    cb = { qty = 0, avgCost = 0, totalCost = 0, realizedProfit = 0 }
                    inv.byChar[charKey] = cb
                end
                cb.qty = (cb.qty or 0) + delta
                cb.totalCost = cb.totalCost or 0
                cb.avgCost = (cb.qty > 0 and cb.totalCost > 0) and math.floor((cb.totalCost / cb.qty) + 0.5) or 0

                inv.qty = (inv.qty or 0) + delta
                inv.totalCost = inv.totalCost or 0
                inv.avgCost = (inv.qty > 0 and inv.totalCost > 0) and math.floor((inv.totalCost / inv.qty) + 0.5) or 0
                if inv.totalCost == 0 then
                    inv.source = "FARMED"
                end
                if cats and cats.FARMED then
                    cats.FARMED.qty = (cats.FARMED.qty or 0) + delta
                    cats.FARMED.totalCost = 0
                    cats.FARMED.avgCost = 0
                end
                inv.name = resolvedName
                inv.icon = resolvedIcon
                inv.quality = resolvedQual
                inv.updatedAt = now
                RebuildInvHolderString(inv)
            end

            importedItems = importedItems + 1
            importedUnits = importedUnits + delta
            table.insert(importedList, { itemID = itemID, name = resolvedName, qty = delta })
        else
            skippedTracked = skippedTracked + 1
        end
    end

    if importedItems > 0 then
        if not opts.marketOverride then
            self:SnapshotCurrentCharBagsAndBank(market)
        end
        self:RefreshAllCharGoldInvValues(market)
        if not opts.marketOverride then
            NS:FireCallback("DATA_UPDATED", nil, "INVESTMENT_UPDATED")
        end
    end

    table.sort(importedList, function(a, b) return (a.qty or 0) > (b.qty or 0) end)
    return {
        importedItems  = importedItems,
        importedUnits  = importedUnits,
        skippedTracked = skippedTracked,
        items          = importedList,
    }
end

--------------------------------------------------------------------------------
-- Character & Character-Group Filtering (Account-Wide / Per-Alt / Custom Groups)
--------------------------------------------------------------------------------

function DB:GetCharacterGroups()
    local market = self:GetActiveMarket()
    if type(market.charGroups) ~= "table" then
        market.charGroups = {}
    end
    return market.charGroups
end

function DB:SaveCharacterGroup(groupName, membersMap)
    if type(groupName) ~= "string" then return false, "Enter a group name." end
    local clean = NS.SanitizeText(groupName, 32)
    if clean == "" then return false, "Enter a group name." end

    local cleanMembers = {}
    local count = 0
    if type(membersMap) == "table" then
        for charName, flag in pairs(membersMap) do
            if flag and type(charName) == "string" and charName ~= "" then
                cleanMembers[charName] = true
                count = count + 1
            end
        end
    end
    if count == 0 then
        return false, "Select at least one character for this group."
    end

    local groups = self:GetCharacterGroups()
    groups[clean] = cleanMembers
    NS:FireCallback("DATA_UPDATED", nil, "CHAR_GROUPS_UPDATED")
    return true
end

function DB:DeleteCharacterGroup(groupName)
    local groups = self:GetCharacterGroups()
    if groups[groupName] then
        groups[groupName] = nil
        NS:FireCallback("DATA_UPDATED", nil, "CHAR_GROUPS_UPDATED")
        return true
    end
    return false
end

function DB:GetKnownCharacters()
    local market = self:GetActiveMarket()
    local seen = {}
    local list = {}

    local function AddChar(name)
        if type(name) ~= "string" then return end
        local c = name:match("^%s*(.-)%s*$")
        if c ~= "" and c ~= "Alt" and not seen[c] then
            seen[c] = true
            table.insert(list, c)
        end
    end

    AddChar(GetPlayerName(""))

    if type(market.ledger) == "table" then
        for i = 1, #market.ledger do
            AddChar(market.ledger[i].character)
        end
    end

    if type(market.investments) == "table" then
        for _, inv in pairs(market.investments) do
            if type(inv) == "table" then
                if type(inv.byChar) == "table" then
                    for ch in pairs(inv.byChar) do AddChar(ch) end
                end
                if type(inv.holder) == "string" and inv.holder ~= "" then
                    for part in inv.holder:gmatch("[^,]+") do
                        AddChar(part)
                    end
                end
            end
        end
    end

    if type(market.charGroups) == "table" then
        for _, members in pairs(market.charGroups) do
            if type(members) == "table" then
                for ch, flag in pairs(members) do
                    if flag then AddChar(ch) end
                end
            end
        end
    end

    if type(market.charGold) == "table" then
        for ch in pairs(market.charGold) do
            AddChar(ch)
        end
    end
    if type(market.charMeta) == "table" then
        for ch in pairs(market.charMeta) do
            AddChar(ch)
        end
    end

    table.sort(list, function(a, b) return a:lower() < b:lower() end)
    return list
end

function DB:IsKnownCharacter(name)
    if type(name) ~= "string" then return false end
    local q = name:match("^%s*(.-)%s*$"):gsub("%-.*$", ""):lower()
    if q == "" then return false end
    local chars = self:GetKnownCharacters()
    for i = 1, #chars do
        if chars[i]:lower() == q then
            return true, chars[i]
        end
    end
    return false, nil
end

function DB:BuildCharacterFilterSet(charFilter)
    if type(charFilter) ~= "string" or charFilter == "" or charFilter == "ALL" then
        return nil
    end

    if charFilter:sub(1, 5) == "CHAR:" then
        local ch = charFilter:sub(6)
        if ch ~= "" then
            return { [ch:lower()] = true }
        end
        return nil
    elseif charFilter:sub(1, 6) == "GROUP:" then
        local gName = charFilter:sub(7)
        local groups = self:GetCharacterGroups()
        local members = groups[gName]
        if type(members) == "table" then
            local set = {}
            local any = false
            for ch, flag in pairs(members) do
                if flag and type(ch) == "string" and ch ~= "" then
                    set[ch:lower()] = true
                    any = true
                end
            end
            if any then return set end
        end
        return {} -- Group exists/deleted with 0 members -> matches nothing
    end

    -- Allow passing raw character name directly
    return { [charFilter:lower()] = true }
end

function DB:MatchesCharacterFilter(charName, filterSet)
    if not filterSet then return true end
    if type(charName) ~= "string" or charName == "" then return false end
    return filterSet[charName:lower()] == true
end

function DB:GetCharacterFilterOptions()
    local opts = {
        { value = "ALL", label = "All Characters" },
    }
    local groups = self:GetCharacterGroups()
    local gNames = {}
    for gName in pairs(groups) do
        table.insert(gNames, gName)
    end
    table.sort(gNames, function(a, b) return a:lower() < b:lower() end)
    for i = 1, #gNames do
        table.insert(opts, { value = "GROUP:" .. gNames[i], label = "[Grp] " .. gNames[i] })
    end

    local chars = self:GetKnownCharacters()
    for i = 1, #chars do
        table.insert(opts, { value = "CHAR:" .. chars[i], label = chars[i] })
    end
    return opts
end

-- Returns an investment position filtered by character or character group (nil if no match)
function DB:GetInvestmentView(itemID, charFilter)
    local inv = self:GetInvestment(itemID)
    if type(inv) ~= "table" then return nil end

    local filterSet = self:BuildCharacterFilterSet(charFilter)
    if not filterSet then
        return inv
    end

    if type(inv.byChar) == "table" then
        local qty, totalCost, realized = 0, 0, 0
        local holders = {}
        local matchedAny = false
        for ch, cd in pairs(inv.byChar) do
            if filterSet[ch:lower()] then
                matchedAny = true
                qty = qty + (cd.qty or 0)
                totalCost = totalCost + (cd.totalCost or ((cd.qty or 0) * (cd.avgCost or 0)))
                realized = realized + (cd.realizedProfit or 0)
                if (cd.qty or 0) > 0 or (cd.realizedProfit or 0) ~= 0 then
                    table.insert(holders, ch)
                end
            end
        end
        if not matchedAny then return nil end
        table.sort(holders)
        local avgCost = (qty > 0) and math.floor((totalCost / qty) + 0.5) or (inv.avgCost or 0)
        return {
            qty            = qty,
            avgCost        = avgCost,
            totalCost      = totalCost,
            realizedProfit = realized,
            source         = (qty > 0 and totalCost == 0) and "FARMED" or inv.source,
            holder         = (#holders > 0) and table.concat(holders, ", ") or (inv.holder or "Alt"),
            name           = inv.name,
            icon           = inv.icon,
            quality        = inv.quality,
            updatedAt      = inv.updatedAt,
        }
    end

    -- Fallback for legacy pre-Ledger investments without byChar
    if type(inv.holder) == "string" and inv.holder ~= "" then
        for part in inv.holder:gmatch("[^,]+") do
            local clean = part:match("^%s*(.-)%s*$")
            if clean ~= "" and filterSet[clean:lower()] then
                return inv
            end
        end
    end
    return nil
end

function DB:GetPortfolioSummary(charFilter)
    local market = self:GetActiveMarket()
    local investments = market.investments or {}
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05

    local activePositions = 0
    local totalUnits = 0
    local totalInvested = 0
    local estNetValue = 0
    local realizedProfit = 0

    for itemID in pairs(investments) do
        local inv = self:GetInvestmentView(itemID, charFilter)
        if inv then
            realizedProfit = realizedProfit + (inv.realizedProfit or 0)
            if inv.qty and inv.qty > 0 then
                activePositions = activePositions + 1
                totalUnits = totalUnits + inv.qty
                local cost = inv.totalCost or (inv.qty * (inv.avgCost or 0))
                totalInvested = totalInvested + cost

                local hist = market.history and market.history[itemID] or nil
                local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                if latest and latest.min and latest.min > 0 then
                    estNetValue = estNetValue + math.floor((inv.qty * latest.min) * (1 - cutRate) + 0.5)
                else
                    estNetValue = estNetValue + cost
                end
            end
        end
    end

    return {
        activePositions = activePositions,
        totalUnits      = totalUnits,
        totalInvested   = totalInvested,
        estNetValue     = estNetValue,
        unrealizedPnL   = estNetValue - totalInvested,
        realizedProfit  = realizedProfit,
    }
end

--------------------------------------------------------------------------------
-- Per-Character Gold Balance & TSM-Style Gold History Tracking
--------------------------------------------------------------------------------

local GOLD_MERGE_WINDOW       = 300        -- Merge rapid balance changes within 5 minutes
local GOLD_INTRADAY_KEEP_SECS = 14 * 86400 -- Keep intraday points for 14 days, then 1 point/day
local GOLD_MAX_POINTS         = 1200

local function CompactGoldHistory(history, now)
    if type(history) ~= "table" or #history <= 2 then return end
    local intradayCutoff = (now or 0) - GOLD_INTRADAY_KEEP_SECS
    local dailyLast = {}
    local dailyOrder = {}
    local recent = {}

    for i = 1, #history do
        local pt = history[i]
        if type(pt) == "table" and pt[1] and pt[2] ~= nil then
            if pt[1] < intradayCutoff then
                local dk = NS.DayKeyFromTimestamp(pt[1])
                if not dailyLast[dk] then
                    table.insert(dailyOrder, dk)
                end
                dailyLast[dk] = pt
            else
                table.insert(recent, pt)
            end
        end
    end

    table.sort(dailyOrder)
    local out = {}
    for i = 1, #dailyOrder do
        table.insert(out, dailyLast[dailyOrder[i]])
    end
    for i = 1, #recent do
        table.insert(out, recent[i])
    end

    while #out > GOLD_MAX_POINTS do
        table.remove(out, 1)
    end

    for i = 1, #out do history[i] = out[i] end
    for i = #out + 1, #history do history[i] = nil end
end

function DB:GetCharacterInventoryNetValue(character, marketOverride)
    if type(character) ~= "string" or character == "" then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    local investments = market.investments or {}
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05
    local target = character:lower()
    local total = 0

    for itemID, inv in pairs(investments) do
        if type(inv) == "table" then
            local qty, cost = 0, 0
            if type(inv.byChar) == "table" then
                for ch, cd in pairs(inv.byChar) do
                    if ch:lower() == target and (cd.qty or 0) > 0 then
                        qty = qty + cd.qty
                        cost = cost + (cd.totalCost or (cd.qty * (cd.avgCost or inv.avgCost or 0)))
                    end
                end
            elseif (inv.qty or 0) > 0 and type(inv.holder) == "string" then
                local single = inv.holder:match("^%s*([^,]+)%s*$")
                if single and single:lower() == target then
                    qty = inv.qty
                    cost = inv.totalCost or (qty * (inv.avgCost or 0))
                end
            end

            if qty > 0 then
                local hist = market.history and market.history[itemID] or nil
                local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                if latest and latest.min and latest.min > 0 then
                    total = total + math.floor((qty * latest.min) * (1 - cutRate) + 0.5)
                else
                    total = total + cost
                end
            end
        end
    end

    return total
end

function DB:RecordCharacterGold(copper, character, ts, silent, marketOverride, invValueOverride)
    if demoModeActive and not marketOverride then return false end
    copper = math.max(0, math.floor((tonumber(copper) or 0) + 0.5))
    local ch = (type(character) == "string" and character:match("^%s*(.-)%s*$") ~= "")
        and character:match("^%s*(.-)%s*$")
        or GetPlayerName("")
    if type(ch) ~= "string" or ch == "" then return false end

    local market = marketOverride or self:GetActiveMarket()
    if type(market.charGold) ~= "table" then market.charGold = {} end

    local now = ts or (time and time()) or 0
    local invVal = (invValueOverride ~= nil)
        and math.max(0, math.floor((tonumber(invValueOverride) or 0) + 0.5))
        or self:GetCharacterInventoryNetValue(ch, market)

    local rec = market.charGold[ch]
    local changed = false

    if type(rec) ~= "table" then
        rec = {
            current   = copper,
            invValue  = invVal,
            updatedAt = now,
            history   = { { now, copper, invVal } },
        }
        market.charGold[ch] = rec
        changed = true
    else
        if type(rec.history) ~= "table" then rec.history = {} end
        changed = (rec.current ~= copper) or ((rec.invValue or 0) ~= invVal)
        rec.current = copper
        rec.invValue = invVal
        rec.updatedAt = now

        local h = rec.history
        local n = #h
        if n == 0 then
            h[1] = { now, copper, invVal }
        else
            local last = h[n]
            if last and math.abs(now - (last[1] or 0)) < GOLD_MERGE_WINDOW then
                last[1] = math.max(last[1] or now, now)
                last[2] = copper
                last[3] = invVal
            elseif n >= 2
                and h[n][2] == copper and h[n - 1][2] == copper
                and (h[n][3] or 0) == invVal and (h[n - 1][3] or 0) == invVal
            then
                -- Collapse redundant flat points while preserving exact inflection corners
                last[1] = math.max(last[1] or now, now)
            else
                table.insert(h, { now, copper, invVal })
                if #h > 300 and (#h % 25 == 0) then
                    CompactGoldHistory(h, now)
                end
            end
        end
    end

    if changed and not silent then
        NS:FireCallback("DATA_UPDATED", nil, "GOLD_UPDATED")
    end
    return true
end

-- Removes fake 0c gold snapshots previously recorded during PLAYER_LOGOUT (where WoW's
-- GetMoney() returns 0) and restores rec.current from the last valid non-zero balance.
function DB:CleanGoldLogoutZeros(marketOverride)
    local market = marketOverride or self:GetActiveMarket()
    if type(market) ~= "table" or type(market.charGold) ~= "table" then
        return 0, 0
    end

    local removedCount = 0
    local restoredChars = 0

    for _, rec in pairs(market.charGold) do
        if type(rec) == "table" and type(rec.history) == "table" and #rec.history > 0 then
            local h = rec.history
            local n = #h
            local drop = {}

            local i = 1
            while i <= n do
                local pt = h[i]
                local val = (type(pt) == "table") and (tonumber(pt[2]) or 0) or 0
                if val == 0 then
                    local runStart = i
                    while i <= n and type(h[i]) == "table" and (tonumber(h[i][2]) or 0) == 0 do
                        i = i + 1
                    end
                    local runEnd = i - 1
                    local runLen = runEnd - runStart + 1
                    local prevVal = (runStart > 1 and type(h[runStart - 1]) == "table") and (tonumber(h[runStart - 1][2]) or 0) or 0
                    local nextVal = (runEnd < n and type(h[runEnd + 1]) == "table") and (tonumber(h[runEnd + 1][2]) or 0) or 0

                    local isBracketedSpike = (prevVal >= 100 and nextVal >= 100 and runLen <= 2)
                    local isTrailingLogoutZero = (runEnd == n and prevVal >= 100 and runLen == 1)

                    if isBracketedSpike or isTrailingLogoutZero then
                        for k = runStart, runEnd do
                            drop[k] = true
                            removedCount = removedCount + 1
                        end
                    end
                else
                    i = i + 1
                end
            end

            if next(drop) ~= nil then
                local kept = {}
                for k = 1, n do
                    if not drop[k] then
                        table.insert(kept, h[k])
                    end
                end
                rec.history = kept

                local lastKept = kept[#kept]
                if lastKept and (tonumber(rec.current) or 0) == 0 and (tonumber(lastKept[2]) or 0) > 0 then
                    rec.current = math.floor((tonumber(lastKept[2]) or 0) + 0.5)
                    restoredChars = restoredChars + 1
                end
            end
        end
    end

    if (removedCount > 0 or restoredChars > 0) and not marketOverride then
        NS:FireCallback("DATA_UPDATED", nil, "GOLD_UPDATED")
    end
    return removedCount, restoredChars
end

-- Aggregates per-character liquid gold + Net Worth (Liquid + Active Inventory Est. Value)
-- using exact Step-Carry-Forward (LOCF) so multi-character & Character-Group totals stay smooth.
function DB:GetGoldHistorySummary(opts)
    opts = opts or {}
    local market = opts.marketOverride or self:GetActiveMarket()
    local charGold = (type(market.charGold) == "table") and market.charGold or {}
    local filterSet = self:BuildCharacterFilterSet(opts.charFilter)
    local now = opts.nowTs or (time and time()) or 0

    local cutoff = 0
    if opts.days == 1 then
        if date then
            local d = date("*t", now)
            cutoff = now - ((d.hour * 3600) + (d.min * 60) + d.sec)
        else
            cutoff = now - 86400
        end
    elseif opts.days and opts.days > 1 then
        cutoff = now - (opts.days * 86400)
    end

    local matched = {}
    local chars = {}
    local currentTotal = 0
    local liveInvSumFromChars = 0

    for ch, rec in pairs(charGold) do
        if type(rec) == "table" and self:MatchesCharacterFilter(ch, filterSet) then
            local cur = math.max(0, math.floor((tonumber(rec.current) or 0) + 0.5))
            local chInv = self:GetCharacterInventoryNetValue(ch, market)
            if chInv == 0 and rec.invValue and rec.invValue > 0 and opts.marketOverride then
                chInv = math.floor(rec.invValue + 0.5)
            end
            currentTotal = currentTotal + cur
            liveInvSumFromChars = liveInvSumFromChars + chInv
            table.insert(chars, {
                name      = ch,
                copper    = cur,
                invValue  = chInv,
                netWorth  = cur + chInv,
                updatedAt = rec.updatedAt or 0,
            })

            local hist = {}
            if type(rec.history) == "table" and #rec.history > 0 then
                for i = 1, #rec.history do
                    local pt = rec.history[i]
                    if type(pt) == "table" and pt[1] and pt[2] ~= nil then
                        local liq = math.max(0, math.floor((tonumber(pt[2]) or 0) + 0.5))
                        local iv = math.max(0, math.floor((tonumber(pt[3]) or 0) + 0.5))
                        table.insert(hist, { pt[1], liq, iv })
                    end
                end
                table.sort(hist, function(a, b) return a[1] < b[1] end)
            else
                hist[1] = { rec.updatedAt or now, cur, chInv }
            end
            table.insert(matched, { name = ch, current = cur, invValue = chInv, updatedAt = rec.updatedAt or now, history = hist })
        end
    end

    table.sort(chars, function(a, b)
        if a.copper ~= b.copper then return a.copper > b.copper end
        return a.name:lower() < b.name:lower()
    end)

    -- Live filtered inventory value (includes pre-Ledger investments cleanly)
    local currentInvValue = liveInvSumFromChars
    if not opts.marketOverride then
        local port = self:GetPortfolioSummary(opts.charFilter)
        if port and port.estNetValue then
            currentInvValue = math.max(currentInvValue, port.estNetValue)
        end
    end
    local currentNetWorth = currentTotal + currentInvValue

    -- Collect union of timestamps inside [cutoff, now] plus carry-forward anchor at cutoff
    local tsSet = {}
    local tsList = {}
    local anyBeforeCutoff = false
    local maxRecordedTs = 0

    for i = 1, #matched do
        local h = matched[i].history
        for j = 1, #h do
            local t = h[j][1]
            if t > maxRecordedTs then maxRecordedTs = t end
            if cutoff > 0 and t <= cutoff then
                anyBeforeCutoff = true
            elseif t >= cutoff and not tsSet[t] then
                tsSet[t] = true
                table.insert(tsList, t)
            end
        end
    end

    if cutoff > 0 and anyBeforeCutoff and not tsSet[cutoff] then
        tsSet[cutoff] = true
        table.insert(tsList, cutoff)
    end

    if #matched > 0 and now > maxRecordedTs and not tsSet[now] then
        tsSet[now] = true
        table.insert(tsList, now)
    end

    table.sort(tsList)

    -- Step-carry-forward evaluation across all matching characters
    local pointers = {}
    for i = 1, #matched do pointers[i] = 0 end

    local points = {}
    local minCopper, maxCopper = nil, nil
    local minNetWorth, maxNetWorth = nil, nil

    for ti = 1, #tsList do
        local t = tsList[ti]
        local sumLiq = 0
        local sumInv = 0
        local contributing = 0
        for ci = 1, #matched do
            local h = matched[ci].history
            local p = pointers[ci]
            while p < #h and h[p + 1][1] <= t do
                p = p + 1
            end
            pointers[ci] = p
            if p > 0 then
                sumLiq = sumLiq + h[p][2]
                sumInv = sumInv + (h[p][3] or 0)
                contributing = contributing + 1
            end
        end

        if t == now and #matched > 0 then
            sumLiq = currentTotal
            sumInv = currentInvValue
            contributing = #matched
        end

        if contributing > 0 then
            local nw = sumLiq + sumInv
            table.insert(points, { ts = t, copper = sumLiq, invValue = sumInv, netWorth = nw })
            if not minCopper or sumLiq < minCopper then minCopper = sumLiq end
            if not maxCopper or sumLiq > maxCopper then maxCopper = sumLiq end
            if not minNetWorth or nw < minNetWorth then minNetWorth = nw end
            if not maxNetWorth or nw > maxNetWorth then maxNetWorth = nw end
        end
    end

    if #points == 0 and #matched > 0 then
        points[1] = { ts = now, copper = currentTotal, invValue = currentInvValue, netWorth = currentNetWorth }
        minCopper, maxCopper = currentTotal, currentTotal
        minNetWorth, maxNetWorth = currentNetWorth, currentNetWorth
    end

    local startTotal = (#points > 0) and points[1].copper or currentTotal
    local periodDelta = currentTotal - startTotal
    local periodPct = (startTotal > 0) and ((periodDelta / startTotal) * 100) or nil

    local startNetWorth = (#points > 0) and points[1].netWorth or currentNetWorth
    local netWorthDelta = currentNetWorth - startNetWorth
    local netWorthPct = (startNetWorth > 0) and ((netWorthDelta / startNetWorth) * 100) or nil

    return {
        currentTotal    = currentTotal,
        currentInvValue = currentInvValue,
        currentNetWorth = currentNetWorth,
        startTotal      = startTotal,
        periodDelta     = periodDelta,
        periodPct       = periodPct,
        startNetWorth   = startNetWorth,
        netWorthDelta   = netWorthDelta,
        netWorthPct     = netWorthPct,
        minCopper       = minCopper or 0,
        maxCopper       = maxCopper or 0,
        minNetWorth     = minNetWorth or (minCopper or 0),
        maxNetWorth     = maxNetWorth or (maxCopper or 0),
        charCount       = #chars,
        chars           = chars,
        points          = points,
    }
end

--------------------------------------------------------------------------------
-- Seed Capital & Alt-to-Alt Gold Transfer Tracking
--------------------------------------------------------------------------------

function DB:GetCharacterSeedCapital(charName, marketOverride)
    if type(charName) ~= "string" or charName == "" then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    local meta = market.charMeta and market.charMeta[charName]
    return (meta and tonumber(meta.seedCapital)) or 0
end

function DB:SetCharacterSeedCapital(charName, copper, marketOverride)
    if type(charName) ~= "string" then return false end
    local clean = charName:match("^%s*(.-)%s*$")
    if clean == "" then return false end
    local amt = math.max(0, math.floor((tonumber(copper) or 0) + 0.5))

    local market = marketOverride or self:GetActiveMarket()
    if type(market.charMeta) ~= "table" then market.charMeta = {} end
    if type(market.charMeta[clean]) ~= "table" then
        market.charMeta[clean] = { seedCapital = 0, transfersIn = 0, transfersOut = 0 }
    end
    market.charMeta[clean].seedCapital = amt
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", nil, "SEED_UPDATED")
    end
    return true
end

function DB:RecordGoldTransfer(fromChar, toChar, amountCopper, ts, silent, marketOverride)
    if demoModeActive and not marketOverride then return false end
    local amt = math.floor((tonumber(amountCopper) or 0) + 0.5)
    if amt <= 0 then return false end
    local fClean = (type(fromChar) == "string") and fromChar:match("^%s*(.-)%s*$"):gsub("%-.*$", "") or ""
    local tClean = (type(toChar) == "string") and toChar:match("^%s*(.-)%s*$"):gsub("%-.*$", "") or ""
    if fClean == "" or tClean == "" or fClean:lower() == tClean:lower() then return false end

    local market = marketOverride or self:GetActiveMarket()
    if type(market.transfers) ~= "table" then market.transfers = {} end
    if type(market.charMeta) ~= "table" then market.charMeta = {} end

    local now = ts or (time and time()) or 0

    -- Deduplicate SendMail + Mailbox Pickup of the same transfer within 15 minutes
    for i = #market.transfers, math.max(1, #market.transfers - 20), -1 do
        local tr = market.transfers[i]
        if tr
            and tr.fromChar and tr.fromChar:lower() == fClean:lower()
            and tr.toChar and tr.toChar:lower() == tClean:lower()
            and tr.amount == amt
            and math.abs(now - (tr.ts or 0)) <= 900
        then
            return false, tr
        end
    end

    if type(market.charMeta[fClean]) ~= "table" then
        market.charMeta[fClean] = { seedCapital = 0, transfersIn = 0, transfersOut = 0 }
    end
    if type(market.charMeta[tClean]) ~= "table" then
        market.charMeta[tClean] = { seedCapital = 0, transfersIn = 0, transfersOut = 0 }
    end

    market.charMeta[fClean].transfersOut = (market.charMeta[fClean].transfersOut or 0) + amt
    market.charMeta[tClean].transfersIn  = (market.charMeta[tClean].transfersIn or 0) + amt

    local rec = {
        ts       = now,
        fromChar = fClean,
        toChar   = tClean,
        amount   = amt,
    }
    table.insert(market.transfers, rec)
    if #market.transfers > 500 then
        table.remove(market.transfers, 1)
    end

    if not silent and not marketOverride then
        NS:FireCallback("DATA_UPDATED", nil, "TRANSFER_RECORDED")
    end
    return true, rec
end

function DB:GetTransfers(limit, marketOverride)
    local market = marketOverride or self:GetActiveMarket()
    local list = (type(market.transfers) == "table") and market.transfers or {}
    local out = {}
    local maxN = limit or 20
    for i = #list, math.max(1, #list - maxN + 1), -1 do
        table.insert(out, list[i])
    end
    return out
end

function DB:GetFilteredSeedSummary(charFilter, marketOverride)
    local market = marketOverride or self:GetActiveMarket()
    local charMeta = (type(market.charMeta) == "table") and market.charMeta or {}
    local filterSet = self:BuildCharacterFilterSet(charFilter)

    local explicitSeed = 0
    local transfersIn = 0
    local transfersOut = 0

    for ch, meta in pairs(charMeta) do
        if type(meta) == "table" and self:MatchesCharacterFilter(ch, filterSet) then
            explicitSeed = explicitSeed + (tonumber(meta.seedCapital) or 0)
            transfersIn  = transfersIn + (tonumber(meta.transfersIn) or 0)
            transfersOut = transfersOut + (tonumber(meta.transfersOut) or 0)
        end
    end

    local netTransfers = transfersIn - transfersOut
    local effectiveSeed = (explicitSeed > 0) and explicitSeed or math.max(0, netTransfers)

    return {
        explicitSeed  = explicitSeed,
        transfersIn   = transfersIn,
        transfersOut  = transfersOut,
        netTransfers  = netTransfers,
        effectiveSeed = effectiveSeed,
    }
end

--------------------------------------------------------------------------------
-- Posted Auction Deposits & Owned Auctions Undercut Cache
--------------------------------------------------------------------------------

function DB:AddPostedDeposit(itemID, qty, depositCopper, character, ts, marketOverride)
    if demoModeActive and not marketOverride then return end
    itemID = tonumber(itemID)
    local dep = math.floor((tonumber(depositCopper) or 0) + 0.5)
    if not itemID or itemID <= 0 or dep <= 0 then return end

    local market = marketOverride or self:GetActiveMarket()
    if type(market.postedDeposits) ~= "table" then market.postedDeposits = {} end
    if type(market.postedDeposits[itemID]) ~= "table" then market.postedDeposits[itemID] = {} end

    local list = market.postedDeposits[itemID]
    local now = ts or (time and time()) or 0
    for i = #list, 1, -1 do
        if (now - (list[i].ts or 0)) > (96 * 3600) then
            table.remove(list, i)
        end
    end

    table.insert(list, {
        qty     = math.max(1, math.floor((tonumber(qty) or 1) + 0.5)),
        deposit = dep,
        char    = character or GetPlayerName("Alt"),
        ts      = now,
    })
end

function DB:ConsumePostedDeposit(itemID, qty, character, marketOverride)
    if demoModeActive and not marketOverride then return 0 end
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return 0 end

    local market = marketOverride or self:GetActiveMarket()
    local list = market.postedDeposits and market.postedDeposits[itemID]
    if type(list) ~= "table" or #list == 0 then return 0 end

    local targetQty = math.max(1, math.floor((tonumber(qty) or 1) + 0.5))
    local chLower = (type(character) == "string" and character ~= "") and character:lower() or nil

    -- 1. Prefer exact char + exact qty match
    for i = 1, #list do
        local p = list[i]
        if (not chLower or (p.char and p.char:lower() == chLower)) and p.qty == targetQty then
            table.remove(list, i)
            return p.deposit or 0
        end
    end
    -- 2. Next prefer exact char match (prorating if partial expiry/sale)
    for i = 1, #list do
        local p = list[i]
        if not chLower or (p.char and p.char:lower() == chLower) then
            if targetQty >= (p.qty or 1) then
                table.remove(list, i)
                return p.deposit or 0
            else
                local portion = math.max(1, math.floor(((p.deposit or 0) * (targetQty / p.qty)) + 0.5))
                p.qty = p.qty - targetQty
                p.deposit = math.max(0, (p.deposit or 0) - portion)
                return portion
            end
        end
    end
    return 0
end

function DB:SetOwnedAuctions(character, list, ts, marketOverride)
    if demoModeActive and not marketOverride then return end
    local ch = (type(character) == "string" and character ~= "") and character or GetPlayerName("")
    if type(ch) ~= "string" or ch == "" then return end

    local market = marketOverride or self:GetActiveMarket()
    if type(market.ownedAuctions) ~= "table" then market.ownedAuctions = {} end

    market.ownedAuctions[ch] = {
        updatedAt = ts or (time and time()) or 0,
        list      = type(list) == "table" and list or {},
    }
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", nil, "OWNED_AUCTIONS_UPDATED")
    end
end

function DB:GetOwnedAuctionsView(charFilter, marketOverride)
    local market = marketOverride or self:GetActiveMarket()
    local owned = (type(market.ownedAuctions) == "table") and market.ownedAuctions or {}
    local filterSet = self:BuildCharacterFilterSet(charFilter)
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05
    local playerName = GetPlayerName("")

    local out = {}
    local undercutCount = 0
    local belowCostCount = 0
    local totalListedValue = 0
    local latestScanTs = 0

    for ch, bucket in pairs(owned) do
        if type(bucket) == "table" and self:MatchesCharacterFilter(ch, filterSet) then
            if (bucket.updatedAt or 0) > latestScanTs then
                latestScanTs = bucket.updatedAt or 0
            end
            local list = bucket.list or {}
            for i = 1, #list do
                local a = list[i]
                local itemID = tonumber(a.itemID)
                local qty = math.max(1, tonumber(a.qty) or 1)
                local unitPrice = tonumber(a.unitPrice) or 0
                local totalBuyout = tonumber(a.totalBuyout) or (unitPrice * qty)

                local hist = (itemID and market.history) and market.history[itemID] or nil
                local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                local mktMin = (latest and latest.min and latest.min > 0) and latest.min or nil

                local inv = itemID and market.investments and market.investments[itemID] or nil
                local avgCost = (inv and inv.avgCost and inv.avgCost > 0) and inv.avgCost or 0
                local breakEven = (avgCost > 0) and math.ceil(avgCost / (1 - cutRate)) or 0

                local status = "NO_DATA"
                local undercutBy = 0
                if mktMin and unitPrice > 0 then
                    if mktMin < unitPrice then
                        status = "UNDERCUT"
                        undercutBy = unitPrice - mktMin
                        undercutCount = undercutCount + 1
                    else
                        status = "LOWEST"
                    end
                end

                local belowBreakEven = (breakEven > 0 and mktMin ~= nil and mktMin < breakEven)
                if belowBreakEven then
                    belowCostCount = belowCostCount + 1
                end

                totalListedValue = totalListedValue + totalBuyout

                table.insert(out, {
                    auctionID       = a.auctionID,
                    itemID          = itemID,
                    name            = a.name or (itemID and ("Item #" .. tostring(itemID)) or "Unknown Item"),
                    icon            = a.icon or (itemID and NS.Compat.GetItemIconByID(itemID)) or 134400,
                    quality         = a.quality or 1,
                    qty             = qty,
                    unitPrice       = unitPrice,
                    totalBuyout     = totalBuyout,
                    mktMin          = mktMin,
                    avgCost         = avgCost,
                    breakEven       = breakEven,
                    status          = status,
                    undercutBy      = undercutBy,
                    belowBreakEven  = belowBreakEven,
                    timeLeftSeconds = a.timeLeftSeconds,
                    character       = ch,
                    isCurrentChar   = (playerName ~= "" and ch:lower() == playerName:lower()),
                })
            end
        end
    end

    table.sort(out, function(a, b)
        local ra = (a.status == "UNDERCUT" and 1) or (a.status == "LOWEST" and 2) or 3
        local rb = (b.status == "UNDERCUT" and 1) or (b.status == "LOWEST" and 2) or 3
        if ra ~= rb then return ra < rb end
        return (a.totalBuyout or 0) > (b.totalBuyout or 0)
    end)

    return out, {
        totalAuctions    = #out,
        undercutCount    = undercutCount,
        belowCostCount   = belowCostCount,
        totalListedValue = totalListedValue,
        latestScanTs     = latestScanTs,
    }
end

--------------------------------------------------------------------------------
-- Auto-Populated AH Ledger & Cost-Basis Accounting (Account-Wide)
--------------------------------------------------------------------------------

local MAX_LEDGER_ENTRIES = 2500

function DB:ResolveItemIDByName(itemName)
    if type(itemName) ~= "string" then return nil end
    local q = itemName:lower():match("^%s*(.-)%s*$")
    if q == "" then return nil end

    local market = self:GetActiveMarket()

    -- 1. Check active inventory/investments first (highest probability for sales)
    if market.investments then
        for itemID, inv in pairs(market.investments) do
            if inv and inv.name and inv.name:lower() == q then
                return itemID
            end
        end
    end

    -- 2. Check watchlist
    if market.watchlist then
        for itemID, entry in pairs(market.watchlist) do
            if entry and entry.name and entry.name:lower() == q then
                return itemID
            end
        end
    end

    -- 3. Check built-in profession catalog
    if NS.Catalog and NS.Catalog.ITEMS then
        for i = 1, #NS.Catalog.ITEMS do
            local spec = NS.Catalog.ITEMS[i]
            if spec[2] and spec[2]:lower() == q then
                return spec[1]
            end
        end
    end

    -- 4. Check AH price history cache
    if market.history then
        for itemID, hist in pairs(market.history) do
            if hist and hist.name and hist.name:lower() == q then
                return itemID
            end
        end
    end

    -- 5. Ask WoW item cache directly
    local _, link = NS.Compat.GetItemInfo(itemName)
    if link then
        local parsed = NS.Compat.ParseItemID(link)
        if parsed and parsed > 0 then
            return parsed
        end
    end
    local instantID = NS.Compat.GetItemInfoInstant(itemName)
    if instantID and instantID > 0 then
        return instantID
    end

    return nil
end

local function ResolveLedgerItemMeta(market, itemID, meta)
    meta = meta or {}
    local liveName, _, liveQual, _, _, _, _, _, _, liveIcon
    if itemID and itemID > 0 then
        liveName, _, liveQual, _, _, _, _, _, _, liveIcon = NS.Compat.GetItemInfo(itemID)
        if not liveName then
            NS.Compat.RequestLoadItemDataByID(itemID)
        end
    end

    local watch = (itemID and market.watchlist) and market.watchlist[itemID] or nil
    local hist  = (itemID and market.history) and market.history[itemID] or nil
    local cat   = (itemID and NS.Catalog and NS.Catalog.BY_ID) and NS.Catalog.BY_ID[itemID] or nil

    local name = liveName or meta.name or (watch and watch.name) or (hist and hist.name) or (cat and cat[2]) or (itemID and ("Item #" .. tostring(itemID)) or "Unknown Item")
    local icon = liveIcon or meta.icon or (watch and watch.icon) or (hist and hist.icon) or (itemID and NS.Compat.GetItemIconByID(itemID)) or 134400
    local quality = (liveQual ~= nil) and liveQual
        or (meta.quality ~= nil and meta.quality)
        or (watch and watch.quality)
        or (hist and hist.quality)
        or (cat and cat[4])
        or 1

    return name, icon, quality
end

local function EnsureInvCategories(inv)
    if type(inv) ~= "table" then return nil end
    if type(inv.byCategory) ~= "table" then
        local q = math.max(0, math.floor((tonumber(inv.qty) or 0) + 0.5))
        local c = math.max(0, math.floor((tonumber(inv.totalCost) or (q * (inv.avgCost or 0))) + 0.5))
        local avg = (q > 0) and math.floor((c / q) + 0.5) or (inv.avgCost or 0)
        local isShuf = (inv.source == "SHUFFLE" or inv.source == "CRAFT")
        local isFarmed = (inv.source == "FARMED") or (q > 0 and c == 0 and (inv.avgCost or 0) == 0)
        inv.byCategory = {
            FLIP    = { qty = (isShuf or isFarmed) and 0 or q, totalCost = (isShuf or isFarmed) and 0 or c, avgCost = (isShuf or isFarmed) and 0 or avg },
            SHUFFLE = { qty = isShuf and q or 0, totalCost = isShuf and c or 0, avgCost = isShuf and avg or 0 },
            FARMED  = { qty = (isFarmed and not isShuf) and q or 0, totalCost = 0, avgCost = 0 },
        }
    else
        if type(inv.byCategory.FLIP) ~= "table" then
            inv.byCategory.FLIP = { qty = 0, totalCost = 0, avgCost = 0 }
        end
        if type(inv.byCategory.SHUFFLE) ~= "table" then
            inv.byCategory.SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 }
        end
        if type(inv.byCategory.FARMED) ~= "table" then
            inv.byCategory.FARMED = { qty = 0, totalCost = 0, avgCost = 0 }
        end
    end
    return inv.byCategory
end

function DB:RecordVendorPrice(itemID, unitCopper, marketOverride)
    if demoModeActive and not marketOverride then return false end
    itemID = tonumber(itemID)
    unitCopper = math.floor((tonumber(unitCopper) or 0) + 0.5)
    if not itemID or itemID <= 0 or unitCopper <= 0 or unitCopper > NS.MAX_COPPER then return false end
    local market = marketOverride or self:GetActiveMarket()
    if type(market.vendorPrices) ~= "table" then market.vendorPrices = {} end
    market.vendorPrices[itemID] = unitCopper
    return true
end

function DB:GetVendorPrice(itemID, marketOverride)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return 0 end
    local market = marketOverride or self:GetActiveMarket()
    if type(market.vendorPrices) == "table" and market.vendorPrices[itemID] and market.vendorPrices[itemID] > 0 then
        return market.vendorPrices[itemID]
    end
    if NS.Arbitrage and NS.Arbitrage.GetVendorUnitPrice then
        local vp = NS.Arbitrage:GetVendorUnitPrice(itemID)
        if vp and vp > 0 then return vp end
    end
    return 0
end

function DB:SetItemCategoryOverride(itemID, category, marketOverride)
    if demoModeActive and not marketOverride then return false end
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return false end
    local market = marketOverride or self:GetActiveMarket()
    if type(market.categoryOverrides) ~= "table" then market.categoryOverrides = {} end
    if category == "FLIP" or category == "SHUFFLE" or category == "FARMED" then
        market.categoryOverrides[itemID] = category
    else
        market.categoryOverrides[itemID] = nil
    end
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", itemID, "CATEGORY_UPDATED")
    end
    return true
end

function DB:GetItemCategoryOverride(itemID, marketOverride)
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return nil end
    local market = marketOverride or self:GetActiveMarket()
    if type(market.categoryOverrides) == "table" then
        return market.categoryOverrides[itemID]
    end
    return nil
end

function DB:SetLedgerEntryCategory(entryId, category, marketOverride)
    if demoModeActive and not marketOverride then return false end
    local market = marketOverride or self:GetActiveMarket()
    local ledger = market and market.ledger
    if type(ledger) ~= "table" then return false end
    for i = #ledger, 1, -1 do
        local e = ledger[i]
        if e and e.id == entryId then
            if category == "FLIP" or category == "SHUFFLE" or category == "FARMED" then
                e.categoryOverride = category
            else
                e.categoryOverride = nil
            end
            if not marketOverride then
                NS:FireCallback("DATA_UPDATED", e.itemID, "CATEGORY_UPDATED")
            end
            return true
        end
    end
    return false
end

function DB:RecordLedgerBuy(itemID, qty, totalCostCopper, meta)
    if demoModeActive then return false, "Demo mode active" end
    meta = meta or {}
    itemID = tonumber(itemID)
    qty = math.floor((tonumber(qty) or 0) + 0.5)
    totalCostCopper = math.floor((tonumber(totalCostCopper) or 0) + 0.5)
    if qty <= 0 or totalCostCopper <= 0 then
        return false, "Invalid quantity or purchase cost."
    end

    local market = self:GetActiveMarket()
    local now = meta.ts or (time and time()) or 0
    local character = meta.character or GetPlayerName("Alt")
    local unitPrice = math.max(1, math.floor((totalCostCopper / qty) + 0.5))
    local name, icon, quality = ResolveLedgerItemMeta(market, itemID, meta)

    -- Auto-update Inventory (weighted average cost basis + per-character breakdown)
    if itemID and itemID > 0 and not meta.skipInventory then
        local existing = market.investments[itemID]
        if not existing then
            market.investments[itemID] = {
                qty            = qty,
                avgCost        = unitPrice,
                totalCost      = totalCostCopper,
                realizedProfit = 0,
                holder         = character,
                byChar         = {
                    [character] = {
                        qty            = qty,
                        avgCost        = unitPrice,
                        totalCost      = totalCostCopper,
                        realizedProfit = 0,
                    },
                },
                byCategory     = {
                    FLIP    = { qty = qty, totalCost = totalCostCopper, avgCost = unitPrice },
                    SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 },
                },
                name           = name,
                icon           = icon,
                quality        = quality,
                notes          = "",
                source         = meta.source or "AH",
                lastBuyTs      = now,
                updatedAt      = now,
            }
        else
            local prevQty = existing.qty or 0
            local prevTotal = existing.totalCost or (prevQty * (existing.avgCost or 0))
            local newQty = prevQty + qty
            local newTotal = prevTotal + totalCostCopper
            existing.qty       = newQty
            existing.totalCost = newTotal
            existing.avgCost   = (newQty > 0) and math.floor((newTotal / newQty) + 0.5) or unitPrice
            existing.name      = name
            existing.icon      = icon
            existing.quality   = quality
            if type(existing.byChar) ~= "table" then existing.byChar = {} end
            local cb = existing.byChar[character]
            if not cb then
                existing.byChar[character] = {
                    qty            = qty,
                    avgCost        = unitPrice,
                    totalCost      = totalCostCopper,
                    realizedProfit = 0,
                }
            else
                local cq = (cb.qty or 0) + qty
                local ct = (cb.totalCost or ((cb.qty or 0) * (cb.avgCost or 0))) + totalCostCopper
                cb.qty       = cq
                cb.totalCost = ct
                cb.avgCost   = (cq > 0) and math.floor((ct / cq) + 0.5) or unitPrice
            end
            if character and character ~= "" then
                if existing.holder and existing.holder ~= "" and not existing.holder:find(character, 1, true) then
                    existing.holder = existing.holder .. ", " .. character
                else
                    existing.holder = character
                end
            end
            existing.lastBuyTs = now
            existing.updatedAt = now
            local cats = EnsureInvCategories(existing)
            if cats then
                local fl = cats.FLIP
                fl.qty = (fl.qty or 0) + qty
                fl.totalCost = (fl.totalCost or 0) + totalCostCopper
                fl.avgCost = (fl.qty > 0) and math.floor((fl.totalCost / fl.qty) + 0.5) or unitPrice
            end
        end
    end

    local entryId = market.ledgerNextId or ((#market.ledger) + 1)
    market.ledgerNextId = entryId + 1

    local rec = {
        id           = entryId,
        ts           = now,
        type         = "BUY",
        itemID       = itemID,
        name         = name,
        icon         = icon,
        quality      = quality,
        qty          = qty,
        unitPrice    = unitPrice,
        gross        = totalCostCopper,
        ahCut        = 0,
        netTotal     = totalCostCopper,
        costBasis    = totalCostCopper,
        profit       = nil,
        roiPct       = nil,
        matched      = "BUY",
        character    = character,
        counterparty = meta.counterparty or "",
        source       = meta.source or "AH",
    }

    table.insert(market.ledger, rec)
    if #market.ledger > MAX_LEDGER_ENTRIES then
        table.remove(market.ledger, 1)
    end

    NS:FireCallback("DATA_UPDATED", itemID, "LEDGER_BUY")
    return true, rec
end

-- Records a TradeSkill Craft / Shuffle (e.g. Raw Glossy Mightfish + Soothing Spices -> Cooked Glossy Mightfish).
-- Automatically deducts consumed reagents from tracked inventory (preventing Net Worth double-counting!),
-- rolls tracked + vendor reagent costs into the crafted item's SHUFFLE cost basis (accounting for bonus procs!),
-- and coalesces rapid consecutive batch crafts into one clean CRAFT ledger row.
function DB:RecordLedgerCraft(outputItemID, outputQty, reagents, meta, marketOverride)
    if demoModeActive and not marketOverride then return false, "Demo mode active" end
    meta = meta or {}
    outputItemID = tonumber(outputItemID)
    outputQty = math.floor((tonumber(outputQty) or 0) + 0.5)
    if not outputItemID or outputItemID <= 0 or outputQty <= 0 then
        return false, "Invalid craft output."
    end

    local market = marketOverride or self:GetActiveMarket()
    local now = meta.ts or (time and time()) or 0
    local character = meta.character or GetPlayerName("Alt")
    local name, icon, quality = ResolveLedgerItemMeta(market, outputItemID, meta)

    local totalCraftCost = 0
    local usedTrackedOrVendor = false
    local reagentSummary = {}

    if type(reagents) == "table" then
        for i = 1, #reagents do
            local rg = reagents[i]
            local rID = tonumber(rg and rg.itemID)
            local rQty = math.floor((tonumber(rg and rg.qty) or 0) + 0.5)
            if rID and rID > 0 and rQty > 0 then
                local rem = rQty
                local rCost = 0

                -- 1. Consume from tracked investments (preferring crafting char's stock first)
                local rInv = market.investments and market.investments[rID]
                if type(rInv) == "table" and (rInv.qty or 0) > 0 then
                    local take = math.min(rem, rInv.qty)
                    if take > 0 then
                        local unitCost = (rInv.qty > 0 and rInv.totalCost and rInv.totalCost > 0)
                            and (rInv.totalCost / rInv.qty)
                            or (rInv.avgCost or 0)
                        local takeCost = (take == rInv.qty and rInv.totalCost)
                            and rInv.totalCost
                            or math.floor((take * unitCost) + 0.5)

                        rInv.qty = rInv.qty - take
                        rInv.totalCost = math.max(0, (rInv.totalCost or 0) - takeCost)
                        if rInv.qty > 0 then
                            rInv.avgCost = math.floor((rInv.totalCost / rInv.qty) + 0.5)
                        else
                            rInv.totalCost = 0
                        end
                        rInv.updatedAt = now

                        -- Deduct from byCategory (FLIP first, then SHUFFLE)
                        local rCats = EnsureInvCategories(rInv)
                        if rCats then
                            local cRem = take
                            local fTake = math.min(cRem, rCats.FLIP.qty or 0)
                            if fTake > 0 then
                                local fc = (fTake == rCats.FLIP.qty) and (rCats.FLIP.totalCost or 0) or math.floor((fTake * (rCats.FLIP.avgCost or unitCost)) + 0.5)
                                rCats.FLIP.qty = rCats.FLIP.qty - fTake
                                rCats.FLIP.totalCost = math.max(0, (rCats.FLIP.totalCost or 0) - fc)
                                rCats.FLIP.avgCost = (rCats.FLIP.qty > 0) and math.floor((rCats.FLIP.totalCost / rCats.FLIP.qty) + 0.5) or 0
                                cRem = cRem - fTake
                            end
                            local sTake = math.min(cRem, rCats.SHUFFLE.qty or 0)
                            if sTake > 0 then
                                local sc = (sTake == rCats.SHUFFLE.qty) and (rCats.SHUFFLE.totalCost or 0) or math.floor((sTake * (rCats.SHUFFLE.avgCost or unitCost)) + 0.5)
                                rCats.SHUFFLE.qty = rCats.SHUFFLE.qty - sTake
                                rCats.SHUFFLE.totalCost = math.max(0, (rCats.SHUFFLE.totalCost or 0) - sc)
                                rCats.SHUFFLE.avgCost = (rCats.SHUFFLE.qty > 0) and math.floor((rCats.SHUFFLE.totalCost / rCats.SHUFFLE.qty) + 0.5) or 0
                            end
                        end

                        -- Deduct from byChar (preferring crafting character first, then other alts)
                        if type(rInv.byChar) == "table" then
                            local chRem = take
                            local chLower = character:lower()
                            for cKey, cb in pairs(rInv.byChar) do
                                if cKey:lower() == chLower and (cb.qty or 0) > 0 and chRem > 0 then
                                    local ct = math.min(chRem, cb.qty)
                                    local cc = (ct == cb.qty) and (cb.totalCost or 0) or math.floor((ct * (cb.avgCost or unitCost)) + 0.5)
                                    cb.qty = cb.qty - ct
                                    cb.totalCost = math.max(0, (cb.totalCost or 0) - cc)
                                    cb.avgCost = (cb.qty > 0) and math.floor((cb.totalCost / cb.qty) + 0.5) or (cb.avgCost or 0)
                                    chRem = chRem - ct
                                end
                            end
                            if chRem > 0 then
                                for _, cb in pairs(rInv.byChar) do
                                    if (cb.qty or 0) > 0 and chRem > 0 then
                                        local ct = math.min(chRem, cb.qty)
                                        local cc = (ct == cb.qty) and (cb.totalCost or 0) or math.floor((ct * (cb.avgCost or unitCost)) + 0.5)
                                        cb.qty = cb.qty - ct
                                        cb.totalCost = math.max(0, (cb.totalCost or 0) - cc)
                                        cb.avgCost = (cb.qty > 0) and math.floor((cb.totalCost / cb.qty) + 0.5) or (cb.avgCost or 0)
                                        chRem = chRem - ct
                                    end
                                end
                            end
                            RebuildInvHolderString(rInv)
                        end

                        rCost = rCost + takeCost
                        rem = rem - take
                        usedTrackedOrVendor = true
                    end
                end

                -- 2. For any remaining reagent qty, check cached vendor price (e.g. Soothing Spices / Spring Water)
                if rem > 0 then
                    local vp = tonumber(rg.vendorUnitCost) or self:GetVendorPrice(rID, market) or 0
                    if vp > 0 then
                        rCost = rCost + math.floor((rem * vp) + 0.5)
                        usedTrackedOrVendor = true
                    end
                end

                totalCraftCost = totalCraftCost + rCost
                table.insert(reagentSummary, { itemID = rID, qty = rQty, cost = rCost })
            end
        end
    end

    if meta.explicitCostCopper and tonumber(meta.explicitCostCopper) and tonumber(meta.explicitCostCopper) > 0 then
        totalCraftCost = math.floor(tonumber(meta.explicitCostCopper) + 0.5)
        usedTrackedOrVendor = true
    end

    local unitCost = (outputQty > 0) and math.floor((totalCraftCost / outputQty) + 0.5) or 0

    -- Add crafted output into Investments under SHUFFLE lot (even if 0c farmed mats, tag as SHUFFLE if tracked/vendor used)
    if not meta.skipInventory then
        local existing = market.investments[outputItemID]
        if not existing then
            market.investments[outputItemID] = {
                qty            = outputQty,
                avgCost        = unitCost,
                totalCost      = totalCraftCost,
                realizedProfit = 0,
                holder         = character,
                byChar         = {
                    [character] = {
                        qty            = outputQty,
                        avgCost        = unitCost,
                        totalCost      = totalCraftCost,
                        realizedProfit = 0,
                    },
                },
                byCategory     = {
                    FLIP    = { qty = 0, totalCost = 0, avgCost = 0 },
                    SHUFFLE = { qty = outputQty, totalCost = totalCraftCost, avgCost = unitCost },
                },
                name           = name,
                icon           = icon,
                quality        = quality,
                notes          = "",
                source         = "SHUFFLE",
                lastBuyTs      = now,
                updatedAt      = now,
            }
        else
            local prevQty = existing.qty or 0
            local prevTotal = existing.totalCost or (prevQty * (existing.avgCost or 0))
            local newQty = prevQty + outputQty
            local newTotal = prevTotal + totalCraftCost
            existing.qty       = newQty
            existing.totalCost = newTotal
            existing.avgCost   = (newQty > 0) and math.floor((newTotal / newQty) + 0.5) or unitCost
            existing.name      = name
            existing.icon      = icon
            existing.quality   = quality
            if type(existing.byChar) ~= "table" then existing.byChar = {} end
            local cb = existing.byChar[character]
            if not cb then
                existing.byChar[character] = {
                    qty            = outputQty,
                    avgCost        = unitCost,
                    totalCost      = totalCraftCost,
                    realizedProfit = 0,
                }
            else
                local cq = (cb.qty or 0) + outputQty
                local ct = (cb.totalCost or ((cb.qty or 0) * (cb.avgCost or 0))) + totalCraftCost
                cb.qty       = cq
                cb.totalCost = ct
                cb.avgCost   = (cq > 0) and math.floor((ct / cq) + 0.5) or unitCost
            end
            local cats = EnsureInvCategories(existing)
            if cats then
                local sh = cats.SHUFFLE
                sh.qty = (sh.qty or 0) + outputQty
                sh.totalCost = (sh.totalCost or 0) + totalCraftCost
                sh.avgCost = (sh.qty > 0) and math.floor((sh.totalCost / sh.qty) + 0.5) or unitCost
            end
            RebuildInvHolderString(existing)
            existing.lastBuyTs = now
            existing.updatedAt = now
        end
    end

    -- Coalesce rapid consecutive batch crafts (same item + char within 90s) into ONE tidy CRAFT row
    local rec = nil
    local ledger = market.ledger
    local lastRec = ledger and ledger[#ledger]
    if lastRec and lastRec.type == "CRAFT"
        and tonumber(lastRec.itemID) == outputItemID
        and tostring(lastRec.character or ""):lower() == character:lower()
        and math.abs(now - (lastRec.ts or 0)) <= 90
    then
        lastRec.ts        = now
        lastRec.qty       = (lastRec.qty or 0) + outputQty
        lastRec.gross     = (lastRec.gross or 0) + totalCraftCost
        lastRec.netTotal  = (lastRec.netTotal or 0) + totalCraftCost
        lastRec.costBasis = (lastRec.costBasis or 0) + totalCraftCost
        lastRec.unitPrice = (lastRec.qty > 0) and math.floor((lastRec.netTotal / lastRec.qty) + 0.5) or 0
        rec = lastRec
    else
        local entryId = market.ledgerNextId or ((#ledger) + 1)
        market.ledgerNextId = entryId + 1
        rec = {
            id           = entryId,
            ts           = now,
            type         = "CRAFT",
            itemID       = outputItemID,
            name         = name,
            icon         = icon,
            quality      = quality,
            qty          = outputQty,
            unitPrice    = unitCost,
            gross        = totalCraftCost,
            ahCut        = 0,
            netTotal     = totalCraftCost,
            costBasis    = totalCraftCost,
            profit       = nil,
            roiPct       = nil,
            matched      = "CRAFT",
            category     = "SHUFFLE",
            character    = character,
            counterparty = usedTrackedOrVendor and "Craft Shuffle" or "Crafted (Farmed Mats)",
            source       = "SHUFFLE",
        }
        table.insert(ledger, rec)
        if #ledger > MAX_LEDGER_ENTRIES then
            table.remove(ledger, 1)
        end
    end

    self:RefreshAllCharGoldInvValues(market)
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", outputItemID, "LEDGER_CRAFT")
    end
    return true, rec
end

function DB:RecordLedgerSale(itemID, qty, grossCopper, ahCutCopper, meta, marketOverride)
    if demoModeActive and not marketOverride then return false, "Demo mode active" end
    meta = meta or {}
    itemID = tonumber(itemID)
    qty = math.floor((tonumber(qty) or 0) + 0.5)
    grossCopper = math.floor((tonumber(grossCopper) or 0) + 0.5)
    ahCutCopper = math.max(0, math.floor((tonumber(ahCutCopper) or 0) + 0.5))
    if qty <= 0 or grossCopper <= 0 then
        return false, "Invalid quantity or sale price."
    end

    local market = marketOverride or self:GetActiveMarket()
    local now = meta.ts or (time and time()) or 0
    local character = meta.character or GetPlayerName("Alt")
    local netProceeds = math.max(0, grossCopper - ahCutCopper)
    local unitPrice = math.max(1, math.floor((grossCopper / qty) + 0.5))
    local name, icon, quality = ResolveLedgerItemMeta(market, itemID, meta)

    local costBasis = meta.explicitCostBasis
    local matchedQty = meta.explicitMatchedQty or 0
    local profit = nil
    local roiPct = nil
    local matchedState = "UNTRACKED"
    local saleCategory = "FARMED"
    local catSplit = nil

    if meta.skipInventory and costBasis ~= nil then
        profit = netProceeds - costBasis
        roiPct = (costBasis > 0) and ((profit / costBasis) * 100) or nil
        matchedState = "FULL"
        saleCategory = meta.category or "FLIP"
        catSplit = { [saleCategory] = { qty = qty, cost = costBasis, net = netProceeds, profit = profit } }
    elseif itemID and itemID > 0 and not meta.skipInventory then
        local inv = market.investments[itemID]
        if inv and (inv.qty or 0) > 0 then
            matchedQty = math.min(qty, inv.qty)
            local matchedNet = (matchedQty == qty) and netProceeds or math.floor((netProceeds * (matchedQty / qty)) + 0.5)

            -- Draw matched units across FLIP, SHUFFLE, and FARMED lots accurately
            local cats = EnsureInvCategories(inv)
            local remMatch = matchedQty
            local flipQty, flipCost = 0, 0
            local shufQty, shufCost = 0, 0
            local farmLotQty = 0

            if cats then
                local fl = cats.FLIP
                local sh = cats.SHUFFLE
                local fm = cats.FARMED
                if (fl.qty or 0) > 0 and remMatch > 0 then
                    flipQty = math.min(remMatch, fl.qty)
                    flipCost = (flipQty == fl.qty) and (fl.totalCost or 0) or math.floor((flipQty * (fl.avgCost or inv.avgCost or 0)) + 0.5)
                    fl.qty = fl.qty - flipQty
                    fl.totalCost = math.max(0, (fl.totalCost or 0) - flipCost)
                    fl.avgCost = (fl.qty > 0) and math.floor((fl.totalCost / fl.qty) + 0.5) or 0
                    remMatch = remMatch - flipQty
                end
                if (sh.qty or 0) > 0 and remMatch > 0 then
                    shufQty = math.min(remMatch, sh.qty)
                    shufCost = (shufQty == sh.qty) and (sh.totalCost or 0) or math.floor((shufQty * (sh.avgCost or inv.avgCost or 0)) + 0.5)
                    sh.qty = sh.qty - shufQty
                    sh.totalCost = math.max(0, (sh.totalCost or 0) - shufCost)
                    sh.avgCost = (sh.qty > 0) and math.floor((sh.totalCost / sh.qty) + 0.5) or 0
                    remMatch = remMatch - shufQty
                end
                if fm and (fm.qty or 0) > 0 and remMatch > 0 then
                    farmLotQty = math.min(remMatch, fm.qty)
                    fm.qty = fm.qty - farmLotQty
                    fm.totalCost = 0
                    fm.avgCost = 0
                    remMatch = remMatch - farmLotQty
                end
            end
            if remMatch > 0 then
                -- Fallback if legacy inv.qty exceeded byCategory sum
                if (inv.totalCost or 0) == 0 and (inv.avgCost or 0) == 0 then
                    farmLotQty = farmLotQty + remMatch
                else
                    flipQty = flipQty + remMatch
                    flipCost = flipCost + math.floor((remMatch * (inv.avgCost or 0)) + 0.5)
                end
            end

            costBasis = flipCost + shufCost
            local matchedProfit = matchedNet - costBasis

            inv.qty = inv.qty - matchedQty
            inv.totalCost = math.max(0, (inv.totalCost or (inv.qty * (inv.avgCost or 0))) - costBasis)
            if inv.qty > 0 then
                inv.avgCost = math.floor((inv.totalCost / inv.qty) + 0.5)
            else
                inv.totalCost = 0
            end
            inv.realizedProfit = (inv.realizedProfit or 0) + matchedProfit
            inv.name = name
            inv.icon = icon
            inv.quality = quality
            inv.lastSellTs = now
            inv.updatedAt = now

            -- Build exact category split for Profits & Ledger
            catSplit = {}
            local activeCats = 0
            local lastCatName = "FLIP"
            local allocNet = 0
            if flipQty > 0 then
                local fNet = (flipQty == matchedQty) and matchedNet or math.floor((matchedNet * (flipQty / matchedQty)) + 0.5)
                catSplit.FLIP = { qty = flipQty, cost = flipCost, net = fNet, profit = fNet - flipCost }
                allocNet = allocNet + fNet
                activeCats = activeCats + 1
                lastCatName = "FLIP"
            end
            if shufQty > 0 then
                local sNet = (farmLotQty == 0) and math.max(0, matchedNet - allocNet) or math.floor((matchedNet * (shufQty / matchedQty)) + 0.5)
                catSplit.SHUFFLE = { qty = shufQty, cost = shufCost, net = sNet, profit = sNet - shufCost }
                allocNet = allocNet + sNet
                activeCats = activeCats + 1
                lastCatName = "SHUFFLE"
            end
            local overflowFarmedQty = qty - matchedQty
            local totalFarmedQty = farmLotQty + overflowFarmedQty
            if totalFarmedQty > 0 then
                local fNet = math.max(0, netProceeds - allocNet)
                catSplit.FARMED = { qty = totalFarmedQty, cost = 0, net = fNet, profit = fNet }
                activeCats = activeCats + 1
                lastCatName = "FARMED"
            end
            saleCategory = (activeCats > 1) and "MIXED" or lastCatName

            -- Update per-character breakdown (prefer selling char's stock first, then fallback to remaining pool)
            if type(inv.byChar) == "table" then
                local cb = inv.byChar[character]
                if cb and (cb.qty or 0) > 0 then
                    local cTake = math.min(matchedQty, cb.qty)
                    cb.qty = cb.qty - cTake
                    cb.totalCost = cb.qty * (cb.avgCost or inv.avgCost or 0)
                    cb.realizedProfit = (cb.realizedProfit or 0) + matchedProfit
                else
                    if not cb then
                        cb = { qty = 0, avgCost = inv.avgCost or 0, totalCost = 0, realizedProfit = 0 }
                        inv.byChar[character] = cb
                    end
                    cb.realizedProfit = (cb.realizedProfit or 0) + matchedProfit
                    local rem = matchedQty
                    for ch, other in pairs(inv.byChar) do
                        if ch ~= character and rem > 0 and (other.qty or 0) > 0 then
                            local take = math.min(rem, other.qty)
                            other.qty = other.qty - take
                            other.totalCost = other.qty * (other.avgCost or inv.avgCost or 0)
                            rem = rem - take
                        end
                    end
                end
            end

            profit = matchedProfit
            roiPct = (costBasis > 0) and ((profit / costBasis) * 100) or nil
            matchedState = (matchedQty == qty) and "FULL" or "PARTIAL"
        else
            saleCategory = "FARMED"
            catSplit = { FARMED = { qty = qty, cost = 0, net = netProceeds, profit = netProceeds } }
        end
    end

    local entryId = market.ledgerNextId or ((#market.ledger) + 1)
    market.ledgerNextId = entryId + 1

    local rec = {
        id           = entryId,
        ts           = now,
        type         = "SELL",
        itemID       = itemID,
        name         = name,
        icon         = icon,
        quality      = quality,
        qty          = qty,
        matchedQty   = matchedQty,
        unitPrice    = unitPrice,
        gross        = grossCopper,
        ahCut        = ahCutCopper,
        netTotal     = netProceeds,
        costBasis    = costBasis,
        profit       = profit,
        roiPct       = roiPct,
        matched      = matchedState,
        category     = saleCategory,
        catSplit     = catSplit,
        character    = character,
        counterparty = meta.counterparty or "",
        source       = meta.source or "MAIL",
    }

    table.insert(market.ledger, rec)
    if #market.ledger > MAX_LEDGER_ENTRIES then
        table.remove(market.ledger, 1)
    end

    self:RefreshAllCharGoldInvValues(market)
    if not marketOverride then
        NS:FireCallback("DATA_UPDATED", itemID, "LEDGER_SELL")
    end
    return true, rec
end

function DB:GetLedgerEntries(opts)
    opts = opts or {}
    local market = self:GetActiveMarket()
    local ledger = market.ledger or {}
    local out = {}

    local now = opts.nowTs or (time and time()) or 0
    local cutoff = 0
    if opts.days == 1 then
        if date then
            local d = date("*t", now)
            cutoff = now - ((d.hour * 3600) + (d.min * 60) + d.sec)
        else
            cutoff = now - 86400
        end
    elseif opts.days and opts.days > 1 then
        cutoff = now - (opts.days * 86400)
    end

    local typeFilter = opts.typeFilter or "ALL"
    local charFilterSet = self:BuildCharacterFilterSet(opts.charFilter)
    local searchQ = (type(opts.search) == "string") and opts.search:lower():match("^%s*(.-)%s*$") or ""

    for i = #ledger, 1, -1 do
        local e = ledger[i]
        local ok = true
        if cutoff > 0 and (e.ts or 0) < cutoff then
            ok = false
        end
        if ok and typeFilter ~= "ALL" and e.type ~= typeFilter then
            ok = false
        end
        if ok and charFilterSet and not self:MatchesCharacterFilter(e.character, charFilterSet) then
            ok = false
        end
        if ok and searchQ ~= "" then
            local nMatch = e.name and e.name:lower():find(searchQ, 1, true)
            local cMatch = e.character and e.character:lower():find(searchQ, 1, true)
            local pMatch = e.counterparty and e.counterparty:lower():find(searchQ, 1, true)
            if not nMatch and not cMatch and not pMatch then
                ok = false
            end
        end
        if ok then
            table.insert(out, e)
        end
    end

    return out
end

function DB:RecordLedgerDepositLoss(itemID, qty, depositCopper, meta)
    if demoModeActive then return false, "Demo mode active" end
    meta = meta or {}
    itemID = tonumber(itemID)
    qty = math.max(1, math.floor((tonumber(qty) or 1) + 0.5))
    depositCopper = math.floor((tonumber(depositCopper) or 0) + 0.5)
    if depositCopper <= 0 then
        return false, "Invalid deposit amount."
    end

    local market = self:GetActiveMarket()
    local now = meta.ts or (time and time()) or 0
    local character = meta.character or GetPlayerName("Alt")
    local name, icon, quality = ResolveLedgerItemMeta(market, itemID, meta)

    local entryId = market.ledgerNextId or ((#market.ledger) + 1)
    market.ledgerNextId = entryId + 1

    local rec = {
        id           = entryId,
        ts           = now,
        type         = "FEE",
        itemID       = itemID,
        name         = name,
        icon         = icon,
        quality      = quality,
        qty          = qty,
        unitPrice    = math.max(1, math.floor((depositCopper / qty) + 0.5)),
        gross        = depositCopper,
        ahCut        = depositCopper,
        netTotal     = depositCopper,
        costBasis    = 0,
        profit       = -depositCopper,
        roiPct       = nil,
        matched      = "FEE",
        character    = character,
        counterparty = meta.reason or "Expired / Cancelled Deposit",
        source       = meta.source or "EXPIRED",
    }

    table.insert(market.ledger, rec)
    if #market.ledger > MAX_LEDGER_ENTRIES then
        table.remove(market.ledger, 1)
    end

    NS:FireCallback("DATA_UPDATED", itemID, "LEDGER_FEE")
    return true, rec
end

function DB:GetLedgerSummary(days, nowTs, charFilter)
    local entries = self:GetLedgerEntries({ days = days, nowTs = nowTs, charFilter = charFilter })
    local totalBought = 0
    local totalSoldGross = 0
    local totalSoldNet = 0
    local totalFees = 0
    local depositLoss = 0
    local realizedProfit = 0
    local matchedCostBasis = 0
    local buyCount = 0
    local sellCount = 0
    local feeCount = 0
    local matchedSellCount = 0

    for i = 1, #entries do
        local e = entries[i]
        if e.type == "BUY" then
            buyCount = buyCount + 1
            totalBought = totalBought + (e.netTotal or e.gross or 0)
        elseif e.type == "SELL" then
            sellCount = sellCount + 1
            totalSoldGross = totalSoldGross + (e.gross or 0)
            totalSoldNet = totalSoldNet + (e.netTotal or 0)
            totalFees = totalFees + (e.ahCut or 0)
            if e.profit ~= nil then
                realizedProfit = realizedProfit + e.profit
                matchedCostBasis = matchedCostBasis + (e.costBasis or 0)
                matchedSellCount = matchedSellCount + 1
            end
        elseif e.type == "FEE" then
            local loss = math.max(0, e.ahCut or e.netTotal or e.gross or 0)
            feeCount = feeCount + 1
            depositLoss = depositLoss + loss
            totalFees = totalFees + loss
            realizedProfit = realizedProfit - loss
        end
    end

    return {
        totalBought      = totalBought,
        totalSoldGross   = totalSoldGross,
        totalSoldNet     = totalSoldNet,
        totalFees        = totalFees,
        depositLoss      = depositLoss,
        netCashflow      = totalSoldNet - totalBought - depositLoss,
        realizedProfit   = realizedProfit,
        matchedCostBasis = matchedCostBasis,
        realizedRoiPct   = (matchedCostBasis > 0) and ((realizedProfit / matchedCostBasis) * 100) or nil,
        buyCount         = buyCount,
        sellCount        = sellCount,
        feeCount         = feeCount,
        matchedSellCount = matchedSellCount,
        totalCount       = #entries,
    }
end

-- Rolls up all Ledger transactions (and open Inventory positions) into ONE summary row per item
-- with automatic 3-category accounting: Flips (AH Buy -> Sell), Shuffles (Crafted -> Sell), and Farmed.
function DB:GetItemProfitSummaries(opts)
    opts = opts or {}
    local market = opts.marketOverride or self:GetActiveMarket()
    local entries
    if opts.marketOverride then
        entries = market.ledger or {}
    else
        entries = self:GetLedgerEntries({ days = opts.days, nowTs = opts.nowTs, charFilter = opts.charFilter })
    end
    local investments = market.investments or {}
    local catOverrides = (type(market.categoryOverrides) == "table") and market.categoryOverrides or {}
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05
    local searchQ = (type(opts.search) == "string") and opts.search:lower():match("^%s*(.-)%s*$") or ""
    local catFilter = opts.categoryFilter -- nil/"ALL", "FLIP", "SHUFFLE", "FARMED"
    if catFilter == "ALL" then catFilter = nil end

    local byKey = {}

    local function GetOrCreateBucket(itemID, name, icon, quality)
        local key = (itemID and itemID > 0) and itemID or ("NAME:" .. tostring(name or "Unknown"):lower())
        local b = byKey[key]
        if not b then
            local resolvedName, resolvedIcon, resolvedQual = ResolveLedgerItemMeta(market, itemID, {
                name    = name,
                icon    = icon,
                quality = quality,
            })
            b = {
                key              = key,
                itemID           = (itemID and itemID > 0) and itemID or nil,
                name             = resolvedName,
                icon             = resolvedIcon,
                quality          = resolvedQual,
                buyCount         = 0,
                buyQty           = 0,
                buyTotal         = 0,
                craftCount       = 0,
                craftQty         = 0,
                craftTotal       = 0,
                sellCount        = 0,
                sellQty          = 0,
                sellGross        = 0,
                sellNet          = 0,
                sellFees         = 0,
                depositLoss      = 0,
                feeCount         = 0,
                matchedProfit    = 0,
                matchedCost      = 0,
                matchedSellCount = 0,
                untrackedSellNet = 0,
                -- Per-category realized & cost buckets
                flipSellQty      = 0,
                flipNet          = 0,
                flipCost         = 0,
                flipProfit       = 0,
                shuffleSellQty   = 0,
                shuffleNet       = 0,
                shuffleCost      = 0,
                shuffleProfit    = 0,
                farmedSellQty    = 0,
                farmedNet        = 0,
                -- Open stock per category
                onHandQty        = 0,
                onHandCost       = 0,
                onHandNetVal     = 0,
                onHandFlipQty    = 0,
                onHandFlipCost   = 0,
                onHandFlipNet    = 0,
                onHandShufQty    = 0,
                onHandShufCost   = 0,
                onHandShufNet    = 0,
                unrealizedPnL    = 0,
                lastTs           = 0,
                categoryOverride = (itemID and itemID > 0) and catOverrides[itemID] or nil,
            }
            byKey[key] = b
        end
        return b
    end

    -- 1. Aggregate every Ledger transaction in the selected timeframe
    for i = 1, #entries do
        local e = entries[i]
        local b = GetOrCreateBucket(e.itemID, e.name, e.icon, e.quality)
        if (e.ts or 0) > b.lastTs then
            b.lastTs = e.ts or 0
        end
        if e.type == "BUY" then
            b.buyCount = b.buyCount + 1
            b.buyQty   = b.buyQty + (e.qty or 0)
            b.buyTotal = b.buyTotal + (e.netTotal or e.gross or 0)
        elseif e.type == "CRAFT" then
            b.craftCount = b.craftCount + 1
            b.craftQty   = b.craftQty + (e.qty or 0)
            b.craftTotal = b.craftTotal + (e.netTotal or e.gross or 0)
        elseif e.type == "SELL" then
            b.sellCount = b.sellCount + 1
            b.sellQty   = b.sellQty + (e.qty or 0)
            b.sellGross = b.sellGross + (e.gross or 0)
            b.sellNet   = b.sellNet + (e.netTotal or 0)
            b.sellFees  = b.sellFees + (e.ahCut or 0)

            local eNet = e.netTotal or 0
            local eQty = e.qty or 0
            local ovr = e.categoryOverride or (b.categoryOverride and e.profit == nil and b.categoryOverride) or nil

            if e.profit ~= nil then
                b.matchedProfit    = b.matchedProfit + e.profit
                b.matchedCost      = b.matchedCost + (e.costBasis or 0)
                b.matchedSellCount = b.matchedSellCount + 1
            else
                b.untrackedSellNet = b.untrackedSellNet + eNet
            end

            -- Attribute sale cleanly across FLIP / SHUFFLE / FARMED
            if ovr == "FLIP" then
                local c = e.costBasis or 0
                b.flipSellQty = b.flipSellQty + eQty
                b.flipNet     = b.flipNet + eNet
                b.flipCost    = b.flipCost + c
                b.flipProfit  = b.flipProfit + (eNet - c)
            elseif ovr == "SHUFFLE" then
                local c = e.costBasis or 0
                b.shuffleSellQty = b.shuffleSellQty + eQty
                b.shuffleNet     = b.shuffleNet + eNet
                b.shuffleCost    = b.shuffleCost + c
                b.shuffleProfit  = b.shuffleProfit + (eNet - c)
            elseif ovr == "FARMED" then
                b.farmedSellQty = b.farmedSellQty + eQty
                b.farmedNet     = b.farmedNet + eNet
            elseif type(e.catSplit) == "table" then
                local fl = e.catSplit.FLIP
                if fl and (fl.qty or 0) > 0 then
                    b.flipSellQty = b.flipSellQty + fl.qty
                    b.flipNet     = b.flipNet + (fl.net or 0)
                    b.flipCost    = b.flipCost + (fl.cost or 0)
                    b.flipProfit  = b.flipProfit + (fl.profit or ((fl.net or 0) - (fl.cost or 0)))
                end
                local sh = e.catSplit.SHUFFLE
                if sh and (sh.qty or 0) > 0 then
                    b.shuffleSellQty = b.shuffleSellQty + sh.qty
                    b.shuffleNet     = b.shuffleNet + (sh.net or 0)
                    b.shuffleCost    = b.shuffleCost + (sh.cost or 0)
                    b.shuffleProfit  = b.shuffleProfit + (sh.profit or ((sh.net or 0) - (sh.cost or 0)))
                end
                local fa = e.catSplit.FARMED
                if fa and (fa.qty or 0) > 0 then
                    local fallbackOvr = b.categoryOverride
                    if fallbackOvr == "SHUFFLE" then
                        b.shuffleSellQty = b.shuffleSellQty + fa.qty
                        b.shuffleNet     = b.shuffleNet + (fa.net or 0)
                        b.shuffleProfit  = b.shuffleProfit + (fa.net or 0)
                    elseif fallbackOvr == "FLIP" then
                        b.flipSellQty = b.flipSellQty + fa.qty
                        b.flipNet     = b.flipNet + (fa.net or 0)
                        b.flipProfit  = b.flipProfit + (fa.net or 0)
                    else
                        b.farmedSellQty = b.farmedSellQty + fa.qty
                        b.farmedNet     = b.farmedNet + (fa.net or 0)
                    end
                end
            else
                -- Legacy pre-v2.8.0 entry without catSplit
                if e.profit ~= nil then
                    local mq = math.min(eQty, e.matchedQty or eQty)
                    local mNet = (mq == eQty and eQty > 0) and eNet or math.floor((eNet * (mq / math.max(1, eQty))) + 0.5)
                    b.flipSellQty = b.flipSellQty + mq
                    b.flipNet     = b.flipNet + mNet
                    b.flipCost    = b.flipCost + (e.costBasis or 0)
                    b.flipProfit  = b.flipProfit + e.profit
                    local remQ = eQty - mq
                    if remQ > 0 then
                        local remNet = math.max(0, eNet - mNet)
                        if b.categoryOverride == "SHUFFLE" then
                            b.shuffleSellQty = b.shuffleSellQty + remQ
                            b.shuffleNet     = b.shuffleNet + remNet
                            b.shuffleProfit  = b.shuffleProfit + remNet
                        else
                            b.farmedSellQty = b.farmedSellQty + remQ
                            b.farmedNet     = b.farmedNet + remNet
                        end
                    end
                else
                    if b.categoryOverride == "SHUFFLE" then
                        b.shuffleSellQty = b.shuffleSellQty + eQty
                        b.shuffleNet     = b.shuffleNet + eNet
                        b.shuffleProfit  = b.shuffleProfit + eNet
                    elseif b.categoryOverride == "FLIP" then
                        b.flipSellQty = b.flipSellQty + eQty
                        b.flipNet     = b.flipNet + eNet
                        b.flipProfit  = b.flipProfit + eNet
                    else
                        b.farmedSellQty = b.farmedSellQty + eQty
                        b.farmedNet     = b.farmedNet + eNet
                    end
                end
            end
        elseif e.type == "FEE" then
            local loss = math.max(0, e.ahCut or e.netTotal or e.gross or 0)
            b.feeCount = b.feeCount + 1
            b.depositLoss = b.depositLoss + loss
        end
    end

    -- 2. Attach open Inventory positions (filtered by charFilter when selected)
    for itemID in pairs(investments) do
        local inv = opts.marketOverride and investments[itemID] or self:GetInvestmentView(itemID, opts.charFilter)
        if type(inv) == "table" and ((inv.qty or 0) > 0 or (inv.realizedProfit or 0) ~= 0) then
            local alreadyPresent = (byKey[itemID] ~= nil)
            if alreadyPresent or (opts.days == nil) then
                local b = GetOrCreateBucket(itemID, inv.name, inv.icon, inv.quality)
                local qty = inv.qty or 0
                local cost = inv.totalCost or (qty * (inv.avgCost or 0))
                local hist = market.history and market.history[itemID] or nil
                local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                local mktPrice = (latest and latest.min and latest.min > 0) and latest.min or nil
                local netVal = (qty > 0 and mktPrice) and math.floor((qty * mktPrice) * (1 - cutRate) + 0.5) or cost

                b.onHandQty     = qty
                b.onHandCost    = cost
                b.onHandNetVal  = netVal
                b.unrealizedPnL = (qty > 0) and (netVal - cost) or 0

                -- Split open stock between FLIP, SHUFFLE, and FARMED using raw inv.byCategory proportions
                local rawInv = investments[itemID]
                local cats = rawInv and EnsureInvCategories(rawInv) or nil
                local fq = (cats and cats.FLIP and cats.FLIP.qty) or 0
                local sq = (cats and cats.SHUFFLE and cats.SHUFFLE.qty) or 0
                local fmq = (cats and cats.FARMED and cats.FARMED.qty) or 0
                local paidQ = fq + sq
                local totCatQ = paidQ + fmq
                if qty > 0 then
                    if paidQ == 0 and (fmq > 0 or (cost == 0 and rawInv and rawInv.source == "FARMED")) then
                        b.onHandFlipQty  = 0
                        b.onHandFlipCost = 0
                        b.onHandFlipNet  = 0
                        b.onHandShufQty  = 0
                        b.onHandShufCost = 0
                        b.onHandShufNet  = 0
                    elseif totCatQ > 0 and (sq > 0 or fmq > 0) then
                        local shShare = sq / totCatQ
                        local flShare = fq / totCatQ
                        b.onHandShufQty  = math.floor((qty * shShare) + 0.5)
                        b.onHandFlipQty  = math.floor((qty * flShare) + 0.5)
                        local shCostShare = (paidQ > 0) and (sq / paidQ) or 0
                        b.onHandShufCost = math.floor((cost * shCostShare) + 0.5)
                        b.onHandFlipCost = math.max(0, cost - b.onHandShufCost)
                        b.onHandShufNet  = math.floor((netVal * shShare) + 0.5)
                        b.onHandFlipNet  = math.floor((netVal * flShare) + 0.5)
                    else
                        b.onHandFlipQty  = qty
                        b.onHandFlipCost = cost
                        b.onHandFlipNet  = netVal
                    end
                end

                if (inv.updatedAt or 0) > b.lastTs then
                    b.lastTs = inv.updatedAt or 0
                end
                if opts.days == nil and b.buyCount == 0 and b.craftCount == 0 and b.sellCount == 0 and (paidQ > 0 or cost > 0) then
                    b.buyQty = qty
                    b.buyTotal = cost
                    if (inv.realizedProfit or 0) ~= 0 then
                        b.matchedProfit = inv.realizedProfit
                        b.matchedSellCount = 1
                        b.flipProfit = inv.realizedProfit
                        b.flipSellQty = math.max(1, qty)
                    end
                end
            end
        end
    end

    -- 3. Finalize per-item P&L metrics, category badges & filter by search/category
    local list = {}
    local totals = {
        itemCount     = 0,
        winners       = 0,
        losers        = 0,
        realizedPnL   = 0,
        unrealizedPnL = 0,
        totalPnL      = 0,
        totalBought   = 0,
        totalSoldNet  = 0,
        bestItem      = nil,
        worstItem     = nil,
    }

    for _, b in pairs(byKey) do
        local keep = true
        if searchQ ~= "" then
            if not (b.name and b.name:lower():find(searchQ, 1, true)) then
                keep = false
            end
        end

        local hasFlip    = (b.buyQty > 0) or (b.flipSellQty > 0) or (b.onHandFlipQty > 0)
        local hasShuffle = (b.craftQty > 0) or (b.shuffleSellQty > 0) or (b.onHandShufQty > 0) or (b.categoryOverride == "SHUFFLE")
        local hasFarmed  = (b.farmedSellQty > 0)
        b.hasFlip    = hasFlip
        b.hasShuffle = hasShuffle
        b.hasFarmed  = hasFarmed

        if keep and catFilter then
            if catFilter == "FLIP" and not hasFlip then
                keep = false
            elseif catFilter == "SHUFFLE" and not hasShuffle then
                keep = false
            elseif catFilter == "FARMED" and not hasFarmed then
                keep = false
            end
        end

        if keep then
            -- Build human-readable category badge
            local cParts = {}
            if hasFlip then table.insert(cParts, "|cFF42A8FAFlip|r") end
            if hasShuffle then table.insert(cParts, "|cFFC878FFShuffle|r") end
            if hasFarmed then table.insert(cParts, "|cFFE6B84CFarmed|r") end
            if #cParts == 0 then
                b.categoryLabel = "|cFF998C78Held|r"
                b.primaryCategory = "FLIP"
            elseif #cParts == 1 then
                b.categoryLabel = cParts[1]
                b.primaryCategory = hasShuffle and "SHUFFLE" or (hasFarmed and "FARMED" or "FLIP")
            else
                b.categoryLabel = table.concat(cParts, "+")
                b.primaryCategory = "MIXED"
            end

            -- Combined acquisition basis (AH buys + Crafts)
            local acqQty = b.buyQty + b.craftQty
            local acqTotal = b.buyTotal + b.craftTotal
            b.acqQty   = acqQty
            b.acqTotal = acqTotal
            b.avgBuy   = (acqQty > 0) and math.floor((acqTotal / acqQty) + 0.5) or 0
            b.avgSell  = (b.sellQty > 0) and math.floor((b.sellNet / b.sellQty) + 0.5) or 0

            -- Category-scoped vs All-category P&L
            if catFilter == "FLIP" then
                b.realizedPnL   = b.flipProfit - (b.depositLoss or 0)
                b.unrealizedPnL = (b.onHandFlipQty > 0) and (b.onHandFlipNet - b.onHandFlipCost) or 0
                b.realizedRoiPct = (b.flipCost > 0) and ((b.realizedPnL / b.flipCost) * 100) or nil
                b.totalPnL      = b.realizedPnL + b.unrealizedPnL
                local cap = math.max(b.buyTotal, b.flipCost + b.onHandFlipCost)
                b.totalRoiPct   = (cap > 0) and ((b.totalPnL / cap) * 100) or nil
                b.isFarmedOnly  = false
            elseif catFilter == "SHUFFLE" then
                b.realizedPnL   = b.shuffleProfit - (not hasFlip and (b.depositLoss or 0) or 0)
                b.unrealizedPnL = (b.onHandShufQty > 0) and (b.onHandShufNet - b.onHandShufCost) or 0
                b.realizedRoiPct = (b.shuffleCost > 0) and ((b.realizedPnL / b.shuffleCost) * 100) or nil
                b.totalPnL      = b.realizedPnL + b.unrealizedPnL
                local cap = math.max(b.craftTotal, b.shuffleCost + b.onHandShufCost)
                b.totalRoiPct   = (cap > 0) and ((b.totalPnL / cap) * 100) or nil
                b.isFarmedOnly  = false
            elseif catFilter == "FARMED" then
                b.realizedPnL    = b.farmedNet - ((not hasFlip and not hasShuffle) and (b.depositLoss or 0) or 0)
                b.unrealizedPnL  = 0
                b.realizedRoiPct = nil
                b.totalPnL       = b.realizedPnL
                b.totalRoiPct    = nil
                b.isFarmedOnly   = true
            else
                -- All categories combined
                b.realizedPnL    = b.matchedProfit + b.untrackedSellNet - (b.depositLoss or 0)
                b.isFarmedOnly   = (not hasFlip and not hasShuffle and hasFarmed)
                b.isShuffleOnly  = (hasShuffle and not hasFlip and not hasFarmed)
                b.realizedRoiPct = (b.matchedCost > 0) and (((b.matchedProfit - (b.depositLoss or 0)) / b.matchedCost) * 100) or nil
                b.totalPnL       = b.realizedPnL + b.unrealizedPnL
                local capitalBasis = math.max(acqTotal, b.matchedCost + b.onHandCost)
                b.totalRoiPct    = (capitalBasis > 0) and ((b.totalPnL / capitalBasis) * 100) or nil
            end

            totals.itemCount     = totals.itemCount + 1
            totals.realizedPnL   = totals.realizedPnL + b.realizedPnL
            totals.unrealizedPnL = totals.unrealizedPnL + b.unrealizedPnL
            totals.totalPnL      = totals.totalPnL + b.totalPnL
            totals.totalBought   = totals.totalBought + acqTotal
            totals.totalSoldNet  = totals.totalSoldNet + b.sellNet

            if b.totalPnL > 0 then
                totals.winners = totals.winners + 1
            elseif b.totalPnL < 0 then
                totals.losers = totals.losers + 1
            end

            if not totals.bestItem or b.totalPnL > totals.bestItem.totalPnL then
                totals.bestItem = b
            end
            if b.totalPnL < 0 and (not totals.worstItem or b.totalPnL < totals.worstItem.totalPnL) then
                totals.worstItem = b
            end

            table.insert(list, b)
        end
    end

    return list, totals
end

-- Replays Ledger transactions chronologically to rebuild exact Inventory qty,
-- weighted average cost basis, per-character byChar splits, and SELL row P&L.
-- When purgeDuplicates is true, removes:
--   1. Corrupted commodity BUY entries with source == "MAIL" (multi-stack mail splitting)
--   2. Corrupted legacy 0c SELL entries (buyout=1 flag bug from early builds)
--   3. Duplicate rapid-fire MAIL SELL entries logged within 3s by Blizzard "Open All" retries
function DB:RebuildAccountingFromLedger(purgeDuplicates, marketOverride, silent)
    if demoModeActive and not marketOverride then
        return { purged = 0, purgedBuys = 0, purgedSells = 0, replayed = 0 }
    end
    local market = marketOverride or self:GetActiveMarket()
    if type(market.ledger) ~= "table" then market.ledger = {} end
    if type(market.investments) ~= "table" then market.investments = {} end

    -- 1. Sort ledger chronologically (ts asc, id asc) before deduplication & replay
    table.sort(market.ledger, function(a, b)
        local at, bt = a.ts or 0, b.ts or 0
        if at ~= bt then return at < bt end
        return (a.id or 0) < (b.id or 0)
    end)

local function IsNonStackableItem(itemID, itemName)
    if itemID and itemID > 0 then
        if C_Item and C_Item.GetItemMaxStackSizeByID then
            local ms = tonumber(C_Item.GetItemMaxStackSizeByID(itemID))
            if ms and ms > 1 then return false end
            if ms and ms == 1 then return true end
        end
        if NS.Compat and NS.Compat.GetItemInfo then
            local _, _, _, _, _, _, _, stackCount = NS.Compat.GetItemInfo(itemID)
            local ms = tonumber(stackCount)
            if ms and ms > 1 then return false end
            if ms and ms == 1 then return true end
        end
    end
    if type(itemName) == "string" and itemName ~= "" then
        local lo = itemName:lower()
        if lo:find("reagent bag", 1, true) or lo:find("backpack", 1, true)
            or lo:find("satchel", 1, true) or lo:find("quiver", 1, true)
            or lo:find("ammo pouch", 1, true) or lo:find("herb bag", 1, true)
            or lo:find("soul pouch", 1, true) or lo:find("mining bag", 1, true)
            or lo:find("enchanting bag", 1, true)
        then
            return true
        end
    end
    return false
end

    -- 2. Identify which itemIDs have live AH buys or are stackable commodities
    local hasAHBuy = {}
    for i = 1, #market.ledger do
        local e = market.ledger[i]
        if e.type == "BUY" and e.source == "AH" and e.itemID then
            hasAHBuy[e.itemID] = true
            -- Guard against legacy non-stackable AH buys that logged slot/aggregate counts (e.g. 32-slot bag)
            if (tonumber(e.qty) or 0) > 1 and IsNonStackableItem(e.itemID, e.name) then
                local tot = math.floor((tonumber(e.netTotal or e.gross) or 0) + 0.5)
                e.qty = 1
                if tot > 0 then
                    e.unitPrice = tot
                    e.costBasis = tot
                end
            end
        end
    end

    local purged = 0
    local purgedBuys = 0
    local purgedSells = 0
    if purgeDuplicates then
        local cleaned = {}
        local lastKeptSellByKey = {}
        for i = 1, #market.ledger do
            local e = market.ledger[i]
            local dropReason = nil

            if e.type == "BUY" and e.source == "MAIL" and e.itemID then
                local maxStack = (C_Item and C_Item.GetItemMaxStackSizeByID and C_Item.GetItemMaxStackSizeByID(e.itemID)) or 1
                if hasAHBuy[e.itemID] or maxStack > 1 then
                    dropReason = "BUY"
                end
            elseif e.type == "SELL" and e.source == "MAIL" then
                local netAmt = tonumber(e.netTotal) or 0
                local grossAmt = tonumber(e.gross) or 0
                if netAmt <= 0 and grossAmt <= 25 then
                    -- Legacy corrupted 0c sale from buyout=1 flag bug
                    dropReason = "SELL"
                else
                    local chKey = tostring(e.character or ""):lower()
                    local itemKey = (e.itemID and tostring(e.itemID)) or ("NAME:" .. tostring(e.name or ""):lower())
                    local sellKey = chKey .. "|" .. itemKey
                    local prev = lastKeptSellByKey[sellKey]
                    if prev
                        and math.abs((e.ts or 0) - (prev.ts or 0)) <= 3
                        and (tonumber(e.qty) or 0) == (tonumber(prev.qty) or 0)
                        and netAmt == (tonumber(prev.netTotal) or 0)
                        and tostring(e.counterparty or "") == tostring(prev.counterparty or "")
                    then
                        dropReason = "SELL"
                    else
                        lastKeptSellByKey[sellKey] = e
                    end
                end
            end

            if dropReason == "BUY" then
                purged = purged + 1
                purgedBuys = purgedBuys + 1
            elseif dropReason == "SELL" then
                purged = purged + 1
                purgedSells = purgedSells + 1
            else
                table.insert(cleaned, e)
            end
        end
        market.ledger = cleaned
        market.pendingMailMatches = {}
    end

    -- 3. Preserve any pre-Ledger manual investments (items with NO AH/MAIL buys in ledger)
    local hasAutoActivity = {}
    for i = 1, #market.ledger do
        local e = market.ledger[i]
        if e.itemID and (e.source == "AH" or e.source == "MAIL") then
            hasAutoActivity[e.itemID] = true
        end
    end

    local oldInvestments = market.investments
    local rebuiltInv = {}
    for itemID, oldInv in pairs(oldInvestments) do
        if type(oldInv) == "table" and not hasAutoActivity[itemID] then
            -- Keep pre-Ledger manual investment intact and ensure byChar exists for char filtering
            if type(oldInv.byChar) ~= "table" then
                local ch = (type(oldInv.holder) == "string" and oldInv.holder ~= "") and oldInv.holder:match("^%s*([^,]+)") or "Alt"
                ch = ch:match("^%s*(.-)%s*$")
                oldInv.byChar = {
                    [ch] = {
                        qty            = oldInv.qty or 0,
                        avgCost        = oldInv.avgCost or 0,
                        totalCost      = oldInv.totalCost or ((oldInv.qty or 0) * (oldInv.avgCost or 0)),
                        realizedProfit = oldInv.realizedProfit or 0,
                    },
                }
            end
            rebuiltInv[itemID] = oldInv
        end
    end

    -- 4. Replay every auto-tracked BUY and SELL chronologically
    local replayed = 0
    for i = 1, #market.ledger do
        local e = market.ledger[i]
        local itemID = tonumber(e.itemID)
        if itemID and itemID > 0 and hasAutoActivity[itemID] then
            local ch = (type(e.character) == "string" and e.character ~= "") and e.character or "Alt"
            local qty = math.max(0, math.floor((tonumber(e.qty) or 0) + 0.5))

            if e.type == "BUY" and qty > 0 then
                local totalCost = math.floor((tonumber(e.netTotal or e.gross) or 0) + 0.5)
                local unitPrice = (qty > 0) and math.max(1, math.floor((totalCost / qty) + 0.5)) or 0
                local inv = rebuiltInv[itemID]
                if not inv then
                    inv = {
                        qty            = qty,
                        avgCost        = unitPrice,
                        totalCost      = totalCost,
                        realizedProfit = 0,
                        holder         = ch,
                        byChar         = {
                            [ch] = {
                                qty            = qty,
                                avgCost        = unitPrice,
                                totalCost      = totalCost,
                                realizedProfit = 0,
                            },
                        },
                        name           = e.name,
                        icon           = e.icon,
                        quality        = e.quality,
                        notes          = (oldInvestments[itemID] and oldInvestments[itemID].notes) or "",
                        source         = e.source or "AH",
                        lastBuyTs      = e.ts or 0,
                        updatedAt      = e.ts or 0,
                    }
                    rebuiltInv[itemID] = inv
                else
                    local newQty = (inv.qty or 0) + qty
                    local newTotal = (inv.totalCost or 0) + totalCost
                    inv.qty = newQty
                    inv.totalCost = newTotal
                    inv.avgCost = (newQty > 0) and math.floor((newTotal / newQty) + 0.5) or unitPrice
                    if not inv.holder or inv.holder == "" then
                        inv.holder = ch
                    elseif not inv.holder:find(ch, 1, true) then
                        inv.holder = inv.holder .. ", " .. ch
                    end
                    local cb = inv.byChar[ch]
                    if not cb then
                        inv.byChar[ch] = {
                            qty            = qty,
                            avgCost        = unitPrice,
                            totalCost      = totalCost,
                            realizedProfit = 0,
                        }
                    else
                        local cq = (cb.qty or 0) + qty
                        local ct = (cb.totalCost or 0) + totalCost
                        cb.qty = cq
                        cb.totalCost = ct
                        cb.avgCost = (cq > 0) and math.floor((ct / cq) + 0.5) or unitPrice
                    end
                    inv.lastBuyTs = math.max(inv.lastBuyTs or 0, e.ts or 0)
                    inv.updatedAt = math.max(inv.updatedAt or 0, e.ts or 0)
                end
                replayed = replayed + 1

            elseif e.type == "SELL" and qty > 0 then
                local netProceeds = math.floor((tonumber(e.netTotal) or 0) + 0.5)
                local inv = rebuiltInv[itemID]
                if inv and (inv.qty or 0) > 0 then
                    local matchedQty = math.min(qty, inv.qty)
                    local costBasis = matchedQty * (inv.avgCost or 0)
                    local matchedNet = (matchedQty == qty) and netProceeds or math.floor((netProceeds * (matchedQty / qty)) + 0.5)
                    local profit = matchedNet - costBasis

                    inv.qty = inv.qty - matchedQty
                    inv.totalCost = inv.qty * (inv.avgCost or 0)
                    inv.realizedProfit = (inv.realizedProfit or 0) + profit
                    inv.lastSellTs = math.max(inv.lastSellTs or 0, e.ts or 0)
                    inv.updatedAt = math.max(inv.updatedAt or 0, e.ts or 0)

                    local cb = inv.byChar[ch]
                    if cb and (cb.qty or 0) > 0 then
                        local cTake = math.min(matchedQty, cb.qty)
                        cb.qty = cb.qty - cTake
                        cb.totalCost = cb.qty * (cb.avgCost or inv.avgCost or 0)
                        cb.realizedProfit = (cb.realizedProfit or 0) + profit
                    else
                        if not cb then
                            cb = { qty = 0, avgCost = inv.avgCost or 0, totalCost = 0, realizedProfit = 0 }
                            inv.byChar[ch] = cb
                        end
                        cb.realizedProfit = (cb.realizedProfit or 0) + profit
                        local rem = matchedQty
                        for otherCh, other in pairs(inv.byChar) do
                            if otherCh ~= ch and rem > 0 and (other.qty or 0) > 0 then
                                local take = math.min(rem, other.qty)
                                other.qty = other.qty - take
                                other.totalCost = other.qty * (other.avgCost or inv.avgCost or 0)
                                rem = rem - take
                            end
                        end
                    end

                    e.matchedQty = matchedQty
                    e.costBasis  = costBasis
                    e.profit     = profit
                    e.roiPct     = (costBasis > 0) and ((profit / costBasis) * 100) or nil
                    e.matched    = (matchedQty == qty) and "FULL" or "PARTIAL"
                else
                    e.matchedQty = 0
                    e.costBasis  = nil
                    e.profit     = nil
                    e.roiPct     = nil
                    e.matched    = "UNTRACKED"
                end
                replayed = replayed + 1
            end
        end
    end

    -- Preserve manually cleared items that had 0 qty and no remaining ledger entries? No, only active rebuilt ones.
    market.investments = rebuiltInv
    self:RefreshAllCharGoldInvValues(market)

    if not silent then
        NS:FireCallback("DATA_UPDATED", nil, "LEDGER_REBUILT")
    end
    return { purged = purged, purgedBuys = purgedBuys, purgedSells = purgedSells, replayed = replayed }
end

function DB:DeleteLedgerEntry(entryId, skipInventorySync)
    local market = self:GetActiveMarket()
    local ledger = market.ledger or {}
    for i = #ledger, 1, -1 do
        local e = ledger[i]
        if e.id == entryId then
            table.remove(ledger, i)

            -- Keep Inventory in sync when deleting an erroneous BUY/SELL ledger entry
            if not skipInventorySync and e.itemID and market.investments and market.investments[e.itemID] then
                local inv = market.investments[e.itemID]
                if e.type == "BUY" and (e.qty or 0) > 0 then
                    local newQty = math.max(0, (inv.qty or 0) - e.qty)
                    local removedCost = e.costBasis or e.netTotal or e.gross or 0
                    local prevTotal = inv.totalCost or ((inv.qty or 0) * (inv.avgCost or 0))
                    local newTotal = math.max(0, prevTotal - removedCost)
                    inv.qty = newQty
                    if newQty > 0 then
                        inv.totalCost = (newTotal > 0) and newTotal or (newQty * (inv.avgCost or 0))
                        inv.avgCost = math.floor((inv.totalCost / newQty) + 0.5)
                    else
                        inv.totalCost = 0
                    end
                    inv.updatedAt = (time and time()) or 0
                elseif e.type == "SELL" and (e.matchedQty or 0) > 0 then
                    local restoredQty = e.matchedQty
                    inv.qty = (inv.qty or 0) + restoredQty
                    inv.totalCost = inv.qty * (inv.avgCost or 0)
                    if e.profit ~= nil then
                        inv.realizedProfit = (inv.realizedProfit or 0) - e.profit
                    end
                    inv.updatedAt = (time and time()) or 0
                end
            end

            NS:FireCallback("DATA_UPDATED", e.itemID, "LEDGER_DELETED")
            return true
        end
    end
    return false
end

function DB:AddPendingMailMatch(itemID, qty, totalPrice, ts)
    if demoModeActive or not itemID or not qty or qty <= 0 then return end
    local market = self:GetActiveMarket()
    local list = market.pendingMailMatches
    local now = ts or (time and time()) or 0

    -- Prune stale pending matches (> 72h old)
    for i = #list, 1, -1 do
        if (now - (list[i].ts or 0)) > (72 * 3600) or (list[i].qty or 0) <= 0 then
            table.remove(list, i)
        end
    end

    table.insert(list, {
        itemID = tonumber(itemID),
        qty    = math.floor(qty + 0.5),
        total  = math.floor((totalPrice or 0) + 0.5),
        ts     = now,
    })
end

-- Matches and consumes pending live-AH purchases when items are collected from Mailbox.
-- Handles BOTH single-mail deliveries (even when Blizzard's commodity invoice reports
-- unit price vs total price) AND split multi-seller commodity mails (e.g. 8 bought -> 5 + 3 mailed).
-- Returns: fullyMatched (boolean), remainingUnmatchedQty (number)
function DB:ConsumePendingMailMatch(itemID, qty, totalPrice, nowTs)
    if demoModeActive or not itemID or not qty or qty <= 0 then return false, qty or 0 end
    local market = self:GetActiveMarket()
    local list = market.pendingMailMatches
    local now = nowTs or (time and time()) or 0
    local idNum = tonumber(itemID)
    local qNum = math.floor(qty + 0.5)
    local tNum = math.floor((totalPrice or 0) + 0.5)

    -- Prune expired/empty entries first
    for i = #list, 1, -1 do
        if (now - (list[i].ts or 0)) > (72 * 3600) or (list[i].qty or 0) <= 0 then
            table.remove(list, i)
        end
    end

    -- Pass 1: Exact itemID + qty + close totalPrice match
    for i = 1, #list do
        local m = list[i]
        if m.itemID == idNum and m.qty == qNum and tNum > 0 and math.abs((m.total or 0) - tNum) <= math.max(5, qNum) then
            table.remove(list, i)
            return true, 0
        end
    end

    -- Pass 2: Exact itemID + qty match (covers commodity invoices where bid/buyout is unit price)
    for i = 1, #list do
        local m = list[i]
        if m.itemID == idNum and m.qty == qNum then
            table.remove(list, i)
            return true, 0
        end
    end

    -- Pass 3: Partial / split-mail consumption across pending live-AH buys for the same itemID
    local remaining = qNum
    for i = 1, #list do
        local m = list[i]
        if m.itemID == idNum and (m.qty or 0) > 0 and remaining > 0 then
            local take = math.min(m.qty, remaining)
            m.qty = m.qty - take
            remaining = remaining - take
        end
    end

    -- Clean up depleted entries
    for i = #list, 1, -1 do
        if (list[i].qty or 0) <= 0 then
            table.remove(list, i)
        end
    end

    return (remaining == 0), remaining
end

-- Checks whether a matching live AH BUY already exists in the ledger within `windowSecs`
-- (backup deduplication guard for non-commodity MAIL buyer invoices across /reload).
function DB:HasRecentAHBuy(itemID, qty, totalPrice, windowSecs, nowTs, marketOverride)
    itemID = tonumber(itemID)
    qty = math.floor((tonumber(qty) or 0) + 0.5)
    totalPrice = math.floor((tonumber(totalPrice) or 0) + 0.5)
    if not itemID or itemID <= 0 or qty <= 0 then return false end

    local market = marketOverride or self:GetActiveMarket()
    local ledger = market and market.ledger
    if type(ledger) ~= "table" or #ledger == 0 then return false end

    local now = nowTs or (time and time()) or 0
    local win = windowSecs or 600
    local me = GetPlayerName("")
    local meLower = me:lower()

    for i = #ledger, 1, -1 do
        local e = ledger[i]
        if type(e) == "table" then
            local ets = tonumber(e.ts) or 0
            if now > 0 and ets > 0 and (now - ets) > win then
                break
            end
            if e.type == "BUY" and e.source == "AH" and tonumber(e.itemID) == itemID
                and math.floor((tonumber(e.qty) or 0) + 0.5) == qty
            then
                local eTot = math.floor((tonumber(e.netTotal or e.gross) or 0) + 0.5)
                local sameChar = (meLower == "") or (tostring(e.character or ""):lower() == meLower)
                if sameChar and (totalPrice <= 0 or math.abs(eTot - totalPrice) <= math.max(5, qty)) then
                    return true
                end
            end
        end
    end
    return false
end

-- Non-destructive accounting & Net Worth anomaly sanitizer (v8 schema migration):
--   1. Clamps non-stackable AH buys that logged bogus stack counts (e.g. 32-slot bag logged as qty=32)
--   2. Purges duplicate Open-All non-commodity MAIL buys matching a live AH buy within 15m
--   3. Clears stale pendingMailMatches for non-stackable items
--   4. Adjusts active investments ONLY for items still present (never resurrects manually deleted items!)
--   5. Cleans phantom chart spikes in charGold.history caused by clamped qty bugs & refreshes invValue
function DB:SanitizeAccountingAnomalies(marketOverride)
    if demoModeActive and not marketOverride then
        return { clampedBuys = 0, purgedDupBuys = 0, fixedHistoryPoints = 0 }
    end
    local market = marketOverride or self:GetActiveMarket()
    if type(market) ~= "table" then
        return { clampedBuys = 0, purgedDupBuys = 0, fixedHistoryPoints = 0 }
    end

    local ledger = (type(market.ledger) == "table") and market.ledger or {}
    local investments = (type(market.investments) == "table") and market.investments or {}
    local cutRate = (NS.Analytics and NS.Analytics.GetAHCutRate()) or 0.05

    local clampedBuys = 0
    local purgedDupBuys = 0
    local fixedHistoryPoints = 0
    local phantomSpikes = {} -- { { char, ts, excessCopper } }

    -- Helper matching IsNonStackableItem (works even before item cache warms up)
    local function CheckNonStackable(itemID, itemName)
        if itemID and itemID > 0 then
            if C_Item and C_Item.GetItemMaxStackSizeByID then
                local ms = tonumber(C_Item.GetItemMaxStackSizeByID(itemID))
                if ms and ms > 1 then return false end
                if ms and ms == 1 then return true end
            end
            if NS.Compat and NS.Compat.GetItemInfo then
                local _, _, _, _, _, _, _, stackCount = NS.Compat.GetItemInfo(itemID)
                local ms = tonumber(stackCount)
                if ms and ms > 1 then return false end
                if ms and ms == 1 then return true end
            end
        end
        if type(itemName) == "string" and itemName ~= "" then
            local lo = itemName:lower()
            if lo:find("reagent bag", 1, true) or lo:find("backpack", 1, true)
                or lo:find("satchel", 1, true) or lo:find("quiver", 1, true)
                or lo:find("ammo pouch", 1, true) or lo:find("herb bag", 1, true)
                or lo:find("soul pouch", 1, true) or lo:find("mining bag", 1, true)
                or lo:find("enchanting bag", 1, true)
            then
                return true
            end
        end
        return false
    end

    local function TrimActiveInvestmentQty(itemID, charName, removeQty, removeCost)
        local inv = investments[itemID]
        if type(inv) ~= "table" or (inv.qty or 0) <= 0 or removeQty <= 0 then return end
        local chLower = tostring(charName or ""):lower()
        if type(inv.byChar) == "table" then
            for cKey, cb in pairs(inv.byChar) do
                if cKey:lower() == chLower and type(cb) == "table" and (cb.qty or 0) > 0 then
                    local take = math.min(cb.qty, removeQty)
                    cb.qty = cb.qty - take
                    if removeCost and removeCost > 0 then
                        cb.totalCost = math.max(0, (cb.totalCost or 0) - removeCost)
                    end
                    cb.avgCost = (cb.qty > 0) and math.floor((cb.totalCost / cb.qty) + 0.5) or (cb.avgCost or 0)
                    break
                end
            end
            local newQ, newC = 0, 0
            for _, cb in pairs(inv.byChar) do
                if type(cb) == "table" and (cb.qty or 0) > 0 then
                    newQ = newQ + cb.qty
                    newC = newC + (cb.totalCost or 0)
                end
            end
            inv.qty = newQ
            inv.totalCost = math.floor(newC + 0.5)
            if newQ > 0 then
                inv.avgCost = math.floor((inv.totalCost / newQ) + 0.5)
            end
            RebuildInvHolderString(inv)
        else
            inv.qty = math.max(0, (inv.qty or 0) - removeQty)
            if removeCost and removeCost > 0 then
                inv.totalCost = math.max(0, (inv.totalCost or 0) - removeCost)
            end
            if inv.qty > 0 then
                inv.avgCost = math.floor((inv.totalCost / inv.qty) + 0.5)
            end
        end
    end

    -- Pass 1 & 2: Clamp bad non-stackable AH BUY qty > 1 and purge duplicate Open-All BUY|MAIL rows
    local recentAHBuys = {}
    local keptLedger = {}
    for i = 1, #ledger do
        local e = ledger[i]
        local drop = false
        if type(e) == "table" and e.type == "BUY" and e.itemID then
            local idNum = tonumber(e.itemID)
            local qtyNum = math.floor((tonumber(e.qty) or 0) + 0.5)
            local totNum = math.floor((tonumber(e.netTotal or e.gross) or 0) + 0.5)
            local chKey = tostring(e.character or ""):lower()

            if e.source == "AH" then
                if qtyNum > 1 and CheckNonStackable(idNum, e.name) then
                    local phantomQty = qtyNum - 1
                    e.qty = 1
                    if totNum > 0 then
                        e.unitPrice = totNum
                        e.costBasis = totNum
                    end
                    clampedBuys = clampedBuys + 1
                    TrimActiveInvestmentQty(idNum, e.character, phantomQty, 0)

                    -- Compute exact phantom Net Worth excess for chart history cleanup
                    local hist = market.history and market.history[idNum] or nil
                    local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
                    local unitVal = (latest and latest.min and latest.min > 0)
                        and math.floor((latest.min * (1 - cutRate)) + 0.5)
                        or totNum
                    if unitVal > 0 then
                        table.insert(phantomSpikes, {
                            char = chKey,
                            ts   = tonumber(e.ts) or 0,
                            excess = phantomQty * unitVal,
                        })
                    end
                end
                table.insert(recentAHBuys, {
                    itemID = idNum,
                    qty    = math.floor((tonumber(e.qty) or 1) + 0.5),
                    total  = totNum,
                    char   = chKey,
                    ts     = tonumber(e.ts) or 0,
                    used   = false,
                })
            elseif e.source == "MAIL" then
                for j = #recentAHBuys, 1, -1 do
                    local a = recentAHBuys[j]
                    if not a.used and a.itemID == idNum and a.char == chKey
                        and a.qty == qtyNum
                        and math.abs(a.total - totNum) <= math.max(5, qtyNum)
                        and math.abs((tonumber(e.ts) or 0) - a.ts) <= 900
                    then
                        a.used = true
                        drop = true
                        purgedDupBuys = purgedDupBuys + 1
                        TrimActiveInvestmentQty(idNum, e.character, qtyNum, totNum)
                        break
                    end
                end
            end
        end
        if not drop then
            table.insert(keptLedger, e)
        end
    end
    market.ledger = keptLedger

    -- Pass 3: Clean stale/corrupted pendingMailMatches for non-stackable items
    if type(market.pendingMailMatches) == "table" then
        for i = #market.pendingMailMatches, 1, -1 do
            local pm = market.pendingMailMatches[i]
            if type(pm) == "table" and (tonumber(pm.qty) or 0) > 1 and CheckNonStackable(tonumber(pm.itemID), nil) then
                table.remove(market.pendingMailMatches, i)
            end
        end
    end

    -- Pass 4: Clean phantom chart spikes in charGold.history and refresh current invValue
    if #phantomSpikes > 0 and type(market.charGold) == "table" then
        for ch, rec in pairs(market.charGold) do
            if type(rec) == "table" and type(rec.history) == "table" then
                local chLower = ch:lower()
                for si = 1, #phantomSpikes do
                    local sp = phantomSpikes[si]
                    if sp.char == chLower and sp.excess > 0 then
                        for hi = 1, #rec.history do
                            local pt = rec.history[hi]
                            if type(pt) == "table" and (tonumber(pt[1]) or 0) >= sp.ts and (tonumber(pt[3]) or 0) >= sp.excess then
                                pt[3] = math.max(0, math.floor((tonumber(pt[3]) or 0) - sp.excess))
                                fixedHistoryPoints = fixedHistoryPoints + 1
                            end
                        end
                    end
                end
            end
        end
    end

    self:RefreshAllCharGoldInvValues(market)
    if (clampedBuys > 0 or purgedDupBuys > 0 or fixedHistoryPoints > 0) and not marketOverride then
        NS:FireCallback("DATA_UPDATED", nil, "GOLD_UPDATED")
    end

    return {
        clampedBuys = clampedBuys,
        purgedDupBuys = purgedDupBuys,
        fixedHistoryPoints = fixedHistoryPoints,
    }
end

function DB:GetActiveMarket()
    return self:GetMarket(self:GetActiveMarketKey())
end

--------------------------------------------------------------------------------
-- Pre-Populate All Profession Materials
--------------------------------------------------------------------------------

function DB:SeedProfessionMaterials(silent)
    if demoModeActive then return 0 end
    if not NS.Catalog or not NS.Catalog.ITEMS then return 0 end

    local market = self:GetActiveMarket()

    -- Ensure all profession groups exist
    local groupSet = {}
    for i = 1, #market.groups do
        groupSet[market.groups[i]] = true
    end
    for i = 1, #NS.Catalog.PROFESSION_GROUPS do
        local g = NS.Catalog.PROFESSION_GROUPS[i]
        if not groupSet[g] then
            table.insert(market.groups, g)
            groupSet[g] = true
        end
    end

    local now = (time and time()) or 0
    local added = 0
    for i = 1, #NS.Catalog.ITEMS do
        local spec = NS.Catalog.ITEMS[i]
        local itemID, fallbackName, groupName, quality = spec[1], spec[2], spec[3], spec[4]
        if not market.watchlist[itemID] then
            local liveName, _, liveQuality, _, _, _, _, _, _, liveIcon = NS.Compat.GetItemInfo(itemID)
            if not liveName then
                NS.Compat.RequestLoadItemDataByID(itemID)
            end
            market.watchlist[itemID] = {
                itemID     = itemID,
                name       = liveName or fallbackName,
                icon       = liveIcon or NS.Compat.GetItemIconByID(itemID) or 134400,
                quality    = liveQuality ~= nil and liveQuality or quality,
                group      = groupName,
                buyTarget  = nil,
                sellTarget = nil,
                addedAt    = now,
            }
            added = added + 1
        end
    end

    market.professionsSeeded = true
    if not silent and added > 0 then
        NS.Print(string.format("Pre-populated %d crafting materials across all professions.", added))
    end
    NS:FireCallback("GROUPS_UPDATED")
    NS:FireCallback("DATA_UPDATED", nil, "PROFESSIONS_SEEDED")
    return added
end

--------------------------------------------------------------------------------
-- Groups CRUD
--------------------------------------------------------------------------------

function DB:GetGroups()
    local market = self:GetActiveMarket()
    return market.groups
end

function DB:HasGroup(groupName)
    local groups = self:GetGroups()
    for i = 1, #groups do
        if groups[i] == groupName then
            return true, i
        end
    end
    return false, nil
end

function DB:AddGroup(groupName)
    if type(groupName) ~= "string" then return false, "Invalid group name." end
    local clean = NS.SanitizeText(groupName, 32)
    if clean == "" or clean == "All" or clean == "Alerts Only" or clean == "ENTIRE_AH" then
        return false, "Reserved or empty group name."
    end
    if self:HasGroup(clean) then
        return false, "Group already exists."
    end
    local market = self:GetActiveMarket()
    table.insert(market.groups, clean)
    NS:FireCallback("GROUPS_UPDATED")
    return true
end

function DB:RenameGroup(oldName, newName)
    if type(newName) ~= "string" then return false, "Invalid group name." end
    local clean = NS.SanitizeText(newName, 32)
    if clean == "" or clean == "All" or clean == "Alerts Only" or clean == "ENTIRE_AH" then
        return false, "Reserved or empty group name."
    end
    local exists, idx = self:HasGroup(oldName)
    if not exists then return false, "Group not found." end
    if self:HasGroup(clean) then return false, "Target group name already exists." end

    local market = self:GetActiveMarket()
    market.groups[idx] = clean
    for _, item in pairs(market.watchlist) do
        if item.group == oldName then
            item.group = clean
        end
    end
    NS:FireCallback("GROUPS_UPDATED")
    NS:FireCallback("DATA_UPDATED")
    return true
end

function DB:DeleteGroup(groupName)
    local market = self:GetActiveMarket()
    if #market.groups <= 1 then
        return false, "At least one group must remain."
    end
    local exists, idx = self:HasGroup(groupName)
    if not exists then return false, "Group not found." end

    table.remove(market.groups, idx)
    local fallback = market.groups[1]
    for _, item in pairs(market.watchlist) do
        if item.group == groupName then
            item.group = fallback
        end
    end
    NS:FireCallback("GROUPS_UPDATED")
    NS:FireCallback("DATA_UPDATED")
    return true
end

--------------------------------------------------------------------------------
-- Watchlist CRUD
--------------------------------------------------------------------------------

function DB:RefreshItemMetadata(itemID, entry)
    if not itemID or not entry then return end
    local name, _, quality, _, _, _, _, _, _, icon = NS.Compat.GetItemInfo(itemID)
    if name and name ~= "" then
        entry.name = name
    end
    if quality ~= nil then
        entry.quality = quality
    end
    if icon then
        entry.icon = icon
    elseif not entry.icon then
        entry.icon = NS.Compat.GetItemIconByID(itemID)
    end
end

function DB:AddWatchItem(itemID, groupName, explicitName, explicitIcon, explicitQuality)
    itemID = NS.Compat.ParseItemID(itemID)
    if not itemID then
        return false, "Could not resolve an Item ID."
    end

    local market = self:GetActiveMarket()
    local groups = market.groups
    local name, _, quality, _, _, _, _, _, _, icon = NS.Compat.GetItemInfo(itemID)
    if not name then
        NS.Compat.RequestLoadItemDataByID(itemID)
    end
    local catSpec = NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[itemID]
    local resolvedName = name or explicitName or (catSpec and catSpec[2]) or ("Item #" .. tostring(itemID))

    local targetGroup = groupName
    if not targetGroup or targetGroup == "All" or targetGroup == "Alerts Only" or not self:HasGroup(targetGroup) then
        -- Auto-classify by profession catalog, WoW item subtype, or name pattern (fallback: Flipping)
        local guessed = (NS.Catalog and NS.Catalog.GuessGroupForItem) and NS.Catalog.GuessGroupForItem(itemID, resolvedName) or nil
        if guessed and self:HasGroup(guessed) then
            targetGroup = guessed
        elseif self:HasGroup("Flipping") then
            targetGroup = "Flipping"
        else
            targetGroup = groups[#groups] or groups[1] or "Flipping"
        end
    end

    local existing = market.watchlist[itemID]
    if existing then
        if groupName and self:HasGroup(groupName) then
            existing.group = groupName
        end
        self:RefreshItemMetadata(itemID, existing)
        NS:FireCallback("DATA_UPDATED", itemID, "WATCH_UPDATED")
        return true, existing, false
    end

    local entry = {
        itemID     = itemID,
        name       = resolvedName,
        icon       = icon or explicitIcon or NS.Compat.GetItemIconByID(itemID) or 134400,
        quality    = quality ~= nil and quality or (explicitQuality ~= nil and explicitQuality or (catSpec and catSpec[4]) or 1),
        group      = targetGroup,
        buyTarget  = nil,
        sellTarget = nil,
        addedAt    = (time and time()) or 0,
    }
    market.watchlist[itemID] = entry
    NS:FireCallback("DATA_UPDATED", itemID, "WATCH_ADDED")
    return true, entry, true
end

function DB:RemoveWatchItem(itemID)
    local market = self:GetActiveMarket()
    if market.watchlist[itemID] then
        market.watchlist[itemID] = nil
        NS:FireCallback("DATA_UPDATED", itemID, "WATCH_REMOVED")
        return true
    end
    return false
end

function DB:GetWatchItem(itemID)
    local market = self:GetActiveMarket()
    return market.watchlist[itemID]
end

function DB:GetWatchlist()
    local market = self:GetActiveMarket()
    return market.watchlist
end

function DB:GetWatchedItemIDs(groupFilter)
    local market = self:GetActiveMarket()
    local list = {}
    for itemID, entry in pairs(market.watchlist) do
        if not groupFilter or groupFilter == "All" or groupFilter == "Alerts Only" or entry.group == groupFilter then
            table.insert(list, itemID)
        end
    end
    table.sort(list)
    return list
end

function DB:GetTargetedItemIDs()
    local market = self:GetActiveMarket()
    local list = {}
    for itemID, entry in pairs(market.watchlist) do
        if entry and ((entry.buyTarget and entry.buyTarget > 0) or (entry.sellTarget and entry.sellTarget > 0)) then
            table.insert(list, itemID)
        end
    end
    table.sort(list)
    return list
end

function DB:SetItemGroup(itemID, groupName)
    local entry = self:GetWatchItem(itemID)
    if not entry or not self:HasGroup(groupName) then
        return false
    end
    entry.group = groupName
    NS:FireCallback("DATA_UPDATED", itemID, "GROUP_CHANGED")
    return true
end

function DB:SetItemTargets(itemID, buyTarget, sellTarget)
    local entry = self:GetWatchItem(itemID)
    if not entry then return false end
    entry.buyTarget = (buyTarget and buyTarget > 0) and math.floor(buyTarget + 0.5) or nil
    entry.sellTarget = (sellTarget and sellTarget > 0) and math.floor(sellTarget + 0.5) or nil
    NS:FireCallback("DATA_UPDATED", itemID, "TARGETS_CHANGED")
    return true
end

-- Unified offline item search: merges Catalog + Player Bags + Watchlist + Passive AH History
function DB:SearchOfflineItems(query, limit)
    if type(query) ~= "string" then return {} end
    local q = query:lower():match("^%s*(.-)%s*$")
    if q == "" then return {} end

    local maxResults = limit or 12
    local market = self:GetActiveMarket()
    local results = {}
    local seen = {}

    local function PushResult(itemID, name, icon, quality, source)
        if not itemID or seen[itemID] then return end
        seen[itemID] = true
        local hist = market.history[itemID]
        local latest = hist and NS.Analytics and NS.Analytics.GetLatestPoint(hist) or nil
        table.insert(results, {
            itemID  = itemID,
            name    = name or ("Item #" .. tostring(itemID)),
            icon    = icon or NS.Compat.GetItemIconByID(itemID) or 134400,
            quality = quality or 1,
            source  = source or "Catalog",
            price   = latest and latest.min or nil,
            watched = market.watchlist[itemID] ~= nil,
        })
    end

    -- 1. Direct numeric itemID lookup OR exact cached WoW item name (works for ANY gear/item WoW knows!)
    local numeric = tonumber(q)
    if numeric and numeric > 0 then
        local liveName, _, liveQual, _, _, _, _, _, _, liveIcon = NS.Compat.GetItemInfo(numeric)
        local catSpec = NS.Catalog and NS.Catalog.BY_ID and NS.Catalog.BY_ID[numeric]
        PushResult(numeric, liveName or (catSpec and catSpec[2]) or ("Item #" .. numeric), liveIcon, liveQual or (catSpec and catSpec[4]) or 1, "Item ID")
    else
        local trimmedOrig = query:match("^%s*(.-)%s*$")
        local directName, directLink, directQual, _, _, _, _, _, _, directIcon = NS.Compat.GetItemInfo(trimmedOrig)
        local directID = (directLink and NS.Compat.ParseItemID(directLink)) or NS.Compat.GetItemInfoInstant(trimmedOrig)
        if directID and directID > 0 then
            PushResult(directID, directName or trimmedOrig, directIcon, directQual or 1, "Game Cache")
        end
    end

    -- 2. Built-in Profession Catalog
    if NS.Catalog and NS.Catalog.Search then
        local catMatches = NS.Catalog.Search(q, maxResults)
        for i = 1, #catMatches do
            local m = catMatches[i]
            PushResult(m.itemID, m.name, m.icon, m.quality, m.source)
            if #results >= maxResults then return results end
        end
    end

    -- 3. Player Bags
    if NS.Catalog and NS.Catalog.SearchPlayerBags then
        local bagMatches = NS.Catalog.SearchPlayerBags(q, maxResults)
        for i = 1, #bagMatches do
            local m = bagMatches[i]
            PushResult(m.itemID, m.name, m.icon, m.quality, m.source)
            if #results >= maxResults then return results end
        end
    end

    -- 4. Passive & Watched AH History
    for itemID, entry in pairs(market.watchlist) do
        if not seen[itemID] and entry.name and entry.name:lower():find(q, 1, true) then
            PushResult(itemID, entry.name, entry.icon, entry.quality, entry.group or "Watched")
            if #results >= maxResults then return results end
        end
    end
    for itemID, hist in pairs(market.history) do
        if not seen[itemID] then
            local name = hist.name
            if not name then
                name = NS.Compat.GetItemInfo(itemID)
            end
            if name and name:lower():find(q, 1, true) then
                PushResult(itemID, name, hist.icon, hist.quality, "AH History")
                if #results >= maxResults then return results end
            end
        end
    end

    return results
end

--------------------------------------------------------------------------------
-- Price History Recording & Intraday -> Daily Compaction
--------------------------------------------------------------------------------

local function FoldPointIntoDaily(dailyTable, dayKey, minP, avgP, maxP, qty)
    local d = dailyTable[dayKey]
    if not d then
        dailyTable[dayKey] = { minP, avgP, maxP, minP, qty, 1 }
    else
        local count = d[6] or 1
        local newCount = count + 1
        d[1] = math.min(d[1], minP)
        d[2] = math.floor(((d[2] * count) + avgP) / newCount + 0.5)
        d[3] = math.max(d[3], maxP)
        d[4] = minP
        d[5] = math.floor(((d[5] * count) + qty) / newCount + 0.5)
        d[6] = newCount
    end
end

local priorityCatalogCache = nil
local function GetPriorityCatalogSet()
    if priorityCatalogCache then return priorityCatalogCache end
    local set = {}
    if NS.Catalog and type(NS.Catalog.BY_ID) == "table" then
        for id in pairs(NS.Catalog.BY_ID) do
            set[id] = true
        end
    end
    if NS.Arbitrage and type(NS.Arbitrage.RECIPES) == "table" then
        for i = 1, #NS.Arbitrage.RECIPES do
            local rec = NS.Arbitrage.RECIPES[i]
            if type(rec) == "table" then
                if rec.productID then set[rec.productID] = true end
                if type(rec.reagents) == "table" then
                    for r = 1, #rec.reagents do
                        local rid = rec.reagents[r] and rec.reagents[r][1]
                        if rid then set[rid] = true end
                    end
                end
            end
        end
    end
    priorityCatalogCache = set
    return set
end

function DB:IsPriorityHistoryItem(itemID, market)
    if not itemID then return false end
    if GetPriorityCatalogSet()[itemID] then return true end
    if type(market) == "table" then
        if market.watchlist and market.watchlist[itemID] ~= nil then return true end
        if market.investments and market.investments[itemID] ~= nil then return true end
    end
    return false
end

function DB:CompactItemHistory(itemHist, nowTs, isPriority)
    if type(itemHist) ~= "table" then return end
    local now = nowTs or (time and time()) or 0
    -- Default to priority (7-day full retention) when caller omits flag
    local priority = (isPriority ~= false)

    -- Prune expired orderBook.tiers sub-tables (>2h old) to prevent hundreds of thousands
    -- of stale tier tables from bloating SavedVariables & Lua GC while keeping wallQty/wallCost/nextPrice.
    local ob = itemHist.orderBook
    if type(ob) == "table" and type(ob.tiers) == "table" then
        local obAge = now - (tonumber(ob.updatedAt) or 0)
        if now > 0 and obAge > ORDERBOOK_TIERS_TTL_SECONDS then
            ob.tiers = nil
        elseif #ob.tiers > 12 then
            for k = #ob.tiers, 13, -1 do
                ob.tiers[k] = nil
            end
        end
    end

    local retention = priority and INTRADAY_RETENTION_SECONDS or PASSIVE_INTRADAY_RETENTION_SECONDS
    local cutoff = now - retention
    local thinCutoff = priority and 0 or (now - PASSIVE_THIN_AGE_SECONDS)
    local intraday = itemHist.intraday
    if type(intraday) ~= "table" or #intraday == 0 then return end
    if type(itemHist.daily) ~= "table" then
        itemHist.daily = {}
    end

    -- Fast path: skip sorting & table copy when already chronological, within retention, and not needing thinning
    local n = #intraday
    local needsSort = false
    local hasOld = false
    local needsThin = false
    local prevTs = -1
    local lastThinBucket = -1
    for i = 1, n do
        local ts = intraday[i][1] or 0
        if ts < prevTs then
            needsSort = true
        end
        if ts < cutoff then
            hasOld = true
        elseif (not priority) and ts < thinCutoff then
            local bkt = math.floor(ts / PASSIVE_THIN_BUCKET_SECONDS)
            if bkt == lastThinBucket then
                needsThin = true
            else
                lastThinBucket = bkt
            end
        end
        prevTs = ts
    end
    if not needsSort and not hasOld and not needsThin then
        return
    end
    if needsSort then
        table.sort(intraday, function(a, b) return a[1] < b[1] end)
    end
    if not hasOld and not needsThin then
        return
    end

    local kept = {}
    local keptBucket = -1
    for i = 1, n do
        local pt = intraday[i]
        local ts = pt[1]
        if ts < cutoff then
            local dayKey = NS.DayKeyFromTimestamp(ts)
            FoldPointIntoDaily(itemHist.daily, dayKey, pt[2], pt[3], pt[4], pt[5])
        elseif (not priority) and ts < thinCutoff then
            local bkt = math.floor(ts / PASSIVE_THIN_BUCKET_SECONDS)
            if bkt ~= keptBucket then
                keptBucket = bkt
                table.insert(kept, pt)
            else
                -- Keep latest representative point in this 4-hour bucket
                kept[#kept] = pt
            end
        else
            table.insert(kept, pt)
        end
    end
    itemHist.intraday = kept
end

function DB:CompactAll(nowTs)
    if demoModeActive then return end
    if not ForeverMarketWatchDB or not ForeverMarketWatchDB.markets then return end
    local now = nowTs or (time and time()) or 0
    local passiveCutoff = now - (PASSIVE_PRUNE_DAYS * 86400)

    for _, market in pairs(ForeverMarketWatchDB.markets) do
        if type(market.history) == "table" then
            local toRemove = {}
            for itemID, itemHist in pairs(market.history) do
                local isPriority = self:IsPriorityHistoryItem(itemID, market)
                self:CompactItemHistory(itemHist, now, isPriority)
                if not isPriority and (itemHist.lastScan or 0) < passiveCutoff then
                    table.insert(toRemove, itemID)
                end
            end
            for i = 1, #toRemove do
                market.history[toRemove[i]] = nil
            end
        end
    end
end

function DB:GetItemHistory(itemID)
    local market = self:GetActiveMarket()
    return market.history[itemID]
end

function DB:RecordSnapshot(itemID, minPrice, avgPrice, maxPrice, totalQty, timestamp, isPassive, marketKeyOverride, orderBook, silent)
    if demoModeActive then return false end
    itemID = tonumber(itemID)
    if not itemID or itemID <= 0 then return false end
    if not minPrice or minPrice <= 0 then return false end

    local now = timestamp or (time and time()) or 0
    local minP = math.floor(minPrice + 0.5)
    local avgP = math.floor((avgPrice and avgPrice > 0 and avgPrice or minP) + 0.5)
    local maxP = math.floor((maxPrice and maxPrice > 0 and maxPrice or minP) + 0.5)
    if maxP < minP then maxP = minP end
    local qty = math.max(0, math.floor((totalQty or 0) + 0.5))

    local market = self:GetMarket(marketKeyOverride)
    local hist = market.history[itemID]
    if type(hist) ~= "table" then
        hist = { intraday = {}, daily = {}, lastScan = 0 }
        market.history[itemID] = hist
    end
    if type(hist.intraday) ~= "table" then hist.intraday = {} end
    if type(hist.daily) ~= "table" then hist.daily = {} end

    if not hist.name then
        local name, _, quality, _, _, _, _, _, _, icon = NS.Compat.GetItemInfo(itemID)
        if name then
            hist.name = name
            hist.quality = quality
            hist.icon = icon
        end
    end
    if market.watchlist[itemID] then
        self:RefreshItemMetadata(itemID, market.watchlist[itemID])
    end

    local intraday = hist.intraday
    local last = intraday[#intraday]

    if last and math.abs(now - last[1]) < INTRADAY_MERGE_WINDOW then
        last[1] = now
        last[2] = minP
        last[3] = avgP
        last[4] = math.max(last[4], maxP)
        last[5] = qty
    else
        table.insert(intraday, { now, minP, avgP, maxP, qty })
    end

    hist.lastScan = now

    if type(orderBook) == "table" and orderBook.wallQty then
        hist.orderBook = {
            wallQty   = orderBook.wallQty or 0,
            wallCost  = orderBook.wallCost or 0,
            nextPrice = orderBook.nextPrice or 0,
            tiers     = orderBook.tiers,
            updatedAt = now,
        }
    end

    if #intraday > 0 and intraday[1][1] < (now - INTRADAY_RETENTION_SECONDS) then
        self:CompactItemHistory(hist, now)
    end

    if not silent then
        NS:FireCallback("HISTORY_UPDATED", itemID, isPassive)
    end
    return true
end
