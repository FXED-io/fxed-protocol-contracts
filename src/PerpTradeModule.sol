// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "./PerpEngineStore.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStork} from "./stork/IStork.sol";

/// @title PerpTradeModule
/// @notice Open, increase, close, liquidation, and copy execution for PerpEngine.
///         The engine delegatecalls this contract. It has no role of its own.
///         Direct calls revert. It inherits the engine storage layout and must not
///         add state variables of its own. The constructor only pins the delegatecall guard.
///         See docs/audit/DELEGATECALL.md.
contract PerpTradeModule is PerpEngineStore {
    /// @dev This module's own address. `address(this)` differs only when delegatecalled.
    address private immutable _self;

    constructor() PerpEngineStore(address(1)) {
        _self = address(this);
    }

    modifier onlyDelegatecall() {
        if (address(this) == _self) revert PerpError_Invalid();
        _;
    }

    function openOrUpdatePosition(
        Trade calldata order,
        bytes calldata signature
    ) external onlyDelegatecall {
        if (order.issuedAt == 0 || order.issuedAt > block.timestamp || order.issuedAt > order.deadline) revert PerpError_Expired();
        address signer = _consumeTrade(order, signature);
        _pendingDelegate = signer == order.trader ? address(0) : signer;
        _pendingNotional = order.isClose ? 0 : order.margin * order.leverage;
        if (!order.isClose && opensPaused) revert PerpError_OpensPaused();
        if (!order.isClose && marketPaused[order.pair]) revert PerpError_MarketPaused();
        address trader = order.trader;
        bytes32 pair = order.pair;
        uint256 leverage = order.leverage;
        bool isLong = order.isLong;
        bool isClose = order.isClose;
        bool crossMarginEnabled = false;
        if (!validPairs[pair]) revert PerpError_InvalidPair();
        uint256 mid = _verifiedMark(pair, order.issuedAt);
        uint256 fill = _fill(mid, isLong, isClose);
        _requireAcceptable(fill, _buying(isLong, isClose), order.acceptablePrice);

        uint256 timestamp = block.timestamp;

        (
            uint256 oldSize,
            uint256 oldEntry,
            uint256 oldMargin,
            uint256 oldLeverage,
            bool oldIsLong,
            bool active,
            bool isCross
        ) = posStorage.getPosition(trader, pair, isLong);
        uint256 margin = order.margin;
        if (isClose) {
            if (order.fractionBps == 0 || order.fractionBps > 10_000 || !active) revert PerpError_Invalid();
            uint256 exitPrice = fill;
            if (order.fractionBps == 10_000) {
                _closeFull(trader, pair, oldSize, oldEntry, oldMargin, oldIsLong, exitPrice, timestamp, isCross);
            } else {
                uint256 part = Math.mulDiv(oldSize, order.fractionBps, 10_000);
                if (part == 0 || part >= oldSize) revert PerpError_Invalid();
                _closePartial(trader, pair, oldSize, oldEntry, oldMargin, oldLeverage, oldIsLong, part, exitPrice, timestamp, isCross);
            }
            return;
        } else if (order.fractionBps != 0) {
            revert PerpError_Invalid();
        }

        if (active && isCross != crossMarginEnabled) {
            revert PerpError_Invalid();
        }

        // Closes returned above. `isClose` is false for the rest of this call.
        // An open against a stored position of the other side is a no-op, as before.
        if (!active) {
            _openPosition(trader, pair, margin, leverage, isLong, fill, timestamp, crossMarginEnabled);
            if (order.takeProfit != 0 || order.stopLoss != 0) {
                riskLevels[trader][pair][isLong] = RiskLevel(order.takeProfit, order.stopLoss);
                emit RiskSet(trader, pair, isLong, order.takeProfit, order.stopLoss);
            } else {
                // A new position does not inherit a stop signed for a position that already closed.
                delete riskLevels[trader][pair][isLong];
            }
        } else if (oldIsLong == isLong) {
            _increasePosition(
                trader, pair, oldSize, oldEntry, oldMargin, leverage, isLong, margin, fill, timestamp, crossMarginEnabled
            );
        }
    }

    function _openPosition(
        address trader,
        bytes32 pair,
        uint256 margin,
        uint256 leverage,
        bool isLong,
        uint256 price,
        uint256 timestamp,
        bool isCross
    ) internal {
        (,,,,, bool exists,) = posStorage.getPosition(trader, pair, isLong);
        if (exists) revert PerpError_Invalid();
        _requireLeverage(pair, leverage);
        if (margin < minMargin) revert PerpError_InsufficientMargin();

        (uint256 openFee,,) = feeManager.getOpenFee(margin);

        uint256 effectiveMargin = margin - openFee;
        uint256 maxPay = _quoteMaxPayout(effectiveMargin);
        _consumeOpenBudget(maxPay);

        if (isCross) revert PerpError_Invalid();
        if (openFee > 0) vault.collectFeeFromAvailable(trader, openFee);
        vault.lockMargin(trader, effectiveMargin);
        _emitFee(trader, pair, openFee);

        // notional = effectiveMargin * leverage. Tracked exactly, not via size * price.
        uint256 notional = Math.mulDiv(effectiveMargin, leverage, 1);
        // size = notional * 1e6 / price, rounded down (protocol keeps the dust).
        uint256 addedSize = Math.mulDiv(notional, 1e6, price);
        uint256 quote = addedSize * price;
        positionNotional[trader][pair][isLong] = notional;
        positionQuote[trader][pair][isLong] = quote;
        positionMaxPayout[trader][pair][isLong] = maxPay;
        reservedPayout += maxPay;
        _addBook(pair, addedSize, quote, effectiveMargin, maxPay, isLong);

        posStorage.setPosition(
            trader,
            pair,
            addedSize,
            price,
            effectiveMargin,
            leverage,
            isLong,
            isCross
        );
        _rememberDelegate(trader, pair, isLong);
        _increaseOI(pair, notional, isLong, notional);

        emit PositionOpened(
            trader,
            pair,
            addedSize,
            effectiveMargin,
            leverage,
            isLong,
            price,
            timestamp
        );
    }

    function _increasePosition(
        address trader,
        bytes32 pair,
        uint256 oldSize,
        uint256 oldEntry,
        uint256 oldMargin,
        uint256 leverage,
        bool isLong,
        uint256 margin,
        uint256 price,
        uint256 timestamp,
        bool isCross
    ) internal {
        _requireLeverage(pair, leverage);
        if (margin == 0) revert PerpError_InsufficientMargin();

        (uint256 openFee,,) = feeManager.getOpenFee(margin);

        uint256 effectiveMargin = margin - openFee;
        uint256 maxPay = _quoteMaxPayout(effectiveMargin);
        _consumeOpenBudget(maxPay);

        if (isCross) revert PerpError_Invalid();
        if (openFee > 0) vault.collectFeeFromAvailable(trader, openFee);
        vault.lockMargin(trader, effectiveMargin);
        _emitFee(trader, pair, openFee);

        int256 newMarginSigned = int256(oldMargin) + int256(effectiveMargin);
        if (newMarginSigned < 0) revert PerpError_InsufficientMargin();
        uint256 newMargin = uint256(newMarginSigned);
        if (newMargin < minMargin) revert PerpError_InsufficientMargin();

        uint256 notionalAdd = Math.mulDiv(effectiveMargin, leverage, 1);
        uint256 addedSize = Math.mulDiv(notionalAdd, 1e6, price);
        uint256 quoteAdd = addedSize * price;
        positionNotional[trader][pair][isLong] += notionalAdd;
        positionQuote[trader][pair][isLong] += quoteAdd;
        positionMaxPayout[trader][pair][isLong] += maxPay;
        reservedPayout += maxPay;
        _addBook(pair, addedSize, quoteAdd, effectiveMargin, maxPay, isLong);

        uint256 newSize = oldSize + addedSize;

        uint256 newEntry = (newSize > 0)
            ? (Math.mulDiv(oldSize, oldEntry, 1) +
                Math.mulDiv(addedSize, price, 1)) / newSize
            : 0;

        uint256 newLeverage = Math.mulDiv(newSize, price, newMargin * 1e6);

        if (Math.mulDiv(newSize, price, 1) > _pairCap(pair) * newMargin * 1e6) {
            revert PerpError_InvalidLeverage();
        }

        posStorage.setPosition(
            trader,
            pair,
            newSize,
            newEntry,
            newMargin,
            newLeverage,
            isLong,
            isCross
        );

        _rememberDelegate(trader, pair, isLong);
        _increaseOI(pair, notionalAdd, isLong, positionNotional[trader][pair][isLong]);

        emit PositionUpdated(
            trader,
            pair,
            newSize,
            newMargin,
            newLeverage,
            isLong,
            newEntry,
            timestamp
        );
    }

    function _closeFull(
        address trader,
        bytes32 pair,
        uint256 oldSize,
        uint256 oldEntry,
        uint256 oldMargin,
        bool oldIsLong,
        uint256 price,
        uint256 timestamp,
        bool isCross
    ) internal {
        if (isCross) revert PerpError_Invalid();
        int256 tradePnl = _calcTradePnl(oldSize, oldEntry, price, oldIsLong);
        int256 combinedPnl = _haircut(pair, tradePnl, oldMargin);

        uint256 exitNotional = Math.mulDiv(oldSize, price, 1e6);
        uint256 closeFee = _closeFee(exitNotional);
        uint256 maxPay = positionMaxPayout[trader][pair][oldIsLong];
        uint256 tracked = _releaseFull(trader, pair, oldIsLong, oldSize, oldMargin);

        vault.settleClose(trader, oldMargin, combinedPnl, closeFee, maxPay);
        _emitFee(trader, pair, closeFee);

        posStorage.clearPosition(trader, pair, oldIsLong);
        delete riskLevels[trader][pair][oldIsLong];
        _decreaseOI(pair, tracked, oldIsLong);
        _releaseDelegate(trader, pair, oldIsLong, 1, 1, true);
        _noteCopyClose(trader, pair, oldIsLong, oldMargin, combinedPnl, true);

        emit PositionClosed(
            trader,
            pair,
            oldSize,
            combinedPnl,
            price,
            oldIsLong,
            timestamp
        );
    }

    function _closePartial(
        address trader,
        bytes32 pair,
        uint256 oldSize,
        uint256 oldEntry,
        uint256 oldMargin,
        uint256 oldLeverage,
        bool oldIsLong,
        uint256 closeSize,
        uint256 price,
        uint256 timestamp,
        bool isCross
    ) internal {
        uint256 closedMargin = Math.mulDiv(oldMargin, closeSize, oldSize);

        if (isCross) revert PerpError_Invalid();
        int256 tradePnl = _calcTradePnl(closeSize, oldEntry, price, oldIsLong);
        int256 combinedPartial = _haircut(pair, tradePnl, closedMargin);

        uint256 exitNotional = Math.mulDiv(closeSize, price, 1e6);
        uint256 closeFee = _closeFee(exitNotional);
        (uint256 tracked, uint256 maxPay) = _releasePartial(trader, pair, oldIsLong, closeSize, oldSize, closedMargin);

        vault.settleClose(trader, closedMargin, combinedPartial, closeFee, maxPay);
        _emitFee(trader, pair, closeFee);

        uint256 remainingSize = oldSize - closeSize;
        uint256 remainingMargin = oldMargin - closedMargin;

        posStorage.setPosition(
            trader,
            pair,
            remainingSize,
            oldEntry,
            remainingMargin,
            oldLeverage,
            oldIsLong,
            isCross
        );

        _decreaseOI(pair, tracked, oldIsLong);
        _releaseDelegate(trader, pair, oldIsLong, closeSize, oldSize, false);
        _noteCopyClose(trader, pair, oldIsLong, closedMargin, combinedPartial, false);

        emit PositionClosed(
            trader,
            pair,
            closeSize,
            combinedPartial,
            price,
            oldIsLong,
            timestamp
        );
    }

    function _noteCopyClose(address trader, bytes32 pair, bool isLong, uint256 closedMargin, int256 pnl, bool full) internal {
        bytes32 id = positionCopy[trader][pair][isLong];
        if (id == bytes32(0)) return;
        CopyUse storage use = copyUse[id];
        if (closedMargin >= use.marginUsed) use.marginUsed = 0;
        else use.marginUsed -= closedMargin;
        if (pnl < 0) use.losses += uint256(-pnl);
        if (full) {
            if (use.opens > 0) use.opens -= 1;
            positionCopy[trader][pair][isLong] = bytes32(0);
        }
    }

    function liquidate(
        address trader,
        bytes32 pair,
        bool isLongPosition
    ) external onlyDelegatecall {
        (
            uint256 size,
            uint256 entryPrice,
            uint256 margin,
            ,
            bool isLong,
            bool active,
            bool isCross
        ) = posStorage.getPosition(trader, pair, isLongPosition);
        if (!active) revert PerpError_NoPosition();
        if (isCross) revert PerpError_Invalid();
        uint256 closePrice = _verifiedMark(pair, 0);
        uint256 timestamp = block.timestamp;
        if (closePrice == 0) revert PerpError_PriceUnavailable();
        int256 tradePnl = _calcTradePnl(size, entryPrice, closePrice, isLong);
        int256 combined = _haircut(pair, tradePnl, margin);
        int256 equity = int256(margin) + combined;
        uint256 threshold = (margin * liquidationThresholdBps) / 10000;
        if (equity > int256(threshold)) revert PerpError_LiquidationConditionNotMet();

        // Close fee is 0.10% of notional. The penalty is `liqPenaltyBps` of the same notional.
        // The close fee is taken first, then the penalty, and the sum cannot exceed equity.
        // The penalty is not run through the 70/10/20 split: it is booked entirely to insurance.
        uint256 exitNotional = Math.mulDiv(size, closePrice, 1e6);
        uint256 closeFee = _closeFee(exitNotional);
        uint256 penalty = (exitNotional * liqPenaltyBps) / 10_000;
        uint256 tracked = _releaseFull(trader, pair, isLongPosition, size, margin);
        if (equity >= 0) {
            uint256 eq = uint256(equity);
            uint256 totalFee = closeFee + penalty;
            if (totalFee > eq) totalFee = eq;
            uint256 closeCharged = closeFee > totalFee ? totalFee : closeFee;
            uint256 penaltyCharged = totalFee - closeCharged;
            uint256 traderReceives = eq - totalFee;
            // Equity at liquidation is at most the threshold share of margin, so the trader's
            // receipt fits in the locked margin and `keep` covers the fee.
            if (traderReceives > margin) traderReceives = margin;
            uint256 keep = margin - traderReceives;
            _emitFee(trader, pair, totalFee);
            if (traderReceives > 0) vault.unlockMargin(trader, traderReceives);
            if (keep > 0) vault.deductLocked(trader, keep, closeCharged, 0);
            if (penaltyCharged > 0) vault.accrueInsurance(trader, penaltyCharged);
        } else {
            // Equity is gone. The whole margin is a loss to LPs. No fee is booked on it.
            _emitFee(trader, pair, 0);
            if (margin > 0) vault.deductLocked(trader, margin, 0, 0);
        }
        posStorage.clearPosition(trader, pair, isLongPosition);
        delete riskLevels[trader][pair][isLongPosition];
        _decreaseOI(pair, tracked, isLongPosition);
        _releaseDelegate(trader, pair, isLongPosition, 1, 1, true);
        _noteCopyClose(trader, pair, isLongPosition, margin, combined, true);
        emit PositionLiquidated(
            trader,
            pair,
            size,
            combined,
            closePrice,
            isLong,
            timestamp
        );
    }

    function _increaseOI(bytes32 pair, uint256 notional, bool isLong, uint256 positionTotal) internal {
        if (isLong) {
            totalLongOI[pair] += notional;
        } else {
            totalShortOI[pair] += notional;
        }
        uint256 next = totalExposure + notional;
        if (exposureCeiling != 0 && next > exposureCeiling) revert PerpError_ExposureCeiling();
        // Cap the position, not the single fill. Chunked increases were bypassing the limit.
        if (maxPositionNotional != 0 && positionTotal > maxPositionNotional) revert PerpError_PositionCap();
        uint256 side = isLong ? totalLongOI[pair] : totalShortOI[pair];
        uint256 sideCap = isLong ? pairLongCap[pair] : pairShortCap[pair];
        if (sideCap != 0 && side > sideCap) revert PerpError_OiCap();
        if (pairOiCap[pair] != 0 && totalLongOI[pair] + totalShortOI[pair] > pairOiCap[pair]) revert PerpError_OiCap();
        if (netExposureBps != 0 || globalOiBps != 0) {
            uint256 tvl = vault.totalAssets();
            if (tvl == 0) revert PerpError_OiCap();
            if (globalOiBps != 0 && next * 10_000 > tvl * globalOiBps) revert PerpError_OiCap();
            if (netExposureBps != 0) {
                uint256 lo = totalLongOI[pair];
                uint256 sh = totalShortOI[pair];
                uint256 net = lo > sh ? lo - sh : sh - lo;
                if (net * 10_000 > tvl * netExposureBps) revert PerpError_OiCap();
            }
        }
        totalExposure = next;
        _syncVault(pair);
    }

    function _decreaseOI(bytes32 pair, uint256 notional, bool isLong) internal {
        if (isLong) {
            if (notional > totalLongOI[pair]) {
                emit InterestDust(pair, notional - totalLongOI[pair]);
                totalLongOI[pair] = 0;
            } else {
                totalLongOI[pair] -= notional;
            }
        } else {
            if (notional > totalShortOI[pair]) {
                emit InterestDust(pair, notional - totalShortOI[pair]);
                totalShortOI[pair] = 0;
            } else {
                totalShortOI[pair] -= notional;
            }
        }
        if (totalLongOI[pair] == 0 && totalShortOI[pair] == 0) {
            totalLongOI[pair] = 0;
            totalShortOI[pair] = 0;
        }
        totalExposure = notional >= totalExposure ? 0 : totalExposure - notional;
        _syncVault(pair);
    }

    function triggerRisk(address trader, bytes32 pair, bool isLong) external onlyDelegatecall {
        uint256 mark = _verifiedMark(pair, 0);
        RiskLevel memory level = riskLevels[trader][pair][isLong];
        bool hit;
        if (isLong) {
            hit = (level.takeProfit != 0 && mark >= level.takeProfit) || (level.stopLoss != 0 && mark <= level.stopLoss);
        } else {
            hit = (level.takeProfit != 0 && mark <= level.takeProfit) || (level.stopLoss != 0 && mark >= level.stopLoss);
        }
        if (!hit) revert PerpError_Invalid();
        Trade memory order = Trade({
            trader: trader,
            pair: pair,
            margin: 0,
            leverage: 0,
            isLong: isLong,
            isClose: true,
            fractionBps: 10_000,
            takeProfit: 0,
            stopLoss: 0,
            nonce: 0,
            deadline: 0,
            acceptablePrice: 0,
            issuedAt: 0
        });
        _closeSigned(order, mark);
    }

    function relayCopy(
        CopyConsent calldata consent,
        bytes calldata signature,
        bytes32 pair,
        uint256 margin,
        uint256 leverage,
        bool isLong
    ) external onlyDelegatecall {
        if (opensPaused) revert PerpError_OpensPaused();
        if (marketPaused[pair]) revert PerpError_MarketPaused();
        if (
            consent.follower == address(0) || consent.maxTotalLoss == 0 || consent.issuedAt == 0
                || block.timestamp > consent.expiry || consent.issuedAt > block.timestamp + maxFutureSkew
        ) revert PerpError_Consent();
        if (copyRevoked[consent.follower][consent.nonce]) revert PerpError_Consent();
        if (keccak256(bytes(consent.mode)) != keccak256("real")) revert PerpError_Consent();
        bytes32 id = _copyHash(consent);
        if (!_signed(consent.follower, _digest(_domain(COPY_NAME_HASH), _copyHash(consent)), signature)) revert PerpError_BadSignature();
        bool allowed = false;
        uint256 n = consent.allowedPairs.length;
        if (n > 32) revert PerpError_Consent();
        for (uint256 i = 0; i < n; i++) {
            if (consent.allowedPairs[i] == pair) allowed = true;
        }
        if (!allowed) revert PerpError_Consent();
        if (margin == 0 || margin > consent.maxMarginPerTrade) revert PerpError_Consent();
        bytes32 sizing = keccak256(bytes(consent.sizingType));
        if (sizing == keccak256("fixed")) {
            if (consent.fixedMargin == 0 || margin > consent.fixedMargin) revert PerpError_Consent();
        } else if (sizing == keccak256("ratio")) {
            if (consent.ratioBps == 0 || consent.ratioBps > 10_000) revert PerpError_Consent();
        } else {
            revert PerpError_Consent();
        }
        bytes32 levMode = keccak256(bytes(consent.leverageMode));
        if (levMode == keccak256("cap")) {
            if (consent.leverageCap == 0 || leverage > consent.leverageCap) revert PerpError_Consent();
        } else if (levMode == keccak256("follow")) {
            if (consent.leverageCap != 0 && leverage > consent.leverageCap) revert PerpError_Consent();
        } else {
            revert PerpError_Consent();
        }
        CopyUse storage use = copyUse[id];
        if (use.maxLoss == 0) use.maxLoss = consent.maxTotalLoss;
        // Count the margin that will be locked. Closes release the post-fee position margin,
        // so counting the pre-fee amount left the open fee stuck in `marginUsed` forever.
        (uint256 openFee,,) = feeManager.getOpenFee(margin);
        if (openFee >= margin) revert PerpError_InsufficientMargin();
        uint256 counted = margin - openFee;
        if (use.losses >= use.maxLoss || use.marginUsed + counted > consent.maxExposure || use.opens >= consent.maxOpenCopies) {
            revert PerpError_Consent();
        }
        (
            uint256 oldSize,
            uint256 oldEntry,
            uint256 oldMargin,
            ,
            ,
            bool active,
        ) = posStorage.getPosition(consent.follower, pair, isLong);
        bytes32 existingCopy = positionCopy[consent.follower][pair][isLong];
        if (active && existingCopy != bytes32(0) && existingCopy != id) revert PerpError_Invalid();
        use.marginUsed += counted;
        use.opens += 1;
        if (existingCopy == bytes32(0)) positionCopy[consent.follower][pair][isLong] = id;
        uint256 mid = _verifiedMark(pair, consent.issuedAt);
        uint256 tradePrice = _fill(mid, isLong, false);
        if (!active) {
            delete riskLevels[consent.follower][pair][isLong];
            _openPosition(consent.follower, pair, margin, leverage, isLong, tradePrice, block.timestamp, false);
        } else {
            _increasePosition(
                consent.follower, pair, oldSize, oldEntry, oldMargin, leverage, isLong, margin, tradePrice, block.timestamp, false
            );
        }
    }

    function _closeSigned(Trade memory order, uint256 mark) internal {
        if (!validPairs[order.pair]) revert PerpError_InvalidPair();
        (
            uint256 oldSize,
            uint256 oldEntry,
            uint256 oldMargin,
            uint256 oldLeverage,
            bool oldIsLong,
            bool active,
            bool isCross
        ) = posStorage.getPosition(order.trader, order.pair, order.isLong);
        if (!active || order.fractionBps == 0 || order.fractionBps > 10_000) revert PerpError_Invalid();
        uint256 closePrice = mark;
        if (order.fractionBps == 10_000) {
            _closeFull(order.trader, order.pair, oldSize, oldEntry, oldMargin, oldIsLong, closePrice, block.timestamp, isCross);
        } else {
            uint256 part = Math.mulDiv(oldSize, order.fractionBps, 10_000);
            if (part == 0 || part >= oldSize) revert PerpError_Invalid();
            _closePartial(
                order.trader, order.pair, oldSize, oldEntry, oldMargin, oldLeverage, oldIsLong,
                part, closePrice, block.timestamp, isCross
            );
        }
    }

    function _consumeTrade(Trade calldata order, bytes calldata signature) internal returns (address signer) {
        if (order.trader == address(0) || block.timestamp > order.deadline) revert PerpError_Expired();
        if (nonceUsed[order.trader][order.nonce]) revert PerpError_NonceUsed();
        bytes32 digest = _digest(_domain(NAME_HASH), _tradeHash(order));
        if (_signed(order.trader, digest, signature)) {
            signer = order.trader;
        } else {
            signer = _recover(digest, signature);
            if (signer == address(0) || address(delegates) == address(0)) revert PerpError_BadSignature();
        }
        // Consume the nonce before the delegate callback so a reentering bot cannot replay it.
        nonceUsed[order.trader][order.nonce] = true;
        if (signer != order.trader) {
            delegates.onTrade(order.trader, signer, order.pair, order.margin, order.leverage, order.isClose);
        }
    }

    function _rememberDelegate(address trader, bytes32 pair, bool isLong) internal {
        if (_pendingDelegate == address(0) || _pendingNotional == 0) return;
        address current = positionDelegate[trader][pair][isLong];
        // A second bot must not take over the reservation. The first bot's budget would never be released.
        if (current != address(0) && current != _pendingDelegate) revert PerpError_Invalid();
        positionDelegate[trader][pair][isLong] = _pendingDelegate;
        delegateReserved[trader][pair][isLong] += _pendingNotional;
    }

    function _releaseDelegate(address trader, bytes32 pair, bool isLong, uint256 numer, uint256 denom, bool full) internal {
        address bot = positionDelegate[trader][pair][isLong];
        uint256 reserved = delegateReserved[trader][pair][isLong];
        if (bot == address(0) || reserved == 0 || address(delegates) == address(0)) return;
        uint256 rel = full || denom == 0 ? reserved : (reserved * numer) / denom;
        if (rel > reserved) rel = reserved;
        delegateReserved[trader][pair][isLong] = reserved - rel;
        if (full || delegateReserved[trader][pair][isLong] == 0) {
            positionDelegate[trader][pair][isLong] = address(0);
            delegateReserved[trader][pair][isLong] = 0;
        }
        delegates.release(trader, bot, rel);
    }

    function _pairCap(bytes32 pair) internal view returns (uint256) {
        uint256 cap = pairLeverageCap[pair];
        if (cap == 0 || cap > maxLeverage) revert PerpError_InvalidLeverage();
        return cap;
    }

    function _requireLeverage(bytes32 pair, uint256 leverage) internal view {
        if (leverage == 0 || leverage > _pairCap(pair)) revert PerpError_InvalidLeverage();
        // Distance to liquidation, in bps, is (10_000 - threshold) / leverage.
        // A single breaker step must not be wider than that, or the gap is socialized.
        uint256 room = 10_000 - liquidationThresholdBps;
        if (_jumpBps(pair) * leverage > room) revert PerpError_InvalidLeverage();
    }

    function _fill(uint256 mid, bool isLong, bool isClose) internal view returns (uint256 fill) {
        if (!isClose && OPEN_SPREAD_BPS > maxSpreadBps) revert PerpError_PriceDeviation();
        if (isClose) {
            fill = mid;
        } else {
            uint256 markup = (mid * OPEN_SPREAD_BPS) / 10_000;
            fill = isLong ? mid + markup : mid - markup;
        }
        uint256 diff = fill > mid ? fill - mid : mid - fill;
        if (mid == 0 || diff * 10_000 > mid * maxDeviationBps) revert PerpError_PriceDeviation();
    }

    function _buying(bool isLong, bool isClose) internal pure returns (bool) {
        return isLong != isClose;
    }

    function _requireAcceptable(uint256 fill, bool buying, uint256 acceptable) internal pure {
        if (acceptable == 0) revert PerpError_Slippage();
        if (buying && fill > acceptable) revert PerpError_Slippage();
        if (!buying && fill < acceptable) revert PerpError_Slippage();
    }

    function _emitFee(address trader, bytes32 pair, uint256 fee) internal {
        emit FeesAccrued(trader, pair, (fee * 2_000) / 10_000, (fee * 7_000) / 10_000);
    }

    function _closeFee(uint256 notional) internal view returns (uint256 fee) {
        if (notional == 0) return 0;
        (fee,,) = feeManager.getCloseFee(notional);
    }

    function _quoteMaxPayout(uint256 margin_) internal view returns (uint256 payout) {
        payout = margin_ * maxProfitMultiple;
        uint256 nav = vault.totalAssets();
        uint256 tvlCap = (nav * maxProfitTvlBps) / 10_000;
        if (payout > tvlCap || reservedPayout + payout > nav) revert PerpError_MaxPayout();
    }

    function _consumeOpenBudget(uint256 payout) internal {
        if (block.timestamp >= openBudgetReset + 1 days) {
            openBudgetUsed = 0;
            openBudgetReset = block.timestamp;
        }
        uint256 next = openBudgetUsed + payout;
        if (next > _dailyOpenCap()) revert PerpError_DailyOpenCap();
        openBudgetUsed = next;
    }

    function _dailyOpenCap() internal view returns (uint256) {
        uint256 pct = (vault.totalAssets() * maxDailyOpenBps) / 10_000;
        return pct < maxDailyOpenAbsolute ? pct : maxDailyOpenAbsolute;
    }

    function _haircut(bytes32 pair, int256 pnl, uint256 margin) internal returns (int256) {
        if (pnl > 0) {
            uint256 d = book[pair].deficit;
            if (d == 0) return pnl;
            uint256 cut = uint256(pnl) > d ? d : uint256(pnl);
            book[pair].deficit = d - cut;
            return int256(uint256(pnl) - cut);
        }
        if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            if (loss > margin) book[pair].deficit += loss - margin;
        }
        return pnl;
    }

    function _addBook(bytes32 pair, uint256 size, uint256 quote, uint256 margin, uint256 cap, bool isLong) internal {
        Book storage b = book[pair];
        if (isLong) {
            b.longSize += size;
            b.longQuote += quote;
            b.longMargin += margin;
            b.longCap += cap;
        } else {
            b.shortSize += size;
            b.shortQuote += quote;
            b.shortMargin += margin;
            b.shortCap += cap;
        }
    }

    function _subBook(bytes32 pair, uint256 size, uint256 quote, uint256 margin, uint256 cap, bool isLong) internal {
        Book storage b = book[pair];
        if (isLong) {
            if (size > b.longSize || quote > b.longQuote) {
                emit InterestDust(pair, size);
                b.longSize = 0;
                b.longQuote = 0;
                b.longMargin = 0;
                b.longCap = 0;
            } else {
                b.longSize -= size;
                b.longQuote -= quote;
                b.longMargin = margin >= b.longMargin ? 0 : b.longMargin - margin;
                b.longCap = cap >= b.longCap ? 0 : b.longCap - cap;
                if (b.longSize == 0) {
                    b.longQuote = 0;
                    b.longMargin = 0;
                    b.longCap = 0;
                }
            }
        } else if (size > b.shortSize || quote > b.shortQuote) {
            emit InterestDust(pair, size);
            b.shortSize = 0;
            b.shortQuote = 0;
            b.shortMargin = 0;
            b.shortCap = 0;
        } else {
            b.shortSize -= size;
            b.shortQuote -= quote;
            b.shortMargin = margin >= b.shortMargin ? 0 : b.shortMargin - margin;
            b.shortCap = cap >= b.shortCap ? 0 : b.shortCap - cap;
            if (b.shortSize == 0) {
                b.shortQuote = 0;
                b.shortMargin = 0;
                b.shortCap = 0;
            }
        }
    }

    function _releaseFull(address trader, bytes32 pair, bool isLong, uint256 size, uint256 margin)
        internal
        returns (uint256 notionalReleased)
    {
        notionalReleased = positionNotional[trader][pair][isLong];
        uint256 quote = positionQuote[trader][pair][isLong];
        uint256 payout = positionMaxPayout[trader][pair][isLong];
        positionNotional[trader][pair][isLong] = 0;
        positionQuote[trader][pair][isLong] = 0;
        positionMaxPayout[trader][pair][isLong] = 0;
        reservedPayout = payout > reservedPayout ? 0 : reservedPayout - payout;
        _subBook(pair, size, quote, margin, payout, isLong);
    }

    function _releasePartial(
        address trader,
        bytes32 pair,
        bool isLong,
        uint256 closeSize,
        uint256 oldSize,
        uint256 closedMargin
    ) internal returns (uint256 notionalReleased, uint256 payoutReleased) {
        uint256 n = positionNotional[trader][pair][isLong];
        uint256 q = positionQuote[trader][pair][isLong];
        uint256 p = positionMaxPayout[trader][pair][isLong];
        notionalReleased = oldSize == 0 ? 0 : Math.mulDiv(n, closeSize, oldSize);
        uint256 quoteReleased = oldSize == 0 ? 0 : Math.mulDiv(q, closeSize, oldSize, Math.Rounding.Ceil);
        if (quoteReleased > q) quoteReleased = q;
        payoutReleased = oldSize == 0 ? 0 : Math.mulDiv(p, closeSize, oldSize);
        positionNotional[trader][pair][isLong] = n - notionalReleased;
        positionQuote[trader][pair][isLong] = q - quoteReleased;
        positionMaxPayout[trader][pair][isLong] = p - payoutReleased;
        reservedPayout = payoutReleased > reservedPayout ? 0 : reservedPayout - payoutReleased;
        _subBook(pair, closeSize, quoteReleased, closedMargin, payoutReleased, isLong);
    }

}
