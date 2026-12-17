// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/PerpTradeModule.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import {StorkStructs} from "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// Proves the trade module preserves the fee, spread, and liquidation rules.
/// Open fee is 0.10% of margin. Close fee is 0.10% of size (exit notional).
/// Liquidation is at 15% of margin. Opens pay the 0.10% spread. Closes print the mid.
contract QuoteToken is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract ModuleStork is IStork {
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

    function singleUpdateFeeInWei() external pure returns (uint256) { return 0; }

    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata) external pure returns (uint256) {
        return 0;
    }

    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata) external payable {}
}

contract ModuleBehaviourTest is Test {
    QuoteToken usdc;
    ModuleStork stork;
    Deployer.Deployment d;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    uint256 constant TRADER_KEY = 0xA11CE;
    address trader;
    uint256 nextNonce = 1;
    Markets.Market eur;

    function setUp() public {
        vm.warp(1_700_000_000);
        usdc = new QuoteToken();
        stork = new ModuleStork();
        trader = vm.addr(TRADER_KEY);
        address safe = makeAddr("safe");
        address guardian = makeAddr("guardian");
        d = SystemDeploy.fresh(
            new Deployer(address(this), safe, guardian), safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), safe, safe
        );
        eur = Markets.all()[0];
        stork.set(eur.storkId, 1.1e18);

        address lp = makeAddr("lp");
        usdc.mint(lp, 200_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(200_000e6, lp);
        vm.stopPrank();

        usdc.mint(trader, 2_000e6);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(1_000e6);
        vm.stopPrank();
    }

    function test_openFeeIsTenBpsOfMarginAndSpreadMarksTheOpen() public {
        assertEq(d.engine.OPEN_SPREAD_BPS(), 10);
        assertEq(d.fees.openFeeBps(), 10);
        assertEq(d.fees.closeFeeBps(), 10);
        assertEq(d.engine.liquidationThresholdBps(), 1500);
        assertEq(address(d.engine.tradeModule()), address(d.module));

        uint256 margin = 100e6;
        uint256 mid = _mid();
        uint256 fill = mid + (mid * d.engine.OPEN_SPREAD_BPS()) / 10_000;
        uint256 openFee = (margin * 10) / 10_000;

        _open(margin, 10);

        (uint256 size, uint256 entry, uint256 locked,,,,) = d.store.getPosition(trader, eur.pair, true);
        assertEq(entry, fill, "long opens at the mid plus 0.10%");
        assertEq(locked, margin - openFee, "open fee is 0.10% of margin");
        assertGt(size, 0);
        assertEq(d.vault.insuranceBalance(), (openFee * 1_000) / 10_000);
        assertEq(d.vault.accruedProtocolFees(), (openFee * 2_000) / 10_000);
        assertEq(d.vault.totalLpFees(), openFee - d.vault.insuranceBalance() - d.vault.accruedProtocolFees());
    }

    function test_closeFeeIsTenBpsOfSizeAndPrintsTheMid() public {
        uint256 margin = 100e6;
        _open(margin, 10);
        (uint256 size,,,,,,) = d.store.getPosition(trader, eur.pair, true);
        uint256 mid = _mid();
        uint256 exitNotional = (size * mid) / 1e6;
        uint256 closeFee = (exitNotional * 10) / 10_000;
        uint256 insuranceBefore = d.vault.insuranceBalance();
        uint256 protocolBefore = d.vault.accruedProtocolFees();

        vm.recordLogs();
        _close();
        uint256 printed = _closedPrice();

        assertEq(printed, mid, "closes print the verified mid, with no spread");
        (,,,,,, bool active) = d.store.getPosition(trader, eur.pair, true);
        assertFalse(active);
        assertEq(d.vault.insuranceBalance() - insuranceBefore, (closeFee * 1_000) / 10_000);
        assertEq(d.vault.accruedProtocolFees() - protocolBefore, (closeFee * 2_000) / 10_000);
    }

    function test_liquidationAtFifteenPercentOfMargin() public {
        uint256 margin = 100e6;
        _open(margin, 10);
        (uint256 size, uint256 entry, uint256 locked,,,,) = d.store.getPosition(trader, eur.pair, true);
        uint256 threshold = (locked * 1_500) / 10_000;
        assertEq(threshold, (locked * 15) / 100);

        // Highest mark that is still above the 15% line, then the next mark that is not.
        uint256 safePrice = entry;
        uint256 liquidPrice = 1;
        while (safePrice > liquidPrice + 1) {
            uint256 midPrice = (safePrice + liquidPrice) / 2;
            if (_equity(entry, size, locked, midPrice) > int256(threshold)) safePrice = midPrice;
            else liquidPrice = midPrice;
        }
        assertGt(_equity(entry, size, locked, safePrice), int256(threshold));
        assertLe(_equity(entry, size, locked, liquidPrice), int256(threshold));

        _mark(safePrice);
        vm.prank(keeper);
        vm.expectRevert(PerpError_LiquidationConditionNotMet.selector);
        d.engine.liquidate(trader, eur.pair, true);

        _mark(liquidPrice);
        vm.prank(keeper);
        d.engine.liquidate(trader, eur.pair, true);
        (,,,,,, bool active) = d.store.getPosition(trader, eur.pair, true);
        assertFalse(active);
    }

    function test_moduleRejectsADirectCall() public {
        PerpEngine.Trade memory t = _order(100e6, 10, false, 0);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        vm.expectRevert(PerpError_Invalid.selector);
        d.module.openOrUpdatePosition(t, sig);
    }

    function _mid() internal view returns (uint256) {
        return uint256(uint192(stork.getTemporalNumericValueV1(eur.storkId).quantizedValue)) / 1e10;
    }

    function _mark(uint256 price) internal {
        uint256 wait = d.engine.jumpDelay(eur.pair, price);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(eur.storkId, int192(uint192(price)) * 1e10);
    }

    /// Same PnL the engine uses: `(mark - entry) * size / 1e6`, added to locked margin.
    function _equity(uint256 entry, uint256 size, uint256 locked, uint256 price) internal pure returns (int256) {
        if (price >= entry) return int256(locked) + int256(Math.mulDiv(price - entry, size, 1e6));
        return int256(locked) - int256(Math.mulDiv(entry - price, size, 1e6));
    }

    function _order(uint256 margin, uint256 lev, bool isClose, uint256 fraction) internal returns (PerpEngine.Trade memory t) {
        t.trader = trader;
        t.pair = eur.pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = true;
        t.isClose = isClose;
        t.fractionBps = fraction;
        t.nonce = nextNonce++;
        t.deadline = block.timestamp + 1 hours;
        t.acceptablePrice = isClose ? 1 : type(uint256).max;
        t.issuedAt = block.timestamp;
    }

    function _sign(PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(TRADER_KEY, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _open(uint256 margin, uint256 lev) internal {
        PerpEngine.Trade memory t = _order(margin, lev, false, 0);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _close() internal {
        PerpEngine.Trade memory t = _order(0, 0, true, 10_000);
        bytes memory sig = _sign(t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _closedPrice() internal view returns (uint256 price) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 topic = keccak256("PositionClosed(address,bytes32,uint256,int256,uint256,bool,uint256)");
        for (uint256 i = logs.length; i > 0; i--) {
            if (logs[i - 1].topics[0] == topic) {
                (, , price,,) = abi.decode(logs[i - 1].data, (uint256, int256, uint256, bool, uint256));
                return price;
            }
        }
        revert("no close");
    }
}
