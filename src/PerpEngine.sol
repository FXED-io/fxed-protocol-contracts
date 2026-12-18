// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "./PerpEngineStore.sol";
import {PerpTradeModule} from "./PerpTradeModule.sol";
import {IOpenPnlSource} from "../interfaces/IOpenPnlSource.sol";
import {OfficialLeverage} from "./OfficialLeverage.sol";
import {IVault} from "../interfaces/IVault.sol";
import {IPositionStorage} from "../interfaces/IPositionStorage.sol";
import {IFeeManager} from "../interfaces/IFeeManagement.sol";
import {IStork} from "./stork/IStork.sol";
import {IDelegateRegistry} from "./IDelegateRegistry.sol";

contract PerpEngine is PerpEngineStore, IOpenPnlSource {

    /// @dev Auth and the reentrancy guard stay here. The body runs in the trade module
    ///      against this contract's storage. The module address is immutable.
    function _delegateModule() internal {
        (bool ok, bytes memory ret) = tradeModule.delegatecall(msg.data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(ret, 32), mload(ret))
            }
        }
    }

    function openOrUpdatePosition(Trade calldata order, bytes calldata signature) external onlyOperator nonReentrant {
        _delegateModule();
    }

    function liquidate(address trader, bytes32 pair, bool isLongPosition) external onlyLiquidator nonReentrant {
        _delegateModule();
    }

    function triggerRisk(address trader, bytes32 pair, bool isLong) external onlyOperator nonReentrant {
        _delegateModule();
    }

    function relayCopy(
        CopyConsent calldata consent,
        bytes calldata signature,
        bytes32 pair,
        uint256 margin,
        uint256 leverage,
        bool isLong
    ) external onlyOperator nonReentrant {
        _delegateModule();
    }

    /// @notice Trading module. Fixed at deploy. The engine delegatecalls it and it cannot be replaced.
    address public immutable tradeModule;

    constructor(
        address _vault,
        address _posStorage,
        address _feeManager,
        uint256 _minMargin,
        uint256 _maxLeverage,
        uint256 _liquidationThresholdBps,
        uint256 _feeBps,
        uint256 _protocolShareBps,
        address _operator,
        address _stork,
        uint256 _maxDeviationBps,
        uint256 _maxStaleness,
        uint256 _maxSpreadBps
    ) PerpEngineStore(msg.sender) {
        if (
            _vault == address(0) || _posStorage == address(0) || _feeManager == address(0) || _operator == address(0)
                || _stork == address(0)
        ) revert PerpError_ZeroAddress();
        // Created here, not passed in. The address is not a caller-chosen argument, and it
        // cannot be replaced. The creation code is init code only; it is not part of the runtime.
        tradeModule = address(new PerpTradeModule());
        _validateParams(_minMargin, _maxLeverage, _liquidationThresholdBps, _feeBps, _protocolShareBps);
        _validatePriceBound(_maxDeviationBps, _maxStaleness, _maxSpreadBps);
        vault = IVault(_vault);
        posStorage = IPositionStorage(_posStorage);
        feeManager = IFeeManager(_feeManager);
        stork = IStork(_stork);
        minMargin = _minMargin;
        maxLeverage = _maxLeverage;
        liquidationThresholdBps = _liquidationThresholdBps;
        feeBps = _feeBps;
        protocolShareBps = _protocolShareBps;
        operator = _operator;
        maxDeviationBps = _maxDeviationBps;
        maxStaleness = _maxStaleness;
        maxSpreadBps = _maxSpreadBps;
        // The deployer holds this until it hands it to the 14-day timelock, in the same transaction.
        criticalAdmin = msg.sender;
        emit CriticalAdminAccepted(msg.sender);
    }

    /// @notice The 3-day owner may tighten a bound. Loosening it, or any other caller, reverts.
    ///         The 14-day critical admin may loosen or tighten. That wait is longer than an LP exit.
    function _gate(bool loosens) internal view {
        if (msg.sender == criticalAdmin) return;
        if (msg.sender == owner() && !loosens) return;
        if (loosens) revert PerpError_Loosens();
        revert PerpError_NotCritical();
    }

    /// @notice 0 means the cap is off. Turning a cap off loosens. Turning one on tightens.
    function _capLoosens(uint256 current, uint256 next) internal pure returns (bool) {
        if (next == current) return false;
        if (next == 0) return true;
        if (current == 0) return false;
        return next > current;
    }

    /// @notice Replace the relayer. Critical timelock: the new key can submit every still-valid signature.
    function setOperator(address _operator) external onlyCritical {
        if (_operator == address(0) || _operator == guardian) revert PerpError_ZeroAddress();
        address old = operator;
        operator = _operator;
        emit OperatorSet(old, _operator);
    }

    function setDelegateRegistry(address registry) external onlyOwner {
        if (registry == address(0) || address(delegates) != address(0)) revert PerpError_ZeroAddress();
        delegates = IDelegateRegistry(registry);
    }

    function setGuardian(address _guardian) external onlyOwner {
        if (_guardian == address(0) || _guardian == operator) revert PerpError_ZeroAddress();
        guardian = _guardian;
        emit GuardianSet(_guardian);
    }

    /// @notice Start a handoff of the 14-day role. The proposed admin must accept.
    function proposeCriticalAdmin(address admin) external onlyCritical {
        if (admin == address(0)) revert PerpError_ZeroAddress();
        pendingCriticalAdmin = admin;
        emit CriticalAdminProposed(admin);
    }

    /// @notice Finish a critical-admin handoff. Callable only by the proposed admin.
    function acceptCriticalAdmin() external {
        if (msg.sender != pendingCriticalAdmin) revert PerpError_NotCritical();
        criticalAdmin = msg.sender;
        pendingCriticalAdmin = address(0);
        emit CriticalAdminAccepted(msg.sender);
    }

    function renounceOwnership() public pure override {
        revert PerpError_RenounceDisabled();
    }

    /// Instant pause of new opens and copy opens. Closes, TP/SL, liquidations,
    /// and vault withdrawals are not affected. The guardian cannot unpause.
    function pauseMarket(bytes32 pair) external onlyGuardian {
        marketPaused[pair] = true;
        emit MarketPausedSet(pair, true);
    }

    function unpauseMarket(bytes32 pair) external onlyOwner {
        marketPaused[pair] = false;
        emit MarketPausedSet(pair, false);
    }

    function setPairRisk(bytes32 pair, uint256 oiCap, uint256 longCap, uint256 shortCap, uint256 staleness) external {
        if (staleness != 0 && (staleness < MIN_STALENESS || staleness > MAX_STALENESS)) revert PerpError_ParamOutOfBounds();
        uint256 staleNow = pairStaleness[pair] == 0 ? maxStaleness : pairStaleness[pair];
        uint256 staleNext = staleness == 0 ? maxStaleness : staleness;
        bool loosens = _capLoosens(pairOiCap[pair], oiCap) || _capLoosens(pairLongCap[pair], longCap)
            || _capLoosens(pairShortCap[pair], shortCap) || staleNext > staleNow;
        _gate(loosens);
        pairOiCap[pair] = oiCap;
        pairLongCap[pair] = longCap;
        pairShortCap[pair] = shortCap;
        pairStaleness[pair] = staleness;
        emit PairRiskSet(pair, oiCap, longCap, shortCap, staleness);
    }

    function setGlobalRisk(uint256 maxPosition, uint256 netBps, uint256 globalBps, uint256 futureSkew) external {
        if (netBps > 10_000 || globalBps > 10_000) revert PerpError_ParamOutOfBounds();
        if (futureSkew < 1 || futureSkew > 30) revert PerpError_ParamOutOfBounds();
        bool loosens = _capLoosens(maxPositionNotional, maxPosition) || _capLoosens(netExposureBps, netBps)
            || _capLoosens(globalOiBps, globalBps) || futureSkew > maxFutureSkew;
        _gate(loosens);
        maxPositionNotional = maxPosition;
        netExposureBps = netBps;
        globalOiBps = globalBps;
        maxFutureSkew = futureSkew;
        emit GlobalRiskSet(maxPosition, netBps, globalBps, futureSkew);
    }

    function pauseOpens() external onlyGuardian {
        opensPaused = true;
        emit OpensPaused(msg.sender);
    }

    /// @notice One guardian call. Pauses new opens here and pauses the vault.
    ///         Closes, liquidations, margin withdrawals, and LP redemption requests keep working.
    ///         The vault pause also rejects `lockMargin`, so an open cannot land if only one side was paused.
    function pauseSystem() external onlyGuardian nonReentrant {
        if (!opensPaused) {
            opensPaused = true;
            emit OpensPaused(msg.sender);
        }
        emit SystemPaused(msg.sender);
        if (!vault.paused()) vault.pause();
    }

    function unpauseOpens() external onlyOwner {
        opensPaused = false;
        emit OpensUnpaused(msg.sender);
    }

    /// 0 disables the ceiling. Disabling it, or raising it, waits on the critical timelock.
    function setExposureCeiling(uint256 ceiling) external {
        _gate(_capLoosens(exposureCeiling, ceiling));
        exposureCeiling = ceiling;
        emit ExposureCeilingSet(ceiling);
    }

    /// @notice Authorise a dedicated keeper that may ONLY call liquidate().
    function addLiquidator(address _liquidator) external onlyOwner {
        if (_liquidator == address(0)) revert PerpError_ZeroAddress();
        liquidators[_liquidator] = true;
        emit LiquidatorAdded(_liquidator);
    }

    /// @notice Revoke a dedicated liquidator. Operator/owner can still liquidate.
    function removeLiquidator(address _liquidator) external onlyOwner {
        liquidators[_liquidator] = false;
        emit LiquidatorRemoved(_liquidator);
    }

    /// @notice Enable or disable a market. The first enable adds it to the open-PnL loop.
    function setPair(bytes32 pair, bool v) external onlyOwner {
        validPairs[pair] = v;
        if (v && !pairListed[pair]) {
            if (pairs.length >= MAX_PAIRS) revert PerpError_ParamOutOfBounds();
            pairListed[pair] = true;
            pairs.push(pair);
        }
        emit PairSet(pair, v);
    }

    /// @notice Point settlement at another vault. Critical timelock. The vault's own engine pointer is separate.
    function setVault(address _v) external onlyCritical {
        if (_v == address(0)) revert PerpError_ZeroAddress();
        vault = IVault(_v);
    }

    /// @notice Replace the position book the engine trusts for size and entry. Critical timelock.
    function setPositionStorage(address _ps) external onlyCritical {
        if (_ps == address(0)) revert PerpError_ZeroAddress();
        posStorage = IPositionStorage(_ps);
    }

    /// @notice Replace the fee contract. A swapped contract can return any fee, so this waits 14 days.
    function setFeeManager(address _fm) external onlyCritical {
        if (_fm == address(0)) revert PerpError_ZeroAddress();
        feeManager = IFeeManager(_fm);
    }

    function setParams(
        uint256 _minMargin,
        uint256 _maxLeverage,
        uint256 _liquidationThresholdBps,
        uint256 _feeBps,
        uint256 _protocolShareBps
    ) external {
        _validateParams(_minMargin, _maxLeverage, _liquidationThresholdBps, _feeBps, _protocolShareBps);
        // A lower liquidation threshold lets equity fall further before a liquidation. That loosens LP risk.
        bool loosens = _maxLeverage > maxLeverage || _liquidationThresholdBps < liquidationThresholdBps
            || _minMargin < minMargin || _feeBps < feeBps;
        _gate(loosens);
        minMargin = _minMargin;
        maxLeverage = _maxLeverage;
        liquidationThresholdBps = _liquidationThresholdBps;
        feeBps = _feeBps;
        protocolShareBps = _protocolShareBps;
    }

    /// Official pairs cannot be set above their class cap. An unknown pair
    /// cannot be set above the global maxLeverage, which itself cannot exceed 200.
    function setPairLeverageCap(bytes32 pair, uint256 cap) external {
        uint256 official = OfficialLeverage.cap(pair);
        uint256 ceiling = official == 0 ? maxLeverage : official;
        if (cap == 0 || cap > ceiling || cap > maxLeverage) revert PerpError_InvalidLeverage();
        _gate(cap > pairLeverageCap[pair]);
        pairLeverageCap[pair] = cap;
        emit PairLeverageCapSet(pair, cap);
    }

    /// @notice Point a market at a different Stork feed. Critical timelock: the feed is the price.
    function setStorkFeed(bytes32 pair, bytes32 feedId) external onlyCritical {
        if (feedId == bytes32(0)) revert PerpError_PriceUnavailable();
        storkFeedId[pair] = feedId;
        emit StorkFeedSet(pair, feedId);
    }

    /// @notice Replace the price contract. Critical timelock.
    function setStork(address _stork) external onlyCritical {
        if (_stork == address(0)) revert PerpError_ZeroAddress();
        stork = IStork(_stork);
    }

    function setPriceBound(uint256 _maxDeviationBps, uint256 _maxStaleness, uint256 _maxSpreadBps) external {
        _validatePriceBound(_maxDeviationBps, _maxStaleness, _maxSpreadBps);
        bool loosens = _maxDeviationBps > maxDeviationBps || _maxStaleness > maxStaleness || _maxSpreadBps > maxSpreadBps;
        _gate(loosens);
        maxDeviationBps = _maxDeviationBps;
        maxStaleness = _maxStaleness;
        maxSpreadBps = _maxSpreadBps;
        emit PriceBoundSet(_maxDeviationBps, _maxStaleness, _maxSpreadBps);
    }

    /// @notice Circuit-breaker step and the window before the anchor may move.
    ///         Raising the step, or shortening the window, waits on the critical timelock.
    function setJumpBound(uint256 jumpBps, uint256 window) external {
        if (jumpBps < MIN_JUMP_BPS || jumpBps > MAX_JUMP_BPS) revert PerpError_ParamOutOfBounds();
        if (window < MIN_JUMP_WINDOW || window > MAX_JUMP_WINDOW) revert PerpError_ParamOutOfBounds();
        _gate(jumpBps > maxJumpBps || window < jumpWindow);
        maxJumpBps = jumpBps;
        jumpWindow = window;
        emit JumpBoundSet(jumpBps, window);
    }

    /// @notice Per-market jump step. 0 clears the override and uses `maxJumpBps`.
    ///         A wider step than the one in force waits on the critical timelock.
    function setPairJump(bytes32 pair, uint256 jumpBps) external {
        if (jumpBps != 0 && (jumpBps < MIN_JUMP_BPS || jumpBps > MAX_JUMP_BPS)) revert PerpError_ParamOutOfBounds();
        uint256 cur = pairJumpBps[pair] == 0 ? maxJumpBps : pairJumpBps[pair];
        uint256 next = jumpBps == 0 ? maxJumpBps : jumpBps;
        _gate(next > cur);
        pairJumpBps[pair] = jumpBps;
        emit PairJumpSet(pair, jumpBps);
    }

    /// @notice Copy open-interest counters from an engine being replaced.
    ///         Overwrites the counters and pushes them to the vault. A lower counter
    ///         would open room under the caps, so this waits on the critical timelock.
    function seedOpenInterest(bytes32 pair, uint256 longOI, uint256 shortOI) external onlyCritical {
        totalLongOI[pair] = longOI;
        totalShortOI[pair] = shortOI;
        emit OpenInterestSeeded(pair, longOI, shortOI);
        _syncVault(pair);
    }

    /// @notice Cap a position's profit at `multiple` times its margin, and at `tvlBps` of LP NAV.
    function setMaxProfit(uint256 multiple, uint256 tvlBps) external {
        if (multiple < 1 || multiple > 50) revert PerpError_ParamOutOfBounds();
        if (tvlBps < 100 || tvlBps > 2_000) revert PerpError_ParamOutOfBounds();
        _gate(multiple > maxProfitMultiple || tvlBps > maxProfitTvlBps);
        maxProfitMultiple = multiple;
        maxProfitTvlBps = tvlBps;
        emit MaxProfitSet(multiple, tvlBps);
    }

    /// @notice Extra penalty on liquidation, in bps of exit notional, on top of the close fee.
    ///         Owner timelock only. 0 is allowed. 100 bps (1% of notional) is the maximum.
    function setLiqPenaltyBps(uint256 bps) external onlyOwner {
        if (bps > 100) revert PerpError_ParamOutOfBounds();
        liqPenaltyBps = bps;
        emit LiqPenaltySet(bps);
    }

    /// @notice Daily budget for the max profit of new opens. Closes do not consume it.
    ///         Raising either cap waits on the critical timelock.
    function setOpenBudget(uint256 bps, uint256 absolute) external {
        if (bps == 0 || bps > 2_000 || absolute < 1_000e6) revert PerpError_ParamOutOfBounds();
        _gate(bps > maxDailyOpenBps || absolute > maxDailyOpenAbsolute);
        maxDailyOpenBps = bps;
        maxDailyOpenAbsolute = absolute;
        emit OpenBudgetSet(bps, absolute);
    }

    function setDefaultEpsilonNotional(
        uint256 _newNotional
    ) external onlyOwner {
        if (_newNotional == 0) revert PerpError_EpsilonNotionalInvalid();
        defaultEpsilonNotional = _newNotional;
        emit EpsilonNotionalSet(bytes32(0), _newNotional);
    }

    function setPairEpsilonNotional(
        bytes32 pair,
        uint256 _newNotional
    ) external onlyOwner {
        if (_newNotional == 0) revert PerpError_EpsilonNotionalInvalid();
        pairEpsilonNotional[pair] = _newNotional;
        emit EpsilonNotionalSet(pair, _newNotional);
    }











    function getOpenInterest(
        bytes32 pair
    ) external view returns (uint256 longOI, uint256 shortOI) {
        longOI = totalLongOI[pair];
        shortOI = totalShortOI[pair];
    }




    function hashTrade(Trade calldata order) external view returns (bytes32) {
        return _digest(_domain(NAME_HASH), _tradeHash(order));
    }

    function hashRisk(
        address trader, bytes32 pair, bool isLong, uint256 takeProfit, uint256 stopLoss, uint256 nonce, uint256 deadline
    ) external view returns (bytes32) {
        return _digest(_domain(NAME_HASH), keccak256(abi.encode(RISK_TYPE, trader, pair, isLong, takeProfit, stopLoss, nonce, deadline)));
    }

    function hashCancel(address trader, uint256 nonce, uint256 deadline) external view returns (bytes32) {
        return _digest(_domain(NAME_HASH), keccak256(abi.encode(CANCEL_TYPE, trader, nonce, deadline)));
    }

    function hashRevokeCopy(address follower, uint256 nonce, uint256 deadline) external view returns (bytes32) {
        return _digest(_domain(COPY_NAME_HASH), keccak256(abi.encode(REVOKE_TYPE, follower, nonce, deadline)));
    }

    function hashCopy(CopyConsent calldata consent) external view returns (bytes32) {
        return _digest(_domain(COPY_NAME_HASH), _copyHash(consent));
    }

    function setRisk(
        address trader,
        bytes32 pair,
        bool isLong,
        uint256 takeProfit,
        uint256 stopLoss,
        uint256 nonce,
        uint256 deadline,
        bytes calldata signature
    ) external onlyOperator {
        _consume(
            trader, nonce, deadline, _domain(NAME_HASH),
            keccak256(abi.encode(RISK_TYPE, trader, pair, isLong, takeProfit, stopLoss, nonce, deadline)),
            signature
        );
        (,,,,, bool active,) = posStorage.getPosition(trader, pair, isLong);
        if (!active) revert PerpError_NoPosition();
        riskLevels[trader][pair][isLong] = RiskLevel(takeProfit, stopLoss);
        emit RiskSet(trader, pair, isLong, takeProfit, stopLoss);
    }

    function cancel(address trader, uint256 nonce, uint256 deadline, bytes calldata signature) external onlyOperator {
        _consume(trader, nonce, deadline, _domain(NAME_HASH), keccak256(abi.encode(CANCEL_TYPE, trader, nonce, deadline)), signature);
        emit NonceCancelled(trader, nonce);
    }

    function revokeCopy(address follower, uint256 nonce, uint256 deadline, bytes calldata signature) external onlyOperator {
        if (follower == address(0) || block.timestamp > deadline) revert PerpError_Expired();
        if (copyNonceUsed[follower][nonce]) revert PerpError_NonceUsed();
        bytes32 structHash = keccak256(abi.encode(REVOKE_TYPE, follower, nonce, deadline));
        if (!_signed(follower, _digest(_domain(COPY_NAME_HASH), structHash), signature)) revert PerpError_BadSignature();
        copyNonceUsed[follower][nonce] = true;
        copyRevoked[follower][nonce] = true;
        emit CopyRevoked(follower, nonce);
    }

    /// Closes the whole position when the verified price has crossed the signed TP or SL.



    function _consume(
        address trader, uint256 nonce, uint256 deadline, bytes32 domain, bytes32 structHash, bytes calldata signature
    ) internal {
        if (trader == address(0) || block.timestamp > deadline) revert PerpError_Expired();
        if (nonceUsed[trader][nonce]) revert PerpError_NonceUsed();
        if (!_signed(trader, _digest(domain, structHash), signature)) revert PerpError_BadSignature();
        nonceUsed[trader][nonce] = true;
    }

    /// The trader may sign, or a bot the trader named. The bot signs the same Trade
    /// with trader set to the owner. Margin and PnL stay on the owner's account.











    /// The Stork price for this call. The publisher signature and Stork's own window are
    /// checked inside `getTemporalNumericValueV1`. A future print, a stale print, a print
    /// older than one already used, or a print from before the order was signed is rejected.
    /// `issuedAt == 0` is only for liquidations and TP/SL triggers, which have no order clock.


    /// @notice Bps the next mark may sit from the anchor. One step inside the window,
    ///         then one more step per full window, capped at `JUMP_BPS_CAP`.



    /// @notice Accept `mid` against the anchor. Inside a window the anchor does not move,
    ///         so repeated reads in one transaction cannot walk the band.

    /// @notice How long until `mid` is inside the band. `type(uint256).max` means it is past
    ///         `JUMP_BPS_CAP` and has to be stepped in with `rollJumpAnchor`.
    function jumpDelay(bytes32 pair, uint256 mid) external view returns (uint256) {
        uint256 ref = jumpAnchor[pair].price;
        if (ref == 0 || mid == 0 || _jumpAllows(pair, mid)) return 0;
        uint256 jump = _jumpBps(pair);
        uint256 diff = mid > ref ? mid - ref : ref - mid;
        uint256 need = (diff * 10_000 + ref - 1) / ref;
        if (need > JUMP_BPS_CAP) return type(uint256).max;
        uint256 stepsPlus = (need + jump - 1) / jump;
        if (stepsPlus <= 1) return 0;
        uint256 ready = uint256(jumpAnchor[pair].at) + (stepsPlus - 1) * jumpWindow;
        if (block.timestamp >= ready) return 0;
        return ready - block.timestamp;
    }

    /// @notice Move the anchor one step toward the current Stork mark. Permissionless.
    ///         A gap trades in one shot once enough windows have passed. This steps it
    ///         without a fill, at `maxJumpBps` per `jumpWindow`.
    function rollJumpAnchor(bytes32 pair) external nonReentrant {
        if (!validPairs[pair]) revert PerpError_InvalidPair();
        Anchor memory a = jumpAnchor[pair];
        if (a.price == 0) revert PerpError_PriceUnavailable();
        if (block.timestamp < uint256(a.at) + jumpWindow) revert PerpError_PriceJump();
        uint256 spot = _peekMid(pair);
        uint256 jump = _jumpBps(pair);
        uint256 stepped = _stepToward(a.price, spot, jump);
        jumpAnchor[pair] = Anchor(uint128(stepped), uint64(block.timestamp));
        emit JumpAnchorRolled(pair, stepped);
    }

    function _stepToward(uint256 ref, uint256 spot, uint256 bps) internal pure returns (uint256) {
        if (_near(ref, spot, bps)) return spot;
        uint256 delta = (ref * bps) / 10_000;
        if (delta == 0) delta = 1;
        if (spot > ref) return ref + delta;
        return delta >= ref ? 1 : ref - delta;
    }

    /// @notice Fresh Stork mid, or zero when the print would not be tradable.
    function _peekMid(bytes32 pair) internal view returns (uint256 mid) {
        bytes32 feed = storkFeedId[pair];
        if (feed == bytes32(0) || address(stork) == address(0)) revert PerpError_PriceUnavailable();
        IStork.TemporalNumericValue memory v = stork.getTemporalNumericValueV1(feed);
        if (v.quantizedValue <= 0) revert PerpError_PriceUnavailable();
        uint256 nowNs = block.timestamp * 1_000_000_000;
        if (uint256(v.timestampNs) > nowNs + maxFutureSkew * 1_000_000_000) revert PerpError_StalePrice();
        uint256 staleFor = pairStaleness[pair] == 0 ? maxStaleness : pairStaleness[pair];
        if (uint256(v.timestampNs) + staleFor * 1_000_000_000 < nowNs) revert PerpError_StalePrice();
        mid = uint256(uint192(v.quantizedValue)) / 1e10;
        if (mid == 0) revert PerpError_PriceUnavailable();
    }

    /// @notice Opens pay the 0.10% spread. Closes and liquidations print the verified mid.
    ///         `maxDeviationBps` bounds how far that fill may sit from the mid.



    function marketState(bytes32 pair) external view returns (
        uint256 longOI, uint256 shortOI, uint256 net, bool paused, uint256 staleness
    ) {
        longOI = totalLongOI[pair];
        shortOI = totalShortOI[pair];
        net = longOI > shortOI ? longOI - shortOI : shortOI - longOI;
        paused = marketPaused[pair] || opensPaused;
        staleness = pairStaleness[pair] == 0 ? maxStaleness : pairStaleness[pair];
    }

    function quotePnl(uint256 size, uint256 entry, uint256 mark, bool isLong) external pure returns (int256) {
        return _calcTradePnl(size, entry, mark, isLong);
    }

    function _validateParams(
        uint256 _minMargin,
        uint256 _maxLeverage,
        uint256 _liquidationThresholdBps,
        uint256 _feeBps,
        uint256 _protocolShareBps
    ) internal pure {
        if (_minMargin < 1_000_000 || _minMargin > 1_000_000_000_000) revert PerpError_ParamOutOfBounds();
        if (_maxLeverage < 1 || _maxLeverage > 200) revert PerpError_ParamOutOfBounds();
        if (_liquidationThresholdBps < 500 || _liquidationThresholdBps > 5_000) revert PerpError_ParamOutOfBounds();
        if (_feeBps > 100) revert PerpError_ParamOutOfBounds();
        if (_protocolShareBps > 5_000) revert PerpError_ParamOutOfBounds();
    }

    function _validatePriceBound(uint256 deviationBps, uint256 staleness, uint256 spreadBps) internal pure {
        if (deviationBps < 1 || deviationBps > 500) revert PerpError_ParamOutOfBounds();
        if (staleness < MIN_STALENESS || staleness > MAX_STALENESS) revert PerpError_ParamOutOfBounds();
        if (spreadBps > 200) revert PerpError_ParamOutOfBounds();
    }

    /// @inheritdoc IOpenPnlSource
    /// @dev Sum of market net exposure marked at the Stork mid. Vault PnL is rounded toward -infinity
    ///      so NAV is not overstated. A missing mark forces `updatedAt = 0` and contributes nothing.
    function vaultOpenPnl() external view returns (int256 pnl, uint256 updatedAt) {
        uint256 n = pairs.length;
        if (n == 0) return (0, block.timestamp);
        uint256 oldest = block.timestamp;
        bool any = false;
        bool disputed = false;
        for (uint256 i = 0; i < n; i++) {
            Book memory b = book[pairs[i]];
            if (b.longSize == 0 && b.shortSize == 0) continue;
            any = true;
            (uint256 mark, uint256 ts, bool bad) = _viewMark(pairs[i], b);
            if (mark == 0) return (pnl, 0);
            if (bad) disputed = true;
            else if (ts < oldest) oldest = ts;
            pnl += _marketVaultPnl(b, mark);
        }
        if (!any) return (0, block.timestamp);
        // Sentinel: a live print is outside the circuit breaker. The vault treats this as stale
        // so nobody mints or exits against the last accepted mark while spot has already moved.
        if (disputed) return (pnl, type(uint256).max);
        return (pnl, oldest);
    }

    /// @notice Permissionless mark refresh. Reverts when Stork is stale, so it cannot freeze a bad price in.
    function refreshMark(bytes32 pair) external nonReentrant {
        if (!validPairs[pair]) revert PerpError_InvalidPair();
        _verifiedMark(pair, 0);
    }











    function _viewMark(bytes32 pair, Book memory b) internal view returns (uint256 mark, uint256 ts, bool disputed) {
        bytes32 feed = storkFeedId[pair];
        if (feed != bytes32(0) && address(stork) != address(0)) {
            try stork.getTemporalNumericValueV1(feed) returns (IStork.TemporalNumericValue memory v) {
                if (v.quantizedValue > 0) {
                    uint256 nowNs = block.timestamp * 1_000_000_000;
                    uint256 staleFor = pairStaleness[pair] == 0 ? maxStaleness : pairStaleness[pair];
                    bool fresh = uint256(v.timestampNs) + staleFor * 1_000_000_000 >= nowNs
                        && uint256(v.timestampNs) <= nowNs + maxFutureSkew * 1_000_000_000;
                    if (fresh) {
                        uint256 live = uint256(uint192(v.quantizedValue)) / 1e10;
                        if (live != 0 && _jumpAllows(pair, live)) {
                            return (live, uint256(v.timestampNs) / 1_000_000_000, false);
                        }
                        // Keep the last accepted mark for the number, but do not call it fresh.
                        if (live != 0) disputed = true;
                    }
                }
            } catch {}
        }
        if (b.mark != 0) return (b.mark, b.markAt, disputed);
        return (0, 0, disputed);
    }

    /// @dev Vault perspective. Positive when traders lose. Each leg is capped at its
    ///      posted margin (a loss) and at its max payout (a win). The market deficit
    ///      then reduces what winners will actually be paid. Rounded toward -infinity.
    function _marketVaultPnl(Book memory b, uint256 mark) internal pure returns (int256) {
        int256 trader = _clampLeg(_legTrader(b.longSize, b.longQuote, mark, true), b.longMargin, b.longCap);
        trader += _clampLeg(_legTrader(b.shortSize, b.shortQuote, mark, false), b.shortMargin, b.shortCap);
        if (trader > 0 && b.deficit > 0) {
            uint256 owe = uint256(trader);
            uint256 cut = b.deficit > owe ? owe : b.deficit;
            trader -= int256(cut);
        }
        return -trader;
    }

    function _legTrader(uint256 size, uint256 quote, uint256 mark, bool isLong) internal pure returns (int256) {
        if (size == 0 || mark == 0) return 0;
        int256 num = isLong ? int256(mark) * int256(size) - int256(quote) : int256(quote) - int256(mark) * int256(size);
        if (num >= 0) return num / 1e6;
        int256 q = num / 1e6;
        if (num % 1e6 != 0) q -= 1;
        return q;
    }

    function _clampLeg(int256 pnl, uint256 margin, uint256 cap) internal pure returns (int256) {
        if (pnl > 0) return uint256(pnl) > cap ? int256(cap) : pnl;
        if (pnl < 0 && uint256(-pnl) > margin) return -int256(margin);
        return pnl;
    }
}
