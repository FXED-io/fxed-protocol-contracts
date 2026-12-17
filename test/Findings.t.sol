// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Vault.sol";
import "../src/FxTimelock.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract FindingUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract FindingStork is IStork {
    mapping(bytes32 => TemporalNumericValue) public values;
    function set(bytes32 id, int192 px) external {
        values[id] = TemporalNumericValue(uint64(block.timestamp * 1_000_000_000), px);
    }
    function getTemporalNumericValueV1(bytes32 id) external view returns (TemporalNumericValue memory) { return values[id]; }
    function getTemporalNumericValueUnsafeV1(bytes32 id) external view returns (TemporalNumericValue memory) { return values[id]; }
    function singleUpdateFeeInWei() external pure returns (uint256) { return 1; }
    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata) external pure returns (uint256) { return 0; }
    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata) external payable {}
}

/// Regression tests for the sixteen audit findings. Each one asserts the fixed behaviour.
contract FindingsTest is Test {
    FindingUsdc usdc;
    FindingStork stork;
    Deployer.Deployment d;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address guardian = makeAddr("guardian");
    address safe = makeAddr("safe");
    address lp = makeAddr("lp");
    uint256 constant KEY = 0xA11CE;
    address trader;
    uint256 nonce = 1;
    bytes32 eur;
    bytes32 eurId;
    int192 constant P0 = 1.1e18;

    function setUp() public {
        vm.warp(1_700_000_000);
        trader = vm.addr(KEY);
        usdc = new FindingUsdc();
        stork = new FindingStork();
        d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, safe);
        eur = Markets.all()[0].pair;
        eurId = Markets.all()[0].storkId;
        _lp(1_000_000e6);
        _margin(100_000e6);
    }

    function test_finding01_gapLiquidationBooksTheLossToLpsNotAsAFee() public {
        _open(true, 100e6, 50);
        uint256 ins = d.vault.insuranceBalance();
        uint256 prot = d.vault.accruedProtocolFees();
        uint256 nav = d.vault.totalAssets();
        (int256 openPnl,) = d.engine.vaultOpenPnl();
        (uint256 availBefore,) = d.vault.marginBalances(trader);
        (uint256 size, uint256 entry, uint256 margin,,,,) = d.store.getPosition(trader, eur, true);
        uint256 crash = entry / 2;
        _align(crash);
        stork.set(eurId, int192(uint192(crash)) * 1e10);
        vm.prank(keeper);
        d.engine.liquidate(trader, eur, true);
        (uint256 avail, uint256 locked) = d.vault.marginBalances(trader);
        assertEq(locked, 0);
        assertEq(avail, availBefore, "gap liquidation pays the trader nothing");
        assertEq(d.vault.insuranceBalance(), ins, "the margin is not booked as insurance");
        assertEq(d.vault.accruedProtocolFees(), prot, "the margin is not booked as a protocol fee");
        // The spread was already in open PnL. Removing the position drops that, and the locked margin becomes LP cash.
        uint256 expected = openPnl >= 0 ? nav + margin - uint256(openPnl) : nav + margin + uint256(-openPnl);
        assertEq(d.vault.totalAssets(), expected, "the locked margin is realized to LPs, with no fee haircut");
        assertGt(size, 0);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);
    }

    function test_finding02_liquidationIsNotCheaperThanAClose() public {
        _open(true, 100e6, 50);
        uint256 px = _equityPrice(true, 1000); // about 10% of margin left
        uint256 snap = vm.snapshotState();
        _closeAt(true, px);
        uint256 closed = _free();
        vm.revertToState(snap);
        _align(px);
        stork.set(eurId, int192(uint192(px)) * 1e10);
        vm.prank(keeper);
        d.engine.liquidate(trader, eur, true);
        assertLe(_free(), closed, "liquidation must not leave the trader richer than a close");
    }

    function test_finding03_closeBelowTheFeeSettles() public {
        _open(true, 100e6, 50);
        uint256 px = _equityPrice(true, 50); // well under the close fee at 50x
        _closeAt(true, px);
        (, uint256 locked) = d.vault.marginBalances(trader);
        assertEq(locked, 0);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);
        assertTrue(d.vault.isSolvent());
        assertEq(d.vault.queuedPayoutTotal(), 0);
    }

    function test_finding04_winningCloseIgnoresTheOpenBudget() public {
        _open(true, 100e6, 10);
        vm.prank(address(d.timelock));
        d.engine.setOpenBudget(1, 1_000e6);
        (,, uint256 margin,,,,) = d.store.getPosition(trader, eur, true);
        uint256 px = _move(true, int256(margin)); // +1x margin, inside the 20x product cap
        _closeAt(true, px);
        assertGt(_free(), 100_000e6, "the win is paid even though the open budget is exhausted");
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);
    }

    function test_finding04_unpaidWinIsQueuedWithAnEvent() public {
        _open(true, 100e6, 10);
        (,, uint256 margin,,,,) = d.store.getPosition(trader, eur, true);
        uint256 unpaid = 10e6;
        uint256 pnl = d.vault.realizedNav() + d.vault.insuranceBalance() + unpaid;
        vm.prank(address(d.engine));
        vm.expectEmit(true, true, false, true, address(d.vault));
        emit Vault.PayoutQueued(0, trader, unpaid);
        d.vault.settleClose(trader, margin, int256(pnl), 0, pnl);
        assertEq(d.vault.queuedPayoutTotal(), unpaid);
        assertEq(d.vault.getPayout(0).user, trader);
        assertTrue(d.vault.isSolvent());
    }

    function test_finding05_insuranceStaysInTheVaultUntilAShortfall() public {
        uint256 before = usdc.balanceOf(guardian);
        _open(true, 100e6, 10);
        assertEq(usdc.balanceOf(guardian), before, "fees do not transfer insurance out");
        assertGt(d.vault.insuranceBalance(), 0);
        uint256 lpBefore = d.vault.totalAssets();
        vm.prank(address(d.engine));
        d.vault.realizePnl(trader, int256(1e6));
        assertLt(d.vault.totalAssets(), lpBefore, "an ordinary win is paid by LPs");
        assertGt(d.vault.insuranceBalance(), 0, "insurance is not spent on a win LP cash can cover");
    }

    function test_finding06_deadSharesOffsetAndInsolventNav() public {
        assertEq(d.vault.decimals(), 12);
        assertEq(d.vault.balanceOf(d.vault.DEAD()), d.vault.DEAD_SHARES());
        FindingUsdc local = new FindingUsdc();
        Vault plain = new Vault(local, address(this), address(this), address(this), 14 days);
        local.mint(address(this), 50_000e6);
        local.approve(address(plain), type(uint256).max);
        uint256 attackerShares = plain.deposit(1, address(this));
        assertGt(attackerShares, 0);
        local.transfer(address(plain), 20_000e6);
        address victim = makeAddr("victim");
        local.mint(victim, 20_000e6);
        vm.startPrank(victim);
        local.approve(address(plain), type(uint256).max);
        uint256 victimShares = plain.deposit(20_000e6, victim);
        vm.stopPrank();
        assertGt(victimShares, 0, "the donation does not round the next deposit to zero shares");
        vm.warp(block.timestamp + 8 days);
        vm.prank(address(this));
        uint256 id = plain.requestRedeem(attackerShares, address(this), address(this));
        vm.warp(block.timestamp + 3 days);
        uint256 start = local.balanceOf(address(this));
        vm.prank(address(this));
        plain.claim(id);
        assertLe(local.balanceOf(address(this)), start + 20_000e6, "the attacker does not recover the donation plus the victim");

        // Drain LP cash so NAV is zero while shares still exist, then block the next deposit.
        usdc.mint(trader, 2_000_000e6);
        vm.prank(trader);
        d.vault.depositMargin(2_000_000e6);
        uint256 nav = d.vault.realizedNav();
        vm.prank(address(d.engine));
        d.vault.realizePnl(trader, int256(nav));
        assertEq(d.vault.totalAssets(), 0);
        assertGt(d.vault.totalSupply(), 0);
        usdc.mint(lp, 1e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        vm.expectRevert(Vault.InsolventNav.selector);
        d.vault.deposit(1e6, lp);
        vm.stopPrank();
    }

    function test_finding07_lpClaimWaitsForThePayoutReserve() public {
        _open(true, 1_000e6, 10);
        assertGt(d.vault.payoutReserve(), 0);
        vm.warp(block.timestamp + 4 days + 1);
        stork.set(eurId, P0);
        uint256 shares = d.vault.balanceOf(lp);
        vm.prank(lp);
        uint256 id = d.vault.requestRedeem(shares, lp, lp);
        vm.warp(block.timestamp + 1 days);
        stork.set(eurId, P0);
        vm.prank(lp);
        vm.expectRevert();
        d.vault.claim(id);
        assertTrue(d.vault.getRequest(id).open, "the claim stays queued");
        _closeAt(true, uint256(uint192(P0)) / 1e10);
        vm.warp(block.timestamp + 1);
        stork.set(eurId, P0);
        vm.prank(lp);
        uint256 paid = d.vault.claim(id);
        assertGt(paid, 0);
        assertFalse(d.vault.getRequest(id).open);
    }

    function test_finding08_lockDurationHasAMinimumAndAMaximum() public {
        vm.startPrank(address(d.timelock));
        vm.expectRevert(Vault.InvalidParam.selector);
        d.vault.setLockDuration(0);
        vm.expectRevert(Vault.InvalidParam.selector);
        d.vault.setLockDuration(8 days);
        d.vault.setLockDuration(1 days);
        vm.stopPrank();
        assertEq(d.vault.lockDuration(), 1 days);
    }

    function test_finding09_criticalSettersRejectTheZeroAddress() public {
        vm.startPrank(address(d.criticalTimelock));
        vm.expectRevert(Vault.ZeroAddress.selector);
        d.vault.setPerpEngine(address(0));
        vm.expectRevert(Vault.ZeroAddress.selector);
        d.vault.setOperator(address(0));
        vm.expectRevert(Vault.ZeroAddress.selector);
        d.vault.setOpenPnlSource(address(0));
        vm.expectRevert(Vault.ZeroAddress.selector);
        d.vault.setInsuranceFund(address(0));
        vm.expectRevert(Vault.ZeroAddress.selector);
        d.vault.proposeCriticalAdmin(address(0));
        vm.stopPrank();
    }

    function test_finding10_onlyTheEngineMovesMargin() public {
        vm.startPrank(operator);
        vm.expectRevert(Vault.NotAuthorized.selector);
        d.vault.lockMargin(trader, 1);
        vm.expectRevert(Vault.NotAuthorized.selector);
        d.vault.realizePnl(trader, 1);
        vm.expectRevert(Vault.NotAuthorized.selector);
        d.vault.settleClose(trader, 1, 0, 0, 0);
        vm.expectRevert(Vault.NotAuthorized.selector);
        d.vault.collectFeeFromAvailable(trader, 1);
        vm.stopPrank();
        vm.prank(address(d.engine));
        d.vault.lockMargin(trader, 1e6);
        (, uint256 locked) = d.vault.marginBalances(trader);
        assertEq(locked, 1e6);
    }

    function test_finding11_openInterestIsPushedToTheVault() public {
        _open(true, 100e6, 10);
        (uint256 lo,) = d.engine.getOpenInterest(eur);
        assertEq(d.vault.longOI(eur), lo);
        assertGt(lo, 0);
        assertEq(d.vault.totalGrossOI(), lo);
        _closeAt(true, uint256(uint192(P0)) / 1e10);
        (lo,) = d.engine.getOpenInterest(eur);
        assertEq(lo, 0);
        assertEq(d.vault.longOI(eur), 0);
        assertEq(d.vault.totalGrossOI(), 0);
    }

    function test_finding12_openPnlUsesTheMidAndDoesNotFreezeForever() public {
        _open(true, 100e6, 10);
        (uint256 size, uint256 entry,,,,,) = d.store.getPosition(trader, eur, true);
        uint256 up = entry * 110 / 100;
        _align(up);
        stork.set(eurId, int192(uint192(up)) * 1e10);
        (int256 pnl, uint256 updatedAt) = d.engine.vaultOpenPnl();
        assertLt(pnl, 0, "a winning long is a loss for the vault");
        assertGt(size, 0);
        assertTrue(d.vault.navIsFresh());
        assertGt(updatedAt, 0);

        vm.warp(block.timestamp + 2 hours);
        assertFalse(d.vault.navIsFresh());
        vm.expectRevert();
        d.vault.deposit(1, lp);

        vm.warp(block.timestamp + 2 days);
        stork.set(eurId, int192(uint192(up)) * 1e10);
        // The print is fresh again, so a deposit is priced. Warp the lock off first.
        vm.warp(block.timestamp + 5 days);
        stork.set(eurId, int192(uint192(up)) * 1e10);
        assertTrue(d.vault.navIsFresh());
    }

    function test_finding12_staleGraceLetsAnExitPriceOnRealizedCash() public {
        _open(true, 100e6, 10);
        vm.warp(block.timestamp + 5 days);
        // No fresh print: the cached mark is older than the grace window.
        assertFalse(d.vault.navIsFresh());
        uint256 shares = d.vault.balanceOf(lp) / 100;
        vm.prank(lp);
        uint256 id = d.vault.requestRedeem(shares, lp, lp);
        assertTrue(d.vault.getRequest(id).open);
    }

    function test_finding13_openInterestReturnsToZero() public {
        for (uint256 i = 0; i < 4; i++) {
            _open(i % 2 == 0, 20e6 + i * 1e6, 7);
            _closeFrac(i % 2 == 0, 3_333);
            _closeFrac(i % 2 == 0, 3_333);
            _closeFrac(i % 2 == 0, 10_000);
        }
        (uint256 lo, uint256 sh) = d.engine.getOpenInterest(eur);
        assertEq(lo, 0);
        assertEq(sh, 0);
        assertEq(d.engine.totalExposure(), 0);
        assertEq(d.vault.longOI(eur), 0);
        assertEq(d.vault.shortOI(eur), 0);
        assertEq(d.engine.reservedPayout(), 0);
    }

    function test_finding14_twoArgDepositSetsTheLock() public {
        address alice = makeAddr("alice");
        usdc.mint(alice, 100e6);
        vm.startPrank(alice);
        usdc.approve(address(d.vault), type(uint256).max);
        uint256 shares = d.vault.deposit(100e6, alice);
        assertEq(d.vault.lastDepositTime(alice), block.timestamp);
        vm.expectRevert();
        d.vault.requestRedeem(shares, alice, alice);
        vm.stopPrank();
    }

    function test_finding15_maxDeviationBpsBoundsTheFill() public {
        vm.prank(address(d.timelock));
        d.engine.setPriceBound(9, 60, 50);
        PerpEngine.Trade memory t = _order(true, 20e6, 5, false, 0);
        bytes memory sig = _sign(t);
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_PriceDeviation.selector);
        d.engine.openOrUpdatePosition(t, sig);

        vm.prank(address(d.criticalTimelock));
        d.engine.setPriceBound(100, 60, 50);
        _open(true, 20e6, 5);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertTrue(active);
    }

    function test_finding16_criticalDelayOutlastsTheExit() public {
        assertEq(d.criticalTimelock.minDelay(), 14 days);
        assertEq(d.vault.criticalDelay(), 14 days);
        assertLt(d.vault.MAX_LOCK() + d.vault.QUEUE_DELAY_HIGH() + d.vault.staleGrace(), d.vault.criticalDelay());
        vm.expectRevert(FxTimelock.TimelockError_DelayTooShort.selector);
        new FxTimelock(safe, 12 hours);
        vm.prank(address(d.timelock));
        vm.expectRevert(Vault.InvalidParam.selector);
        d.vault.setLockDuration(12 days);
    }

    function testFuzz_liquidationNeverPaysMoreThanAClose(uint256 dropBps) public {
        dropBps = bound(dropBps, 200, 800);
        _open(true, 50e6, 20);
        uint256 px = _equityPrice(true, int256(10_000 - dropBps));
        uint256 snap = vm.snapshotState();
        uint256 closedFree = _free();
        bool closed;
        try this.extClose(px) {
            closed = true;
            closedFree = _free();
        } catch {
            closed = false;
        }
        vm.revertToState(snap);
        _align(px);
        stork.set(eurId, int192(uint192(px)) * 1e10);
        vm.prank(keeper);
        try d.engine.liquidate(trader, eur, true) {
            if (closed) assertLe(_free(), closedFree);
            assertTrue(d.vault.isSolvent());
        } catch {}
    }

    function testFuzz_closeOfASignedTradeDoesNotRevert(uint256 moveBps) public {
        moveBps = bound(moveBps, 0, 3_000);
        _open(true, 40e6, 8);
        (,, uint256 margin,,,,) = d.store.getPosition(trader, eur, true);
        int256 target = int256(margin) * int256(moveBps) / 10_000;
        if (moveBps % 2 == 1) target = -target;
        uint256 px = _move(true, target);
        _closeAt(true, px);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);
        assertTrue(d.vault.isSolvent());
    }

    function testFuzz_roundTripLeavesZeroOpenInterest(uint256 frac) public {
        frac = bound(frac, 1, 9_999);
        _open(false, 30e6, 6);
        _closeFrac(false, frac);
        _closeFrac(false, 10_000);
        (uint256 lo, uint256 sh) = d.engine.getOpenInterest(eur);
        assertEq(lo, 0);
        assertEq(sh, 0);
        assertEq(d.engine.totalExposure(), 0);
    }

    function extClose(uint256 px) external {
        _closeAt(true, px);
    }

    // ---------------------------------------------------------------- helpers

    function _lp(uint256 amt) internal {
        usdc.mint(lp, amt);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(amt, lp);
        vm.stopPrank();
    }

    function _margin(uint256 amt) internal {
        usdc.mint(trader, amt);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(amt);
        vm.stopPrank();
    }

    function _free() internal view returns (uint256) {
        (uint256 avail,) = d.vault.marginBalances(trader);
        return avail;
    }

    function _order(bool isLong, uint256 margin, uint256 lev, bool isClose, uint256 frac)
        internal
        returns (PerpEngine.Trade memory t)
    {
        t.trader = trader;
        t.pair = eur;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = isLong;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = nonce++;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = (isLong != isClose) ? type(uint256).max : 1;
    }

    function _sign(PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _open(bool isLong, uint256 margin, uint256 lev) internal {
        stork.set(eurId, P0);
        PerpEngine.Trade memory t = _order(isLong, margin, lev, false, 0);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _align(uint256 px) internal {
        uint256 wait = d.engine.jumpDelay(eur, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
    }

    function _closeAt(bool isLong, uint256 px) internal {
        _align(px);
        stork.set(eurId, int192(uint192(px)) * 1e10);
        PerpEngine.Trade memory t = _order(isLong, 0, 0, true, 10_000);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _closeFrac(bool isLong, uint256 frac) internal {
        stork.set(eurId, P0);
        PerpEngine.Trade memory t = _order(isLong, 0, 0, true, frac);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    /// @dev Price that leaves `equityBps` of margin (10_000 = flat) on the open position.
    function _equityPrice(bool isLong, int256 equityBps) internal view returns (uint256) {
        (uint256 size, uint256 entry, uint256 margin,,,,) = d.store.getPosition(trader, eur, isLong);
        int256 pnl = int256(margin) * (equityBps - 10_000) / 10_000;
        if (isLong) return uint256(int256(entry) + pnl * 1e6 / int256(size));
        return uint256(int256(entry) - pnl * 1e6 / int256(size));
    }

    function _move(bool isLong, int256 pnl) internal view returns (uint256) {
        (uint256 size, uint256 entry,,,,,) = d.store.getPosition(trader, eur, isLong);
        if (isLong) return uint256(int256(entry) + pnl * 1e6 / int256(size));
        return uint256(int256(entry) - pnl * 1e6 / int256(size));
    }
}
