// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract Quote is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract TestStork is IStork {
    uint256 public constant FEE = 1 gwei;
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

    function singleUpdateFeeInWei() external pure returns (uint256) { return FEE; }

    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata data) external pure returns (uint256) {
        return data.length * FEE;
    }

    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata data) external payable {
        if (msg.value != data.length * FEE) revert();
        for (uint256 i = 0; i < data.length; i++) {
            if (data[i].v != 27 && data[i].v != 28) revert();
            values[data[i].id] = TemporalNumericValue(
                data[i].temporalNumericValue.timestampNs,
                data[i].temporalNumericValue.quantizedValue
            );
        }
    }
}

contract SimulatedSafe {
    function accept(address target, bytes calldata data) external {
        (bool ok, bytes memory err) = target.call(data);
        if (!ok) {
            assembly { revert(add(err, 32), mload(err)) }
        }
    }
}

contract FreshDeployTest is Test {
    Deployer deployer;
    SimulatedSafe safe;
    Quote usdc;
    TestStork stork;
    address gas = makeAddr("gas");
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address lp = makeAddr("lp");
    address guardian = makeAddr("guardian");
    uint256 constant TRADER_KEY = 0xA11CE;
    address trader;
    uint256 nextNonce = 1;

    function setUp() public {
        vm.warp(1_700_000_000);
        safe = new SimulatedSafe();
        vm.prank(gas);
        deployer = new Deployer(gas, address(safe), guardian);
        usdc = new Quote();
        stork = new TestStork();
        trader = vm.addr(TRADER_KEY);
    }

    function _accept(Deployer.Deployment memory d) internal {
        bytes memory own = abi.encodeWithSignature("acceptOwnership()");
        safe.accept(address(d.vault), own);
        safe.accept(address(d.fees), own);
        safe.accept(address(d.engine), own);
        safe.accept(address(d.publisher), own);
        safe.accept(address(d.store), abi.encodeWithSignature("acceptOwner()"));
    }

    function test_deployerAndGasEoaEndWithNoPrivilege() public {
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(deployer, 
            address(safe), operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, address(safe)
        );

        vm.prank(gas);
        vm.expectRevert();
        d.engine.setParams(10e6, 200, 1500, 10, 3000);

        assertEq(d.engine.owner(), address(d.timelock));
        assertEq(d.engine.pendingOwner(), address(0));
        assertEq(d.engine.guardian(), guardian);
        assertEq(d.engine.exposureCeiling(), 0);
        assertEq(d.timelock.safe(), address(safe));
        assertEq(d.timelock.minDelay(), 3 days);
        assertEq(d.criticalTimelock.minDelay(), 14 days);
        assertEq(d.vault.criticalAdmin(), address(d.criticalTimelock));
        assertEq(d.vault.perpEngine(), address(d.engine));
        assertEq(address(d.vault.openPnlSource()), address(d.engine));
        assertEq(d.engine.operator(), operator);
        assertEq(d.engine.criticalAdmin(), address(d.criticalTimelock));
        assertTrue(d.engine.liquidators(keeper));
        assertFalse(d.store.writers(address(deployer)));
        assertFalse(d.store.writers(gas));
        assertTrue(d.store.writers(address(d.engine)));
        assertEq(d.vault.protocolFeeRecipient(), address(safe));
        assertEq(d.vault.insuranceFund(), guardian);
        assertEq(d.vault.guardian(), guardian);

        Markets.Market[19] memory markets = Markets.all();
        for (uint256 i = 0; i < markets.length; i++) {
            assertTrue(d.engine.validPairs(markets[i].pair));
            assertEq(d.engine.pairLeverageCap(markets[i].pair), markets[i].cap);
            assertEq(d.engine.storkFeedId(markets[i].pair), markets[i].storkId);
        }

        assertEq(d.engine.owner(), address(d.timelock));
        assertEq(d.vault.owner(), address(d.timelock));
        assertEq(d.fees.owner(), address(d.timelock));
        assertEq(d.publisher.owner(), address(d.timelock));
        assertEq(d.store.owner(), address(d.criticalTimelock));
        assertEq(d.store.pendingOwner(), address(0));

        vm.prank(address(safe));
        vm.expectRevert();
        d.engine.setParams(10e6, 200, 1500, 10, 3000);

        vm.prank(address(deployer));
        vm.expectRevert();
        d.engine.setParams(10e6, 200, 1500, 10, 3000);
        vm.prank(gas);
        vm.expectRevert();
        d.vault.setOperator(gas);
        vm.prank(address(deployer));
        vm.expectRevert();
        d.store.setWriter(gas, true);
    }

    function test_rehearsal_depositOpenCloseLiquidate() public {
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(deployer, 
            address(safe), operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, address(safe)
        );
        Markets.Market[19] memory markets = Markets.all();
        // Last on-chain BTC print was about $94,249. Other classes use round reference prices.
        stork.set(markets[0].storkId, 1.1e18);       // EUR
        stork.set(markets[9].storkId, 94249e18);     // BTC
        stork.set(markets[11].storkId, 140e18);      // NVDA

        usdc.mint(lp, 200_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(200_000e6, lp);
        vm.stopPrank();
        assertGt(d.vault.balanceOf(lp), 0);
        assertApproxEqAbs(d.vault.convertToAssets(d.vault.balanceOf(lp)), 200_000e6, 1e6);

        usdc.mint(trader, 2_000e6);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(1_000e6);
        vm.stopPrank();

        _open(d, markets[0], 100e6, 10, 1.1e18);
        _close(d, markets[0], 100e6, 10, 1.1e18, 1.122e18); // +2% take profit

        _open(d, markets[11], 100e6, 5, 140e18);
        _close(d, markets[11], 100e6, 5, 140e18, 135.8e18); // -3% stop

        _open(d, markets[9], 100e6, 20, 94249e18);
        uint256 liq = uint256(uint192(94249e18)) / 1e10 * 90 / 100;
        uint256 wait = d.engine.jumpDelay(markets[9].pair, liq);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(markets[9].storkId, int192(uint192(liq)) * 1e10);
        (uint256 availBefore,) = d.vault.marginBalances(trader);
        vm.prank(keeper);
        d.engine.liquidate(trader, markets[9].pair, true);
        (uint256 availAfter, uint256 lockedAfter) = d.vault.marginBalances(trader);
        assertEq(lockedAfter, 0);
        assertLe(availAfter, availBefore + 100e6);
        assertTrue(d.vault.isSolvent());

        stork.set(markets[17].storkId, 20e18);
        uint256 spcx = _px(markets[17].storkId);
        PerpEngine.Trade memory bad = _order(markets[17].pair, 100e6, 21, false, 0);
        bytes memory badSig = _sign(d, bad);
        vm.prank(operator);
        vm.expectRevert(bytes4(keccak256("PerpError_InvalidLeverage()")));
        d.engine.openOrUpdatePosition(bad, badSig);
    }

    function test_publisherChargesTheQuotedFee() public {
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(deployer, 
            address(safe), operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, address(safe)
        );
        StorkStructs.TemporalNumericValueInput[] memory updates = new StorkStructs.TemporalNumericValueInput[](2);
        updates[0].id = Markets.all()[0].storkId;
        updates[0].temporalNumericValue.quantizedValue = 1.1e18;
        updates[0].temporalNumericValue.timestampNs = uint64(block.timestamp * 1_000_000_000);
        updates[0].v = 27;
        updates[1] = updates[0];
        updates[1].id = Markets.all()[9].storkId;
        uint256 fee = stork.getUpdateFeeV1(updates);
        assertEq(fee, 2 gwei);
        vm.deal(operator, 1 ether);
        vm.prank(operator);
        d.publisher.push{value: fee}(updates);
        assertEq(address(stork).balance, fee);
        assertEq(stork.getTemporalNumericValueV1(updates[1].id).quantizedValue, 1.1e18);
        vm.prank(operator);
        vm.expectRevert();
        d.publisher.push{value: fee - 1}(updates);
        vm.deal(gas, 1 ether);
        vm.prank(gas);
        vm.expectRevert(bytes4(keccak256("PublisherError_NotPublisher()")));
        d.publisher.push{value: fee}(updates);
    }

    function test_timelockGuardianAndCeiling() public {
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(deployer, 
            address(safe), operator, keeper, guardian, 3 days, address(usdc), address(stork), guardian, address(safe)
        );
        Markets.Market memory eur = Markets.all()[0];
        stork.set(eur.storkId, 1.1e18);
        usdc.mint(lp, 50_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(50_000e6, lp);
        vm.stopPrank();
        usdc.mint(trader, 500e6);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(400e6);
        vm.stopPrank();

        vm.prank(guardian);
        d.engine.pauseOpens();
        PerpEngine.Trade memory openOrder = _order(eur.pair, 100e6, 10, false, 0);
        bytes memory openSig = _sign(d, openOrder);
        uint256 eurPx = _px(eur.storkId);
        vm.prank(operator);
        vm.expectRevert(PerpError_OpensPaused.selector);
        d.engine.openOrUpdatePosition(openOrder, openSig);

        vm.prank(address(safe));
        vm.expectRevert();
        d.engine.unpauseOpens();
        vm.prank(guardian);
        vm.expectRevert();
        d.engine.unpauseOpens();
        vm.prank(guardian);
        vm.expectRevert();
        d.vault.withdraw(1, lp, lp);

        bytes memory data = abi.encodeWithSelector(d.engine.unpauseOpens.selector);
        vm.prank(address(safe));
        bytes32 id = d.timelock.schedule(address(d.engine), 0, data, bytes32(0), bytes32("unpause"), 3 days);
        vm.prank(address(safe));
        vm.expectRevert(bytes4(keccak256("TimelockError_NotReady()")));
        d.timelock.execute(address(d.engine), 0, data, bytes32(0), bytes32("unpause"));
        vm.prank(address(safe));
        d.timelock.cancel(id);
        assertEq(d.timelock.timestamps(id), 0);

        vm.prank(address(safe));
        d.timelock.schedule(address(d.engine), 0, data, bytes32(0), bytes32("unpause-2"), 3 days);
        vm.warp(block.timestamp + 3 days);
        stork.set(eur.storkId, 1.1e18);
        vm.prank(address(safe));
        d.timelock.execute(address(d.engine), 0, data, bytes32(0), bytes32("unpause-2"));
        assertFalse(d.engine.opensPaused());

        _open(d, eur, 100e6, 10, 1.1e18);
        PerpEngine.Trade memory closeOrder = _order(eur.pair, 0, 0, true, 10_000);
        bytes memory closeSig = _sign(d, closeOrder);
        vm.prank(guardian);
        d.engine.pauseOpens();
        stork.set(eur.storkId, 1.1e18);
        uint256 closePx = _px(eur.storkId);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(closeOrder, closeSig);

        bytes memory cap = abi.encodeWithSelector(d.engine.setExposureCeiling.selector, uint256(1));
        vm.prank(address(safe));
        d.timelock.schedule(address(d.engine), 0, cap, bytes32(0), bytes32("cap"), 3 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(safe));
        d.timelock.execute(address(d.engine), 0, cap, bytes32(0), bytes32("cap"));
        assertEq(d.engine.exposureCeiling(), 1);
        vm.prank(address(safe));
        d.timelock.schedule(address(d.engine), 0, abi.encodeWithSelector(d.engine.unpauseOpens.selector), bytes32(0), bytes32("unpause-3"), 3 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(safe));
        d.timelock.execute(address(d.engine), 0, abi.encodeWithSelector(d.engine.unpauseOpens.selector), bytes32(0), bytes32("unpause-3"));
        stork.set(eur.storkId, 1.1e18);
        PerpEngine.Trade memory blocked = _order(eur.pair, 100e6, 10, false, 0);
        bytes memory blockedSig = _sign(d, blocked);
        uint256 blockedPx = _px(eur.storkId);
        vm.prank(operator);
        vm.expectRevert(PerpError_ExposureCeiling.selector);
        d.engine.openOrUpdatePosition(blocked, blockedSig);
    }

    function _px(bytes32 id) internal view returns (uint256) {
        return uint256(uint192(stork.getTemporalNumericValueV1(id).quantizedValue)) / 1e10;
    }

    function _order(bytes32 pair, uint256 margin, uint256 lev, bool isClose, uint256 fraction) internal returns (PerpEngine.Trade memory t) {
        t.trader = trader;
        t.pair = pair;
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

    function _sign(Deployer.Deployment memory d, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(TRADER_KEY, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _open(Deployer.Deployment memory d, Markets.Market memory m, uint256 margin, uint256 lev, int192 px) internal {
        stork.set(m.storkId, px);
        uint256 price = _px(m.storkId);
        PerpEngine.Trade memory t = _order(m.pair, margin, lev, false, 0);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _close(
        Deployer.Deployment memory d,
        Markets.Market memory m,
        uint256 margin,
        uint256 lev,
        int192 openPx,
        int192 closePx
    ) internal {
        uint256 mark = uint256(uint192(closePx)) / 1e10;
        uint256 wait = d.engine.jumpDelay(m.pair, mark);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
        stork.set(m.storkId, closePx);
        PerpEngine.Trade memory t = _order(m.pair, margin, lev, true, 10_000);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }
}
