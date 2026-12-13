-- Ledger.lua
-- Automatic Auction House Purchase & Mailbox Sale Accounting Engine.
-- Zero manual entry required:
--   * Hooks C_AuctionHouse commodity purchases & item buyouts (works with Blizzard AH,
--     Auctionator, and ForeverMarketWatch Quick Buy — 100% taint-safe via hooksecurefunc).
--   * Hooks Mailbox collection (TakeInboxMoney / TakeInboxItem / AutoLootMailItem) to
--     capture exact Blizzard-verified AH sales (gross, 5%/15% AH cut, net proceeds, realized
--     profit vs Inventory avg cost basis) plus offline bid wins with exact deduplication.

local _, NS = ...

local Ledger = {}
NS.Ledger = Ledger

local initialized = false
local eventFrame = nil
local isLoggingOut = false

function Ledger:IsLoggingOut()
    return isLoggingOut
end

-- Active purchase tracking state
local pendingCommodity = nil
local pendingBid = nil
local auctionCache = {}
local auctionCacheCount = 0

-- Mailbox invoice snapshot (rebuilt cleanly on MAIL_SHOW / MAIL_INBOX_UPDATE)
local inboxSnapshot = {}
-- Pending mailbox sale payouts awaiting actual PLAYER_MONEY gold-receipt confirmation.
-- Prevents duplicate SELL logging when Blizzard "Open All" or rapid clicks retry a mail
-- before MAIL_INBOX_UPDATE removes it from the client inbox.
local pendingMailSales = {}
-- Recent buyer mail signatures (survives RefreshInboxSnapshot() during Blizzard "Open All"
-- retries so already-matched non-commodity buyouts never fall through to duplicate MAIL buys).
local recentBuyerMailSigs = {}
-- Active TradeSkill craft / shuffle context (populated by C_TradeSkillUI.CraftRecipe / DoTradeSkill
-- and consumed on CHAT_MSG_LOOT "You create: ..." so even Master Chef +50% procs log exact output!).
local activeCraft = nil
local craftAnnouncePending = nil
local lastKnownMoney = 0

local function GetSafeMaxStack(itemID)
    if not itemID or itemID <= 0 then return nil end
    if C_Item and C_Item.GetItemMaxStackSizeByID then
        local ms = tonumber(C_Item.GetItemMaxStackSizeByID(itemID))
        if ms and ms >= 1 then return ms end
    end
    if NS.Compat and NS.Compat.GetItemInfo then
        local _, _, _, _, _, _, _, stackCount = NS.Compat.GetItemInfo(itemID)
        local ms = tonumber(stackCount)
        if ms and ms >= 1 then return ms end
    end
    return nil
end

local function ClampAuctionItemQty(itemID, rawQty)
    local qty = math.max(1, math.floor((tonumber(rawQty) or 1) + 0.5))
    local maxStack = GetSafeMaxStack(itemID)
    if maxStack and maxStack <= 1 then
        -- Non-stackable items (bags, armor, weapons, recipes) can NEVER be >1 per auction.
        -- Guards against WoW: Forever GetItemSearchResultInfo returning slot/aggregate counts (e.g. 32 on 32-slot bags).
        return 1
    elseif maxStack and qty > maxStack then
        return maxStack
    end
    return qty
end

local function IsTrackingEnabled()
    if NS.DB:IsDemoMode() then return false end
    local s = NS.DB:GetSettings()
    return s and s.autoTrackLedger ~= false
end

local function ShouldAnnounce()
    local s = NS.DB:GetSettings()
    return s and s.announceAutoLedger ~= false
end

local function SafeGetMoney()
    return (GetMoney and GetMoney()) or 0
end

local function IsSameRealmCharacter(rawName)
    if type(rawName) ~= "string" or rawName == "" then return false, "" end
    local clean = NS.SanitizeText(rawName, 64)
    local shortName, realmSuffix = clean:match("^([^%-]+)%-(.+)$")
    if not shortName then
        return true, clean
    end
    local myNorm = (GetNormalizedRealmName and GetNormalizedRealmName()) or ""
    local myRaw = (GetRealmName and GetRealmName()) or ""
    local myStripped = myRaw:gsub("%s+", "")
    local rStripped = realmSuffix:gsub("%s+", "")
    if (myNorm ~= "" and rStripped:lower() == myNorm:lower())
        or (myStripped ~= "" and rStripped:lower() == myStripped:lower())
    then
        return true, shortName
    end
    -- On WoW: Forever (surname-enabled client), there is no cross-realm "-Realm" suffix
    if NS.GetSurnameSeparator and NS.GetSurnameSeparator() then
        return true, clean
    end
    return false, shortName
end

local function AnnounceBuy(rec)
    if not ShouldAnnounce() or not rec then return end
    NS.Print(string.format(
        "|cFF42A8FA[BUY]|r %dx %s @ %s (%s total)",
        rec.qty or 1,
        NS.SanitizeText(rec.name or "Item", 80),
        NS.FormatMoney(rec.unitPrice or 0, true),
        NS.FormatMoney(rec.netTotal or rec.gross or 0, true)
    ))
end

local function AnnounceFee(rec)
    if not ShouldAnnounce() or not rec then return end
    NS.Print(string.format(
        "|cFFFFA030[FEE]|r %dx %s — lost %s deposit (%s)",
        rec.qty or 1,
        NS.SanitizeText(rec.name or "Item", 80),
        NS.FormatMoney(rec.ahCut or rec.netTotal or 0, true),
        NS.SanitizeText(rec.source or "EXPIRED", 24)
    ))
end

local function AnnounceTransfer(fromChar, toChar, amountCopper)
    if not ShouldAnnounce() then return end
    NS.Print(string.format(
        "|cFFFFD100[TRANSFER]|r %s -> %s: %s (alt-to-alt transfer)",
        NS.SanitizeText(fromChar or "Alt", 32),
        NS.SanitizeText(toChar or "Alt", 32),
        NS.FormatMoney(amountCopper or 0, true)
    ))
end

local function ResolveItemIDFromLocation(itemLocation)
    if type(itemLocation) ~= "table" then return nil end
    if C_Item and C_Item.GetItemID then
        local ok, id = pcall(C_Item.GetItemID, itemLocation)
        if ok and id and id > 0 then return id end
    end
    if itemLocation.bagID ~= nil and itemLocation.slotIndex ~= nil then
        if C_Container and C_Container.GetContainerItemID then
            return C_Container.GetContainerItemID(itemLocation.bagID, itemLocation.slotIndex)
        elseif GetContainerItemID then
            return GetContainerItemID(itemLocation.bagID, itemLocation.slotIndex)
        end
    end
    return nil
end

local function AnnounceSale(rec)
    if not ShouldAnnounce() or not rec then return end
    local safeName = NS.SanitizeText(rec.name or "Item", 80)
    if rec.profit ~= nil then
        local clr = (rec.profit >= 0) and "|cFF38D972+" or "|cFFF55954"
        NS.Print(string.format(
            "|cFF38D972[SELL]|r %dx %s for %s net (%s%s|r profit)",
            rec.qty or 1,
            safeName,
            NS.FormatMoney(rec.netTotal or 0, true),
            clr,
            NS.FormatMoney(rec.profit, true)
        ))
    else
        NS.Print(string.format(
            "|cFF38D972[SELL]|r %dx %s for %s net (no tracked cost basis)",
            rec.qty or 1,
            safeName,
            NS.FormatMoney(rec.netTotal or 0, true)
        ))
    end
end

--------------------------------------------------------------------------------
-- Commodity Purchase Finalization
--------------------------------------------------------------------------------

local function CommitCommodityPurchase(p, totalCopper)
    if not p or not p.itemID or not p.qty or p.qty <= 0 then return end
    if not totalCopper or totalCopper <= 0 then return end
    if not IsTrackingEnabled() then return end

    local ok, rec = NS.DB:RecordLedgerBuy(p.itemID, p.qty, totalCopper, {
        source = "AH",
    })
    if ok and rec then
        NS.DB:AddPendingMailMatch(p.itemID, p.qty, totalCopper, rec.ts)
        AnnounceBuy(rec)
    end
end

local function OnCommodityPurchaseSucceeded()
    local p = pendingCommodity
    pendingCommodity = nil
    if not p or not IsTrackingEnabled() then return end

    local now = (time and time()) or 0
    if p.ts and (now - p.ts) > 30 then
        return -- Stale pending quote
    end

    local total = p.totalPrice
    if (not total or total <= 0) and p.unitPrice and p.unitPrice > 0 and p.qty and p.qty > 0 then
        total = p.unitPrice * p.qty
    end
    if (not total or total <= 0) and p.moneyBefore then
        local spent = p.moneyBefore - SafeGetMoney()
        if spent > 0 then
            total = spent
        end
    end

    if total and total > 0 then
        CommitCommodityPurchase(p, total)
    elseif p.moneyBefore and C_Timer and C_Timer.After then
        -- Wait one tick for PLAYER_MONEY to reflect exact gold deducted
        local saved = p
        C_Timer.After(0.2, function()
            local spent = saved.moneyBefore - SafeGetMoney()
            if spent > 0 then
                CommitCommodityPurchase(saved, spent)
            end
        end)
    end
end

--------------------------------------------------------------------------------
-- Non-Commodity Auction Cache & Instant Buyout Confirmation
--------------------------------------------------------------------------------

local function CacheItemSearchResults(itemKey)
    if not C_AuctionHouse or not C_AuctionHouse.GetNumItemSearchResults or not C_AuctionHouse.GetItemSearchResultInfo then
        return
    end
    if type(itemKey) ~= "table" or not itemKey.itemID then return end

    local num = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
    if num <= 0 or num > 150 then return end

    if auctionCacheCount > 600 then
        auctionCache = {}
        auctionCacheCount = 0
    end

    for i = 1, num do
        local info = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
        if info and info.auctionID then
            local id = (info.itemKey and info.itemKey.itemID) or itemKey.itemID
            if id and id > 0 then
                if not auctionCache[info.auctionID] then
                    auctionCacheCount = auctionCacheCount + 1
                end
                auctionCache[info.auctionID] = {
                    itemID = id,
                    qty    = ClampAuctionItemQty(id, info.quantity),
                    buyout = info.buyoutAmount or 0,
                    bid    = info.bidAmount or info.minBid or 0,
                }
            end
        end
    end
end

local function CheckPendingBidMoney()
    local b = pendingBid
    if not b then return end

    local now = (time and time()) or 0
    if (now - (b.ts or 0)) > 6 then
        pendingBid = nil
        return
    end

    local spent = (b.moneyBefore or 0) - SafeGetMoney()
    if spent >= b.totalPrice and b.totalPrice > 0 then
        pendingBid = nil
        if not IsTrackingEnabled() then return end
        local safeQty = ClampAuctionItemQty(b.itemID, b.qty)
        local ok, rec = NS.DB:RecordLedgerBuy(b.itemID, safeQty, b.totalPrice, {
            source = "AH",
        })
        if ok and rec then
            NS.DB:AddPendingMailMatch(b.itemID, safeQty, b.totalPrice, rec.ts)
            AnnounceBuy(rec)
        end
    end
end

--------------------------------------------------------------------------------
-- Mailbox Snapshot & Exact Blizzard Invoice Capture (Sales + Offline Wins)
--------------------------------------------------------------------------------

local function ParseQuantityFromSubject(subject)
    if type(subject) ~= "string" then return 1 end
    local q = subject:match("%(x?(%d+)%)")
    local n = tonumber(q)
    if n and n > 0 then
        return n
    end
    return 1
end

local function RefreshInboxSnapshot()
    inboxSnapshot = {}
    if not GetInboxNumItems or not GetInboxHeaderInfo or not GetInboxInvoiceInfo then
        return
    end

    local mailItemCounts = {}
    local maxSlots = ATTACHMENTS_MAX_RECEIVE or 12
    local numItems = GetInboxNumItems() or 0
    for i = 1, numItems do
        local invoiceType, itemName, playerName, bid, buyout, deposit, consignment, _, _, _, invCount, commerceAuction = GetInboxInvoiceInfo(i)
        local _, _, sender, subject, money, codAmount, _, hasItem = GetInboxHeaderInfo(i)
        local safeSubject = NS.SanitizeText(subject or "", 120)
        local subjLower = safeSubject:lower()
        local sameRealm, senderClean = IsSameRealmCharacter(sender)
        local isCod = (tonumber(codAmount) or 0) > 0

        -- Always tally all physical item attachments sitting in the mailbox (including alt-sent items & expired/won AH mail)
        if ((hasItem and hasItem > 0) or (GetInboxItemLink and GetInboxItemLink(i, 1) ~= nil)) then
            for slot = 1, maxSlots do
                local sLink = (GetInboxItemLink and GetInboxItemLink(i, slot)) or nil
                local sItemID = sLink and NS.Compat.ParseItemID(sLink) or nil
                local slotCount = 0
                if GetInboxItem then
                    local a1, a2, a3, a4 = GetInboxItem(i, slot)
                    if a1 then
                        if type(a2) == "number" and type(a4) == "number" then
                            if not sItemID then sItemID = a2 end
                            slotCount = math.max(1, a4)
                        else
                            slotCount = math.max(1, tonumber(a3) or 1)
                        end
                    end
                elseif sItemID then
                    slotCount = 1
                end
                if sItemID and sItemID > 0 and slotCount > 0 then
                    mailItemCounts[sItemID] = (mailItemCounts[sItemID] or 0) + slotCount
                end
            end
        end

        local isExpiredAHMail = (invoiceType == nil) and (not isCod)
            and ((hasItem and hasItem > 0) or (GetInboxItemLink and GetInboxItemLink(i, 1) ~= nil))
            and (subjLower:find("expired", 1, true) ~= nil or subjLower:find("cancelled", 1, true) ~= nil or subjLower:find("canceled", 1, true) ~= nil)

        local isKnownSender = (invoiceType == nil) and (not isCod) and sameRealm
            and ((tonumber(money) or 0) > 0) and senderClean ~= "" and NS.DB:IsKnownCharacter(senderClean)

        if invoiceType == "seller" or invoiceType == "buyer" or isExpiredAHMail or isKnownSender then
            local firstLink = nil
            local attachName, attachItemID, attachIcon = nil, nil, nil
            local totalAttachCount = 0
            local attachSlots = 0

            for slot = 1, maxSlots do
                local sLink = (GetInboxItemLink and GetInboxItemLink(i, slot)) or nil
                if sLink and not firstLink then
                    firstLink = sLink
                end
                if GetInboxItem then
                    local a1, a2, a3, a4 = GetInboxItem(i, slot)
                    if a1 then
                        attachSlots = attachSlots + 1
                        if not attachName then attachName = a1 end
                        local slotCount = 1
                        -- WoW Modern/Forever returns (name, itemID, texture, count, ...); legacy returns (name, texture, count, ...)
                        if type(a2) == "number" and type(a4) == "number" then
                            if not attachItemID then attachItemID = a2 end
                            if not attachIcon then attachIcon = a3 end
                            slotCount = a4
                        else
                            if not attachIcon then attachIcon = a2 end
                            slotCount = tonumber(a3) or 1
                        end
                        totalAttachCount = totalAttachCount + math.max(1, slotCount)
                    end
                end
            end

            local itemID = (firstLink and NS.Compat.ParseItemID(firstLink)) or attachItemID or nil
            local rawResolvedName = (itemName and itemName ~= "" and itemName) or attachName or ""
            local resolvedName = NS.SanitizeText(rawResolvedName, 100)
            local safePlayer = NS.SanitizeText(playerName or senderClean, 48)
            local qty = (totalAttachCount > 0 and totalAttachCount)
                or (tonumber(invCount) and tonumber(invCount) > 0 and tonumber(invCount))
                or ParseQuantityFromSubject(safeSubject)

            local maxStack = (itemID and C_Item and C_Item.GetItemMaxStackSizeByID and C_Item.GetItemMaxStackSizeByID(itemID)) or 1
            local isCommodityMail = (commerceAuction == true) or (attachSlots > 1) or (maxStack > 1)
            local resolvedType = invoiceType or (isExpiredAHMail and "expired") or "transfer"

            inboxSnapshot[i] = {
                invoiceType = resolvedType,
                isCommodity = isCommodityMail,
                attachSlots = attachSlots,
                itemID      = itemID,
                itemName    = resolvedName,
                icon        = attachIcon,
                playerName  = safePlayer,
                sender      = senderClean,
                subject     = safeSubject,
                bid         = tonumber(bid) or 0,
                buyout      = tonumber(buyout) or 0,
                deposit     = tonumber(deposit) or 0,
                consignment = tonumber(consignment) or 0,
                money       = tonumber(money) or 0,
                hasItem     = (hasItem and hasItem > 0) or (firstLink ~= nil) or (attachSlots > 0),
                count       = math.max(1, math.floor((qty or 1) + 0.5)),
                collected   = false,
            }
        end
    end

    if NS.DB and NS.DB.UpdateMailInventorySnapshot then
        NS.DB:UpdateMailInventorySnapshot(mailItemCounts)
    end
end

local function PruneStalePendingSales(now)
    for i = #pendingMailSales, 1, -1 do
        local p = pendingMailSales[i]
        if not p or (now - (p.ts or 0)) > 8 then
            table.remove(pendingMailSales, i)
        end
    end
end

local function FindExactSubsetIndices(list, target)
    local n = math.min(#list, 10)
    if n < 2 or target <= 0 then return nil end

    local found = nil
    local function Search(idx, rem, chosen)
        if rem == 0 then
            found = {}
            for i = 1, #chosen do found[i] = chosen[i] end
            return true
        end
        if idx > n or rem < 0 then return false end
        local val = list[idx].money or 0
        if val > 0 and val <= rem then
            chosen[#chosen + 1] = idx
            if Search(idx + 1, rem - val, chosen) then return true end
            chosen[#chosen] = nil
        end
        return Search(idx + 1, rem, chosen)
    end

    Search(1, target, {})
    return found
end

local function CommitPendingMailSale(sale)
    if not sale then return end
    if sale.isTransfer then
        local me = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
        if me == "" then me = "Alt" end
        local ok = NS.DB:RecordGoldTransfer(sale.sender, me, sale.money)
        if ok then
            AnnounceTransfer(sale.sender, me, sale.money)
        end
        return
    end
    if not IsTrackingEnabled() then return end
    local itemID = sale.itemID or NS.DB:ResolveItemIDByName(sale.itemName)
    if itemID then
        -- Auction sold -> WoW refunds the listing deposit, so clear it from pending deposit queue
        NS.DB:ConsumePostedDeposit(itemID, sale.count)
    end
    local ok, rec = NS.DB:RecordLedgerSale(itemID, sale.count, sale.gross, sale.ahCut, {
        name         = sale.itemName,
        counterparty = sale.playerName,
        source       = "MAIL",
    })
    if ok and rec then
        AnnounceSale(rec)
    end
end

local function CaptureCurrentGold(silent, fromMoneyEvent)
    if isLoggingOut then return end
    if NS.DB and NS.DB.RecordCharacterGold and not NS.DB:IsDemoMode() then
        local cur = SafeGetMoney()
        -- WoW can briefly return 0 from GetMoney() during login/zone-in or teardown events.
        -- Never overwrite an existing positive balance with 0 unless PLAYER_MONEY fired directly
        -- (or after a post-load re-check confirms the character really has 0c).
        if cur == 0 and not fromMoneyEvent then
            local ch = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
            if ch == "" then ch = nil end
            local mkt = NS.DB.GetActiveMarket and NS.DB:GetActiveMarket()
            local prev = (ch and mkt and mkt.charGold and mkt.charGold[ch] and mkt.charGold[ch].current) or 0
            if prev > 0 then
                return
            end
        end
        NS.DB:RecordCharacterGold(cur, nil, nil, silent)
    end
end

local function OnPlayerMoneyChanged()
    if isLoggingOut then return end
    local current = SafeGetMoney()
    local delta = current - (lastKnownMoney or current)
    lastKnownMoney = current
    CaptureCurrentGold(false, true)

    if pendingBid then
        CheckPendingBidMoney()
    end

    if delta > 0 and #pendingMailSales > 0 then
        local now = (time and time()) or 0
        PruneStalePendingSales(now)
        if #pendingMailSales == 0 then return end

        -- 1. Exact single-mail match (handles normal & Open-All sequential pickups)
        for i = 1, #pendingMailSales do
            if pendingMailSales[i].money == delta then
                local sale = table.remove(pendingMailSales, i)
                CommitPendingMailSale(sale)
                return
            end
        end

        -- 2. Batched server tick: multiple sales credited in one PLAYER_MONEY event
        local subset = FindExactSubsetIndices(pendingMailSales, delta)
        if subset and #subset > 0 then
            local toCommit = {}
            for i = #subset, 1, -1 do
                local sale = table.remove(pendingMailSales, subset[i])
                table.insert(toCommit, 1, sale)
            end
            for i = 1, #toCommit do
                CommitPendingMailSale(toCommit[i])
            end
        end
    end
end

local function ProcessCollectedMail(mailIndex, mode)
    if not IsTrackingEnabled() then return end
    local snap = inboxSnapshot[mailIndex]
    if not snap or snap.collected then return end

    if snap.invoiceType == "seller" and (mode == "MONEY" or mode == "AUTO") then
        if not snap.money or snap.money <= 0 then return end
        snap.collected = true

        -- In WoW: Forever (modern C_AuctionHouse), GetInboxInvoiceInfo can set `buyout = 1` as a flag
        -- while `money` (from GetInboxHeaderInfo) ALWAYS equals: grossSale - consignment + deposit.
        local ahCut = snap.consignment or 0
        local deposit = snap.deposit or 0
        local netFromMail = math.max(0, snap.money - deposit)
        local grossFromMail = netFromMail + ahCut

        local gross = grossFromMail
        if gross <= 0 then
            gross = math.max(snap.bid or 0, snap.buyout or 0)
        elseif snap.bid and snap.bid > ahCut and math.abs(snap.bid - grossFromMail) <= math.max(5, snap.count) then
            gross = snap.bid
        end
        if gross <= 0 then return end

        -- Queue for PLAYER_MONEY confirmation instead of committing immediately.
        -- If Blizzard "Open All" retries this exact mail index before the server deletes it,
        -- the duplicate signature is coalesced AND no second PLAYER_MONEY gain ever arrives.
        local now = (time and time()) or 0
        PruneStalePendingSales(now)
        local sig = string.format("%d|%d|%s|%d|%s", mailIndex, snap.money, snap.itemName or "", snap.count or 1, snap.playerName or "")
        for i = 1, #pendingMailSales do
            if pendingMailSales[i].sig == sig then
                pendingMailSales[i].ts = now
                return
            end
        end

        table.insert(pendingMailSales, {
            mailIndex  = mailIndex,
            sig        = sig,
            money      = snap.money,
            gross      = gross,
            ahCut      = ahCut,
            itemID     = snap.itemID,
            itemName   = snap.itemName,
            count      = snap.count,
            playerName = snap.playerName,
            ts         = now,
        })

    elseif snap.invoiceType == "buyer" and (mode == "ITEM" or mode == "AUTO") then
        if not snap.hasItem then return end
        snap.collected = true

        local itemID = snap.itemID or NS.DB:ResolveItemIDByName(snap.itemName)
        -- Prefer `bid` / max(bid, buyout) so a `buyout = 1` flag never overrides the real purchase price
        local paid = math.max(snap.bid or 0, snap.buyout or 0)

        -- Commodities on WoW: Forever are 100% instant-purchase (no bidding) and are ALWAYS
        -- captured live at the AH via COMMODITY_PURCHASE_SUCCEEDED with exact qty & copper.
        -- Never re-log commodity buyer mails from the mailbox (avoids multi-stack split inflation!).
        if snap.isCommodity then
            if itemID then
                NS.DB:ConsumePendingMailMatch(itemID, snap.count, paid)
            end
            return
        end

        if paid <= 0 then return end

        local now = (time and time()) or 0
        for sigKey, sigTs in pairs(recentBuyerMailSigs) do
            if (now - sigTs) > 120 then
                recentBuyerMailSigs[sigKey] = nil
            end
        end
        local safeCount = ClampAuctionItemQty(itemID, snap.count)
        local buyerSig = string.format("%d|%d|%d|%s", itemID or 0, safeCount, paid, snap.playerName or "")
        if recentBuyerMailSigs[buyerSig] then
            -- Blizzard "Open All" retried this exact buyer mail after MAIL_INBOX_UPDATE
            return
        end

        if itemID then
            local fullyMatched = NS.DB:ConsumePendingMailMatch(itemID, safeCount, paid)
            if fullyMatched then
                -- Non-commodity buyout already auto-logged live at the AH; skip duplicate
                recentBuyerMailSigs[buyerSig] = now
                return
            end
            if NS.DB.HasRecentAHBuy and NS.DB:HasRecentAHBuy(itemID, safeCount, paid, 600) then
                -- Already logged live at the AH within the last 10m (e.g. across a /reload)
                recentBuyerMailSigs[buyerSig] = now
                return
            end
        end

        recentBuyerMailSigs[buyerSig] = now
        -- Non-commodity offline bid win (e.g. BoE gear/weapon/recipe won while offline)
        local ok, rec = NS.DB:RecordLedgerBuy(itemID, safeCount, paid, {
            name         = snap.itemName,
            icon         = snap.icon,
            counterparty = snap.playerName,
            source       = "MAIL",
        })
        if ok and rec then
            AnnounceBuy(rec)
        end

    elseif snap.invoiceType == "expired" and (mode == "ITEM" or mode == "AUTO") then
        if not snap.hasItem then return end
        snap.collected = true

        local itemID = snap.itemID or NS.DB:ResolveItemIDByName(snap.itemName)
        if itemID then
            local lostDeposit = NS.DB:ConsumePostedDeposit(itemID, snap.count)
            if lostDeposit and lostDeposit > 0 then
                local isCancel = snap.subject and snap.subject:lower():find("cancel", 1, true) ~= nil
                local ok, rec = NS.DB:RecordLedgerDepositLoss(itemID, snap.count, lostDeposit, {
                    name   = snap.itemName,
                    icon   = snap.icon,
                    source = isCancel and "CANCELLED" or "EXPIRED",
                    reason = isCancel and "Cancelled Auction Deposit" or "Expired Auction Deposit",
                })
                if ok and rec then
                    AnnounceFee(rec)
                end
            end
        end

    elseif snap.invoiceType == "transfer" and (mode == "MONEY" or mode == "AUTO") then
        if not snap.money or snap.money <= 0 then return end
        snap.collected = true

        local now = (time and time()) or 0
        PruneStalePendingSales(now)
        local sig = string.format("XFER|%d|%d|%s", mailIndex, snap.money, snap.sender or "")
        for i = 1, #pendingMailSales do
            if pendingMailSales[i].sig == sig then
                pendingMailSales[i].ts = now
                return
            end
        end
        table.insert(pendingMailSales, {
            mailIndex  = mailIndex,
            sig        = sig,
            isTransfer = true,
            sender     = snap.sender,
            money      = snap.money,
            ts         = now,
        })
    end
end

--------------------------------------------------------------------------------
-- Initialization (100% Taint-Safe Hooks & Events)
--------------------------------------------------------------------------------

function Ledger:Init()
    if initialized then return end
    initialized = true

    -- 1. Hook C_AuctionHouse purchase functions (works for Blizzard AH, Auctionator, Quick Buy)
    if C_AuctionHouse and hooksecurefunc then
        if C_AuctionHouse.StartCommoditiesPurchase then
            hooksecurefunc(C_AuctionHouse, "StartCommoditiesPurchase", function(itemID, quantity, maybeUnitPrice)
                if not IsTrackingEnabled() then return end
                pendingCommodity = {
                    itemID      = tonumber(itemID),
                    qty         = tonumber(quantity) or 0,
                    unitPrice   = tonumber(maybeUnitPrice),
                    totalPrice  = nil,
                    confirmed   = false,
                    moneyBefore = nil,
                    ts          = (time and time()) or 0,
                }
            end)
        end

        if C_AuctionHouse.ConfirmCommoditiesPurchase then
            hooksecurefunc(C_AuctionHouse, "ConfirmCommoditiesPurchase", function(itemID, quantity, maybeTotalPrice)
                if not IsTrackingEnabled() then return end
                local idNum = tonumber(itemID)
                local qNum = tonumber(quantity) or 0
                if not pendingCommodity or pendingCommodity.itemID ~= idNum then
                    pendingCommodity = {
                        itemID     = idNum,
                        qty        = qNum,
                        unitPrice  = nil,
                        totalPrice = nil,
                    }
                end
                pendingCommodity.qty = (qNum > 0) and qNum or pendingCommodity.qty
                pendingCommodity.confirmed = true
                pendingCommodity.moneyBefore = SafeGetMoney()
                pendingCommodity.ts = (time and time()) or 0
                if tonumber(maybeTotalPrice) and tonumber(maybeTotalPrice) > 0 and not pendingCommodity.totalPrice then
                    pendingCommodity.totalPrice = tonumber(maybeTotalPrice)
                end
            end)
        end

        if C_AuctionHouse.PlaceBid then
            hooksecurefunc(C_AuctionHouse, "PlaceBid", function(auctionID, bidAmount)
                if not IsTrackingEnabled() then return end
                local info = auctionCache[auctionID]
                local amt = tonumber(bidAmount) or 0
                if info and info.buyout and info.buyout > 0 and amt >= info.buyout then
                    pendingBid = {
                        auctionID   = auctionID,
                        itemID      = info.itemID,
                        qty         = info.qty or 1,
                        totalPrice  = amt,
                        moneyBefore = SafeGetMoney(),
                        ts          = (time and time()) or 0,
                    }
                end
            end)
        end

        if C_AuctionHouse.PostCommodity then
            hooksecurefunc(C_AuctionHouse, "PostCommodity", function(itemLocation, duration, quantity)
                if not IsTrackingEnabled() then return end
                local itemID = ResolveItemIDFromLocation(itemLocation)
                local qty = math.max(1, tonumber(quantity) or 1)
                if itemID and C_AuctionHouse.CalculateCommodityDeposit then
                    local ok, dep = pcall(C_AuctionHouse.CalculateCommodityDeposit, itemID, duration, qty)
                    if ok and tonumber(dep) and tonumber(dep) > 0 then
                        NS.DB:AddPostedDeposit(itemID, qty, tonumber(dep))
                    end
                end
            end)
        end

        if C_AuctionHouse.PostItem then
            hooksecurefunc(C_AuctionHouse, "PostItem", function(itemLocation, duration, quantity)
                if not IsTrackingEnabled() then return end
                local itemID = ResolveItemIDFromLocation(itemLocation)
                local qty = math.max(1, tonumber(quantity) or 1)
                if itemID and C_AuctionHouse.CalculateItemDeposit then
                    local ok, dep = pcall(C_AuctionHouse.CalculateItemDeposit, itemLocation, duration, qty)
                    if ok and tonumber(dep) and tonumber(dep) > 0 then
                        NS.DB:AddPostedDeposit(itemID, qty, tonumber(dep))
                    end
                end
            end)
        end

        if C_AuctionHouse.CancelAuction then
            hooksecurefunc(C_AuctionHouse, "CancelAuction", function(auctionID)
                if not IsTrackingEnabled() or not auctionID then return end
                local info = nil
                if C_AuctionHouse.GetOwnedAuctionInfo and C_AuctionHouse.GetNumOwnedAuctions then
                    local n = C_AuctionHouse.GetNumOwnedAuctions() or 0
                    for i = 1, n do
                        local a = C_AuctionHouse.GetOwnedAuctionInfo(i)
                        if a and a.auctionID == auctionID then
                            info = a
                            break
                        end
                    end
                end
                local itemID = info and info.itemKey and info.itemKey.itemID or nil
                local qty = (info and info.quantity) or 1
                if itemID then
                    local lostDeposit = NS.DB:ConsumePostedDeposit(itemID, qty)
                    if lostDeposit and lostDeposit > 0 then
                        local ok, rec = NS.DB:RecordLedgerDepositLoss(itemID, qty, lostDeposit, {
                            source = "CANCELLED",
                            reason = "Cancelled Auction Deposit",
                        })
                        if ok and rec then
                            AnnounceFee(rec)
                        end
                    end
                end
            end)
        end
    end

    -- 2. Hook Mailbox collection & alt-to-alt SendMail functions
    if hooksecurefunc then
        if SendMail then
            hooksecurefunc("SendMail", function(recipient)
                if NS.DB:IsDemoMode() or type(recipient) ~= "string" or recipient == "" then return end
                local sameRealm, shortRecipient = IsSameRealmCharacter(recipient)
                if not sameRealm or shortRecipient == "" then return end
                local isKnown, canonName = NS.DB:IsKnownCharacter(shortRecipient)
                if not isKnown then return end

                local me = (NS.GetPlayerFullName and NS.GetPlayerFullName()) or ""
        if me == "" then me = "Alt" end
                if canonName:lower() == me:lower() then return end

                -- 1. Track alt-to-alt gold transfer
                local money = (GetSendMailMoney and tonumber(GetSendMailMoney())) or 0
                if money > 0 then
                    local ok = NS.DB:RecordGoldTransfer(me, canonName, money)
                    if ok then
                        AnnounceTransfer(me, canonName, money)
                    end
                end

                -- 2. Track alt-to-alt item transfers so cost basis & inventory move cleanly between alts
                if GetSendMailItem and NS.DB.TransferInvestmentBetweenChars then
                    local maxSend = ATTACHMENTS_MAX_SEND or 12
                    local sentByItem = {}
                    local sentNames = {}
                    for slot = 1, maxSend do
                        local sName, sArg2, sArg3, sArg4 = GetSendMailItem(slot)
                        if sName then
                            local itemLink = GetSendMailItemLink and GetSendMailItemLink(slot) or nil
                            local itemID = (itemLink and NS.Compat and NS.Compat.ParseItemID(itemLink)) or nil
                            local slotCount = 1
                            -- WoW Modern/Forever: (name, itemID, texture, count, ...); legacy: (name, texture, count, ...)
                            if type(sArg2) == "number" and type(sArg4) == "number" then
                                if not itemID then itemID = sArg2 end
                                slotCount = sArg4
                            else
                                slotCount = tonumber(sArg3) or 1
                            end
                            slotCount = math.max(1, math.floor((tonumber(slotCount) or 1) + 0.5))
                            if itemID and itemID > 0 then
                                sentByItem[itemID] = (sentByItem[itemID] or 0) + slotCount
                                sentNames[itemID] = NS.SanitizeText(sName, 80)
                            end
                        end
                    end
                    for itemID, qty in pairs(sentByItem) do
                        local moved = NS.DB:TransferInvestmentBetweenChars(itemID, qty, me, canonName)
                        if moved and moved > 0 and ShouldAnnounce() then
                            NS.Print(string.format(
                                "|cFF42C8FA[ALT MAIL]|r Moved %dx %s (%s -> %s)",
                                moved,
                                sentNames[itemID] or ("Item #" .. tostring(itemID)),
                                NS.SanitizeText(me, 32),
                                NS.SanitizeText(canonName, 32)
                            ))
                        end
                    end
                end
            end)
        end
        if TakeInboxMoney then
            hooksecurefunc("TakeInboxMoney", function(mailIndex)
                ProcessCollectedMail(mailIndex, "MONEY")
            end)
        end
        if TakeInboxItem then
            hooksecurefunc("TakeInboxItem", function(mailIndex)
                ProcessCollectedMail(mailIndex, "ITEM")
            end)
        end
        if AutoLootMailItem then
            hooksecurefunc("AutoLootMailItem", function(mailIndex)
                ProcessCollectedMail(mailIndex, "AUTO")
            end)
        end

        -- 2b. Hook TradeSkill crafting (Modern C_TradeSkillUI + legacy DoTradeSkill) for automatic Shuffles
        if C_TradeSkillUI and C_TradeSkillUI.CraftRecipe then
            hooksecurefunc(C_TradeSkillUI, "CraftRecipe", function(recipeID, numCasts)
                if not IsTrackingEnabled() or not recipeID then return end
                local schematic = C_TradeSkillUI.GetRecipeSchematic and C_TradeSkillUI.GetRecipeSchematic(recipeID, false) or nil
                local outID = schematic and tonumber(schematic.outputItemID) or nil
                if (not outID or outID <= 0) and C_TradeSkillUI.GetRecipeItemLink then
                    local ok, link = pcall(C_TradeSkillUI.GetRecipeItemLink, recipeID)
                    if ok and link and NS.Compat then
                        outID = NS.Compat.ParseItemID(link)
                    end
                end
                if not outID or outID <= 0 then return end

                local reagents = {}
                if schematic and type(schematic.reagentSlotSchematics) == "table" then
                    local basicType = (Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic) or nil
                    for i = 1, #schematic.reagentSlotSchematics do
                        local slot = schematic.reagentSlotSchematics[i]
                        local isBasic = (basicType == nil) or (slot.reagentType == nil) or (slot.reagentType == basicType) or (slot.required == true)
                        if isBasic and (tonumber(slot.quantityRequired) or 0) > 0 and type(slot.reagents) == "table" and slot.reagents[1] then
                            local rID = tonumber(slot.reagents[1].itemID)
                            if rID and rID > 0 then
                                table.insert(reagents, { itemID = rID, qty = math.floor(slot.quantityRequired + 0.5) })
                            end
                        end
                    end
                end

                activeCraft = {
                    recipeID       = recipeID,
                    outputItemID   = outID,
                    reagents       = reagents,
                    baseQty        = (schematic and tonumber(schematic.quantityMin)) or 1,
                    remainingCasts = math.max(1, tonumber(numCasts) or 1),
                    ts             = (time and time()) or 0,
                }
            end)
        end

        if DoTradeSkill then
            hooksecurefunc("DoTradeSkill", function(index, repeatCount)
                if not IsTrackingEnabled() or not index or not GetTradeSkillItemLink then return end
                local outLink = GetTradeSkillItemLink(index)
                local outID = outLink and NS.Compat and NS.Compat.ParseItemID(outLink) or nil
                if not outID or outID <= 0 then return end

                local reagents = {}
                local numReag = (GetTradeSkillNumReagents and GetTradeSkillNumReagents(index)) or 0
                for r = 1, numReag do
                    local rLink = GetTradeSkillReagentItemLink and GetTradeSkillReagentItemLink(index, r) or nil
                    local rID = rLink and NS.Compat and NS.Compat.ParseItemID(rLink) or nil
                    local _, _, reqCount = GetTradeSkillReagentInfo and GetTradeSkillReagentInfo(index, r)
                    if rID and rID > 0 and (tonumber(reqCount) or 0) > 0 then
                        table.insert(reagents, { itemID = rID, qty = math.floor(reqCount + 0.5) })
                    end
                end

                local minMade = (GetTradeSkillNumMade and GetTradeSkillNumMade(index)) or 1
                activeCraft = {
                    recipeID       = index,
                    outputItemID   = outID,
                    reagents       = reagents,
                    baseQty        = math.max(1, tonumber(minMade) or 1),
                    remainingCasts = math.max(1, tonumber(repeatCount) or 1),
                    ts             = (time and time()) or 0,
                }
            end)
        end
    end

    -- Helper: Scan merchant vendor prices (captures exact Honored / Bartering discounts)
    local function CaptureMerchantVendorPrices()
        if NS.DB:IsDemoMode() or not GetMerchantNumItems or not GetMerchantItemInfo then return end
        local n = GetMerchantNumItems() or 0
        for i = 1, n do
            local link = GetMerchantItemLink and GetMerchantItemLink(i) or nil
            local itemID = link and NS.Compat and NS.Compat.ParseItemID(link) or nil
            if itemID and itemID > 0 then
                local _, _, price, quantity = GetMerchantItemInfo(i)
                local p = tonumber(price) or 0
                local q = math.max(1, tonumber(quantity) or 1)
                if p > 0 then
                    NS.DB:RecordVendorPrice(itemID, math.max(1, math.floor((p / q) + 0.5)))
                end
            end
        end
    end

    -- Helper: Parse CHAT_MSG_LOOT "You create: [Item]xN." to record exact Shuffle output (incl. bonus procs!)
    local createPrefix = "You create:"
    if type(LOOT_ITEM_CREATED_SELF) == "string" then
        local p = LOOT_ITEM_CREATED_SELF:match("^(.-)%%s")
        if p and p ~= "" then createPrefix = p:match("^%s*(.-)%s*$") end
    end

    local function OnLootMessage(msg)
        if not IsTrackingEnabled() or not activeCraft or type(msg) ~= "string" then return end
        if not msg:find(createPrefix, 1, true) then return end

        local now = (time and time()) or 0
        if (now - (activeCraft.ts or 0)) > 20 then
            activeCraft = nil
            return
        end

        local itemID = tonumber(msg:match("|Hitem:(%d+):"))
        if not itemID or itemID ~= activeCraft.outputItemID then return end

        local createdQty = tonumber(msg:match("|h|r%s*[xX](%d+)")) or 1
        createdQty = math.max(1, math.floor(createdQty + 0.5))

        activeCraft.ts = now
        activeCraft.remainingCasts = math.max(0, (activeCraft.remainingCasts or 1) - 1)

        local ok, rec = NS.DB:RecordLedgerCraft(itemID, createdQty, activeCraft.reagents, {
            source = "SHUFFLE",
        })
        if ok and rec and ShouldAnnounce() then
            -- Debounce batch craft announcements (1 clean line 3s after batch finishes, zero spam!)
            craftAnnouncePending = {
                rec = rec,
                ts  = now,
            }
            if C_Timer and C_Timer.After then
                local stampedTs = now
                C_Timer.After(5.5, function()
                    if craftAnnouncePending and craftAnnouncePending.ts == stampedTs then
                        local r = craftAnnouncePending.rec
                        craftAnnouncePending = nil
                        if r then
                            NS.Print(string.format(
                                "|cFFC878FF[SHUFFLE]|r Crafted %dx %s @ %s avg (%s total)",
                                r.qty or 1,
                                NS.SanitizeText(r.name or "Item", 80),
                                NS.FormatMoney(r.unitPrice or 0, true),
                                NS.FormatMoney(r.netTotal or 0, true)
                            ))
                        end
                    end
                end)
            end
        end
    end

    -- 3. Event listener (wait until PLAYER_ENTERING_WORLD before recording gold;
    --    GetMoney() can return 0 during PLAYER_LOGIN and ALWAYS returns 0 during PLAYER_LOGOUT)
    lastKnownMoney = SafeGetMoney()
    eventFrame = CreateFrame("Frame")
    eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
    eventFrame:RegisterEvent("PLAYER_LOGOUT")
    eventFrame:RegisterEvent("COMMODITY_PRICE_UPDATED")
    eventFrame:RegisterEvent("COMMODITY_PURCHASE_SUCCEEDED")
    eventFrame:RegisterEvent("COMMODITY_PURCHASE_FAILED")
    eventFrame:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED")
    eventFrame:RegisterEvent("PLAYER_MONEY")
    eventFrame:RegisterEvent("MAIL_SHOW")
    eventFrame:RegisterEvent("MAIL_INBOX_UPDATE")
    eventFrame:RegisterEvent("MAIL_CLOSED")
    eventFrame:RegisterEvent("AUCTION_HOUSE_CLOSED")
    eventFrame:RegisterEvent("MERCHANT_SHOW")
    eventFrame:RegisterEvent("CHAT_MSG_LOOT")
    eventFrame:RegisterEvent("BAG_UPDATE_DELAYED")
    eventFrame:RegisterEvent("BANKFRAME_OPENED")
    eventFrame:RegisterEvent("BANKFRAME_CLOSED")

    local bagSnapshotPending = false
    local function ScheduleBagBankSnapshot()
        if bagSnapshotPending then return end
        bagSnapshotPending = true
        local function DoSnap()
            bagSnapshotPending = false
            if not isLoggingOut and NS.DB and NS.DB.SnapshotCurrentCharBagsAndBank then
                NS.DB:SnapshotCurrentCharBagsAndBank()
            end
        end
        if C_Timer and C_Timer.After then
            C_Timer.After(0.4, DoSnap)
        else
            DoSnap()
        end
    end

    eventFrame:SetScript("OnEvent", function(_, event, arg1, arg2)
        if event == "PLAYER_ENTERING_WORLD" then
            isLoggingOut = false
            if NS.DB and NS.DB.MigrateLegacyFirstNameToFullName and not NS.DB:IsDemoMode() then
                NS.DB:MigrateLegacyFirstNameToFullName()
            end
            lastKnownMoney = SafeGetMoney()
            if lastKnownMoney > 0 then
                CaptureCurrentGold(false, false)
            elseif C_Timer and C_Timer.After then
                -- Re-verify after world load settles so a brand-new 0c alt or genuinely
                -- broke character is still recorded without transient loading-screen 0s.
                C_Timer.After(1.0, function()
                    if not isLoggingOut then
                        lastKnownMoney = SafeGetMoney()
                        CaptureCurrentGold(false, true)
                    end
                end)
            end
            ScheduleBagBankSnapshot()
        elseif event == "PLAYER_LOGOUT" then
            -- Never call GetMoney() during PLAYER_LOGOUT: WoW clears player state and returns 0!
            isLoggingOut = true
        elseif event == "BAG_UPDATE_DELAYED" or event == "BANKFRAME_OPENED" or event == "BANKFRAME_CLOSED" then
            ScheduleBagBankSnapshot()
        elseif event == "COMMODITY_PRICE_UPDATED" then
            if pendingCommodity then
                local up = tonumber(arg1)
                local tp = tonumber(arg2)
                if up and up > 0 then pendingCommodity.unitPrice = up end
                if tp and tp > 0 then pendingCommodity.totalPrice = tp end
            end
        elseif event == "COMMODITY_PURCHASE_SUCCEEDED" then
            OnCommodityPurchaseSucceeded()
        elseif event == "COMMODITY_PURCHASE_FAILED" then
            pendingCommodity = nil
        elseif event == "ITEM_SEARCH_RESULTS_UPDATED" then
            if IsTrackingEnabled() then
                CacheItemSearchResults(arg1)
            end
        elseif event == "PLAYER_MONEY" then
            OnPlayerMoneyChanged()
        elseif event == "MAIL_SHOW" then
            lastKnownMoney = SafeGetMoney()
            CaptureCurrentGold(true)
            pendingMailSales = {}
            RefreshInboxSnapshot()
        elseif event == "MAIL_INBOX_UPDATE" then
            RefreshInboxSnapshot()
        elseif event == "MAIL_CLOSED" then
            inboxSnapshot = {}
            CaptureCurrentGold(false)
        elseif event == "AUCTION_HOUSE_CLOSED" then
            pendingCommodity = nil
            pendingBid = nil
            auctionCache = {}
            auctionCacheCount = 0
            CaptureCurrentGold(false)
        elseif event == "MERCHANT_SHOW" then
            CaptureMerchantVendorPrices()
        elseif event == "CHAT_MSG_LOOT" then
            OnLootMessage(arg1)
        end
    end)
end
