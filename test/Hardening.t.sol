// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Vault.sol";
import "../src/FxTimelock.sol";
import "../src/PositionStorage.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import {StorkStructs} from "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract HardUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract HardStork is IStork {
    mapping(bytes32 => TemporalNumericValue) public values;
    function set(bytes32 id, int192 px) external {
        values[id] = TemporalNumericValue(uint64(block.timestamp * 1_000_000_000), px);
    }
    function getTemporalNumericValueV1(bytes32 id) external view returns (TemporalNumericValue memory) {
        return values[id];
    }
    function getTemporalNumericValueUnsafeV1(bytes32 id) external view returns (TemporalNumericValue memory) {
        return values[id];
    }
    function singleUpdateFeeInWei() external pure returns (uint256) { return 1; }
    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata) external pure returns (uint256) {
        return 0;
    }
    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata) external payable {}
}

/// @notice Fase 1b. The 14-day timelock is the only address that can redirect prices,
///         the operator, or storage, or loosen a risk bound. A price jump past the
///         per-market band reverts. A guardian pause does not freeze LP exits.
contract HardeningTest is Test {
    HardUsdc usdc;
    HardStork stork;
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
        usdc = new HardUsdc();
        stork = new HardStork();
        d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, safe);
        eur = Markets.all()[0].pair;
        eurId = Markets.all()[0].storkId;
        _lp(1_000_000e6);
        _margin(100_000e6);
    }

    function test_criticalRoleOutlastsAnExitAndTheOwnerTimelockDoesNotHoldIt() public {
        assertEq(d.engine.criticalAdmin(), address(d.criticalTimelock));
        assertEq(d.criticalTimelock.minDelay(), 14 days);
        assertEq(d.timelock.minDelay(), 3 days);
        assertEq(d.store.owner(), address(d.criticalTimelock));
        assertEq(d.engine.pairJumpBps(eur), 200);
        assertEq(d.engine.maxJumpBps(), 500);
        assertEq(d.engine.jumpWindow(), 10 minutes);
        assertLt(d.vault.MAX_LOCK() + d.vault.QUEUE_DELAY_HIGH() + 1 days, 14 days);

        vm.prank(address(d.timelock));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.proposeCriticalAdmin(address(d.timelock));
        vm.prank(address(d.timelock));
        vm.expectRevert(PerpError_RenounceDisabled.selector);
        d.engine.renounceOwnership();
    }

    function test_ownerTimelockCannotRedirectOrLoosen() public {
        vm.startPrank(address(d.timelock));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setStork(address(stork));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setStorkFeed(eur, bytes32("OTHER"));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setOperator(makeAddr("other-op"));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setPositionStorage(address(d.store));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setVault(address(d.vault));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.setFeeManager(address(d.fees));
        vm.expectRevert(PerpError_NotCritical.selector);
        d.engine.seedOpenInterest(eur, 0, 0);
        vm.expectRevert(PerpError_Loosens.selector);
        d.engine.setPriceBound(100, 120, 50);
        vm.expectRevert(PerpError_Loosens.selector);
        d.engine.setParams(10e6, 200, 1_000, 10, 3_000);
        vm.expectRevert(PerpError_Loosens.selector);
        d.engine.setJumpBound(600, 10 minutes);
        vm.expectRevert(PerpError_Loosens.selector);
        d.engine.setPairJump(eur, 300);
        vm.expectRevert(Vault.NotAuthorized.selector);
        d.vault.setMarketCap(eur, true, 9_000, 8_000);
        vm.expectRevert(PositionError_NotAuthorized.selector);
        d.store.setWriter(address(this), true);
        // Tightening stays on the 3-day timelock.
        d.engine.setPriceBound(50, 60, 50);
        d.engine.setParams(10e6, 200, 2_000, 10, 3_000);
        d.vault.setMarketCap(eur, true, 7_000, 7_000);
        vm.stopPrank();
        assertEq(d.engine.maxDeviationBps(), 50);
        assertEq(d.engine.liquidationThresholdBps(), 2_000);
        (bool listed, uint16 net, uint16 side) = d.vault.marketCaps(eur);
        assertTrue(listed);
        assertEq(net, 7_000);
        assertEq(side, 7_000);
    }

    function test_scheduledOwnerCallStillCannotRedirectStork() public {
        address fake = address(new HardStork());
        bytes memory data = abi.encodeWithSelector(PerpEngine.setStork.selector, fake);
        vm.prank(safe);
        d.timelock.schedule(address(d.engine), 0, data, bytes32(0), bytes32("stork"), 3 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        vm.expectRevert(PerpError_NotCritical.selector);
        d.timelock.execute(address(d.engine), 0, data, bytes32(0), bytes32("stork"));
        assertEq(address(d.engine.stork()), address(stork));
    }

    function test_criticalTimelockWaitsFourteenDays() public {
        address fake = address(new HardStork());
        bytes memory data = abi.encodeWithSelector(PerpEngine.setStork.selector, fake);
        vm.prank(safe);
        d.criticalTimelock.schedule(address(d.engine), 0, data, bytes32(0), bytes32("stork"), 14 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        vm.expectRevert(FxTimelock.TimelockError_NotReady.selector);
        d.criticalTimelock.execute(address(d.engine), 0, data, bytes32(0), bytes32("stork"));
        vm.warp(block.timestamp + 11 days);
        vm.prank(safe);
        d.criticalTimelock.execute(address(d.engine), 0, data, bytes32(0), bytes32("stork"));
        assertEq(address(d.engine.stork()), fake);

        vm.prank(address(d.criticalTimelock));
        d.engine.setOperator(makeAddr("later-op"));
        assertEq(d.engine.operator(), makeAddr("later-op"));
        vm.prank(address(d.criticalTimelock));
        d.store.setWriter(makeAddr("writer"), true);
        assertTrue(d.store.writers(makeAddr("writer")));
    }

    function test_priceBoundCannotExceedFiveMinutes() public {
        assertEq(d.engine.MAX_STALENESS(), 5 minutes);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setPriceBound(100, 5 minutes + 1, 50);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setPairRisk(eur, 1, 1, 1, 3_600);
        vm.prank(address(d.criticalTimelock));
        d.engine.setPriceBound(100, 5 minutes, 50);
        assertEq(d.engine.maxStaleness(), 5 minutes);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setJumpBound(1_001, 10 minutes);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setJumpBound(49, 10 minutes);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setJumpBound(500, 1 minutes);
    }

    function test_jumpBandRejectsASameBlockWalkAndAllowsALaterGap() public {
        _open();
        uint256 mid = uint256(uint192(P0)) / 1e10;
        uint256 inside = mid + (mid * 150) / 10_000;
        stork.set(eurId, int192(uint192(inside)) * 1e10);
        d.engine.refreshMark(eur);
        (uint128 anchor,) = d.engine.jumpAnchor(eur);
        assertEq(anchor, uint128(mid), "a print inside the window does not move the anchor");

        uint256 walked = mid + (mid * 350) / 10_000;
        stork.set(eurId, int192(uint192(walked)) * 1e10);
        vm.expectRevert(PerpError_PriceJump.selector);
        d.engine.refreshMark(eur);

        uint256 far = mid * 120 / 100;
        stork.set(eurId, int192(uint192(far)) * 1e10);
        vm.expectRevert(PerpError_PriceJump.selector);
        d.engine.refreshMark(eur);

        uint256 wait = d.engine.jumpDelay(eur, far);
        assertGt(wait, 0);
        vm.warp(block.timestamp + wait);
        stork.set(eurId, int192(uint192(far)) * 1e10);
        d.engine.refreshMark(eur);
        (anchor,) = d.engine.jumpAnchor(eur);
        assertEq(anchor, uint128(far));
    }

    function test_rollStepsAGapLargerThanTheCap() public {
        _open();
        uint256 mid = uint256(uint192(P0)) / 1e10;
        uint256 spot = mid * 25 / 10;
        assertGt(d.engine.jumpDelay(eur, spot), 0);
        assertLt(d.engine.jumpDelay(eur, spot), type(uint256).max);
        stork.set(eurId, int192(uint192(spot)) * 1e10);
        vm.expectRevert(PerpError_PriceJump.selector);
        d.engine.refreshMark(eur);
        vm.expectRevert(PerpError_PriceJump.selector);
        d.engine.rollJumpAnchor(eur);
        vm.warp(block.timestamp + d.engine.jumpWindow());
        stork.set(eurId, int192(uint192(spot)) * 1e10);
        d.engine.rollJumpAnchor(eur);
        (uint128 anchor,) = d.engine.jumpAnchor(eur);
        uint256 step = mid + (mid * d.engine.pairJumpBps(eur)) / 10_000;
        assertEq(anchor, uint128(step));
        assertLt(anchor, uint128(spot));
    }

    function test_guardianPauseDoesNotFreezeExitsAndLocksMargin() public {
        _open();
        vm.warp(block.timestamp + 4 days + 1);
        stork.set(eurId, P0);
        vm.prank(guardian);
        d.engine.pauseSystem();
        assertTrue(d.engine.opensPaused());
        assertTrue(d.vault.paused());

        vm.prank(guardian);
        vm.expectRevert();
        d.engine.unpauseOpens();
        vm.prank(guardian);
        vm.expectRevert();
        d.vault.unpause();

        vm.prank(lp);
        vm.expectRevert();
        d.vault.deposit(1e6, lp);
        vm.prank(address(d.engine));
        vm.expectRevert();
        d.vault.lockMargin(trader, 1);

        uint256 shares = d.vault.balanceOf(lp) / 20;
        vm.prank(lp);
        uint256 id = d.vault.requestRedeem(shares, lp, lp);
        assertTrue(d.vault.getRequest(id).open, "a redemption request is accepted while paused");

        PerpEngine.Trade memory close = _order(true, 10_000);
        bytes memory sig = _sign(close);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(close, sig);
        (,,,,, bool active,) = d.store.getPosition(trader, eur, true);
        assertFalse(active, "a close still settles while both contracts are paused");
    }

    function test_deployRevertsWhenAnAddressIsUnset() public {
        vm.expectRevert(DeployError_ZeroAddress.selector);
        new Deployer(address(this), address(0), guardian);
        vm.expectRevert(DeployError_ZeroAddress.selector);
        new Deployer(address(this), safe, address(0));
        Deployer unset = new Deployer(address(this), safe, guardian);
        vm.expectRevert(DeployError_ZeroAddress.selector);
        SystemDeploy.fresh(unset, safe, operator, keeper, guardian, 3 days, address(usdc), address(0), guardian, safe);
    }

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

    function _open() internal {
        stork.set(eurId, P0);
        PerpEngine.Trade memory t = _order(false, 0);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _order(bool isClose, uint256 frac) internal returns (PerpEngine.Trade memory t) {
        t.trader = trader;
        t.pair = eur;
        t.margin = isClose ? 0 : 20e6;
        t.leverage = isClose ? 0 : 5;
        t.isLong = true;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = nonce++;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = isClose ? 1 : type(uint256).max;
    }

    function _sign(PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }
}
