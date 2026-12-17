// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/PerpEngine.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";

contract MockVault {
    struct Bal { uint256 available; uint256 locked; }
    mapping(address => Bal) public bal;
    mapping(address => uint256) public funded;
    uint256 public taken;

    uint256 public tvl = 1_000_000e6;
    function totalAssets() external view returns (uint256) { return tvl; }
    function setTvl(uint256 v) external { tvl = v; }

    function credit(address user, uint256 amount) external {
        bal[user].available += amount;
        funded[user] += amount;
    }

    function availableOf(address user) external view returns (uint256) {
        return bal[user].available;
    }

    function conserved(address user) external view returns (bool) {
        return bal[user].available + bal[user].locked + taken == funded[user];
    }

    function lockMargin(address user, uint256 amount) external {
        bal[user].available -= amount;
        bal[user].locked += amount;
    }

    function unlockMargin(address user, uint256 amount) external {
        bal[user].locked -= amount;
        bal[user].available += amount;
    }

    function collectFeeFromAvailable(address user, uint256 amount) external {
        bal[user].available -= amount;
        taken += amount;
    }

    function payFeeFromCollateral(address user, uint256 amount) external {
        this.collectFeeFromAvailable(user, amount);
    }

    function deductLocked(address user, uint256 amount, uint256, uint256) external {
        bal[user].locked -= amount;
        taken += amount;
    }

    function getAccountState(address user) external view returns (uint256 collateral, uint256 usedInitial) {
        collateral = bal[user].available;
        usedInitial = 0;
    }

    function increaseUsedInitial(address, uint256) external {}
    function decreaseUsedInitial(address, uint256) external {}
    function onOpenInterestChange(bytes32, uint256, uint256) external {}
    function setPayoutReserve(uint256) external {}
    function accrueInsurance(address, uint256) external {}

    function settleClose(address user, uint256 release, int256 pnl, uint256 fee, uint256 maxProfit)
        external
        returns (uint256 credited, uint256 charged, uint256 queued)
    {
        if (release > 0) this.unlockMargin(user, release);
        int256 applied = pnl;
        if (pnl > 0 && uint256(pnl) > maxProfit) applied = int256(maxProfit);
        this.realizePnl(user, applied);
        uint256 avail = bal[user].available;
        charged = fee > avail ? avail : fee;
        if (charged > 0) this.collectFeeFromAvailable(user, charged);
        credited = bal[user].available;
        queued = 0;
    }

    function realizePnl(address user, int256 pnl) external {
        if (pnl > 0) {
            bal[user].available += uint256(pnl);
            funded[user] += uint256(pnl);
        } else if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            uint256 available = bal[user].available;
            uint256 actual = loss > available ? available : loss;
            bal[user].available = available - actual;
            taken += actual;
        }
    }
}

contract MockStorage {
    struct Pos {
        uint256 size; uint256 entry; uint256 margin; uint256 leverage;
        bool isLong; bool active; bool isCross;
    }
    mapping(bytes32 => Pos) pos;

    function _key(address user, bytes32 pair, bool isLong) internal pure returns (bytes32) {
        return keccak256(abi.encode(user, pair, isLong));
    }

    function setPosition(
        address user, bytes32 pair, uint256 size, uint256 entryPrice, uint256 margin,
        uint256 leverage, bool isLong, bool isCross
    ) external {
        pos[_key(user, pair, isLong)] = Pos(size, entryPrice, margin, leverage, isLong, true, isCross);
    }

    function clearPosition(address user, bytes32 pair, bool isLong) external {
        delete pos[_key(user, pair, isLong)];
    }

    function getPosition(address user, bytes32 pair, bool isLongPosition) external view returns (
        uint256 size, uint256 entryPrice, uint256 margin, uint256 leverage, bool isLong, bool active, bool isCross
    ) {
        Pos memory p = pos[_key(user, pair, isLongPosition)];
        return (p.size, p.entry, p.margin, p.leverage, p.isLong, p.active, p.isCross);
    }
}

contract MockFees {
    function getOpenFee(uint256) external pure returns (uint256, uint256, uint256) { return (0, 0, 0); }
    function getCloseFee(uint256) external pure returns (uint256, uint256, uint256) { return (0, 0, 0); }
    function getWithdrawalFee(uint256) external pure returns (uint256, uint256, uint256) { return (0, 0, 0); }
    function getFundingFee(int256) external pure returns (int256, uint256, uint256) { return (0, 0, 0); }
}

contract MockStork is IStork {
    int192 public px = 1e18;
    uint64 public ts;

    function set(int192 quantized, uint64 timestampNs) external {
        px = quantized;
        ts = timestampNs;
    }

    function getTemporalNumericValueV1(bytes32) external view returns (TemporalNumericValue memory) {
        return TemporalNumericValue(ts, px);
    }

    function getTemporalNumericValueUnsafeV1(bytes32) external view returns (TemporalNumericValue memory) {
        return TemporalNumericValue(ts, px);
    }

    function singleUpdateFeeInWei() external pure returns (uint256) { return 0; }

    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata) external pure returns (uint256) {
        return 0;
    }

    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata) external payable {}
}

contract IsValid {
    address public owner;
    constructor(address _owner) { owner = _owner; }
    function isValidSignature(bytes32 hash, bytes calldata sig) external view returns (bytes4) {
        if (sig.length != 65) return 0xffffffff;
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        if (v < 27) v += 27;
        return ecrecover(hash, v, r, s) == owner ? bytes4(0x1626ba7e) : bytes4(0xffffffff);
    }
}

contract EngineTest is Test {
    PerpEngine engine;
    MockVault vault;
    MockStorage store;
    MockStork stork;
    uint256 constant TRADER_KEY = 0xA11CE;
    address trader;
    uint256 nextNonce = 1;
    bytes32 eur = bytes32("EUR/USD");
    bytes32 btc = bytes32("BTC/USD");
    bytes32 spcx = bytes32("SPCX/USD");
    bytes32 feed = bytes32("EURUSD");

    function setUp() public {
        vm.warp(1_700_000_000);
        vault = new MockVault();
        store = new MockStorage();
        stork = new MockStork();
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        engine = new PerpEngine(
            address(vault), address(store), address(new MockFees()),
            10e6, 200, 1500, 10, 3000, address(this), address(stork), 100, 60, 50
        );
        engine.setPair(eur, true);
        engine.setPair(btc, true);
        engine.setPair(spcx, true);
        engine.setPairLeverageCap(eur, 200);
        engine.setPairLeverageCap(btc, 50);
        engine.setPairLeverageCap(spcx, 20);
        engine.setStorkFeed(eur, feed);
        engine.setStorkFeed(btc, feed);
        engine.setStorkFeed(spcx, feed);
        trader = vm.addr(TRADER_KEY);
        vault.credit(trader, 1_000e6);
    }

    function _trade(bytes32 pair, uint256 margin, uint256 lev, bool isClose, uint256 fraction) internal returns (PerpEngine.Trade memory t) {
        t.trader = trader;
        t.pair = pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = true;
        t.isClose = isClose;
        t.fractionBps = fraction;
        t.deadline = block.timestamp + 1 hours;
        t.nonce = nextNonce++;
        t.acceptablePrice = isClose ? 1 : type(uint256).max;
        t.issuedAt = block.timestamp;
    }

    function _sign(PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(TRADER_KEY, engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _open(bytes32 pair, uint256 margin, uint256 lev, uint256 price1e8) internal {
        stork.set(int192(uint192(price1e8)) * 1e10, uint64(block.timestamp * 1_000_000_000));
        PerpEngine.Trade memory t = _trade(pair, margin, lev, false, 0);
        bytes memory sig = _sign(t);
        engine.openOrUpdatePosition(t, sig);
    }

    function test_equityStillPositive_paysOnlyRemainingEquity() public {
        _open(eur, 100e6, 10, 1e8);
        uint256 px = 0.91e8;
        uint256 wait = engine.jumpDelay(eur, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(int192(uint192(px)) * 1e10, uint64(block.timestamp * 1_000_000_000));
        uint256 beforeAvail = vault.availableOf(trader);
        engine.liquidate(trader, eur, true);
        // Entry is the Stork mid plus the 0.10% open spread, so the remaining equity is
        // a little under the zero-spread 10 USDC. The trader is paid only that equity.
        assertLt(vault.availableOf(trader), beforeAvail + 10e6);
        assertGt(vault.availableOf(trader), beforeAvail);
        assertTrue(vault.conserved(trader));
    }

    function test_slippageAndExpiryAndOldPrint() public {
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        PerpEngine.Trade memory tight = _trade(eur, 100e6, 10, false, 0);
        tight.acceptablePrice = 1e8;
        bytes memory tightSig = _sign(tight);
        vm.expectRevert(PerpError_Slippage.selector);
        engine.openOrUpdatePosition(tight, tightSig);

        PerpEngine.Trade memory expired = _trade(eur, 100e6, 10, false, 0);
        expired.deadline = block.timestamp - 1;
        expired.issuedAt = block.timestamp - 2;
        bytes memory expiredSig = _sign(expired);
        vm.expectRevert(PerpError_Expired.selector);
        engine.openOrUpdatePosition(expired, expiredSig);

        PerpEngine.Trade memory old = _trade(eur, 100e6, 10, false, 0);
        old.issuedAt = block.timestamp;
        stork.set(1e18, uint64((block.timestamp - 5) * 1_000_000_000));
        bytes memory oldSig = _sign(old);
        vm.expectRevert(PerpError_StalePrice.selector);
        engine.openOrUpdatePosition(old, oldSig);

        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        _open(eur, 100e6, 10, 1e8);
        (uint256 size, uint256 entry,,,,,) = store.getPosition(trader, eur, true);
        assertGt(size, 0);
        assertEq(entry, 1e8 + (1e8 * 10) / 10_000);
    }

    function test_staleStorkReverts() public {
        stork.set(1e18, uint64((block.timestamp - 120) * 1_000_000_000));
        PerpEngine.Trade memory t = _trade(eur, 100e6, 10, false, 0);
        bytes memory sig = _sign(t);
        vm.expectRevert(PerpError_StalePrice.selector);
        engine.openOrUpdatePosition(t, sig);
    }

    function test_replayAndSmartWalletAndCopyConsent() public {
        _open(eur, 100e6, 10, 1e8);
        PerpEngine.Trade memory again = _trade(eur, 100e6, 10, false, 0);
        again.nonce = 1;
        bytes memory replay = _sign(again);
        vm.expectRevert(PerpError_NonceUsed.selector);
        engine.openOrUpdatePosition(again, replay);

        IsValid wallet = new IsValid(trader);
        vault.credit(address(wallet), 500e6);
        PerpEngine.Trade memory via = _trade(eur, 50e6, 5, false, 0);
        via.trader = address(wallet);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(TRADER_KEY, engine.hashTrade(via));
        engine.openOrUpdatePosition(via, abi.encodePacked(r, s, v));

        PerpEngine.CopyConsent memory consent;
        consent.follower = trader;
        consent.leader = address(0x1234);
        consent.mode = "real";
        consent.sizingType = "fixed";
        consent.fixedMargin = 20e6;
        consent.maxMarginPerTrade = 20e6;
        consent.leverageMode = "cap";
        consent.leverageCap = 10;
        consent.maxTotalLoss = 50e6;
        consent.maxOpenCopies = 1;
        consent.maxExposure = 20e6;
        consent.allowedPairs = new bytes32[](1);
        consent.allowedPairs[0] = btc;
        consent.termsHash = bytes32("terms");
        consent.nonce = 7;
        consent.issuedAt = block.timestamp;
        consent.expiry = block.timestamp + 1 days;
        (v, r, s) = vm.sign(TRADER_KEY, engine.hashCopy(consent));
        bytes memory csig = abi.encodePacked(r, s, v);
        vm.expectRevert(PerpError_Consent.selector);
        engine.relayCopy(consent, csig, eur, 10e6, 5, true);
        engine.relayCopy(consent, csig, btc, 10e6, 5, true);
        vm.expectRevert(PerpError_Consent.selector);
        engine.relayCopy(consent, csig, btc, 10e6, 5, false);
    }

    function test_futurePriceAndMarketPauseAndCaps() public {
        stork.set(1e18, uint64((block.timestamp + 30) * 1_000_000_000));
        PerpEngine.Trade memory future = _trade(eur, 100e6, 10, false, 0);
        bytes memory futureSig = _sign(future);
        vm.expectRevert(PerpError_StalePrice.selector);
        engine.openOrUpdatePosition(future, futureSig);

        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        address guard = makeAddr("guard");
        engine.setGuardian(guard);
        vm.prank(guard);
        engine.pauseMarket(eur);
        PerpEngine.Trade memory paused = _trade(eur, 100e6, 10, false, 0);
        bytes memory pausedSig = _sign(paused);
        vm.expectRevert(PerpError_MarketPaused.selector);
        engine.openOrUpdatePosition(paused, pausedSig);
        engine.unpauseMarket(eur);

        engine.setGlobalRisk(500e6, 0, 0, 5);
        PerpEngine.Trade memory tooBig = _trade(eur, 100e6, 10, false, 0);
        bytes memory bigSig = _sign(tooBig);
        vm.expectRevert(PerpError_PositionCap.selector);
        engine.openOrUpdatePosition(tooBig, bigSig);

        engine.setGlobalRisk(0, 0, 100, 5);
        // Large enough that the max-profit check passes, small enough that 1% of NAV rejects the open.
        vault.setTvl(20_000e6);
        PerpEngine.Trade memory overTvl = _trade(eur, 100e6, 10, false, 0);
        bytes memory tvlSig = _sign(overTvl);
        vm.expectRevert(PerpError_OiCap.selector);
        engine.openOrUpdatePosition(overTvl, tvlSig);
    }

    function test_unsignedOpenReverts() public {
        PerpEngine.Trade memory t = _trade(eur, 100e6, 10, false, 0);
        vm.expectRevert(PerpError_BadSignature.selector);
        engine.openOrUpdatePosition(t, hex"");
    }

    function test_classCaps() public {
        PerpEngine.Trade memory highBtc = _trade(btc, 100e6, 51, false, 0);
        bytes memory btcSig = _sign(highBtc);
        vm.expectRevert(PerpError_InvalidLeverage.selector);
        engine.openOrUpdatePosition(highBtc, btcSig);
        PerpEngine.Trade memory highSpcx = _trade(spcx, 100e6, 21, false, 0);
        bytes memory spcxSig = _sign(highSpcx);
        vm.expectRevert(PerpError_InvalidLeverage.selector);
        engine.openOrUpdatePosition(highSpcx, spcxSig);
        vm.expectRevert(PerpError_InvalidLeverage.selector);
        engine.setPairLeverageCap(spcx, 21);
        engine.setPairLeverageCap(eur, 200);
    }

    function test_setParamsBounds() public {
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        engine.setParams(1, 200, 1500, 10, 3000);
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        engine.setParams(10e6, 201, 1500, 10, 3000);
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        engine.setParams(10e6, 200, 100, 10, 3000);
        engine.setParams(10e6, 200, 1500, 10, 3000);
    }

    function testFuzz_liquidationDoesNotPayMoreThanEquity(uint256 dropPct) public {
        dropPct = bound(dropPct, 1, 90);
        _open(eur, 100e6, 5, 1e8);
        uint256 px = (1e8 * (100 - dropPct)) / 100;
        uint256 wait = engine.jumpDelay(eur, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(int192(uint192(px * 1e10)), uint64(uint256(block.timestamp) * 1_000_000_000));
        uint256 before = vault.availableOf(trader);
        try engine.liquidate(trader, eur, true) {
            assertTrue(vault.conserved(trader));
            assertLe(vault.availableOf(trader), before + 100e6);
        } catch {
            assertTrue(vault.conserved(trader));
        }
    }
}

contract EngineInvariant is Test {
    PerpEngine engine;
    MockVault vault;
    Handler handler;

    function setUp() public {
        vm.warp(1_700_000_000);
        vault = new MockVault();
        MockStorage store = new MockStorage();
        MockStork stork = new MockStork();
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        engine = new PerpEngine(
            address(vault), address(store), address(new MockFees()),
            10e6, 200, 1500, 10, 3000, address(this), address(stork), 100, 60, 50
        );
        bytes32 eur = bytes32("EUR/USD");
        engine.setPair(eur, true);
        engine.setPairLeverageCap(eur, 200);
        engine.setStorkFeed(eur, bytes32("EURUSD"));
        handler = new Handler(engine, vault, stork, eur);
        vault.credit(handler.trader(), 10_000e6);
        engine.setOperator(address(handler));
        targetContract(address(handler));
    }

    function invariant_liquidationAndOpensCreateNoValue() public view {
        assertTrue(vault.conserved(handler.trader()));
    }

    function invariant_unsignedCallOpensNothing() public view {
        assertTrue(engine.nonceUsed(handler.trader(), 0) == false);
    }
}

contract Handler is Test {
    PerpEngine engine;
    MockVault vault;
    MockStork stork;
    bytes32 pair;
    bool open;
    uint256 constant KEY = 0xB0B;
    uint256 nonce = 1;

    constructor(PerpEngine _engine, MockVault _vault, MockStork _stork, bytes32 _pair) {
        engine = _engine;
        vault = _vault;
        stork = _stork;
        pair = _pair;
    }

    function trader() external pure returns (address) {
        return vm.addr(KEY);
    }

    function openPos() external {
        if (open) return;
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        PerpEngine.Trade memory t;
        t.trader = vm.addr(KEY);
        t.pair = pair;
        t.margin = 100e6;
        t.leverage = 10;
        t.isLong = true;
        t.nonce = nonce++;
        t.deadline = block.timestamp + 1 hours;
        t.acceptablePrice = type(uint256).max;
        t.issuedAt = block.timestamp;
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, engine.hashTrade(t));
        engine.openOrUpdatePosition(t, abi.encodePacked(r, s, v));
        open = true;
    }

    function openUnsigned() external {
        PerpEngine.Trade memory t;
        t.trader = vm.addr(KEY);
        t.pair = pair;
        t.margin = 100e6;
        t.leverage = 10;
        t.isLong = true;
        t.deadline = block.timestamp + 1 hours;
        try engine.openOrUpdatePosition(t, hex"") {} catch {}
    }

    function liquidateSmallLoss() external {
        if (!open) return;
        uint256 px = 0.91e8;
        uint256 wait = engine.jumpDelay(pair, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(int192(uint192(px)) * 1e10, uint64(block.timestamp * 1_000_000_000));
        engine.liquidate(vm.addr(KEY), pair, true);
        open = false;
    }
}
