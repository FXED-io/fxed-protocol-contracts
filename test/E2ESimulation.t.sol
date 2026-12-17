// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Vault.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// Dry-run of a full trading day. Nothing is broadcast. The same steps are in
/// script/SimulateSystem.s.sol for `forge script` without `--broadcast`.
contract E2ESimulation is Test {
    ERC20Like usdc;
    StorkLike stork;
    Deployer.Deployment d;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address guardian = makeAddr("guardian");
    address safe = makeAddr("safe");
    address lp = makeAddr("lp");
    uint256 constant KEY = 0xA11CE;
    uint256 constant KEY2 = 0xB0B;
    address trader;
    address trader2;
    uint256 nonce = 1;
    uint256 nonce2 = 1;
    uint256 minted;
    Markets.Market eur;
    Markets.Market btc;
    Markets.Market nvda;

    function setUp() public {
        vm.warp(1_700_000_000);
        trader = vm.addr(KEY);
        trader2 = vm.addr(KEY2);
        usdc = new ERC20Like();
        stork = new StorkLike();
        d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, safe);
        eur = Markets.all()[0];
        btc = Markets.all()[9];
        nvda = Markets.all()[11];
    }

    function test_endToEndScenarioReconcilesToTheWei() public {
        _mint(lp, 1_000_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(1_000_000e6, lp);
        vm.stopPrank();
        assertEq(d.vault.balanceOf(d.vault.DEAD()), d.vault.DEAD_SHARES());

        _mint(trader, 50_000e6);
        _mint(trader2, 50_000e6);
        _depositMargin(trader, 40_000e6);
        _depositMargin(trader2, 40_000e6);

        uint256 openGas = _open(trader, KEY, eur, true, 1_000e6, 20, 1.1e18);
        uint256 shortGas = _open(trader, KEY, btc, false, 1_000e6, 10, 100_000e18);
        _open(trader2, KEY2, nvda, true, 800e6, 5, 140e18);
        emit log_named_uint("gas open long", openGas);
        emit log_named_uint("gas open short", shortGas);

        uint256 partialGas = _close(trader, KEY, eur, true, 5_000, 1.1e18);
        emit log_named_uint("gas partial close", partialGas);
        (,,,,, bool eurStill,) = d.store.getPosition(trader, eur.pair, true);
        assertTrue(eurStill, "half the EUR long remains");

        uint256 winGas = _close(trader, KEY, btc, false, 10_000, 99_000e18);
        emit log_named_uint("gas win close", winGas);
        (,,,,, bool btcOpen,) = d.store.getPosition(trader, btc.pair, false);
        assertFalse(btcOpen);

        uint256 lossGas = _close(trader2, KEY2, nvda, true, 10_000, 136e18);
        emit log_named_uint("gas loss close", lossGas);

        // Equity still positive, under the 15% liquidation line.
        (uint256 size, uint256 entry, uint256 margin,,,,) = d.store.getPosition(trader, eur.pair, true);
        uint256 soft = uint256(int256(entry) + (int256(margin) * -9000 / 10_000) * 1e6 / int256(size));
        _align(eur.pair, soft);
        stork.set(eur.storkId, int192(uint192(soft)) * 1e10);
        uint256 g0 = gasleft();
        vm.prank(keeper);
        d.engine.liquidate(trader, eur.pair, true);
        emit log_named_uint("gas liquidation equity>=0", g0 - gasleft());
        (,,,,, bool eurGone,) = d.store.getPosition(trader, eur.pair, true);
        assertFalse(eurGone);

        _open(trader2, KEY2, nvda, true, 500e6, 10, 140e18);
        (size, entry,,,,,) = d.store.getPosition(trader2, nvda.pair, true);
        uint256 gap = entry / 2;
        _align(nvda.pair, gap);
        stork.set(nvda.storkId, int192(uint192(gap)) * 1e10);
        uint256 insBefore = d.vault.insuranceBalance();
        uint256 protBefore = d.vault.accruedProtocolFees();
        g0 = gasleft();
        vm.prank(keeper);
        d.engine.liquidate(trader2, nvda.pair, true);
        emit log_named_uint("gas liquidation equity<0", g0 - gasleft());
        assertEq(d.vault.insuranceBalance(), insBefore, "gap loss is not an insurance fee");
        assertEq(d.vault.accruedProtocolFees(), protBefore, "gap loss is not a protocol fee");

        assertEq(d.engine.totalExposure(), 0);
        assertEq(d.vault.totalGrossOI(), 0);
        assertEq(d.engine.reservedPayout(), 0);

        vm.warp(block.timestamp + 4 days + 1);
        uint256 shares = d.vault.balanceOf(lp) / 2;
        vm.prank(lp);
        uint256 id = d.vault.requestRedeem(shares, lp, lp);
        vm.warp(block.timestamp + 1 days);
        vm.prank(lp);
        uint256 paid = d.vault.claim(id);
        assertGt(paid, 0);

        uint256 fees = d.vault.accruedProtocolFees();
        assertGt(fees, 0);
        bytes memory data = abi.encodeWithSelector(d.vault.withdrawProtocolFees.selector);
        vm.prank(safe);
        d.timelock.schedule(address(d.vault), 0, data, bytes32(0), bytes32("fees"), 3 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        d.timelock.execute(address(d.vault), 0, data, bytes32(0), bytes32("fees"));
        assertEq(usdc.balanceOf(safe), fees);
        assertEq(d.vault.accruedProtocolFees(), 0);
        assertEq(usdc.balanceOf(guardian), 0, "insurance was not pushed out");
        assertGt(d.vault.insuranceBalance(), 0);

        _reconcile();
    }

    function _reconcile() internal view {
        uint256 bal = usdc.balanceOf(address(d.vault));
        uint256 hard = d.vault.totalMarginLiability() + d.vault.accruedProtocolFees() + d.vault.insuranceBalance();
        assertGe(bal, hard);
        uint256 cash = bal - hard;
        uint256 queued = d.vault.queuedPayoutTotal();
        assertEq(d.vault.realizedNav(), cash > queued ? cash - queued : 0);
        assertTrue(d.vault.isSolvent());
        uint256 sum = bal + usdc.balanceOf(trader) + usdc.balanceOf(trader2) + usdc.balanceOf(lp) + usdc.balanceOf(safe)
            + usdc.balanceOf(guardian);
        assertEq(sum, minted, "every USDC unit is in the vault, a trader, the LP, or the fee recipient");
    }

    function _mint(address to, uint256 amt) internal {
        usdc.mint(to, amt);
        minted += amt;
    }

    function _depositMargin(address who, uint256 amt) internal {
        vm.startPrank(who);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(amt);
        vm.stopPrank();
    }

    function _align(bytes32 pair, uint256 mid) internal {
        uint256 wait = d.engine.jumpDelay(pair, mid);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
    }

    function _open(address who, uint256 key, Markets.Market memory m, bool isLong, uint256 margin, uint256 lev, int192 px)
        internal
        returns (uint256 gasUsed)
    {
        stork.set(m.storkId, px);
        PerpEngine.Trade memory t = _order(who, key, m.pair, isLong, false, margin, lev, 0);
        bytes memory sig = _sign(key, t);
        uint256 g = gasleft();
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
        gasUsed = g - gasleft();
    }

    function _close(address who, uint256 key, Markets.Market memory m, bool isLong, uint256 frac, int192 px)
        internal
        returns (uint256 gasUsed)
    {
        stork.set(m.storkId, px);
        PerpEngine.Trade memory t = _order(who, key, m.pair, isLong, true, 0, 0, frac);
        bytes memory sig = _sign(key, t);
        uint256 g = gasleft();
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
        gasUsed = g - gasleft();
    }

    function _order(address who, uint256 key, bytes32 pair, bool isLong, bool isClose, uint256 margin, uint256 lev, uint256 frac)
        internal
        returns (PerpEngine.Trade memory t)
    {
        t.trader = who;
        t.pair = pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = isLong;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = key == KEY ? nonce++ : nonce2++;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = (isLong != isClose) ? type(uint256).max : 1;
    }

    function _sign(uint256 key, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }
}

contract ERC20Like is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract StorkLike is IStork {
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
