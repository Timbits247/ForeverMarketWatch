-- Tests.lua
-- Built-in in-game unit test runner (/fmw test) and isolated 90-day Demo Preview
-- dataset generator (/fmw demo) that never modifies real realm SavedVariables.

local _, NS = ...

--------------------------------------------------------------------------------
-- 90-Day Synthetic Demo Dataset (Isolated In-Memory Preview)
--------------------------------------------------------------------------------

local DEMO_ITEMS = {
    {
        itemID = 13468, name = "Black Lotus", icon = 134208, quality = 2,
        group = "Herbalism", basePrice = 852435, volatility = 0.14, trend = 0.08,
        baseQty = 18, buyTarget = 790000, sellTarget = 980000, phase = 0.3,
    },
    {
        itemID = 13444, name = "Major Mana Potion", icon = 134851, quality = 1,
        group = "Alchemy", basePrice = 34275, volatility = 0.18, trend = -0.04,
        baseQty = 260, buyTarget = 31000, sellTarget = 42000, phase = 1.4,
    },
    {
        itemID = 12363, name = "Arcane Crystal", icon = 134118, quality = 2,
        group = "Mining", basePrice = 621580, volatility = 0.11, trend = 0.12,
        baseQty = 35, buyTarget = 590000, sellTarget = 670000, phase = 2.1,
    },
    {
        itemID = 14047, name = "Runecloth", icon = 132903, quality = 1,
        group = "Tailoring", basePrice = 1485, volatility = 0.20, trend = 0.05,
        baseQty = 640, buyTarget = 1250, sellTarget = 1900, phase = 0.9,
    },
    {
        itemID = 14344, name = "Large Brilliant Shard", icon = 132884, quality = 3,
        group = "Enchanting", basePrice = 42540, volatility = 0.15, trend = -0.05,
        baseQty = 48, buyTarget = 39000, sellTarget = 50000, phase = 2.8,
    },
    {
        itemID = 15417, name = "Devilsaur Leather", icon = 134254, quality = 2,
        group = "Skinning", basePrice = 118560, volatility = 0.16, trend = 0.06,
        baseQty = 42, buyTarget = 105000, sellTarget = 135000, phase = 1.9,
    },
}

local function BuildDemoMarket()
    local now = (time and time()) or 1763830000
    local market = {
        groups = {
            "Herbalism", "Mining", "Skinning", "Tailoring",
            "Enchanting", "Alchemy", "Blacksmithing & Eng", "Cooking & Fishing",
        },
        watchlist = {},
        history = {},
        investments = {
            [13468] = {
                qty = 12, avgCost = 815000, totalCost = 9780000,
                realizedProfit = 145000, holder = "Bankalt", notes = "Hold for Tue raid",
                name = "Black Lotus", icon = 134208, quality = 2,
                updatedAt = now - 86400,
            },
            [13444] = {
                qty = 80, avgCost = 29500, totalCost = 2360000,
                realizedProfit = 42000, holder = "Mainchar, Bankalt", notes = "Raid dips",
                name = "Major Mana Potion", icon = 134851, quality = 1,
                updatedAt = now - 43200,
            },
        },
        ledger = {
            {
                id = 1, ts = now - (3 * 86400), type = "BUY", itemID = 13468,
                name = "Black Lotus", icon = 134208, quality = 2, qty = 15,
                unitPrice = 815000, gross = 12225000, ahCut = 0, netTotal = 12225000,
                costBasis = 12225000, profit = nil, roiPct = nil, matched = "BUY",
                character = "Bankalt", counterparty = "", source = "AH",
            },
            {
                id = 2, ts = now - (2 * 86400), type = "SELL", itemID = 13468,
                name = "Black Lotus", icon = 134208, quality = 2, qty = 3, matchedQty = 3,
                unitPrice = 910000, gross = 2730000, ahCut = 136500, netTotal = 2593500,
                costBasis = 2445000, profit = 148500, roiPct = 6.07, matched = "FULL",
                character = "Bankalt", counterparty = "Raiderone", source = "MAIL",
            },
            {
                id = 3, ts = now - (1 * 86400), type = "BUY", itemID = 13444,
                name = "Major Mana Potion", icon = 134851, quality = 1, qty = 100,
                unitPrice = 29500, gross = 2950000, ahCut = 0, netTotal = 2950000,
                costBasis = 2950000, profit = nil, roiPct = nil, matched = "BUY",
                character = "Mainchar", counterparty = "", source = "AH",
            },
            {
                id = 4, ts = now - (6 * 3600), type = "SELL", itemID = 13444,
                name = "Major Mana Potion", icon = 134851, quality = 1, qty = 20, matchedQty = 20,
                unitPrice = 33200, gross = 664000, ahCut = 33200, netTotal = 630800,
                costBasis = 590000, profit = 40800, roiPct = 6.92, matched = "FULL",
                character = "Bankalt", counterparty = "Healbot", source = "MAIL",
            },
        },
        ledgerNextId = 5,
        pendingMailMatches = {},
        charGold = {
            Bankalt = { current = 0, invValue = 9780000, updatedAt = now, history = {} },
            Mainchar = { current = 0, invValue = 2360000, updatedAt = now, history = {} },
        },
        charMeta = {
            Bankalt = { seedCapital = 500000, transfersIn = 500000, transfersOut = 0 },
            Mainchar = { seedCapital = 0, transfersIn = 0, transfersOut = 500000 },
        },
        transfers = {
            { ts = now - (14 * 86400), fromChar = "Mainchar", toChar = "Bankalt", amount = 500000 },
        },
        ownedAuctions = {
            Bankalt = {
                updatedAt = now - 120,
                list = {
                    { auctionID = 9001, itemID = 13468, name = "Black Lotus", icon = 134208, quality = 2, qty = 2, unitPrice = 920000, totalBuyout = 1840000 },
                    { auctionID = 9002, itemID = 13444, name = "Major Mana Potion", icon = 134851, quality = 1, qty = 20, unitPrice = 24000, totalBuyout = 480000 },
                },
            },
        },
        pinned = {
            [13468] = true,
            [13444] = true,
            [12363] = true,
            [14047] = true,
            [14344] = true,
            [15417] = true,
        },
        lastAutoScan = now,
    }

    for idx = 1, #DEMO_ITEMS do
        local spec = DEMO_ITEMS[idx]
        market.watchlist[spec.itemID] = {
            itemID     = spec.itemID,
            name       = spec.name,
            icon       = spec.icon,
            quality    = spec.quality,
            group      = spec.group,
            buyTarget  = spec.buyTarget,
            sellTarget = spec.sellTarget,
            addedAt    = now - (90 * 86400),
        }

        local daily = {}
        local intraday = {}

        for d = 90, 8, -1 do
            local ts = now - (d * 86400)
            local dayKey = NS.DayKeyFromTimestamp(ts)
            local progress = (90 - d) / 90
            local wave = math.sin((d * 0.85) + spec.phase) * spec.volatility
            local raidSpike = ((d % 7) == 2 or (d % 7) == 3) and 0.07 or -0.02
            local factor = 1 + (spec.trend * progress) + wave + raidSpike
            local minP = math.max(15, math.floor(spec.basePrice * factor) + ((d * 17) % 97))
            local avgP = math.floor(minP * 1.07)
            local maxP = math.floor(minP * (1.16 + (math.abs(math.cos(d)) * 0.12)))
            local qty  = math.max(2, math.floor(spec.baseQty * (1 - wave * 0.7)))
            daily[dayKey] = { minP, avgP, maxP, minP, qty, 5 }
        end

        for h = 168, 0, -6 do
            local ts = now - (h * 3600)
            local dayFloat = h / 24
            local wave = math.sin((dayFloat * 0.95) + spec.phase) * spec.volatility
            local micro = math.cos(h * 0.4 + idx) * 0.04
            local factor = 1 + spec.trend + wave + micro
            local minP = math.max(15, math.floor(spec.basePrice * factor) + ((h * 13) % 89))
            local avgP = math.floor(minP * 1.06)
            local maxP = math.floor(minP * 1.18)
            local qty  = math.max(2, math.floor(spec.baseQty * (1 - wave * 0.65)))
            table.insert(intraday, { ts, minP, avgP, maxP, qty })
        end

        if spec.itemID == 13444 then
            intraday[#intraday][2] = 24245 -- Below 31000 buyTarget AND 30-day low!
        elseif spec.itemID == 14047 then
            intraday[#intraday][2] = 1095  -- Triggers 7-day & 24h low!
        elseif spec.itemID == 14344 then
            intraday[#intraday][2] = 35120 -- Triggers 24h low!
        elseif spec.itemID == 12363 then
            intraday[#intraday][2] = 685420 -- Above 670000 sellTarget (68g 54s 20c)
        end

        local latestMin = intraday[#intraday][2]
        local demoWallQty = math.max(4, math.floor(spec.baseQty * 0.18))
        market.history[spec.itemID] = {
            name      = spec.name,
            icon      = spec.icon,
            quality   = spec.quality,
            daily     = daily,
            intraday  = intraday,
            orderBook = {
                wallQty   = demoWallQty,
                wallCost  = math.floor(demoWallQty * latestMin * 1.04),
                nextPrice = math.floor(latestMin * 1.12),
                updatedAt = now - 240,
            },
            lastScan  = now - 240,
        }
    end

    -- Populate realistic 30-day multi-character gold curves for Demo Preview
    local bankGold = 500000 -- 50g starting seed
    local mainGold = 320000 -- 32g main
    for d = 30, 0, -1 do
        local ts = now - (d * 86400)
        local waveB = math.floor(math.sin(d * 0.55) * 35000)
        local trendB = (30 - d) * 14500
        local bVal = math.max(120000, bankGold + trendB + waveB)
        local bInv = 300000 + ((30 - d) * 8500)
        table.insert(market.charGold.Bankalt.history, { ts, bVal, bInv })
        market.charGold.Bankalt.current = bVal
        market.charGold.Bankalt.invValue = bInv
        market.charGold.Bankalt.updatedAt = ts

        local waveM = math.floor(math.cos(d * 0.4) * 22000)
        local trendM = (30 - d) * 6800
        local mVal = math.max(80000, mainGold + trendM + waveM)
        local mInv = 120000 + ((30 - d) * 2500)
        table.insert(market.charGold.Mainchar.history, { ts + 1800, mVal, mInv })
        market.charGold.Mainchar.current = mVal
        market.charGold.Mainchar.invValue = mInv
        market.charGold.Mainchar.updatedAt = ts + 1800
    end

    return market
end

function NS.ToggleDemoMode()
    if NS.DB:IsDemoMode() then
        NS.DB:SetDemoMode(false)
        NS.Print("Demo Preview OFF — switched back to live market: " .. NS.DB:GetActiveMarketKey())
    else
        NS.DB:SetDemoMode(true, BuildDemoMarket())
        NS.Print("Demo Preview ON — showing 90 days of isolated sample data (real AH data untouched). Run /fmw demo again to exit.")
    end
end

--------------------------------------------------------------------------------
-- In-Game Unit Self-Test Suite (/fmw test)
--------------------------------------------------------------------------------

function NS.RunSelfTests()
    local passed = 0
    local failed = 0

    local function AssertEq(label, actual, expected)
        if actual == expected then
            passed = passed + 1
        else
            failed = failed + 1
            NS.PrintError(string.format("FAIL [%s]: expected '%s', got '%s'", label, tostring(expected), tostring(actual)))
        end
    end

    local function AssertTrue(label, cond)
        if cond then
            passed = passed + 1
        else
            failed = failed + 1
            NS.PrintError("FAIL [" .. label .. "]: condition was false")
        end
    end

    -- 1. Money parsing & full Gold/Silver/Copper formatting
    AssertEq("ParseMoney 2g 50s 25c", NS.ParseMoney("2g 50s 25c"), 25025)
    AssertEq("ParseMoney 1.5g", NS.ParseMoney("1.5g"), 15000)
    AssertEq("ParseMoney plain gold", NS.ParseMoney("4.25"), 42500)
    AssertEq("ParseMoney 45s 12c", NS.ParseMoney("45s 12c"), 4512)
    AssertEq("ParseMoney blank", NS.ParseMoney("   "), nil)
    AssertEq("FormatMoneyPlain with copper", NS.FormatMoneyPlain(25025), "2g 50s 25c")
    AssertEq("FormatMoney compact includes copper", NS.FormatMoney(125432, true), "12g 54s 32c")
    AssertTrue("FormatMoney full includes Copper icon", (NS.FormatMoney(125432, false):find("UI%-CopperIcon") ~= nil))
    AssertTrue("FormatSignedMoney has no double plus", (NS.FormatSignedMoney(12500, true):find("%+%+") == nil))
    AssertTrue("FormatSignedPct has no double plus", (NS.FormatSignedPct(18.5, 1):find("%+%+") == nil))

    -- 2. Profession catalog & offline search
    AssertTrue("Catalog populated (>=100 mats)", NS.Catalog and #NS.Catalog.ITEMS >= 100)
    local lotusMatches = NS.Catalog.Search("lotus", 10)
    AssertTrue("Catalog search finds Black Lotus", #lotusMatches >= 1)

    -- 3. Item link & ID parsing (both Classic |cff... and modern 1.60.1/12.x |cnIQ...: links)
    AssertEq("ParseItemID numeric", NS.Compat.ParseItemID("13444"), 13444)
    AssertEq("ParseItemID link", NS.Compat.ParseItemID("|cffffffff|Hitem:13468::::::::60:::::::|h[Black Lotus]|h|r"), 13468)
    AssertEq("ParseItemID modern cnIQ link", NS.Compat.ParseItemID("|cnIQ2:|Hitem:13468::::::::60:::::::|h[Black Lotus]|h|r"), 13468)

    -- 4. Moving average calculation
    local pts = {
        { ts = 1, min = 100 },
        { ts = 2, min = 200 },
        { ts = 3, min = 300 },
        { ts = 4, min = 400 },
    }
    NS.Analytics.ApplyMovingAverage(pts, 2)
    AssertEq("SMA pt1", pts[1].ma, 100)
    AssertEq("SMA pt2", pts[2].ma, 150)
    AssertEq("SMA pt3", pts[3].ma, 250)
    AssertEq("SMA pt4", pts[4].ma, 350)

    -- 5. Target alert evaluation
    AssertEq("Alert BUY", NS.Analytics.EvaluateAlert(24000, 25000, 40000), "BUY")
    AssertEq("Alert SELL", NS.Analytics.EvaluateAlert(41000, 25000, 40000), "SELL")
    AssertEq("Alert NONE", NS.Analytics.EvaluateAlert(32000, 25000, 40000), "NONE")

    -- 6. Intraday -> Daily Compaction (anchor both samples to midday so +1h never crosses midnight!)
    local baseNow = (time and time()) or 1795392000
    local anchorMidday = baseNow - (10 * 86400)
    if date then
        local d = date("*t", anchorMidday)
        if type(d) == "table" and d.hour and d.min and d.sec then
            anchorMidday = anchorMidday - ((d.hour * 3600) + (d.min * 60) + d.sec) + (12 * 3600)
        end
    end
    local oldTs1 = anchorMidday
    local oldTs2 = oldTs1 + 3600
    local recentTs = baseNow - 3600
    local testHist = {
        intraday = {
            { oldTs1, 10000, 12000, 15000, 20 },
            { oldTs2, 14000, 16000, 18000, 40 },
            { recentTs, 11000, 11500, 13000, 30 },
        },
        daily = {},
    }
    NS.DB:CompactItemHistory(testHist, baseNow)
    AssertEq("Compaction kept recent intraday", #testHist.intraday, 1)
    local dayKey = NS.DayKeyFromTimestamp(oldTs1)
    local folded = testHist.daily[dayKey]
    AssertTrue("Compaction created daily bucket", folded ~= nil)
    if folded then
        AssertEq("Daily min", folded[1], 10000)
        AssertEq("Daily avg", folded[2], 14000)
        AssertEq("Daily max", folded[3], 18000)
        AssertEq("Daily avgQty", folded[5], 30)
        AssertEq("Daily samples", folded[6], 2)
    end

    -- 7. Series builder across timeframes
    local series30 = NS.Analytics.BuildSeries(testHist, "30D", baseNow)
    AssertEq("Series 30D combines daily + intraday", #series30, 2)
    local series1D = NS.Analytics.BuildSeries(testHist, "1D", baseNow)
    AssertEq("Series 1D only recent", #series1D, 1)

    -- 8. External Blizzard API Feed merge & deduplication
    local mockMarket = { watchlist = {}, history = {} }
    local factionKey = NS.DB:GetActiveMarketKey():match("%-([^-]+)$") or "Neutral"
    local mockFeed = {
        syncedAt = baseNow,
        houses = {
            [factionKey] = {
                [13468] = {
                    intraday = {
                        { baseNow - 7200, 100000, 105000, 115000, 20 },
                        { baseNow - 3600, 102000, 107000, 118000, 24 },
                    },
                    daily = {
                        [20261110] = { 95000, 101000, 112000, 99000, 19, 12 },
                    },
                    lastScan = baseNow - 3600,
                },
            },
        },
    }
    local merged1 = NS.DB:MergeExternalFeed(mockFeed, mockMarket)
    local merged2 = NS.DB:MergeExternalFeed(mockFeed, mockMarket) -- idempotent re-merge
    AssertEq("External feed merged 1 item", merged1, 1)
    AssertEq("External feed re-merge idempotent", merged2, 1)
    AssertEq("External feed intraday deduped", #mockMarket.history[13468].intraday, 2)
    AssertTrue("External feed daily merged", mockMarket.history[13468].daily[20261110] ~= nil)

    -- 9. 24h / 7d / 30d Low Filter Detection
    local lowHist = {
        intraday = {
            { baseNow - 5 * 86400, 12000, 12500, 13000, 40 },
            { baseNow - 12 * 3600, 11000, 11500, 12000, 35 },
            { baseNow - 1800,       9500, 10000, 10500, 50 }, -- Lowest in 24h, 7d, and 30d!
        },
        daily = {
            [NS.DayKeyFromTimestamp(baseNow - 20 * 86400)] = { 10500, 11000, 12000, 10800, 30, 5 },
        },
        lastScan = baseNow - 1800,
    }
    local lows = NS.Analytics.CheckPeriodLows(lowHist, baseNow)
    AssertTrue("Detects 24h Low", lows.low24h)
    AssertTrue("Detects 7d Low", lows.low7d)
    AssertTrue("Detects 30d Low", lows.low30d)

    local flatHist = {
        intraday = {
            { baseNow - 3600, 10000, 10000, 10000, 10 },
            { baseNow - 600,  10000, 10000, 10000, 10 },
        },
        daily = {},
        lastScan = baseNow - 600,
    }
    AssertTrue("Flat price is not a false 24h low", not NS.Analytics.IsAtPeriodLow(flatHist, "1D", baseNow))

    -- 10. Day-of-Week Seasonality & 5% AH-Cut Net Profit / Break-Even
    local cyc = NS.Analytics.ComputeDayOfWeekCycle(lowHist)
    AssertTrue("Weekday cycle computes valid days", cyc.validDays >= 2)
    local sumFlip = NS.Analytics.GetItemSummary({ itemID = 999999 }, lowHist, "7D", baseNow)
    AssertTrue("Break-even > latestMin (5% AH cut)", sumFlip.breakEven and sumFlip.breakEven > 9500)
    AssertTrue("Est ROI% computed", sumFlip.estRoiPct ~= nil)
    AssertTrue("7D Volatility swing% computed", sumFlip.swing7dPct and sumFlip.swing7dPct > 0)

    -- 11. Account-Wide Investment Ledger (weighted avg + realized profit after 5% cut)
    local testInvID = 999998
    NS.DB:ClearInvestment(testInvID)
    local okBuy1 = NS.DB:LogInvestmentBuy(testInvID, 10, 10000, "Bankalt", nil, true)
    local okBuy2 = NS.DB:LogInvestmentBuy(testInvID, 10, 20000, "Mainchar", nil, true)
    local inv = NS.DB:GetInvestment(testInvID)
    AssertTrue("Investment buys logged", okBuy1 and okBuy2 and inv ~= nil)
    if inv then
        AssertEq("Investment total qty", inv.qty, 20)
        AssertEq("Investment weighted avg cost", inv.avgCost, 15000)
    end
    local okSale, netProf = NS.DB:LogInvestmentSale(testInvID, 10, 20000, true) -- 10 @ 2g = 20g * 0.95 = 19g - 15g = +4g (40000c)
    AssertTrue("Investment sale booked", okSale)
    AssertEq("Investment net realized profit (5% cut)", netProf, 40000)
    NS.DB:ClearInvestment(testInvID)

    -- 12. Dashboard Pinning, Drag-and-Drop Reorder & Google Finance 1D Day Bounds
    local testPinB = 999997
    NS.DB:SetPinned(testInvID, true)
    NS.DB:SetPinned(testPinB, true)
    AssertTrue("Item pinned to Dashboard", NS.DB:IsPinned(testInvID))
    local moved = NS.DB:MovePinnedItem(testPinB, testInvID)
    AssertTrue("Pinned item reordered via MovePinnedItem", moved)
    NS.DB:SetPinned(testInvID, false)
    NS.DB:SetPinned(testPinB, false)
    AssertTrue("Item unpinned from Dashboard", not NS.DB:IsPinned(testInvID))
    local dayCtx = NS.Analytics.GetDayContext(lowHist, baseNow)
    AssertTrue("Day context spans 24h (86400s)", (dayCtx.dayEnd - dayCtx.dayStart) == 86400)

    -- 13. Crafted Item Underlying Mats, Craft Cost Overlay Lookup & Smart Auto-Classification
    local fapRec = NS.Arbitrage and NS.Arbitrage.GetRecipeForProduct(5634)
    AssertTrue("Free Action Potion recipe exists", fapRec ~= nil and #fapRec.reagents == 3)
    local silkBoltRec = NS.Arbitrage and NS.Arbitrage.GetRecipeForProduct(4305)
    AssertTrue("Bolt of Silk Cloth recipe exists (4x Silk Cloth)", silkBoltRec ~= nil and silkBoltRec.reagents[1][1] == 4306 and silkBoltRec.reagents[1][2] == 4)
    AssertEq("GuessGroup Bolt of Silk Cloth -> Tailoring", NS.Catalog.GuessGroupForItem(4305, "Bolt of Silk Cloth"), "Tailoring")
    AssertEq("GuessGroup Big Iron Bomb -> Blacksmithing & Eng", NS.Catalog.GuessGroupForItem(4394, "Big Iron Bomb"), "Blacksmithing & Eng")
    AssertEq("GuessGroup Small Lustrous Pearl -> Enchanting", NS.Catalog.GuessGroupForItem(5498, "Small Lustrous Pearl"), "Enchanting")
    AssertEq("GuessGroup Pyrite -> Mining", NS.Catalog.GuessGroupForItem(249391, "Pyrite"), "Mining")
    AssertEq("GuessGroup Frilled Lichen -> Herbalism", NS.Catalog.GuessGroupForItem(249399, "Frilled Lichen"), "Herbalism")

    -- 14. Auto-Ledger Buy/Sale Accounting & Mailbox Dedup
    local testLedID = 999996
    NS.DB:ClearInvestment(testLedID)
    local okLB, buyRec = NS.DB:RecordLedgerBuy(testLedID, 10, 100000, { name = "Test Lotus", source = "AH", ts = baseNow - 600 })
    AssertTrue("Auto-ledger BUY recorded", okLB and buyRec ~= nil)
    local invAfterBuy = NS.DB:GetInvestment(testLedID)
    AssertTrue("Auto-ledger BUY populated Inventory", invAfterBuy and invAfterBuy.qty == 10 and invAfterBuy.avgCost == 10000)

    NS.DB:AddPendingMailMatch(testLedID, 10, 100000, baseNow - 600)
    -- Test split commodity delivery (e.g. bought 10 at AH -> arrives as 6 + 4 in mailbox)
    local m1 = NS.DB:ConsumePendingMailMatch(testLedID, 6, 60000, baseNow)
    local m2 = NS.DB:ConsumePendingMailMatch(testLedID, 4, 40000, baseNow)
    local m3 = NS.DB:ConsumePendingMailMatch(testLedID, 4, 40000, baseNow)
    AssertTrue("Mailbox dedup consumes split delivery (6 + 4)", m1 and m2)
    AssertTrue("Mailbox dedup rejects extra duplicate after consumed", not m3)

    local okLS, sellRec = NS.DB:RecordLedgerSale(testLedID, 4, 60000, 3000, { name = "Test Lotus", source = "MAIL", ts = baseNow - 100 })
    AssertTrue("Auto-ledger SELL recorded", okLS and sellRec ~= nil)
    if sellRec then
        AssertEq("Auto-ledger SELL net profit (57000 - 40000)", sellRec.profit, 17000)
    end
    local invAfterSell = NS.DB:GetInvestment(testLedID)
    AssertEq("Inventory qty reduced after SELL", invAfterSell and invAfterSell.qty, 6)

    -- Clean up synthetic ledger test entries
    if buyRec and buyRec.id then NS.DB:DeleteLedgerEntry(buyRec.id, true) end
    if sellRec and sellRec.id then NS.DB:DeleteLedgerEntry(sellRec.id, true) end
    NS.DB:ClearInvestment(testLedID)

    -- 15. Flipping Tab Targeted Items & Per-Item Profit Rollup Summary
    AssertTrue("GetTargetedItemIDs returns table", type(NS.DB:GetTargetedItemIDs()) == "table")
    local testRollID = 999995
    NS.DB:ClearInvestment(testRollID)
    local _, rb1 = NS.DB:RecordLedgerBuy(testRollID, 5, 50000, { name = "Rollup Herb", source = "AH", ts = baseNow - 900 })
    local _, rb2 = NS.DB:RecordLedgerBuy(testRollID, 5, 50000, { name = "Rollup Herb", source = "AH", ts = baseNow - 800 })
    local _, rs1 = NS.DB:RecordLedgerSale(testRollID, 4, 60000, 3000, { name = "Rollup Herb", source = "MAIL", ts = baseNow - 400 })
    local _, rs2 = NS.DB:RecordLedgerSale(testRollID, 6, 90000, 4500, { name = "Rollup Herb", source = "MAIL", ts = baseNow - 200 })
    local rollList = NS.DB:GetItemProfitSummaries({ search = "rollup herb", nowTs = baseNow })
    AssertEq("Per-item rollup merges 4 trades into 1 row", #rollList, 1)
    if rollList[1] then
        AssertEq("Rollup buyQty = 10", rollList[1].buyQty, 10)
        AssertEq("Rollup sellQty = 10", rollList[1].sellQty, 10)
        AssertEq("Rollup realizedPnL = +42500c", rollList[1].realizedPnL, 42500)
    end
    if rb1 and rb1.id then NS.DB:DeleteLedgerEntry(rb1.id, true) end
    if rb2 and rb2.id then NS.DB:DeleteLedgerEntry(rb2.id, true) end
    if rs1 and rs1.id then NS.DB:DeleteLedgerEntry(rs1.id, true) end
    if rs2 and rs2.id then NS.DB:DeleteLedgerEntry(rs2.id, true) end
    NS.DB:ClearInvestment(testRollID)

    -- 16. Accounting Auto-Repair (Purge Commodity Mail Dups + Open-All Duplicate Sells + 0c Legacy) & Char Filter
    local mockRepairMkt = {
        investments = {},
        history = {},
        charGroups = {},
        ledger = {
            { id = 1, ts = baseNow - 500, type = "BUY",  itemID = 2318, name = "Light Leather",     qty = 100, unitPrice = 75,  gross = 7500,  ahCut = 0,   netTotal = 7500,  character = "Investor", source = "AH" },
            { id = 2, ts = baseNow - 400, type = "BUY",  itemID = 2318, name = "Light Leather",     qty = 20,  unitPrice = 375, gross = 7500,  ahCut = 0,   netTotal = 7500,  character = "Investor", source = "MAIL" }, -- phantom dup BUY!
            { id = 3, ts = baseNow - 300, type = "SELL", itemID = 3240, name = "Heavy Weightstone", qty = 17,  unitPrice = 1,   gross = 17,    ahCut = 17,  netTotal = 0,     character = "Timbits",  source = "MAIL" }, -- legacy 0c bug row!
            { id = 4, ts = baseNow - 200, type = "SELL", itemID = 2318, name = "Light Leather",     qty = 50,  unitPrice = 100, gross = 5000,  ahCut = 250, netTotal = 4750,  character = "Investor", source = "MAIL", counterparty = "" },
            { id = 5, ts = baseNow - 199, type = "SELL", itemID = 2318, name = "Light Leather",     qty = 50,  unitPrice = 100, gross = 5000,  ahCut = 250, netTotal = 4750,  character = "Investor", source = "MAIL", counterparty = "" }, -- duplicate Open-All SELL!
        },
        pendingMailMatches = {},
    }
    local repStats = NS.DB:RebuildAccountingFromLedger(true, mockRepairMkt, true)
    AssertEq("Repair purged 3 bad rows (1 buy + 2 sells)", repStats.purged, 3)
    AssertEq("Repair purged 1 phantom commodity MAIL buy", repStats.purgedBuys, 1)
    AssertEq("Repair purged 2 duplicate/0c MAIL sells", repStats.purgedSells, 2)
    AssertEq("Repair rebuilt exact qty (100 - 50 = 50)", mockRepairMkt.investments[2318] and mockRepairMkt.investments[2318].qty, 50)
    AssertEq("Repair rebuilt exact avgCost (75c)", mockRepairMkt.investments[2318] and mockRepairMkt.investments[2318].avgCost, 75)
    AssertEq("Repair rebuilt exact SELL profit (4750 - 3750 = +1000c)", mockRepairMkt.ledger[2] and mockRepairMkt.ledger[2].profit, 1000)

    NS.DB:SaveCharacterGroup("_TestGroup_", { Investor = true, Bankalt = true })
    local fSet = NS.DB:BuildCharacterFilterSet("GROUP:_TestGroup_")
    AssertTrue("Char group matches Investor", NS.DB:MatchesCharacterFilter("Investor", fSet))
    AssertTrue("Char group excludes Timbits", not NS.DB:MatchesCharacterFilter("Timbits", fSet))

    -- 17. Per-Character Gold + Net Worth History & Filtered Step-Carry-Forward Aggregation
    local mockGoldMkt = { charGold = {}, charGroups = {}, charMeta = {}, transfers = {}, postedDeposits = {}, ownedAuctions = {}, investments = {}, history = {} }
    NS.DB:RecordCharacterGold(50000, "Investor", baseNow - 7200, true, mockGoldMkt, 0)      -- 5g liquid
    NS.DB:RecordCharacterGold(100000, "Timbits", baseNow - 5400, true, mockGoldMkt, 20000)  -- 10g liquid + 2g stock
    NS.DB:RecordCharacterGold(76900, "Investor", baseNow - 1800, true, mockGoldMkt, 30000)  -- 7g 69s liquid + 3g stock
    local gAll = NS.DB:GetGoldHistorySummary({ charFilter = "ALL", nowTs = baseNow, marketOverride = mockGoldMkt })
    local gInv = NS.DB:GetGoldHistorySummary({ charFilter = "CHAR:Investor", nowTs = baseNow, marketOverride = mockGoldMkt })
    local gGrp = NS.DB:GetGoldHistorySummary({ charFilter = "GROUP:_TestGroup_", nowTs = baseNow, marketOverride = mockGoldMkt })
    AssertEq("Gold ALL current total (7g69s + 10g)", gAll.currentTotal, 176900)
    AssertEq("Gold ALL current Net Worth (+5g stock)", gAll.currentNetWorth, 226900)
    AssertEq("Gold ALL charCount = 2", gAll.charCount, 2)
    AssertEq("Gold Investor current total (7g 69s)", gInv.currentTotal, 76900)
    AssertEq("Gold Investor Net Worth (10g 69s)", gInv.currentNetWorth, 106900)
    AssertEq("Gold Investor period delta (+2g 69s)", gInv.periodDelta, 26900)
    AssertEq("Gold Group filters to Investor only (7g 69s)", gGrp.currentTotal, 76900)

    -- 18. Seed Capital, Alt Transfer Dedup, Deposit Burn Queue, & Undercut Check
    NS.DB:SetCharacterSeedCapital("Investor", 50000, mockGoldMkt)
    local okTr1 = NS.DB:RecordGoldTransfer("Timbits", "Investor", 50000, baseNow - 300, true, mockGoldMkt)
    local okTr2 = NS.DB:RecordGoldTransfer("Timbits", "Investor", 50000, baseNow - 240, true, mockGoldMkt) -- dup within 15m!
    AssertTrue("Transfer recorded once & deduped on pickup", okTr1 and (not okTr2))
    local seedSum = NS.DB:GetFilteredSeedSummary("CHAR:Investor", mockGoldMkt)
    AssertEq("Investor explicit seed = 5g", seedSum.effectiveSeed, 50000)
    AssertEq("Investor transfersIn = 5g", seedSum.transfersIn, 50000)

    NS.DB:AddPostedDeposit(2318, 20, 450, "Investor", baseNow - 1000, mockGoldMkt)
    local depPop = NS.DB:ConsumePostedDeposit(2318, 20, "Investor", mockGoldMkt)
    AssertEq("Posted deposit FIFO pop returns 450c", depPop, 450)

    mockGoldMkt.history[2318] = { intraday = { { baseNow - 60, 80, 85, 90, 50 } }, daily = {}, lastScan = baseNow - 60 }
    mockGoldMkt.investments[2318] = { qty = 100, avgCost = 85, totalCost = 8500 } -- break-even = 90c
    NS.DB:SetOwnedAuctions("Investor", {
        { auctionID = 777, itemID = 2318, name = "Light Leather", qty = 20, unitPrice = 95, totalBuyout = 1900 },
    }, baseNow, mockGoldMkt)
    local ownList, ownMeta = NS.DB:GetOwnedAuctionsView("CHAR:Investor", mockGoldMkt)
    AssertEq("Undercut check finds 1 undercut", ownMeta.undercutCount, 1)
    AssertEq("Undercut check flags below break-even (80c < 90c)", ownMeta.belowCostCount, 1)
    AssertEq("Undercut amount = 15c", ownList[1] and ownList[1].undercutBy, 15)

    -- 19. Data-Driven Percentile Buy/Sell Target Recommender & Plan Evaluator
    local distHist = { intraday = {}, daily = {} }
    local distPrices = { 10, 70, 72, 75, 78, 80, 82, 85, 88, 92, 96, 100, 105, 110, 115, 500 } -- includes 10c & 500c outliers!
    for i = 1, #distPrices do
        table.insert(distHist.intraday, { baseNow - (i * 3600), distPrices[i], distPrices[i], distPrices[i], 50 })
    end
    local recT = NS.Analytics.RecommendTargets(distHist, 7, baseNow)
    AssertTrue("Target recommender ready with 16 scans", recT and recT.ready)
    AssertTrue("Outlier-resistant P10 ignores 10c typo (>65c)", recT.p10 and recT.p10 > 65)
    AssertTrue("Outlier-resistant P90 ignores 500c spike (<150c)", recT.p90 and recT.p90 < 150)
    AssertTrue("Sniper preset has wider margin than Quick", recT.presets[3].netRoiPct > recT.presets[1].netRoiPct)
    local badPlan = NS.Analytics.EvaluateTargetPlan(distHist, 100, 102, 7, baseNow)
    AssertTrue("Evaluator catches loss after 5% AH cut (102*0.95 < 100)", badPlan.netProfit < 0)

    -- 20. Fast Zero-Series GetWatchlistRowSummary Parity & Filter Early-Exit
    local flipHist = {
        intraday = {
            { baseNow - 86400 * 3, 1200, 1250, 1300, 40 },
            { baseNow - 86400 * 2, 1180, 1220, 1280, 45 },
            { baseNow - 3600 * 4,  1150, 1200, 1260, 50 },
            { baseNow - 60,        700,  1180, 1250, 55 },
        },
        daily = {
            [NS.DayKeyFromTimestamp(baseNow - 86400 * 15)] = { 1100, 1150, 1250, 1120, 35, 4 },
        },
        orderBook = { wallQty = 4, wallCost = 2800, nextPrice = 1150 },
        lastScan = baseNow - 60,
    }
    local fullFlip = NS.Analytics.GetItemSummary({ itemID = 99901, buyTarget = 750 }, flipHist, "30D", baseNow)
    local fastFlip = NS.Analytics.GetWatchlistRowSummary(99901, { itemID = 99901, buyTarget = 750 }, flipHist, "FLIPS", baseNow, 0.05)
    AssertTrue("Fast row summary matches hot flip", fastFlip ~= nil and fastFlip.isHotFlip == fullFlip.isHotFlip)
    AssertEq("Fast row summary matches 24h low", fastFlip and fastFlip.low24h, fullFlip.low24h)
    AssertEq("Fast row summary matches 7d low", fastFlip and fastFlip.low7d, fullFlip.low7d)
    AssertEq("Fast row summary matches 30d low", fastFlip and fastFlip.low30d, fullFlip.low30d)
    AssertEq("Fast row summary matches BUY alert", fastFlip and fastFlip.alert, "BUY")

    local flatHist = {
        intraday = {
            { baseNow - 3600, 500, 500, 500, 20 },
            { baseNow - 60,   500, 500, 500, 20 },
        },
        daily = {},
        lastScan = baseNow - 60,
    }
    AssertEq("Fast row summary early-rejects non-flip as nil", NS.Analytics.GetWatchlistRowSummary(99902, nil, flatHist, "FLIPS", baseNow, 0.05), nil)
    AssertEq("Fast row summary early-rejects flat 30D low as nil", NS.Analytics.GetWatchlistRowSummary(99902, nil, flatHist, "30D", baseNow, 0.05), nil)

    -- 21. Dashboard Profession Sub-Tab Categorizer (Herbs, Mining Ores/Bars, Fishing vs Cooking)
    AssertEq("Frilled Lichen in generic group -> Herbalism", NS.Catalog.GetDashboardCategory(249399, { name = "Frilled Lichen", group = "Watch list" }), "Herbalism")
    AssertEq("Pyrite in generic group -> Mining", NS.Catalog.GetDashboardCategory(249391, { name = "Pyrite", group = "Watch list" }), "Mining")
    AssertEq("Mithril Bar -> Mining", NS.Catalog.GetDashboardCategory(3860, { name = "Mithril Bar", group = "Mining" }), "Mining")
    AssertEq("Stonescale Eel -> Fishing", NS.Catalog.GetDashboardCategory(13422, { name = "Stonescale Eel", group = "Cooking & Fishing" }), "Fishing")
    AssertEq("Raw Winter Squid -> Fishing", NS.Catalog.GetDashboardCategory(13755, { name = "Raw Winter Squid", group = "Cooking & Fishing" }), "Fishing")
    AssertEq("Tender Wolf Meat -> Cooking", NS.Catalog.GetDashboardCategory(12208, { name = "Tender Wolf Meat", group = "Cooking & Fishing" }), "Cooking")
    AssertEq("Free Action Potion in generic group -> Alchemy", NS.Catalog.GetDashboardCategory(5634, { name = "Free Action Potion", group = "Watch list" }), "Alchemy")

    -- 22. Security Hardening Self-Tests (UI escape stripping, money overflow/NaN guards, timestamp bounds)
    AssertEq("SanitizeText strips texture escape", NS.SanitizeText("Hello|TInterface\\Icons\\INV_Misc_Coin_01:2048:2048|tWorld"), "HelloWorld")
    AssertEq("SanitizeText strips color & hyperlink escapes", NS.SanitizeText("|cFFFF0000|Hitem:19019::::::::60|h[Thunderfury]|h|r"), "[Thunderfury]")
    AssertEq("SanitizeText strips named quality color", NS.SanitizeText("|cnIQ4:[Flask]|r"), "[Flask]")
    AssertEq("SanitizeText strips control chars & caps length", NS.SanitizeText("Line1\r\nLine2", 8), "Line1 Li")
    AssertEq("ParseMoney rejects infinity overflow 1e309g", NS.ParseMoney("1e309g"), nil)
    AssertEq("ParseMoney rejects inf literal", NS.ParseMoney("inf"), nil)
    AssertEq("ParseMoney rejects negative input", NS.ParseMoney("-5g"), nil)
    AssertEq("ParseMoney rejects above MAX_COPPER", NS.ParseMoney("999999999g"), nil)
    AssertEq("ParseMoney parses normal g/s/c", NS.ParseMoney("12g 34s 56c"), 123456)
    AssertEq("DayKeyFromTimestamp rejects negative ts", NS.DayKeyFromTimestamp(-999999), 0)
    AssertEq("DayKeyFromTimestamp rejects huge ts", NS.DayKeyFromTimestamp(999999999999), 0)
    AssertEq("DayKeyFromTimestamp rejects math.huge", NS.DayKeyFromTimestamp(math.huge), 0)
    AssertEq("TimestampFromDayKey rejects out-of-range year", NS.TimestampFromDayKey(99999999), 0)

    -- 23. Gold History Logout-Zero Cleanup (strips fake PLAYER_LOGOUT 0c cliffs & restores current)
    local mockLogoutMkt = {
        charGold = {
            Timbits = {
                current = 0,
                invValue = 150000,
                updatedAt = baseNow,
                history = {
                    { baseNow - 86400, 180000, 150000 },
                    { baseNow - 80000, 0,      150000 }, -- mid-history PLAYER_LOGOUT 0c spike
                    { baseNow - 40000, 210000, 150000 },
                    { baseNow - 1000,  222649, 150000 },
                    { baseNow - 100,   0,      150000 }, -- trailing PLAYER_LOGOUT 0c spike
                },
            },
            NewAlt = {
                current = 0,
                invValue = 0,
                updatedAt = baseNow,
                history = {
                    { baseNow - 3600, 0, 0 },
                    { baseNow - 60,   0, 0 },
                },
            },
        },
        investments = {},
        history = {},
        charGroups = {},
    }
    local zRem, zRest = NS.DB:CleanGoldLogoutZeros(mockLogoutMkt)
    AssertEq("Logout zero cleanup removed 2 fake spikes", zRem, 2)
    AssertEq("Logout zero cleanup restored 1 alt balance", zRest, 1)
    AssertEq("Timbits current restored to 22g 26s 49c", mockLogoutMkt.charGold.Timbits.current, 222649)
    AssertEq("Timbits history kept 3 real points", #mockLogoutMkt.charGold.Timbits.history, 3)
    AssertEq("Brand-new 0c alt history preserved", #mockLogoutMkt.charGold.NewAlt.history, 2)

    -- 24. Full AH Scan (ReplicateItems) Bucket Commit & Order-Book Aggregation
    local mockFullKey = "__FMW_TEST_FULLSCAN__"
    local repEntries = {
        { price = 100, qty = 20 },
        { price = 105, qty = 30 },
        { price = 150, qty = 50 },
    }
    local okCommit = NS.Scanner:CommitReplicateBucket(99955, repEntries, { name = "Test Replicate Herb", quality = 1, icon = 134400 }, baseNow, mockFullKey)
    local mockFullMkt = NS.DB:GetMarket(mockFullKey)
    local repHist = mockFullMkt and mockFullMkt.history and mockFullMkt.history[99955]
    AssertTrue("Replicate bucket committed snapshot", okCommit == true and repHist ~= nil)
    AssertEq("Replicate bucket min price is 100c", repHist and repHist.intraday[#repHist.intraday][2], 100)
    AssertEq("Replicate bucket total qty is 100", repHist and repHist.intraday[#repHist.intraday][5], 100)
    AssertEq("Replicate bucket Dip Wall (+10%) qty is 50", repHist and repHist.orderBook and repHist.orderBook.wallQty, 50)
    AssertEq("Replicate bucket Dip Wall nextPrice is 150c", repHist and repHist.orderBook and repHist.orderBook.nextPrice, 150)
    AssertEq("Replicate bucket saved item name", repHist and repHist.name, "Test Replicate Herb")
    if ForeverMarketWatchDB and ForeverMarketWatchDB.markets then
        ForeverMarketWatchDB.markets[mockFullKey] = nil
    end

    -- 25. v8 Net Worth Integrity: Non-Stackable Qty Clamp, Dup MAIL Buy Purge, Alt Item Mail Transfer & Bag/AH Stock Sync
    local mockNW = {
        ledger = {
            { id = 1, ts = baseNow - 300, type = "BUY", itemID = 254035, name = "Mageweave Reagent Bag", qty = 32, unitPrice = 1248, gross = 39950, ahCut = 0, netTotal = 39950, character = "Investor", source = "AH" },
            { id = 2, ts = baseNow - 250, type = "BUY", itemID = 18712,  name = "Arena Vambraces",       qty = 1,  unitPrice = 45018, gross = 45018, ahCut = 0, netTotal = 45018, character = "Timbits", source = "AH" },
            { id = 3, ts = baseNow - 200, type = "BUY", itemID = 18712,  name = "Arena Vambraces",       qty = 1,  unitPrice = 45018, gross = 45018, ahCut = 0, netTotal = 45018, character = "Timbits", source = "MAIL" },
        },
        investments = {
            [254035] = {
                qty = 32, avgCost = 1248, totalCost = 39950, realizedProfit = 0, holder = "Investor",
                byChar = { Investor = { qty = 32, avgCost = 1248, totalCost = 39950, realizedProfit = 0 } },
            },
            [13754] = {
                qty = 500, avgCost = 100, totalCost = 50000, realizedProfit = 0, holder = "Investor",
                byChar = { Investor = { qty = 500, avgCost = 100, totalCost = 50000, realizedProfit = 0 } },
            },
        },
        pendingMailMatches = {
            { itemID = 254035, qty = 31, total = 39950, ts = baseNow - 300 },
        },
        history = {
            [254035] = { intraday = { { baseNow - 60, 42000, 42000, 42000, 5 } }, daily = {} },
            [13754]  = { intraday = { { baseNow - 60, 100, 100, 100, 500 } }, daily = {} },
        },
        charGold = {
            Investor = {
                current = 500000,
                invValue = 1324300,
                updatedAt = baseNow - 60,
                history = {
                    { baseNow - 500, 500000, 47500 },
                    { baseNow - 200, 500000, 1284400 },
                },
            },
        },
        charGroups = {},
    }
    local san = NS.DB:SanitizeAccountingAnomalies(mockNW)
    AssertEq("v8 sanitizer clamped 1 non-stackable bag buy", san.clampedBuys, 1)
    AssertEq("v8 sanitizer purged 1 duplicate MAIL buy", san.purgedDupBuys, 1)
    AssertEq("v8 sanitizer fixed Mageweave Reagent Bag ledger qty to 1", mockNW.ledger[1] and mockNW.ledger[1].qty, 1)
    AssertEq("v8 sanitizer fixed Mageweave Reagent Bag active inv qty to 1", mockNW.investments[254035] and mockNW.investments[254035].qty, 1)
    AssertEq("v8 sanitizer cleaned phantom chart spike", san.fixedHistoryPoints, 1)
    AssertTrue("v8 sanitizer did NOT resurrect deleted Arena Vambraces", mockNW.investments[18712] == nil)

    local movedFish = NS.DB:TransferInvestmentBetweenChars(13754, 200, "Investor", "Timbits", mockNW)
    AssertEq("Alt mail moved 200 fish Investor -> Timbits", movedFish, 200)
    AssertEq("Investor fish remaining is 300", mockNW.investments[13754].byChar.Investor.qty, 300)
    AssertEq("Timbits fish received is 200", mockNW.investments[13754].byChar.Timbits.qty, 200)

    local syncRes = NS.DB:SyncStockWithBagsAndAH("Investor", mockNW, { [13754] = 150 })
    AssertEq("SyncStock trimmed 2 items on Investor (1 bag + 150 fish)", syncRes.trimmedItems, 2)
    AssertEq("SyncStock left 150 fish on Investor (and kept 200 on Timbits)", mockNW.investments[13754].qty, 350)
    AssertTrue("SyncStock cleared equipped 0-qty bag cleanly", mockNW.investments[254035] == nil)

    -- 26. v2.8.0 3-Category Accounting (Flips, Shuffles with Master Chef Procs, Farmed & Mixed Sales)
    local mockCatMkt = {
        ledger = {},
        ledgerNextId = 1,
        investments = {
            [13754] = {
                qty = 100, avgCost = 80, totalCost = 8000, realizedProfit = 0, holder = "Timbits",
                byChar = { Timbits = { qty = 100, avgCost = 80, totalCost = 8000, realizedProfit = 0 } },
                byCategory = { FLIP = { qty = 100, totalCost = 8000, avgCost = 80 }, SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 } },
            },
            [13931] = {
                qty = 50, avgCost = 150, totalCost = 7500, realizedProfit = 0, holder = "Investor",
                byChar = { Investor = { qty = 50, avgCost = 150, totalCost = 7500, realizedProfit = 0 } },
                byCategory = { FLIP = { qty = 50, totalCost = 7500, avgCost = 150 }, SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 } },
            },
        },
        vendorPrices = {},
        categoryOverrides = {},
        history = {},
        charGold = {},
        charGroups = {},
    }
    NS.DB:RecordVendorPrice(3713, 144, mockCatMkt) -- Honored Soothing Spices = 1s 44c
    AssertEq("Vendor price recorded (Soothing Spices 1s 44c)", NS.DB:GetVendorPrice(3713, mockCatMkt), 144)

    -- Cook 10 Raw Glossy Mightfish (80c) + 10 Soothing Spices (144c) -> 15 Cooked (Master Chef +50% proc!)
    local okCraft1, recCraft1 = NS.DB:RecordLedgerCraft(13927, 15, { { itemID = 13754, qty = 10 }, { itemID = 3713, qty = 10 } }, { character = "Timbits", ts = baseNow - 50 }, mockCatMkt)
    AssertTrue("Craft shuffle recorded", okCraft1 == true and recCraft1 ~= nil)
    AssertEq("Raw Glossy Mightfish deducted from 100 -> 90", mockCatMkt.investments[13754].qty, 90)
    AssertEq("Crafted 15 Cooked Glossy Mightfish cost basis = 2240c", mockCatMkt.investments[13927].totalCost, 2240)
    AssertEq("Crafted avg cost with +50% proc = 149c", mockCatMkt.investments[13927].avgCost, 149)

    -- Batch craft 5 more within 90s -> coalesces into ONE tidy CRAFT row
    NS.DB:RecordLedgerCraft(13927, 5, { { itemID = 13754, qty = 5 }, { itemID = 3713, qty = 5 } }, { character = "Timbits", ts = baseNow - 30 }, mockCatMkt)
    AssertEq("Batch crafts coalesced into 1 CRAFT row (qty=20)", #mockCatMkt.ledger == 1 and mockCatMkt.ledger[1].qty, 20)

    -- Sell 20 Cooked Glossy Mightfish @ 280c gross (14c cut -> 5320c net) -> pure SHUFFLE sale
    local okSaleS, recSaleS = NS.DB:RecordLedgerSale(13927, 20, 5600, 280, { character = "Investor", ts = baseNow - 20 }, mockCatMkt)
    AssertTrue("Shuffle sale recorded", okSaleS == true and recSaleS ~= nil)
    AssertEq("Cooked Glossy Mightfish tagged SHUFFLE", recSaleS.category, "SHUFFLE")
    AssertEq("Cooked Glossy Mightfish real shuffle profit (5320 - 3360 = +1960c)", recSaleS.profit, 1960)

    -- Also craft 50 Nightfin Soup on top of 50 FLIP Nightfin Soup, then sell 80 -> MIXED (50 FLIP + 30 SHUFFLE)
    NS.DB:RecordLedgerCraft(13931, 50, { { itemID = 159, qty = 50, vendorUnitCost = 5 } }, { character = "Timbits", explicitCostCopper = 6000, ts = baseNow - 15 }, mockCatMkt)
    local _, recSaleM = NS.DB:RecordLedgerSale(13931, 80, 24000, 1200, { character = "Investor", ts = baseNow - 10 }, mockCatMkt)
    AssertEq("Mixed Nightfin Soup sale tagged MIXED", recSaleM.category, "MIXED")
    AssertEq("Mixed Nightfin Soup FLIP slice = 50", recSaleM.catSplit and recSaleM.catSplit.FLIP and recSaleM.catSplit.FLIP.qty, 50)
    AssertEq("Mixed Nightfin Soup SHUFFLE slice = 30", recSaleM.catSplit and recSaleM.catSplit.SHUFFLE and recSaleM.catSplit.SHUFFLE.qty, 30)

    -- Sell 10 farmed herbs (no stock) -> FARMED
    local _, recSaleF = NS.DB:RecordLedgerSale(2447, 10, 1500, 75, { character = "Investor", ts = baseNow - 5 }, mockCatMkt)
    AssertEq("Untracked herb sale tagged FARMED", recSaleF.category, "FARMED")

    local shufList = NS.DB:GetItemProfitSummaries({ categoryFilter = "SHUFFLE", marketOverride = mockCatMkt })
    local farmList = NS.DB:GetItemProfitSummaries({ categoryFilter = "FARMED", marketOverride = mockCatMkt })
    AssertEq("SHUFFLE filter returns 2 items (Mightfish + Nightfin Soup)", #shufList, 2)
    AssertEq("FARMED filter returns 1 item (Peacebloom)", #farmList, 1)

    NS.DB:SetItemCategoryOverride(2447, "SHUFFLE", mockCatMkt)
    local farmAfterOvr = NS.DB:GetItemProfitSummaries({ categoryFilter = "FARMED", marketOverride = mockCatMkt })
    AssertEq("Right-click override moved Peacebloom out of FARMED", #farmAfterOvr, 0)

    -- 27. v2.8.3 Inventory Audit: Bag/Bank/AH/Mail Breakdown, Safe Sync & ByChar Drift Repair
    local mockAuditMkt = {
        investments = {
            [249391] = {
                name = "Pyrite",
                qty = 149, -- drifted legacy total vs 100 + 38 = 138
                avgCost = 483,
                totalCost = 71967,
                realizedProfit = 69166,
                holder = "Investor",
                byChar = {
                    Investor = { qty = 100, avgCost = 493, totalCost = 49300, realizedProfit = 69166 },
                    Timbits  = { qty = 38,  avgCost = 428, totalCost = 16266, realizedProfit = 0 },
                },
                byCategory = {
                    FLIP    = { qty = 149, totalCost = 71967, avgCost = 483 },
                    SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 },
                },
            },
            [249399] = {
                name = "Frilled Lichen",
                qty = 29,
                avgCost = 967,
                totalCost = 28043,
                realizedProfit = 22372,
                holder = "Investor", -- stale holder (Timbits owns all 29!)
                byChar = {
                    Investor = { qty = 0,  avgCost = 4847, totalCost = 0,     realizedProfit = 19008 },
                    Timbits  = { qty = 29, avgCost = 967,  totalCost = 28043, realizedProfit = 3364 },
                },
            },
        },
        charInventory = {
            Investor = {
                bag = {},
                bank = { [249391] = 11 },
                mail = { [249391] = 4 },
                updatedAt = baseNow,
                mailUpdatedAt = baseNow,
            },
            Timbits = {
                bag = { [249391] = 8, [249399] = 29 },
                bank = { [249391] = 30 },
                mail = {},
                updatedAt = baseNow,
                mailUpdatedAt = baseNow,
            },
        },
        ownedAuctions = {
            Investor = {
                updatedAt = baseNow,
                list = { { itemID = 249391, qty = 5, unitPrice = 1100 } },
            },
        },
        history = {},
        charGold = {},
        charGroups = {},
    }

    local driftFixed = NS.DB:ReconcileInvestmentByCharDrift(mockAuditMkt)
    AssertEq("ByChar drift repair fixed 2 items (Pyrite qty + Frilled Lichen holder)", driftFixed, 2)
    AssertEq("Pyrite aggregate qty reconciled 149 -> 138", mockAuditMkt.investments[249391].qty, 138)
    AssertEq("Frilled Lichen stale holder repaired to Timbits", mockAuditMkt.investments[249399].holder, "Timbits")

    local physInv = NS.DB:GetPhysicalItemBreakdown(249391, "Investor", mockAuditMkt)
    AssertEq("Investor Pyrite Bag = 0", physInv.bag, 0)
    AssertEq("Investor Pyrite Bank = 11", physInv.bank, 11)
    AssertEq("Investor Pyrite AH = 5", physInv.ah, 5)
    AssertEq("Investor Pyrite Mail = 4", physInv.mail, 4)
    AssertEq("Investor Pyrite Total = 20", physInv.total, 20)

    local physAll = NS.DB:GetPhysicalItemBreakdown(249391, "ALL", mockAuditMkt)
    AssertEq("All-char Pyrite Bag = 8", physAll.bag, 8)
    AssertEq("All-char Pyrite Bank = 41", physAll.bank, 41)
    AssertEq("All-char Pyrite Total = 58", physAll.total, 58)

    -- Safe single-item Sync Stock preserves Bank (11) + AH (5) + Mail (4) = 20 on Investor (trims 80 missing)
    local singleSync = NS.DB:SyncStockWithBagsAndAH("Investor", mockAuditMkt, nil, 249391)
    AssertEq("Single-item Sync trimmed 1 item", singleSync.trimmedItems, 1)
    AssertEq("Single-item Sync trimmed 80 missing Pyrite on Investor", singleSync.trimmedUnits, 80)
    AssertEq("Investor Pyrite synced to 20 (Bank 11 + AH 5 + Mail 4 preserved!)", mockAuditMkt.investments[249391].byChar.Investor.qty, 20)
    AssertEq("Timbits Pyrite untouched at 38 (aggregate = 58)", mockAuditMkt.investments[249391].qty, 58)

    -- Mail snapshot helper updates charInventory.mail cleanly
    NS.DB:UpdateMailInventorySnapshot({ [249391] = 12 }, "Investor", mockAuditMkt)
    local physAfterMail = NS.DB:GetPhysicalItemBreakdown(249391, "Investor", mockAuditMkt)
    AssertEq("Updated mailbox snapshot reflected (Mail = 12)", physAfterMail.mail, 12)

    -- 28. v2.9.0 Advisor Engine (Anti-Bait, Craft Arb, Falling-Knife Guard, Quick Flip, Holdings & HOLD CASH)
    AssertTrue("Advisor module loaded", NS.Advisor ~= nil and type(NS.Advisor.Analyze) == "function")
    if NS.Advisor and NS.Advisor.Analyze then
        local function MakePts(count, basePrice, latestPrice, baseQty, latestQty)
            local pts = {}
            for i = 1, count do
                local age = (count - i) * 14400 -- every 4h
                local p = (i == count) and latestPrice or basePrice
                local q = (i == count) and latestQty or baseQty
                table.insert(pts, { baseNow - age, p, p, p * 2, q })
            end
            return pts
        end

        local mockAdvMkt = {
            lastFullScan = baseNow,
            history = {
                -- Bait test: 1u @ 32s, real wall @ 53s
                [13463] = {
                    name = "Dreamfoil", lastScan = baseNow,
                    intraday = MakePts(20, 5300, 3200, 1000, 1000),
                    orderBook = { updatedAt = baseNow, tiers = { { 3200, 1 }, { 5300, 200 } }, wallQty = 1, wallCost = 3200, nextPrice = 5300 },
                },
                [13466] = { name = "Plaguebloom", lastScan = baseNow, intraday = MakePts(20, 2800, 2800, 1000, 1000) },
                [8839]  = { name = "Blindweed", lastScan = baseNow, intraday = MakePts(20, 6200, 6200, 1000, 1000) },
                [3358]  = { name = "Khadgar's Whisker", lastScan = baseNow, intraday = MakePts(20, 950, 950, 1000, 1000) },
                -- Craft Arb Winner: Elixir of Greater Intellect @ 42s vs 72s live craft cost
                [9179] = {
                    name = "Elixir of Greater Intellect", lastScan = baseNow,
                    intraday = MakePts(20, 4200, 4200, 800, 500),
                    orderBook = { updatedAt = baseNow, tiers = { { 4200, 80 }, { 4800, 200 } }, wallQty = 80, wallCost = 336000, nextPrice = 4800 },
                },
                -- Falling Knife Trap: med3 (15000) / med7 (35000) = 0.43 < 0.65 -> MUST BE REJECTED
                [12804] = {
                    name = "Powerful Mojo", lastScan = baseNow,
                    intraday = (function()
                        local p = {}
                        for i = 1, 12 do table.insert(p, { baseNow - (7 - i*0.3)*86400, 35000, 35000, 40000, 200 }) end
                        for i = 1, 10 do table.insert(p, { baseNow - (2.5 - i*0.25)*86400, 15000, 15000, 18000, 500 }) end
                        table.insert(p, { baseNow, 8000, 8000, 10000, 900 })
                        return p
                    end)(),
                },
                -- Quick Wall-Gap Flip: Essence of Undeath 10u @ 1g -> next 1g 35s (med 1g 15s)
                [12808] = {
                    name = "Essence of Undeath", lastScan = baseNow,
                    intraday = MakePts(20, 11500, 10000, 150, 140),
                    orderBook = { updatedAt = baseNow, tiers = { { 10000, 10 }, { 13500, 40 } }, wallQty = 10, wallCost = 100000, nextPrice = 13500 },
                },
                -- Portfolio Blow-off Top: Elixir of the Sages @ 3g vs 1g 10s craft cost -> SELL_NOW
                [13447] = {
                    name = "Elixir of the Sages", lastScan = baseNow,
                    intraday = MakePts(20, 10000, 30000, 100, 350),
                    orderBook = { updatedAt = baseNow, tiers = { { 30000, 50 }, { 35000, 100 } }, wallQty = 50, wallCost = 1500000, nextPrice = 35000 },
                },
                -- Underwater Holding: Essence of Fire @ 98s vs 1g 30s avg -> HOLD
                [7078] = {
                    name = "Essence of Fire", lastScan = baseNow,
                    intraday = MakePts(20, 13000, 9800, 500, 1500),
                },
            },
            investments = {
                [13447] = { name = "Elixir of the Sages", qty = 30, avgCost = 8800, totalCost = 264000, holder = "Investor" },
                [7078]  = { name = "Essence of Fire",     qty = 10, avgCost = 13000, totalCost = 130000, holder = "Investor" },
            },
            charInventory = {},
            ownedAuctions = {},
            charGold = { Investor = { current = 1500000 } },
            charGroups = {},
        }

        -- Anti-bait check on Dreamfoil
        local realDF = NS.Advisor.ExtractOrderBookFloor(mockAdvMkt.history[13463], baseNow)
        AssertEq("Anti-bait skipped 1u 32s Dreamfoil -> real floor 53s", realDF, 5300)

        -- Full analysis with 150g cash
        local advRes = NS.Advisor:Analyze({
            marketOverride = mockAdvMkt,
            cashOverride   = 1500000,
            nowOverride    = baseNow,
            minNetROI      = 25,
            reservePct     = 20,
            commoditiesOnly = true,
        })
        AssertEq("Advisor deploys when high-conviction setups exist", advRes.stance, "DEPLOY")
        AssertTrue("Advisor preserves >= 20% reserve cash", (advRes.totalCash - advRes.allocatedTotal) >= advRes.reserveCash)

        local foundCraftArb, foundQuick, foundKnife = false, false, false
        for i = 1, #advRes.buyRows do
            local r = advRes.buyRows[i]
            if r.itemID == 9179 and r.tag == "CRAFT_ARB" then foundCraftArb = true end
            if r.itemID == 12808 and r.tag == "QUICK_FLIP" then foundQuick = true end
            if r.itemID == 12804 then foundKnife = true end
        end
        AssertTrue("Advisor flagged Elixir of Greater Intellect as CRAFT_ARB", foundCraftArb)
        AssertTrue("Advisor flagged Essence of Undeath as QUICK_FLIP", foundQuick)
        AssertTrue("Advisor rejected falling-knife Powerful Mojo", not foundKnife)

        local foundSellNow, foundHold = false, false
        for i = 1, #advRes.holdingRows do
            local h = advRes.holdingRows[i]
            if h.itemID == 13447 and h.tag == "SELL_NOW" then foundSellNow = true end
            if h.itemID == 7078 and h.tag == "HOLD" then foundHold = true end
        end
        AssertTrue("Holdings Advisor flagged blow-off Elixir of the Sages as SELL_NOW", foundSellNow)
        AssertTrue("Holdings Advisor flagged dipped Essence of Fire as HOLD", foundHold)

        -- Guardrail test 1: Low cash (<10g) -> HOLD_CASH (0 buys allocated, reference watchBuyRows populated)
        local lowCashRes = NS.Advisor:Analyze({ marketOverride = mockAdvMkt, cashOverride = 80000, nowOverride = baseNow })
        AssertEq("Low cash (8g) triggers HOLD_CASH stance", lowCashRes.stance, "HOLD_CASH")
        AssertEq("Low cash returns 0 buy picks", #lowCashRes.buyRows, 0)
        AssertTrue("Low cash still populates reference watchBuyRows", #(lowCashRes.watchBuyRows or {}) >= 1)

        -- Guardrail test 2: High cash (200g) but no setups pass 95% ROI -> HOLD_CASH
        local strictRes = NS.Advisor:Analyze({ marketOverride = mockAdvMkt, cashOverride = 2000000, nowOverride = baseNow, minNetROI = 95 })
        AssertEq("No passing setups triggers HOLD_CASH stance", strictRes.stance, "HOLD_CASH")
        AssertEq("No passing setups returns 0 buy picks", #strictRes.buyRows, 0)

        -- v2.9.6 test: AH-aware Holdings (ON AH -> LISTED) + Raw Raid Mat Ladder (Essence of Water) + Target ROI
        mockAdvMkt.history[7080] = {
            name = "Essence of Water", lastScan = baseNow,
            intraday = MakePts(20, 55000, 37300, 300, 260),
        }
        mockAdvMkt.investments[9179] = { name = "Elixir of Greater Intellect", qty = 134, avgCost = 3853, totalCost = 516302, holder = "Investor" }
        mockAdvMkt.investments[7080] = { name = "Essence of Water", qty = 7, avgCost = 32800, totalCost = 229600, holder = "Investor" }
        mockAdvMkt.charInventory = {
            Investor = {
                bag = { [9179] = 67, [7080] = 7, [7078] = 10, [13447] = 30 },
                bank = {},
                mail = {},
                updatedAt = baseNow,
            },
        }
        mockAdvMkt.ownedAuctions = {
            Investor = {
                updatedAt = baseNow,
                list = { { itemID = 9179, qty = 67, unitPrice = 5000 } },
            },
        }
        local v296Res = NS.Advisor:Analyze({
            marketOverride = mockAdvMkt,
            cashOverride   = 1500000,
            charFilter     = "Investor",
            nowOverride    = baseNow,
        })
        local intListed, intTargetPos, waterLadder = false, false, false
        for i = 1, #v296Res.holdingRows do
            local h = v296Res.holdingRows[i]
            if h.itemID == 9179 and h.tag == "LISTED" then
                intListed = true
                if h.targetROI1 and h.targetROI1 > 0 then intTargetPos = true end
            end
            if h.itemID == 7080 and h.tag == "LADDER" and (h.listQty or 0) >= 3 then
                waterLadder = true
            end
        end
        AssertTrue("AH-aware Holdings marks already-laddered Greater Intellect as LISTED (ON AH)", intListed)
        AssertTrue("LADDER/LISTED computes positive target exit ROI (not red spot P&L)", intTargetPos)
        AssertTrue("Unlisted Essence of Water triggers raw raid-mat LADDER recommendation", waterLadder)

        -- Copyable AI Brief contains stance & picks
        local briefText = NS.Advisor:BuildCopyableBrief(advRes)
        AssertTrue("Copyable AI Brief generated cleanly", type(briefText) == "string" and briefText:find("BUY PLAYS", 1, true) ~= nil)
    end

    -- 29. v2.9.7 WoW: Forever Full Character Name (First + Surname) & Zero-Loss Migration
    AssertTrue("GetPlayerFullName helper exists", type(NS.GetPlayerFullName) == "function")
    local mockFullNameMkt = {
        charGold = {
            Timbits = { current = 1610000, history = { { baseNow - 3600, 1610000, 500000 } } },
        },
        charInventory = {
            Timbits = { bag = { [9179] = 10 }, bank = {}, mail = {}, updatedAt = baseNow },
        },
        ownedAuctions = {
            Timbits = { updatedAt = baseNow, list = { { itemID = 9179, qty = 5, unitPrice = 4500 } } },
        },
        charMeta = {
            Timbits = { seedCapital = 250000 },
        },
        charGroups = {
            ["Alts"] = { Timbits = true },
        },
        investments = {
            [9179] = {
                name = "Elixir of Greater Intellect", qty = 10, avgCost = 3500, totalCost = 35000,
                holder = "Timbits",
                byChar = { Timbits = { qty = 10, avgCost = 3500, totalCost = 35000 } },
            },
        },
        ledger = {
            { type = "BUY", itemID = 9179, qty = 10, gross = 35000, character = "Timbits", ts = baseNow - 1000 },
        },
        goldTransfers = {
            { from = "Timbits", to = "Investor Altman", amount = 200000, ts = baseNow - 500 },
        },
        history = {},
    }

    local didMig1 = NS.DB:MigrateLegacyFirstNameToFullName("Timbits Glazedover", mockFullNameMkt)
    AssertTrue("Legacy 'Timbits' migrated to 'Timbits Glazedover' on first claim", didMig1 == true)
    AssertTrue("Legacy charGold['Timbits'] removed (zero double counting)", mockFullNameMkt.charGold["Timbits"] == nil)
    AssertEq("Migrated charGold['Timbits Glazedover'] preserved", mockFullNameMkt.charGold["Timbits Glazedover"].current, 1610000)
    AssertTrue("Legacy charInventory['Timbits'] cleared for clean re-snapshot", mockFullNameMkt.charInventory["Timbits"] == nil)
    AssertTrue("Legacy ownedAuctions['Timbits'] cleared for clean re-snapshot", mockFullNameMkt.ownedAuctions["Timbits"] == nil)
    AssertEq("Migrated investment holder -> 'Timbits Glazedover'", mockFullNameMkt.investments[9179].holder, "Timbits Glazedover")
    AssertEq("Migrated investment byChar -> 'Timbits Glazedover'", mockFullNameMkt.investments[9179].byChar["Timbits Glazedover"].qty, 10)
    AssertEq("Migrated ledger entry character -> 'Timbits Glazedover'", mockFullNameMkt.ledger[1].character, "Timbits Glazedover")
    AssertEq("Migrated goldTransfer sender -> 'Timbits Glazedover'", mockFullNameMkt.goldTransfers[1].from, "Timbits Glazedover")
    AssertTrue("Migrated charGroup member -> 'Timbits Glazedover'", mockFullNameMkt.charGroups["Alts"]["Timbits Glazedover"] == true and mockFullNameMkt.charGroups["Alts"]["Timbits"] == nil)

    -- Second alt with same first name MUST NOT re-migrate or steal data
    local didMig2 = NS.DB:MigrateLegacyFirstNameToFullName("Timbits Crustader", mockFullNameMkt)
    AssertTrue("Second 'Timbits' alt ('Timbits Crustader') does not re-migrate", didMig2 == false)

    -- Filtering separates same-first-name alts cleanly
    local fGlazed = NS.DB:BuildCharacterFilterSet("CHAR:Timbits Glazedover")
    local fCrust  = NS.DB:BuildCharacterFilterSet("CHAR:Timbits Crustader")
    AssertTrue("Filter matches Timbits Glazedover exactly", NS.DB:MatchesCharacterFilter("Timbits Glazedover", fGlazed))
    AssertTrue("Filter excludes Timbits Crustader from Glazedover view", not NS.DB:MatchesCharacterFilter("Timbits Crustader", fGlazed))
    AssertTrue("Filter matches Timbits Crustader exactly", NS.DB:MatchesCharacterFilter("Timbits Crustader", fCrust))

    -- v2.10.0: Advisor respects global CHAR:<Name> filter for cash lookup
    mockFullNameMkt.charGold["Timbits Crustader"] = { current = 420000, history = {} }
    local advCrust = NS.Advisor:Analyze({
        marketOverride = mockFullNameMkt,
        charFilter     = "CHAR:Timbits Crustader",
        nowOverride    = baseNow,
    })
    AssertEq("Advisor scopes cash to selected CHAR:Timbits Crustader (42g)", advCrust.totalCash, 420000)

    -- v2.10.2: SELL_NOW profit guard (never sell underwater Runn Tum just because raw mat dipped) + bag clutter cap + Shadow Oil excluded
    mockFullNameMkt.history[18255] = { name = "Runn Tum Tuber", lastScan = baseNow, intraday = { { baseNow, 299, 299, 350, 1000 } } }
    mockFullNameMkt.history[18254] = { name = "Runn Tum Tuber Surprise", lastScan = baseNow, intraday = { { baseNow, 748, 748, 850, 1000 } } }
    mockFullNameMkt.investments[18254] = { name = "Runn Tum Tuber Surprise", qty = 160, avgCost = 899, totalCost = 143840, holder = "Timbits Crustader", byChar = { ["Timbits Crustader"] = { qty = 160, avgCost = 899, totalCost = 143840 } } }
    local advGuard = NS.Advisor:Analyze({
        marketOverride = mockFullNameMkt,
        charFilter     = "CHAR:Timbits Crustader",
        nowOverride    = baseNow,
    })
    local rtTag = nil
    for i = 1, #advGuard.holdingRows do
        if advGuard.holdingRows[i].itemID == 18254 then rtTag = advGuard.holdingRows[i].tag end
    end
    AssertEq("Underwater Runn Tum above crashed mat cost stays HOLD (not SELL_NOW)", rtTag, "HOLD")

    -- 30. v2.11.0 Advisor Trust Guards (Anti-Chase, Anti-Supply-Flood, Herb Smoothing, 300g+ Bankroll Scaling) & Period High Outlier Fix
    do
        local function MakePtsV211(count, basePrice, latestPrice, baseQty, latestQty)
            local pts = {}
            for i = 1, count do
                local age = (count - i) * 14400 -- 4h steps (~3.2 days)
                local p = (i == count) and latestPrice or basePrice
                local q = (i == count) and latestQty or baseQty
                table.insert(pts, { baseNow - age, p, p, p * 2, q })
            end
            return pts
        end

        -- 30a. Herb-spike smoothing (Dec 11 hotfix Major Mana = 2x Dreamfoil + 1x Icecap + 5s Crystal Vial)
        local smoothMkt = {
            lastFullScan = baseNow,
            history = {
                [13463] = { name = "Dreamfoil",     lastScan = baseNow, intraday = MakePtsV211(20, 5000, 12000, 800, 600) },
                [13467] = { name = "Icecap",        lastScan = baseNow, intraday = MakePtsV211(20, 4000, 4000,  800, 800) },
                [13464] = { name = "Golden Sansam", lastScan = baseNow, intraday = MakePtsV211(20, 2400, 2400,  800, 800) },
                [8838]  = { name = "Sungrass",      lastScan = baseNow, intraday = MakePtsV211(20, 2500, 2500,  800, 800) },
                [8839]  = { name = "Blindweed",     lastScan = baseNow, intraday = MakePtsV211(20, 5500, 5500,  800, 800) },
                [8836]  = { name = "Arthas' Tears", lastScan = baseNow, intraday = MakePtsV211(20, 3500, 3500,  800, 800) },
            },
        }
        local effCraft, _, liveCraft, med3Craft = NS.Advisor.ComputeRecipeCraftCost(13444, smoothMkt, baseNow, {})
        AssertEq("Raw live Major Mana craft reflects 1h herb spike (2g 85s 00c)", liveCraft, 28500)
        AssertEq("3D median Major Mana craft reflects Dec 11 recipe (1g 45s 00c)", med3Craft, 14500)
        AssertEq("Smoothed craft cost capped at +15% over 3D median (1g 66s 75c)", effCraft, 16675)

        -- 30a2. v2.12.0 WoW: Forever First Aid Major Healing Potion & Dec 11 Hotfix recipes
        local mhpCraft = NS.Advisor.ComputeRecipeCraftCost(13446, smoothMkt, baseNow, {})
        AssertEq("First Aid Major Healing Potion = 1x Sansam + 3x Soothing Spices + 1x Crystal Vial (33s 80c)", mhpCraft, 3380)
        local smpCraft = NS.Advisor.ComputeRecipeCraftCost(13443, smoothMkt, baseNow, {})
        AssertEq("Dec 11 Superior Mana Potion = 1x Sungrass + 1x Blindweed + 1x Crystal Vial (85s 00c)", smpCraft, 8500)
        local gmeCraft = NS.Advisor.ComputeRecipeCraftCost(250341, smoothMkt, baseNow, {})
        AssertEq("WoW Forever Greater Mageblood Elixir = 2x Blindweed + 1x Arthas' Tears + 1x Crystal Vial (1g 50s 00c)", gmeCraft, 15000)

        -- 30a3. v2.12.1 Multi-profession audit checks (Leaded Vial Stonescale Oil, fixed Essence IDs, Natural Flask, Cooking spices)
        smoothMkt.history[13422]  = { name = "Stonescale Eel", lastScan = baseNow, intraday = MakePtsV211(20, 150, 150, 1000, 1000) }
        smoothMkt.history[13755]  = { name = "Winter Squid",   lastScan = baseNow, intraday = MakePtsV211(20, 300, 300, 1000, 1000) }
        smoothMkt.history[248822] = { name = "Death Lotus",    lastScan = baseNow, intraday = MakePtsV211(20, 26000, 26000, 500, 500) }
        smoothMkt.history[248821] = { name = "Demonsage",      lastScan = baseNow, intraday = MakePtsV211(20, 25000, 25000, 500, 500) }
        AssertEq("Stonescale Oil uses Leaded Vial (40c), not Crystal Vial (500c)", NS.Advisor.ComputeRecipeCraftCost(13423, smoothMkt, baseNow, {}), 190)
        AssertEq("Grilled Squid includes Soothing Spices (1s 60c)", NS.Advisor.ComputeRecipeCraftCost(13928, smoothMkt, baseNow, {}), 460)
        AssertEq("Flask of Natural Accuracy uses Death Lotus + 12x Demonsage + 9x Sansam + Imbued Vial (50s)", NS.Advisor.ComputeRecipeCraftCost(274273, smoothMkt, baseNow, {}), 352600)
        AssertTrue("Greater Astral Essence mapped to real itemID 11082", NS.Arbitrage.BY_PRODUCT[11082] ~= nil and NS.Arbitrage.BY_PRODUCT[11038] == nil)
        AssertTrue("Greater Mystic Essence mapped to real itemID 11135", NS.Arbitrage.BY_PRODUCT[11135] ~= nil and NS.Arbitrage.BY_PRODUCT[11136] == nil)

        -- 30b. Anti-chase guard: Major Mana Potion spiked to 2g 60s vs 2g 10s 3D median MUST be blocked -> HOLD_CASH
        local spikedMkt = {
            lastFullScan = baseNow,
            history = {
                [13463] = { name = "Dreamfoil", lastScan = baseNow, intraday = MakePtsV211(20, 13000, 13000, 800, 800) },
                [13467] = { name = "Icecap",    lastScan = baseNow, intraday = MakePtsV211(20, 9000,  9000,  800, 800) },
                [13444] = {
                    name = "Major Mana Potion", lastScan = baseNow,
                    intraday = MakePtsV211(20, 21000, 26000, 500, 750), -- +24% vs 3D median & +50% qty surge
                    orderBook = { updatedAt = baseNow, tiers = { { 26000, 80 }, { 27500, 200 } }, wallQty = 80, wallCost = 2080000, nextPrice = 27500 },
                },
            },
            investments = {},
            charInventory = {},
            ownedAuctions = {},
            charGold = { ["Investor Altman"] = { current = 3500000 } },
            charGroups = {},
        }
        local spikedRes = NS.Advisor:Analyze({
            marketOverride = spikedMkt,
            cashOverride   = 3500000,
            nowOverride    = baseNow,
            minNetROI      = 25,
            commoditiesOnly = true,
        })
        AssertEq("Spiked Major Mana Potion blocked -> HOLD_CASH stance", spikedRes.stance, "HOLD_CASH")
        AssertEq("Spiked Major Mana Potion returns 0 buy plays", #spikedRes.buyRows, 0)
        AssertTrue("blockedBySpikeCount >= 1 when anti-chase blocks setup", (spikedRes.blockedBySpikeCount or 0) >= 1)
        AssertTrue("Stance reason explicitly warns Market is spiked", type(spikedRes.stanceReason) == "string" and spikedRes.stanceReason:find("Market is spiked", 1, true) ~= nil)

        -- 30c. 300g+ Bankroll Scaling: <35s low-ticket potion accepted at 100g, skipped at 350g
        local bankrollMkt = {
            lastFullScan = baseNow,
            history = {
                [8838]  = { name = "Sungrass",       lastScan = baseNow, intraday = MakePtsV211(20, 1200, 1200, 1000, 1000) },
                [13423] = { name = "Stonescale Oil", lastScan = baseNow, intraday = MakePtsV211(20, 1200, 1200, 1000, 1000) },
                [13445] = {
                    name = "Elixir of Greater Defense", lastScan = baseNow,
                    intraday = MakePtsV211(20, 2200, 2000, 400, 300), -- steady 20s (<35s) vs 36s 50c craft
                    orderBook = { updatedAt = baseNow, tiers = { { 2000, 60 }, { 2400, 100 } }, wallQty = 60, wallCost = 120000, nextPrice = 2400 },
                },
            },
            investments = {},
            charInventory = {},
            ownedAuctions = {},
            charGold = { ["Investor Altman"] = { current = 1000000 } },
            charGroups = {},
        }
        local lowBankRes = NS.Advisor:Analyze({ marketOverride = bankrollMkt, cashOverride = 1000000, nowOverride = baseNow, minNetROI = 25 })
        local highBankRes = NS.Advisor:Analyze({ marketOverride = bankrollMkt, cashOverride = 3500000, nowOverride = baseNow, minNetROI = 25 })
        AssertEq("100g bankroll accepts 20s craft arb", #lowBankRes.buyRows, 1)
        AssertEq("350g bankroll skips <35s low-ticket clutter", #highBankRes.buyRows, 0)

        -- 30d. Period High ignores single troll 4,179g max listing and reports highest floor buyout across days
        local trollHist = {
            name = "Major Mana Potion",
            lastScan = baseNow,
            intraday = {
                { baseNow - 90000, 21000, 22000, 41791700, 2000 },
                { baseNow - 3600,  23268, 24000, 41791700, 2100 },
            },
            daily = {},
        }
        local trollSum = NS.Analytics.GetItemSummary(nil, trollHist, "30D", baseNow)
        AssertEq("Period High ignores 4,179g troll max and uses highest floor buyout", trollSum.periodHigh, 23268)

        -- 30e. v2.11.1 Memory/GC compaction: passive items roll >3D into daily, thin 24h..72h, and prune stale >2h orderBook.tiers
        local passiveHist = {
            lastScan = baseNow,
            intraday = {
                { baseNow - (5 * 86400), 1000, 1000, 1200, 10 }, -- >3D -> folds to daily
                { baseNow - (48 * 3600), 1100, 1100, 1200, 10 }, -- 48h ago (same 4h bucket)
                { baseNow - (47 * 3600), 1150, 1150, 1250, 12 }, -- 47h ago (same 4h bucket -> thinned)
                { baseNow - 3600,        1200, 1200, 1300, 15 }, -- <24h -> kept
            },
            daily = {},
            orderBook = {
                updatedAt = baseNow - 10800, -- 3h old (>2h TTL)
                wallQty = 20, wallCost = 24000, nextPrice = 1500,
                tiers = { { 1200, 20 }, { 1500, 30 } },
            },
        }
        NS.DB:CompactItemHistory(passiveHist, baseNow, false)
        AssertEq("Passive compaction rolls >3D to daily & thins 48h/47h bucket -> 2 intraday pts", #passiveHist.intraday, 2)
        AssertTrue("Passive compaction preserves rolled-up daily summary for 5D-old point", passiveHist.daily[NS.DayKeyFromTimestamp(baseNow - (5 * 86400))] ~= nil)
        AssertTrue("Stale >2h orderBook.tiers pruned to cut Lua GC load", passiveHist.orderBook.tiers == nil)
        AssertEq("OrderBook wall summary preserved after tier prune", passiveHist.orderBook.wallQty, 20)

        -- 31. v2.13.0 Farmed Bag Import + Market-Timing Advisor (SELL_NOW / HOLD / LADDER)
        local farmMkt = {
            lastFullScan = baseNow,
            history = {
                [13467] = { -- Icecap: spiked +44% above 3D median -> SELL_NOW
                    name = "Icecap", lastScan = baseNow,
                    intraday = MakePtsV211(20, 1320, 1900, 3000, 4000),
                },
                [13468] = { -- Black Lotus: dipped -15% below 3D/7D median -> HOLD
                    name = "Black Lotus", lastScan = baseNow,
                    intraday = MakePtsV211(20, 84000, 71000, 1200, 1500),
                },
                [12359] = { -- Thorium Bar: near median (-2%) with wall gap to 19s 92c -> LADDER
                    name = "Thorium Bar", lastScan = baseNow,
                    intraday = MakePtsV211(20, 1850, 1807, 8000, 8500),
                    orderBook = { updatedAt = baseNow, tiers = { { 1807, 400 }, { 1992, 600 } }, wallQty = 400, wallCost = 722800, nextPrice = 1992 },
                },
            },
            investments = {
                [7078] = { -- Pre-existing bought Essence of Fire (10u @ 1g)
                    qty = 10, avgCost = 10000, totalCost = 100000, realizedProfit = 0, holder = "Investor Altman",
                    byChar = { ["Investor Altman"] = { qty = 10, avgCost = 10000, totalCost = 100000, realizedProfit = 0 } },
                    byCategory = { FLIP = { qty = 10, totalCost = 100000, avgCost = 10000 }, SHUFFLE = { qty = 0, totalCost = 0, avgCost = 0 } },
                },
            },
            ledger = {},
            charInventory = {},
            ownedAuctions = {},
            charGold = { ["Investor Altman"] = { current = 800000 } },
            charGroups = {},
        }

        local impRes = NS.DB:ImportFarmedFromBags({
            marketOverride = farmMkt,
            character      = "Investor Altman",
            bagItemsOverride = {
                [13467] = { qty = 180, classID = 7, quality = 1, maxStack = 20, name = "Icecap" },
                [13468] = { qty = 1,   classID = 7, quality = 2, maxStack = 20, name = "Black Lotus" },
                [12359] = { qty = 140, classID = 7, quality = 1, maxStack = 20, name = "Thorium Bar" },
                [7078]  = { qty = 15,  classID = 7, quality = 2, maxStack = 20, name = "Essence of Fire" }, -- 10 bought + 5 farmed delta
                [6948]  = { qty = 1,   classID = 15, quality = 1, maxStack = 1, isBound = true, name = "Hearthstone" },
                [99999] = { qty = 5,   classID = 7, quality = 0, maxStack = 20, name = "Grey Trash" },
                [88888] = { qty = 1,   classID = 4, quality = 3, maxStack = 1,  isBound = true, name = "Bound Plate" },
            },
        })
        AssertEq("ImportFarmedFromBags imports 4 eligible commodity items (skips Hearthstone/grey/bound)", impRes.importedItems, 4)
        AssertEq("ImportFarmedFromBags imports exact delta units (180+1+140+5 = 326)", impRes.importedUnits, 326)
        AssertEq("Imported Icecap has 0c Farmed avgCost", farmMkt.investments[13467].avgCost, 0)
        AssertEq("Imported Icecap tracks 180u in FARMED category", farmMkt.investments[13467].byCategory.FARMED.qty, 180)
        AssertEq("Essence of Fire preserves 10 bought FLIP + adds 5 FARMED delta", farmMkt.investments[7078].qty, 15)
        AssertEq("Essence of Fire preserves original 10g bought totalCost", farmMkt.investments[7078].totalCost, 100000)
        AssertEq("Essence of Fire records 5u in FARMED category", farmMkt.investments[7078].byCategory.FARMED.qty, 5)
        AssertTrue("Grey Trash skipped by ImportFarmedFromBags", farmMkt.investments[99999] == nil)
        AssertTrue("Bound Plate skipped by ImportFarmedFromBags", farmMkt.investments[88888] == nil)

        -- Re-running import with same bags imports 0 duplicates
        local impAgain = NS.DB:ImportFarmedFromBags({
            marketOverride = farmMkt,
            character      = "Investor Altman",
            bagItemsOverride = {
                [13467] = { qty = 180, classID = 7, quality = 1, maxStack = 20, name = "Icecap" },
            },
        })
        AssertEq("Re-importing same farmed bags creates 0 duplicates", impAgain.importedItems, 0)

        -- Advisor evaluates Farmed holdings by Market Timing (SELL_NOW / HOLD / LADDER)
        local farmAdv = NS.Advisor:Analyze({
            marketOverride = farmMkt,
            nowOverride    = baseNow,
            charFilter     = "CHAR:Investor Altman",
            cashOverride   = 800000,
        })
        local hById = {}
        for hi = 1, #(farmAdv.holdingRows or {}) do
            hById[farmAdv.holdingRows[hi].itemID] = farmAdv.holdingRows[hi]
        end
        AssertTrue("Farmed Icecap (+44% spike) -> SELL_NOW", hById[13467] ~= nil and hById[13467].tag == "SELL_NOW" and hById[13467].isFarmed == true)
        AssertTrue("Farmed Black Lotus (-15% dip) -> HOLD above live", hById[13468] ~= nil and hById[13468].tag == "HOLD" and (hById[13468].exit1 or 0) > 71000)
        AssertTrue("Farmed Thorium Bar (near med + wall) -> LADDER under wall", hById[12359] ~= nil and hById[12359].tag == "LADDER" and hById[12359].exit1 == 1991)

        -- Selling farmed Icecap books 100% net proceeds as FARMED profit with 0 costBasis
        local okSale, saleRec = NS.DB:RecordLedgerSale(13467, 20, 38000, 1900, { character = "Investor Altman", ts = baseNow }, farmMkt)
        AssertTrue("Selling imported farmed Icecap succeeds", okSale == true and saleRec ~= nil)
        AssertEq("Farmed Icecap sale categorized as FARMED", saleRec and saleRec.category, "FARMED")
        AssertEq("Farmed Icecap sale has 0c costBasis", saleRec and saleRec.costBasis, 0)
        AssertEq("Farmed Icecap remaining qty decremented 180 -> 160", farmMkt.investments[13467].qty, 160)
    end

    NS.DB:DeleteCharacterGroup("_TestGroup_")

    if failed == 0 then
        NS.Print(string.format("Self-tests complete: |cFF38D972%d PASSED|r, 0 failed.", passed))
    else
        NS.PrintError(string.format("Self-tests complete: %d passed, %d FAILED.", passed, failed))
    end
end
