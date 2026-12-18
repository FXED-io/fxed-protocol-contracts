// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Vault.sol";
import "../src/DelegateRegistry.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract AuditUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract AuditStork is IStork {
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

/// Regression tests for the audit fixes. Each case fails on the previous bytecode.
contract AuditFixesTest is Test {
    AuditUsdc usdc;
    AuditStork stork;
    Deployer.Deployment d;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address guardian = makeAddr("guardian");
    address safe = makeAddr("safe");
    address lp = makeAddr("lp");
    uint256 constant KEY = 0xA11CE;
    uint256 constant BOT_A = 0xB07A;
    uint256 constant BOT_B = 0xB07B;
    address trader;
    uint256 nonce = 1;
    bytes32 eur;
    bytes32 eurId;
    int192 constant P0 = 1.1e18;

    function setUp() public {
        vm.warp(1_700_000_000);
        trader = vm.addr(KEY);
        usdc = new AuditUsdc();
        stork = new AuditStork();
        d = SystemDeploy.fresh(
            new Deployer(address(this), safe, guardian),
            safe,
            operator,
            keeper,
            guardian,
            3 days,
            address(usdc),
            address(stork),
            guardian,
            safe
        );
        eur = Markets.all()[0].pair;
        eurId = Markets.all()[0].storkId;
        _lp(1_000_000e6);
        _margin(100_000e6);
    }

    function test_copyOpenIncreasesAnExistingPositionInsteadOfOrphaningIt() public {
        _open(true, 50e6, 5);
        (uint256 sizeBefore,, uint256 marginBefore,,,,) = d.store.getPosition(trader, eur, true);
        (uint256 oiBefore,) = d.engine.getOpenInterest(eur);
        (, uint256 lockedBefore) = d.vault.marginBalances(trader);

        PerpEngine.CopyConsent memory consent = _consent(30e6, 10, 2);
        consent.maxExposure = 80e6;
        bytes memory sig = _signCopy(consent);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.relayCopy(consent, sig, eur, 20e6, 5, true);

        (uint256 sizeAfter,, uint256 marginAfter,,,,) = d.store.getPosition(trader, eur, true);
        (uint256 oiAfter,) = d.engine.getOpenInterest(eur);
        (, uint256 lockedAfter) = d.vault.marginBalances(trader);
        (uint256 bookSize,,,,,,,,,,) = d.engine.book(eur);
        assertGt(sizeAfter, sizeBefore);
        assertGt(marginAfter, marginBefore);
        assertGt(oiAfter, oiBefore);
        assertGt(lockedAfter, lockedBefore);
        assertEq(bookSize, sizeAfter);
        assertEq(lockedAfter, marginAfter);
        assertEq(d.engine.reservedPayout(), d.engine.positionMaxPayout(trader, eur, true));

        PerpEngine.Trade memory closeOrder = _order(true, 0, 0, true, 10_000);
        bytes memory closeSig = _sign(closeOrder);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(closeOrder, closeSig);
        (uint256 bookAfter,,,,,,,,,,) = d.engine.book(eur);
        (uint256 oiEnd,) = d.engine.getOpenInterest(eur);
        (, uint256 lockedEnd) = d.vault.marginBalances(trader);
        assertEq(bookAfter, 0);
        assertEq(oiEnd, 0);
        assertEq(lockedEnd, 0);
        assertEq(d.engine.reservedPayout(), 0);
    }

    function test_leverageThatOneJumpCanBankruptIsRejected() public {
        vm.prank(address(d.criticalTimelock));
        d.engine.setPairJump(eur, 200);
        PerpEngine.Trade memory t = _order(true, 20e6, 200, false, 0);
        bytes memory sig = _sign(t);
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_InvalidLeverage.selector);
        d.engine.openOrUpdatePosition(t, sig);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);
    }

    function test_hedgedGapShowsInNavInsteadOfNettingToZero() public {
        _open(true, 40e6, 10);
        _open(false, 40e6, 10);
        (, uint256 entry,,,,,) = d.store.getPosition(trader, eur, true);
        uint256 up = entry * 120 / 100;
        uint256 wait = d.engine.jumpDelay(eur, up);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(eurId, int192(uint192(up)) * 1e10);
        (int256 pnl,) = d.engine.vaultOpenPnl();
        assertLt(pnl, -20e6, "the short's unpaid loss is no longer hidden by the long's win");
    }

    function test_approvedDepositorCannotResetTheLock() public {
        address router = makeAddr("router");
        vm.prank(lp);
        d.vault.setDepositorApproval(router, true);
        vm.warp(block.timestamp + 4 days + 1);
        usdc.mint(router, 1e6);
        vm.startPrank(router);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(1e6, lp);
        vm.stopPrank();
        uint256 shares = d.vault.balanceOf(lp) / 10;
        vm.prank(lp);
        uint256 id = d.vault.requestRedeem(shares, lp, lp);
        assertTrue(d.vault.getRequest(id).open);
    }

    function test_insuranceBookingDoesNotRevertWhenCashIsShort() public {
        uint256 room = d.vault.realizedNav();
        vm.prank(address(d.engine));
        d.vault.accrueInsurance(trader, room + 1_000e6);
        assertEq(d.vault.insuranceBalance(), room);
        assertEq(d.vault.realizedNav(), 0);
        assertTrue(d.vault.isSolvent());
    }

    function test_tradeNonceDoesNotConsumeTheCopyRevokeNonce() public {
        PerpEngine.CopyConsent memory consent = _consent(30e6, 5, 1);
        consent.nonce = 7;
        bytes memory copySig = _signCopy(consent);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.relayCopy(consent, copySig, eur, 20e6, 5, true);

        PerpEngine.Trade memory t = _order(true, 10e6, 5, false, 0);
        t.nonce = 7;
        bytes memory sig = _sign(t);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
        assertTrue(d.engine.nonceUsed(trader, 7));

        uint256 deadline = block.timestamp + 1 hours;
        bytes32 digest = d.engine.hashRevokeCopy(trader, 7, deadline);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, digest);
        vm.prank(operator);
        d.engine.revokeCopy(trader, 7, deadline, abi.encodePacked(r, s, v));
        assertTrue(d.engine.copyRevoked(trader, 7));
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_Consent.selector);
        d.engine.relayCopy(consent, copySig, eur, 20e6, 5, false);
    }

    function test_liquidatedCopyFreesTheConsentSlot() public {
        PerpEngine.CopyConsent memory consent = _consent(30e6, 10, 1);
        consent.maxTotalLoss = 1_000_000e6;
        consent.expiry = block.timestamp + 30 days;
        bytes memory sig = _signCopy(consent);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.relayCopy(consent, sig, eur, 20e6, 5, true);
        bytes32 id = d.engine.positionCopy(trader, eur, true);
        assertTrue(id != bytes32(0));
        (, uint256 opens,,) = d.engine.copyUse(id);
        assertEq(opens, 1);

        _liquidate();
        assertEq(d.engine.positionCopy(trader, eur, true), bytes32(0));
        (uint256 marginUsed, uint256 opensAfter,,) = d.engine.copyUse(id);
        assertEq(opensAfter, 0);
        assertEq(marginUsed, 0);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active);

        uint256 back = uint256(uint192(P0)) / 1e10;
        uint256 backWait = d.engine.jumpDelay(eur, back);
        if (backWait != 0 && backWait != type(uint256).max) vm.warp(block.timestamp + backWait);
        stork.set(eurId, P0);
        vm.prank(operator);
        d.engine.relayCopy(consent, sig, eur, 20e6, 5, true);
        assertEq(d.engine.positionCopy(trader, eur, true), id);
    }

    function test_splitIncreasesCannotPassThePositionCap() public {
        vm.prank(address(d.timelock));
        d.engine.setGlobalRisk(500e6, 8_000, 9_000, 5);
        _open(true, 40e6, 10);
        uint256 first = d.engine.positionNotional(trader, eur, true);
        assertGt(first, 0);
        assertLe(first, 500e6);

        PerpEngine.Trade memory again = _order(true, 40e6, 10, false, 0);
        bytes memory sig = _sign(again);
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_PositionCap.selector);
        d.engine.openOrUpdatePosition(again, sig);
        assertEq(d.engine.positionNotional(trader, eur, true), first);
    }

    function testFuzz_splitFillsCannotExceedPositionCap(uint256 firstMargin, uint256 secondMargin) public {
        firstMargin = bound(firstMargin, 10e6, 30e6);
        secondMargin = bound(secondMargin, 10e6, 30e6);
        vm.prank(address(d.timelock));
        d.engine.setGlobalRisk(400e6, 8_000, 9_000, 5);
        _open(true, firstMargin, 10);
        uint256 have = d.engine.positionNotional(trader, eur, true);
        uint256 fee = (secondMargin * 10) / 10_000;
        uint256 add = (secondMargin - fee) * 10;
        PerpEngine.Trade memory t = _order(true, secondMargin, 10, false, 0);
        bytes memory sig = _sign(t);
        stork.set(eurId, P0);
        if (have + add > 400e6) {
            vm.prank(operator);
            vm.expectRevert(PerpError_PositionCap.selector);
            d.engine.openOrUpdatePosition(t, sig);
            assertEq(d.engine.positionNotional(trader, eur, true), have);
        } else {
            vm.prank(operator);
            d.engine.openOrUpdatePosition(t, sig);
            assertLe(d.engine.positionNotional(trader, eur, true), 400e6);
        }
    }

    function test_closedPositionDoesNotKeepItsStop() public {
        PerpEngine.Trade memory t = _order(true, 20e6, 5, false, 0);
        t.stopLoss = type(uint256).max;
        stork.set(eurId, P0);
        bytes memory openSig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, openSig);
        vm.prank(operator);
        d.engine.triggerRisk(trader, eur, true);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active, "a live stop still closes the position that signed it");

        _open(true, 20e6, 5);
        vm.prank(operator);
        vm.expectRevert(PerpError_Invalid.selector);
        d.engine.triggerRisk(trader, eur, true);
        (,,,,, active,) = d.store.getPosition(trader, eur, true);
        assertTrue(active, "the next position is not closed by the previous stop");
    }

    function test_liquidationReleasesTheDelegateBudget() public {
        address botA = vm.addr(BOT_A);
        address botB = vm.addr(BOT_B);
        bytes32[] memory markets = new bytes32[](1);
        markets[0] = eur;
        vm.prank(trader);
        d.delegates.setDelegate(botA, 20, 100e6, 5_000e6, markets, block.timestamp + 7 days);
        vm.prank(trader);
        d.delegates.setDelegate(botB, 20, 100e6, 5_000e6, markets, block.timestamp + 7 days);

        PerpEngine.Trade memory openA = _order(true, 30e6, 10, false, 0);
        stork.set(eurId, P0);
        bytes memory sigA = _signAs(BOT_A, openA);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(openA, sigA);
        (,,,, uint256 usedA,) = d.delegates.limits(trader, botA);
        assertGt(usedA, 0);
        assertEq(d.engine.positionDelegate(trader, eur, true), botA);

        PerpEngine.Trade memory incB = _order(true, 20e6, 10, false, 0);
        bytes memory sigB = _signAs(BOT_B, incB);
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_Invalid.selector);
        d.engine.openOrUpdatePosition(incB, sigB);
        (,,,, uint256 usedB,) = d.delegates.limits(trader, botB);
        assertEq(usedB, 0);
        assertEq(d.engine.positionDelegate(trader, eur, true), botA);

        _liquidate();
        (,,,, usedA,) = d.delegates.limits(trader, botA);
        assertEq(usedA, 0);
        assertEq(d.engine.positionDelegate(trader, eur, true), address(0));
        assertEq(d.engine.delegateReserved(trader, eur, true), 0);
    }

    function test_smallerSideCannotGrowThroughTheCap() public {
        uint256 nav = d.vault.totalAssets();
        uint256 oneBps = nav / 10_000;
        vm.prank(address(d.engine));
        d.vault.onOpenInterestChange(eur, oneBps * 5, oneBps / 2);
        vm.prank(address(d.timelock));
        d.vault.setMarketCap(eur, true, 8_000, 1);

        assertFalse(d.vault.checkOpenInterest(eur, oneBps * 5, oneBps + 1));
        assertTrue(d.vault.checkOpenInterest(eur, oneBps * 5, oneBps / 4));
        vm.expectRevert(abi.encodeWithSelector(Vault.OpenInterestCap.selector, eur));
        vm.prank(address(d.engine));
        d.vault.onOpenInterestChange(eur, oneBps * 5, oneBps + 1);
    }

    function testFuzz_everyGrowingSideIsCapped(uint96 longOi, uint96 shortOi, uint96 add) public {
        uint256 nav = d.vault.totalAssets();
        longOi = uint96(bound(longOi, 1e6, uint256(nav / 100)));
        shortOi = uint96(bound(shortOi, 1e6, uint256(nav / 100)));
        add = uint96(bound(add, 1, uint256(nav / 100)));
        vm.prank(address(d.engine));
        d.vault.onOpenInterestChange(eur, longOi, shortOi);
        vm.prank(address(d.timelock));
        d.vault.setMarketCap(eur, true, 8_000, 1);
        uint256 cap = nav / 10_000;
        uint256 newShort = uint256(shortOi) + uint256(add);
        bool over = newShort > cap;
        assertEq(d.vault.checkOpenInterest(eur, longOi, newShort), !over);
    }

    function test_disputedMarkBlocksDepositsUntilTheBandCatchesUp() public {
        _open(true, 100e6, 10);
        int192 jumped = int192(uint192(uint256(uint192(P0)) * 3));
        stork.set(eurId, jumped);
        (, uint256 updatedAt) = d.engine.vaultOpenPnl();
        assertEq(updatedAt, type(uint256).max);
        assertFalse(d.vault.navIsFresh());

        usdc.mint(lp, 10e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        vm.expectRevert(abi.encodeWithSelector(Vault.StaleNav.selector, type(uint256).max));
        d.vault.deposit(10e6, lp);
        vm.stopPrank();

        uint256 mid = uint256(uint192(jumped)) / 1e10;
        uint256 wait = d.engine.jumpDelay(eur, mid);
        assertGt(wait, 0);
        assertLt(wait, type(uint256).max);
        vm.warp(block.timestamp + wait);
        stork.set(eurId, jumped);
        assertTrue(d.vault.navIsFresh());
        vm.prank(lp);
        uint256 shares = d.vault.deposit(10e6, lp);
        assertGt(shares, 0);
    }

    function test_unknownCopyModesAreRejected() public {
        PerpEngine.CopyConsent memory consent = _consent(30e6, 2, 2);
        consent.leverageMode = "fixed";
        bytes memory sig = _signCopy(consent);
        stork.set(eurId, P0);
        vm.prank(operator);
        vm.expectRevert(PerpError_Consent.selector);
        d.engine.relayCopy(consent, sig, eur, 20e6, 10, true);

        consent.leverageMode = "follow";
        consent.leverageCap = 4;
        sig = _signCopy(consent);
        vm.prank(operator);
        vm.expectRevert(PerpError_Consent.selector);
        d.engine.relayCopy(consent, sig, eur, 20e6, 10, true);
        vm.prank(operator);
        d.engine.relayCopy(consent, sig, eur, 20e6, 4, true);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertTrue(active);
    }

    function test_pairListIsBounded() public {
        uint256 room = d.engine.MAX_PAIRS() - Markets.all().length;
        vm.startPrank(address(d.timelock));
        for (uint256 i = 0; i < room; i++) {
            d.engine.setPair(bytes32(uint256(1_000 + i)), true);
        }
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setPair(bytes32("OVERFLOW"), true);
        vm.stopPrank();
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
        return _signAs(KEY, t);
    }

    function _signAs(uint256 key, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _signCopy(PerpEngine.CopyConsent memory consent) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, d.engine.hashCopy(consent));
        return abi.encodePacked(r, s, v);
    }

    function _consent(uint256 maxMargin, uint256 levCap, uint256 maxOpens)
        internal
        view
        returns (PerpEngine.CopyConsent memory consent)
    {
        consent.follower = trader;
        consent.leader = address(0x1234);
        consent.mode = "real";
        consent.sizingType = "fixed";
        consent.fixedMargin = maxMargin;
        consent.maxMarginPerTrade = maxMargin;
        consent.leverageMode = "cap";
        consent.leverageCap = levCap;
        consent.maxTotalLoss = 50e6;
        consent.maxOpenCopies = maxOpens;
        consent.maxExposure = maxMargin;
        consent.allowedPairs = new bytes32[](1);
        consent.allowedPairs[0] = eur;
        consent.termsHash = bytes32("terms");
        consent.nonce = 7;
        consent.issuedAt = block.timestamp;
        consent.expiry = block.timestamp + 1 days;
    }

    function _open(bool isLong, uint256 margin, uint256 lev) internal {
        stork.set(eurId, P0);
        PerpEngine.Trade memory t = _order(isLong, margin, lev, false, 0);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _liquidate() internal {
        (, uint256 entry,,,,,) = d.store.getPosition(trader, eur, true);
        uint256 px = entry / 5;
        if (px == 0) px = 1;
        uint256 wait = d.engine.jumpDelay(eur, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(eurId, int192(uint192(px)) * 1e10);
        vm.prank(keeper);
        d.engine.liquidate(trader, eur, true);
    }
}
