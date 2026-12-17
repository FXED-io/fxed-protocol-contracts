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

contract AdvUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract AdvStork is IStork {
    mapping(bytes32 => TemporalNumericValue) public values;
    function setAt(bytes32 id, int192 px, uint64 ts) external {
        values[id] = TemporalNumericValue(ts, px);
    }
    function set(bytes32 id, int192 px) external {
        values[id] = TemporalNumericValue(uint64(block.timestamp * 1_000_000_000), px);
    }
    function getTemporalNumericValueV1(bytes32 id) external view returns (TemporalNumericValue memory) { return values[id]; }
    function getTemporalNumericValueUnsafeV1(bytes32 id) external view returns (TemporalNumericValue memory) { return values[id]; }
    function singleUpdateFeeInWei() external pure returns (uint256) { return 1; }
    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata) external pure returns (uint256) { return 0; }
    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata) external payable {}
}

contract AdvWallet {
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

contract AdversarialTest is Test {
    AdvUsdc usdc;
    AdvStork stork;
    Deployer.Deployment d;
    DelegateRegistry registry;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address guardian = makeAddr("guardian");
    address safe = makeAddr("safe");
    address lp = makeAddr("lp");
    uint256 constant KEY = 0xA11CE;
    uint256 constant BOT = 0xB07;
    address trader;
    address bot;
    uint256 nonce = 1;
    bytes32 eur;
    bytes32 eurId;

    function setUp() public {
        vm.warp(1_700_000_000);
        trader = vm.addr(KEY);
        bot = vm.addr(BOT);
        usdc = new AdvUsdc();
        stork = new AdvStork();
        d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, safe);
        registry = d.delegates;
        eur = Markets.all()[0].pair;
        eurId = Markets.all()[0].storkId;
        usdc.mint(lp, 1_000_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(1_000_000e6, lp);
        vm.stopPrank();
        usdc.mint(trader, 50_000e6);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(40_000e6);
        vm.stopPrank();
        stork.set(eurId, 1.1e18);
    }

    function test_staleFutureAndReplayedPrints() public {
        PerpEngine.Trade memory stale = _order(trader, true, false, 20e6, 5, 0, 1);
        stale.issuedAt = block.timestamp - 10;
        bytes memory staleSig = _sign(KEY, stale);
        stork.setAt(eurId, 1.1e18, uint64((block.timestamp - 120) * 1_000_000_000));
        vm.prank(operator);
        vm.expectRevert(PerpError_StalePrice.selector);
        d.engine.openOrUpdatePosition(stale, staleSig);

        PerpEngine.Trade memory future = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory futureSig = _sign(KEY, future);
        stork.setAt(eurId, 1.1e18, uint64((block.timestamp + 30) * 1_000_000_000));
        vm.prank(operator);
        vm.expectRevert(PerpError_StalePrice.selector);
        d.engine.openOrUpdatePosition(future, futureSig);

        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory first = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory firstSig = _sign(KEY, first);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(first, firstSig);
        stork.setAt(eurId, 1.1e18, uint64((block.timestamp - 5) * 1_000_000_000));
        PerpEngine.Trade memory replayed = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory replayedSig = _sign(KEY, replayed);
        vm.prank(operator);
        vm.expectRevert(PerpError_StalePrice.selector);
        d.engine.openOrUpdatePosition(replayed, replayedSig);
    }

    function test_signatureReplayNonceAndExpiry() public {
        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory t = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory sig = _sign(KEY, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
        vm.prank(operator);
        vm.expectRevert(PerpError_NonceUsed.selector);
        d.engine.openOrUpdatePosition(t, sig);

        PerpEngine.Trade memory expired = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        expired.deadline = block.timestamp - 1;
        expired.issuedAt = block.timestamp - 2;
        bytes memory expiredSig = _sign(KEY, expired);
        vm.prank(operator);
        vm.expectRevert(PerpError_Expired.selector);
        d.engine.openOrUpdatePosition(expired, expiredSig);
    }

    function test_slippageBothDirections() public {
        stork.set(eurId, 1.1e18);
        uint256 mid = 1.1e8;
        uint256 buyFill = mid + (mid * 10) / 10_000;
        PerpEngine.Trade memory buy = _order(trader, true, false, 20e6, 5, 0, buyFill - 1);
        bytes memory buySig = _sign(KEY, buy);
        vm.prank(operator);
        vm.expectRevert(PerpError_Slippage.selector);
        d.engine.openOrUpdatePosition(buy, buySig);

        uint256 sellFill = mid - (mid * 10) / 10_000;
        PerpEngine.Trade memory sell = _order(trader, false, false, 20e6, 5, 0, sellFill + 1);
        bytes memory sellSig = _sign(KEY, sell);
        vm.prank(operator);
        vm.expectRevert(PerpError_Slippage.selector);
        d.engine.openOrUpdatePosition(sell, sellSig);

        PerpEngine.Trade memory ok = _order(trader, true, false, 20e6, 5, 0, buyFill);
        bytes memory okSig = _sign(KEY, ok);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(ok, okSig);
        PerpEngine.Trade memory closeTight = _order(trader, true, true, 0, 0, 10_000, mid + 1);
        bytes memory closeSig = _sign(KEY, closeTight);
        vm.prank(operator);
        vm.expectRevert(PerpError_Slippage.selector);
        d.engine.openOrUpdatePosition(closeTight, closeSig);
    }

    function test_eip1271WalletCanTrade() public {
        AdvWallet wallet = new AdvWallet(trader);
        usdc.mint(address(wallet), 5_000e6);
        vm.startPrank(address(wallet));
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(5_000e6);
        vm.stopPrank();
        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory t = _order(address(wallet), true, false, 20e6, 5, 0, type(uint256).max);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, d.engine.hashTrade(t));
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, abi.encodePacked(r, s, v));
        (,,,,, bool active,) = d.store.getPosition(address(wallet), eur, true);
        assertTrue(active);
    }

    function test_delegateCannotExceedOnChainLimits() public {
        bytes32[] memory markets = new bytes32[](1);
        markets[0] = eur;
        vm.prank(trader);
        registry.setDelegate(bot, 5, 30e6, 100e6, markets, block.timestamp + 7 days);
        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory overLev = _order(trader, true, false, 20e6, 6, 0, type(uint256).max);
        bytes memory levSig = _sign(BOT, overLev);
        vm.prank(operator);
        vm.expectRevert(DelegateError_Leverage.selector);
        d.engine.openOrUpdatePosition(overLev, levSig);
        PerpEngine.Trade memory overMargin = _order(trader, true, false, 40e6, 5, 0, type(uint256).max);
        bytes memory marginSig = _sign(BOT, overMargin);
        vm.prank(operator);
        vm.expectRevert(DelegateError_Margin.selector);
        d.engine.openOrUpdatePosition(overMargin, marginSig);
        PerpEngine.Trade memory ok = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory okSig = _sign(BOT, ok);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(ok, okSig);
    }

    function test_settersRevertUnlessTimelocked() public {
        address stranger = makeAddr("stranger");
        address[3] memory callers = [stranger, operator, guardian];
        for (uint256 i = 0; i < callers.length; i++) {
            vm.startPrank(callers[i]);
            vm.expectRevert();
            d.engine.setMaxProfit(10, 1_000);
            vm.expectRevert();
            d.engine.setParams(10e6, 200, 1500, 10, 3000);
            vm.expectRevert();
            d.engine.setPriceBound(100, 60, 50);
            vm.expectRevert();
            d.vault.setLockDuration(2 days);
            vm.expectRevert();
            d.vault.setMarketCap(eur, true, 1000, 1000);
            vm.expectRevert();
            d.vault.withdrawProtocolFees();
            vm.expectRevert();
            d.vault.setPerpEngine(callers[i]);
            vm.expectRevert();
            d.vault.withdrawInsurance(1);
            vm.stopPrank();
        }
        vm.prank(address(d.timelock));
        d.engine.setLiqPenaltyBps(0);
        vm.prank(address(d.criticalTimelock));
        vm.expectRevert();
        d.engine.setLiqPenaltyBps(0);
        vm.prank(address(d.timelock));
        vm.expectRevert();
        d.vault.setPerpEngine(address(d.engine));
    }

    function test_guardianCanOnlyPause() public {
        vm.prank(guardian);
        d.engine.pauseOpens();
        vm.prank(guardian);
        d.vault.pause();
        assertTrue(d.engine.opensPaused());
        assertTrue(d.vault.paused());
        vm.prank(guardian);
        vm.expectRevert();
        d.engine.unpauseOpens();
        vm.prank(guardian);
        vm.expectRevert();
        d.vault.unpause();
        vm.prank(guardian);
        vm.expectRevert();
        d.engine.setGuardian(guardian);
        vm.prank(guardian);
        vm.expectRevert();
        d.vault.withdrawProtocolFees();
        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory t = _order(trader, true, false, 20e6, 5, 0, type(uint256).max);
        bytes memory sig = _sign(KEY, t);
        vm.prank(operator);
        vm.expectRevert(PerpError_OpensPaused.selector);
        d.engine.openOrUpdatePosition(t, sig);
        vm.prank(lp);
        vm.expectRevert();
        d.vault.deposit(1e6, lp);
    }

    function test_guardianSafeCannotBeTheMainSafe() public {
        vm.expectRevert(DeployError_SameRole.selector);
        new Deployer(address(this), safe, safe);
    }

    function test_liqPenaltyGoesToInsuranceAndNeverExceedsEquity() public {
        assertEq(d.engine.liqPenaltyBps(), 5);
        vm.prank(address(d.timelock));
        vm.expectRevert(PerpError_ParamOutOfBounds.selector);
        d.engine.setLiqPenaltyBps(101);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert();
        d.engine.setLiqPenaltyBps(5);

        stork.set(eurId, 1.1e18);
        PerpEngine.Trade memory open = _order(trader, true, false, 100e6, 20, 0, type(uint256).max);
        bytes memory openSig = _sign(KEY, open);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(open, openSig);
        (uint256 size, uint256 entry, uint256 margin,,,,) = d.store.getPosition(trader, eur, true);
        uint256 px = uint256(int256(entry) + (int256(margin) * -9000 / 10_000) * 1e6 / int256(size));
        uint256 exitNotional = (size * px) / 1e6;
        uint256 closeFee = (exitNotional * 10) / 10_000;
        uint256 penalty = (exitNotional * 5) / 10_000;
        uint256 equity = margin - (margin * 9000 / 10_000);
        uint256 total = closeFee + penalty;
        if (total > equity) total = equity;
        uint256 closeCharged = closeFee > total ? total : closeFee;
        uint256 penaltyCharged = total - closeCharged;

        uint256 snap = vm.snapshotState();
        _at(px);
        stork.setAt(eurId, int192(uint192(px)) * 1e10, uint64(block.timestamp * 1_000_000_000));
        PerpEngine.Trade memory close = _order(trader, true, true, 0, 0, 10_000, 1);
        bytes memory closeSig = _sign(KEY, close);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(close, closeSig);
        (uint256 closedFree,) = d.vault.marginBalances(trader);
        vm.revertToState(snap);

        uint256 insBefore = d.vault.insuranceBalance();
        _at(px);
        stork.setAt(eurId, int192(uint192(px)) * 1e10, uint64(block.timestamp * 1_000_000_000));
        vm.prank(keeper);
        d.engine.liquidate(trader, eur, true);
        (uint256 liqFree,) = d.vault.marginBalances(trader);
        assertLe(liqFree, closedFree);
        assertLe(penaltyCharged, equity);
        uint256 insFromCloseFee = (closeCharged * 1_000) / 10_000;
        assertEq(d.vault.insuranceBalance(), insBefore + insFromCloseFee + penaltyCharged);
    }

    function _at(uint256 px) internal {
        uint256 wait = d.engine.jumpDelay(eur, px);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
    }

    function _order(address who, bool isLong, bool isClose, uint256 margin, uint256 lev, uint256 frac, uint256 acceptable)
        internal
        returns (PerpEngine.Trade memory t)
    {
        t.trader = who;
        t.pair = eur;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = isLong;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = nonce++;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = acceptable;
    }

    function _sign(uint256 key, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }
}
