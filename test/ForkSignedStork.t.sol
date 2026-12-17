// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngineStore.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";

/// Posts the signed fixture (contracts/test/fixtures/stork-signed.json) to the
/// real Stork contract on an Arbitrum fork, then trades against those prices.
///
/// The signatures do not expire, but Stork's read path treats a value as stale
/// once block.timestamp is more than validTimePeriodSeconds (3600) past the
/// update. This test warps to the fixture second so that window is satisfied.
/// If the push itself reverts (signer rotation, or a rule this fixture no
/// longer meets), the test skips instead of failing CI. Run it with
/// FORK_URL=https://arb1.arbitrum.io/rpc. The suite reverts when FORK_URL is unset.
contract ForkSignedStorkTest is Test {
    uint64 constant BTC_TS = 1795459565728847255;
    uint64 constant EUR_TS = 1795459565614527183;
    uint64 constant NVDA_TS = 1795459565682038446;
    uint256 constant FIXTURE_SEC = 1795459565;
    bytes32 constant ALG = 0x9be7e9f9ed459417d96112a7467bd0b27575a2c7847195c68f805b70ce1795ba;

    Deployer deployer;
    address operator = makeAddr("operator");
    address keeper = makeAddr("keeper");
    address lp = makeAddr("lp");
    address guardian = makeAddr("guardian");
    uint256 constant TRADER_KEY = 0xA11CE;
    address trader;
    uint256 nextNonce = 1;

    modifier forked() {
        string memory url = vm.envOr("FORK_URL", string(""));
        if (bytes(url).length == 0) revert("FORK_URL is required; fork tests do not skip");
        if (block.chainid != 42161) vm.createSelectFork(url);
        trader = vm.addr(TRADER_KEY);
        _;
    }

    function _input(
        bytes32 id,
        uint64 ts,
        int192 px,
        bytes32 root,
        bytes32 r,
        bytes32 s,
        uint8 v
    ) internal pure returns (StorkStructs.TemporalNumericValueInput memory u) {
        u.id = id;
        u.temporalNumericValue.timestampNs = ts;
        u.temporalNumericValue.quantizedValue = px;
        u.publisherMerkleRoot = root;
        u.valueComputeAlgHash = ALG;
        u.r = r;
        u.s = s;
        u.v = v;
    }

    function _signed() internal pure returns (StorkStructs.TemporalNumericValueInput[] memory updates) {
        updates = new StorkStructs.TemporalNumericValueInput[](3);
        updates[0] = _input(
            0x7404e3d104ea7841c3d9e6fd20adfe99b4ad586bc08d8f3bd3afef894cf184de,
            BTC_TS,
            61308628540874997000000,
            0xf9619399494800c6dcdf6ddfdff5de60a891cf484efbc1cf27a392741b6b2cfb,
            0x755fe1766fe310ffd3dfad62e8136105a814499589126708f917eee6da691d0f,
            0x55b58a1368a8c9d79c260fd983ca9b7c38f8b87aced5368907444d0acafee200,
            27
        );
        updates[1] = _input(
            0x0730076c3c0f5da594eb635c5d5a22116233bdb2a9c2977279cc348b8b8ce917,
            EUR_TS,
            1088959999999000000,
            0x5308c76e853ebd1bd58d239b77b6f91eb9175a5b5d9c8e4fd4d64f22b5366b3f,
            0x00522b46a579c73900fb936f129c064362a02525e012de19ffb2061d4fdefca7,
            0x2ed55b9c6fa35038cea45fe51156e561445550548042228ee3ba17ff1df8609a,
            28
        );
        updates[2] = _input(
            0x330dedadc778267efdf9369690c6589819b18bc9453f48a8dd39bb471b43f707,
            NVDA_TS,
            164211000000000000000,
            0xd09c32112fb37fd8ced80e13b74f58e6e9cfcac774bb8d7efe559c17b36fa4d5,
            0x5a3a8a2d71307fa04cdfef6640e6e9b7f663747ba6fc24de788e522463a97ea0,
            0x4cdc235f204122f45bb271f8a4f63e773dd9ec7aeef35bac33b8d23fc6ddf414,
            27
        );
    }

    function _accept(Deployer.Deployment memory d, address safe) internal {
        bytes memory own = abi.encodeWithSignature("acceptOwnership()");
        (bool ok,) = safe.call(abi.encodeWithSignature("accept(address,bytes)", address(d.vault), own));
        require(ok);
        (ok,) = safe.call(abi.encodeWithSignature("accept(address,bytes)", address(d.fees), own));
        require(ok);
        (ok,) = safe.call(abi.encodeWithSignature("accept(address,bytes)", address(d.engine), own));
        require(ok);
        (ok,) = safe.call(abi.encodeWithSignature("accept(address,bytes)", address(d.publisher), own));
        require(ok);
        (ok,) = safe.call(abi.encodeWithSignature(
            "accept(address,bytes)",
            address(d.store),
            abi.encodeWithSignature("acceptOwner()")
        ));
        require(ok);
    }

    function test_signedUpdatesThenTradeThreeClasses() public forked {
        vm.warp(FIXTURE_SEC);
        AcceptSafe safe = new AcceptSafe();
        address gas = makeAddr("gas");
        vm.prank(gas);
        deployer = new Deployer(gas, address(safe), guardian);
        address quote = deployer.USDC();
        address storkOracle = deployer.STORK();
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(
            deployer, address(safe), operator, keeper, guardian, 3 days, quote, storkOracle, guardian, address(safe)
        );
        assertEq(d.engine.owner(), address(d.timelock));

        StorkStructs.TemporalNumericValueInput[] memory updates = _signed();
        uint256 fee = d.publisher.stork().getUpdateFeeV1(updates);
        assertEq(fee, d.publisher.stork().singleUpdateFeeInWei() * updates.length);
        vm.deal(operator, 1 ether);
        uint256 balBefore = operator.balance;
        vm.prank(operator);
        try d.publisher.push{value: fee}(updates) {
            assertEq(balBefore - operator.balance, fee);
        } catch (bytes memory reason) {
            emit log_named_bytes("signed stork push failed", reason);
            revert("signed Stork push failed on the fork");
        }

        IStork live = d.publisher.stork();
        assertEq(live.getTemporalNumericValueV1(updates[1].id).quantizedValue, 1088959999999000000);
        assertEq(live.getTemporalNumericValueV1(updates[0].id).quantizedValue, 61308628540874997000000);
        assertEq(live.getTemporalNumericValueV1(updates[2].id).quantizedValue, 164211000000000000000);

        address usdc = deployer.USDC();
        deal(usdc, lp, 100_000e6);
        deal(usdc, trader, 10_000e6);
        vm.startPrank(lp);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.deposit(100_000e6, lp);
        vm.stopPrank();
        vm.startPrank(trader);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(5_000e6);
        vm.stopPrank();

        _open(d, bytes32("EUR/USD"), updates[1].id, 100e6, 200);
        _open(d, bytes32("BTC/USD"), updates[0].id, 100e6, 50);
        _open(d, bytes32("NVDA/USD"), updates[2].id, 100e6, 20);
        _close(d, bytes32("EUR/USD"), updates[1].id, 100e6, 200);

        uint256 eur = _price(live, updates[1].id);
        uint256 off = eur * 105 / 100;
        PerpEngine.Trade memory bad = _order(bytes32("EUR/USD"), 100e6, 10, false, 0);
        bad.acceptablePrice = eur;
        bytes memory badSig = _sign(d, bad);
        vm.prank(operator);
        vm.expectRevert(PerpError_Slippage.selector);
        d.engine.openOrUpdatePosition(bad, badSig);

        uint256 nvda = _price(live, updates[2].id);
        PerpEngine.Trade memory stale = _order(bytes32("NVDA/USD"), 100e6, 20, false, 0);
        bytes memory staleSig = _sign(d, stale);
        vm.warp(FIXTURE_SEC + 120);
        vm.prank(operator);
        vm.expectRevert(bytes4(keccak256("PerpError_StalePrice()")));
        d.engine.openOrUpdatePosition(stale, staleSig);
    }

    /// One signed EUR update, then an open and a close. Gas is the EVM cost of that push.
    function test_singleFeedPushThenOpenAndClose() public forked {
        vm.warp(FIXTURE_SEC);
        AcceptSafe safe = new AcceptSafe();
        address gas = makeAddr("gas");
        vm.prank(gas);
        deployer = new Deployer(gas, address(safe), guardian);
        address quote = deployer.USDC();
        address storkOracle = deployer.STORK();
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(
            deployer, address(safe), operator, keeper, guardian, 3 days, quote, storkOracle, guardian, address(safe)
        );

        StorkStructs.TemporalNumericValueInput[] memory all = _signed();
        StorkStructs.TemporalNumericValueInput[] memory one = new StorkStructs.TemporalNumericValueInput[](1);
        one[0] = all[1];
        uint256 fee = d.publisher.stork().getUpdateFeeV1(one);
        assertEq(fee, d.publisher.stork().singleUpdateFeeInWei());
        vm.deal(operator, 1 ether);
        uint256 gasBefore = gasleft();
        vm.prank(operator);
        d.publisher.push{value: fee}(one);
        uint256 pushGas = gasBefore - gasleft();
        emit log_named_uint("single feed push gas", pushGas);
        assertGt(pushGas, 20_000);
        assertLt(pushGas, 400_000);

        bytes memory data = abi.encodeCall(d.publisher.push, (one));
        vm.deal(address(this), fee);
        (bool ok, bytes memory ret) = address(0x00000000000000000000000000000000000000C8).call{value: fee}(
            abi.encodeWithSignature("gasEstimateComponents(address,bool,bytes)", address(d.publisher), false, data)
        );
        if (ok && ret.length >= 128) {
            uint64 est = abi.decode(ret, (uint64));
            emit log_named_uint("node gasEstimate", est);
        }

        assertEq(d.publisher.stork().getTemporalNumericValueV1(one[0].id).quantizedValue, 1088959999999000000);

        address usdc = deployer.USDC();
        deal(usdc, lp, 100_000e6);
        deal(usdc, trader, 10_000e6);
        vm.startPrank(lp);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.deposit(100_000e6, lp);
        vm.stopPrank();
        vm.startPrank(trader);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(5_000e6);
        vm.stopPrank();

        _open(d, bytes32("EUR/USD"), one[0].id, 100e6, 200);
        _close(d, bytes32("EUR/USD"), one[0].id, 100e6, 200);
    }

    /// Two opens, then a close, all inside 60s of one print whose timestamp covers issuedAt.
    /// A later issuedAt without a newer print reverts StalePrice.
    function test_twoOpensThenCloseWithinSixtySeconds() public forked {
        vm.warp(FIXTURE_SEC);
        AcceptSafe safe = new AcceptSafe();
        address gas = makeAddr("gas");
        vm.prank(gas);
        deployer = new Deployer(gas, address(safe), guardian);
        address quote = deployer.USDC();
        address storkOracle = deployer.STORK();
        vm.prank(gas);
        Deployer.Deployment memory d = SystemDeploy.fresh(
            deployer, address(safe), operator, keeper, guardian, 3 days, quote, storkOracle, guardian, address(safe)
        );
        StorkStructs.TemporalNumericValueInput[] memory all = _signed();
        StorkStructs.TemporalNumericValueInput[] memory one = new StorkStructs.TemporalNumericValueInput[](1);
        one[0] = all[1];
        uint256 fee = d.publisher.stork().getUpdateFeeV1(one);
        vm.deal(operator, 1 ether);
        vm.prank(operator);
        d.publisher.push{value: fee}(one);

        address usdc = deployer.USDC();
        deal(usdc, lp, 100_000e6);
        deal(usdc, trader, 10_000e6);
        vm.startPrank(lp);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.deposit(100_000e6, lp);
        vm.stopPrank();
        vm.startPrank(trader);
        IERC20(usdc).approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(5_000e6);
        vm.stopPrank();

        _open(d, bytes32("EUR/USD"), one[0].id, 100e6, 200);
        _open(d, bytes32("EUR/USD"), one[0].id, 50e6, 200);
        _close(d, bytes32("EUR/USD"), one[0].id, 100e6, 200);

        PerpEngine.Trade memory future = _order(bytes32("EUR/USD"), 50e6, 200, false, 0);
        future.issuedAt = block.timestamp + 3;
        bytes memory futureSig = _sign(d, future);
        vm.prank(operator);
        vm.expectRevert(bytes4(keccak256("PerpError_Expired()")));
        d.engine.openOrUpdatePosition(future, futureSig);

        vm.warp(FIXTURE_SEC + 10);
        PerpEngine.Trade memory late = _order(bytes32("EUR/USD"), 50e6, 200, false, 0);
        bytes memory lateSig = _sign(d, late);
        vm.prank(operator);
        vm.expectRevert(bytes4(keccak256("PerpError_StalePrice()")));
        d.engine.openOrUpdatePosition(late, lateSig);
    }

    function _price(IStork live, bytes32 id) internal view returns (uint256) {
        return uint256(uint192(live.getTemporalNumericValueV1(id).quantizedValue)) / 1e10;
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

    function _open(Deployer.Deployment memory d, bytes32 pair, bytes32, uint256 margin, uint256 lev) internal {
        uint256 px = _price(d.publisher.stork(), _feed(pair));
        PerpEngine.Trade memory t = _order(pair, margin, lev, false, 0);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _close(Deployer.Deployment memory d, bytes32 pair, bytes32, uint256, uint256) internal {
        uint256 px = _price(d.publisher.stork(), _feed(pair));
        PerpEngine.Trade memory t = _order(pair, 0, 0, true, 10_000);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _feed(bytes32 pair) internal view returns (bytes32) {
        Markets.Market[19] memory markets = Markets.all();
        for (uint256 i = 0; i < markets.length; i++) {
            if (markets[i].pair == pair) return markets[i].storkId;
        }
        revert("pair");
    }
}

contract AcceptSafe {
    function accept(address target, bytes calldata data) external {
        (bool ok, bytes memory err) = target.call(data);
        if (!ok) assembly { revert(add(err, 32), mload(err)) }
    }
}
