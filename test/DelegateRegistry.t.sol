// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngine.sol";
import "../src/DelegateRegistry.sol";
import "../src/Vault.sol";
import "./Engine.t.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract TinyUsdc is ERC20 {
    constructor() ERC20("USDC", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract DelegateRegistryTest is Test {
    uint256 constant OWNER_KEY = 0xA11CE;
    uint256 constant BOT_KEY = 0xB07;
    PerpEngine engine;
    DelegateRegistry registry;
    MockVault vault;
    MockStork stork;
    address owner;
    address bot;
    bytes32 pair = bytes32("EUR/USD");
    uint256 nextNonce = 1;

    function setUp() public {
        vm.warp(1_700_000_000);
        owner = vm.addr(OWNER_KEY);
        bot = vm.addr(BOT_KEY);
        vault = new MockVault();
        stork = new MockStork();
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        registry = new DelegateRegistry(address(this));
        engine = new PerpEngine(
            address(vault), address(new MockStorage()), address(new MockFees()),
            10e6, 200, 1500, 10, 3000, address(this), address(stork), 100, 60, 50
        );
        registry.setEngine(address(engine));
        engine.setDelegateRegistry(address(registry));
        engine.setPair(pair, true);
        engine.setJumpBound(40, 10 minutes);
        engine.setPairLeverageCap(pair, 200);
        engine.setStorkFeed(pair, bytes32("EURUSD"));
        vault.credit(owner, 5_000e6);
        bytes32[] memory markets = new bytes32[](1);
        markets[0] = pair;
        vm.prank(owner);
        registry.setDelegate(bot, 20, 100e6, 2_000e6, markets, block.timestamp + 7 days);
    }

    function _trade(uint256 margin, uint256 lev, bool isClose) internal returns (PerpEngine.Trade memory t) {
        t.trader = owner;
        t.pair = pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = true;
        t.isClose = isClose;
        t.fractionBps = isClose ? 10_000 : 0;
        t.nonce = nextNonce++;
        t.deadline = block.timestamp + 1 hours;
        t.acceptablePrice = isClose ? 1 : type(uint256).max;
        t.issuedAt = block.timestamp;
    }

    function _sign(uint256 key, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function test_delegateOpensWithinLimitsAndOwnerStillSigns() public {
        PerpEngine.Trade memory t = _trade(50e6, 10, false);
        engine.openOrUpdatePosition(t, _sign(BOT_KEY, t));
        (,,,,, bool active,) = MockStorage(address(engine.posStorage())).getPosition(owner, pair, true);
        assertTrue(active);
        assertEq(engine.positionDelegate(owner, pair, true), bot);
        (uint256 maxLev,,,,, bool on) = registry.limits(owner, bot);
        assertEq(maxLev, 20);
        assertTrue(on);
        assertEq(registry.delegatesOf(owner).length, 1);

        PerpEngine.Trade memory own = _trade(50e6, 10, true);
        engine.openOrUpdatePosition(own, _sign(OWNER_KEY, own));
    }

    function test_rejectsOverLimitMarketExpiryAndRevoke() public {
        PerpEngine.Trade memory high = _trade(50e6, 21, false);
        bytes memory highSig = _sign(BOT_KEY, high);
        vm.expectRevert(DelegateError_Leverage.selector);
        engine.openOrUpdatePosition(high, highSig);

        PerpEngine.Trade memory big = _trade(150e6, 10, false);
        bytes memory bigSig = _sign(BOT_KEY, big);
        vm.expectRevert(DelegateError_Margin.selector);
        engine.openOrUpdatePosition(big, bigSig);

        PerpEngine.Trade memory other = _trade(50e6, 10, false);
        other.pair = bytes32("BTC/USD");
        engine.setPair(other.pair, true);
        engine.setPairLeverageCap(other.pair, 50);
        engine.setStorkFeed(other.pair, bytes32("BTC"));
        bytes memory otherSig = _sign(BOT_KEY, other);
        vm.expectRevert(DelegateError_Market.selector);
        engine.openOrUpdatePosition(other, otherSig);

        vm.warp(block.timestamp + 8 days);
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        PerpEngine.Trade memory late = _trade(50e6, 10, false);
        bytes memory lateSig = _sign(BOT_KEY, late);
        vm.expectRevert(DelegateError_Inactive.selector);
        engine.openOrUpdatePosition(late, lateSig);

        vm.warp(1_700_000_000);
        stork.set(1e18, uint64(block.timestamp * 1_000_000_000));
        vm.prank(owner);
        registry.revokeDelegate(bot);
        PerpEngine.Trade memory gone = _trade(50e6, 10, false);
        bytes memory goneSig = _sign(BOT_KEY, gone);
        vm.expectRevert(DelegateError_Inactive.selector);
        engine.openOrUpdatePosition(gone, goneSig);
    }

    function test_closeAllowedAfterLimitsShrink() public {
        PerpEngine.Trade memory t = _trade(50e6, 10, false);
        engine.openOrUpdatePosition(t, _sign(BOT_KEY, t));
        bytes32[] memory markets = new bytes32[](1);
        markets[0] = pair;
        vm.prank(owner);
        registry.setDelegate(bot, 1, 1e6, 1e6, markets, block.timestamp + 1 days);
        PerpEngine.Trade memory closeOrder = _trade(0, 0, true);
        engine.openOrUpdatePosition(closeOrder, _sign(BOT_KEY, closeOrder));
        (,,,,, bool active,) = MockStorage(address(engine.posStorage())).getPosition(owner, pair, true);
        assertFalse(active);
    }

    function test_permitReplayAndBotCannotAuthorizeOrWithdraw() public {
        bytes32[] memory markets = new bytes32[](1);
        markets[0] = pair;
        DelegateRegistry.Permit memory permit;
        permit.trader = owner;
        permit.bot = bot;
        permit.maxLeverage = 10;
        permit.maxMarginPerOrder = 10e6;
        permit.maxOpenNotional = 100e6;
        permit.markets = markets;
        permit.expiry = block.timestamp + 1 days;
        permit.nonce = 7;
        permit.deadline = block.timestamp + 1 hours;
        permit.action = registry.ACTION_SET();
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(OWNER_KEY, registry.hashPermit(permit));
        bytes memory sig = abi.encodePacked(r, s, v);
        registry.submitPermit(permit, sig);
        vm.expectRevert(DelegateError_NonceUsed.selector);
        registry.submitPermit(permit, sig);

        (v, r, s) = vm.sign(BOT_KEY, registry.hashPermit(permit));
        permit.nonce = 8;
        vm.expectRevert(DelegateError_BadSignature.selector);
        registry.submitPermit(permit, abi.encodePacked(r, s, v));

        TinyUsdc usdc = new TinyUsdc();
        Vault real = new Vault(usdc, address(this), address(this), address(this), 14 days);
        usdc.mint(owner, 100e6);
        vm.prank(owner);
        usdc.approve(address(real), type(uint256).max);
        vm.prank(owner);
        real.depositMargin(100e6);
        vm.prank(bot);
        vm.expectRevert();
        real.withdrawMargin(1e6);

        vm.prank(bot);
        vm.expectRevert(DelegateError_NotStricter.selector);
        registry.setDelegate(makeAddr("other"), 500, 1e6, 1e6, markets, block.timestamp + 1 days);
        assertEq(registry.delegatesOf(owner).length, 1);
    }

    function testFuzz_openRespectsLeverageCap(uint256 lev) public {
        lev = bound(lev, 1, 200);
        uint256 snap = vm.snapshot();
        PerpEngine.Trade memory t = _trade(10e6, lev, false);
        bytes memory sig = _sign(BOT_KEY, t);
        if (lev > 20) {
            vm.expectRevert(DelegateError_Leverage.selector);
            engine.openOrUpdatePosition(t, sig);
        } else {
            engine.openOrUpdatePosition(t, sig);
            assertEq(engine.positionDelegate(owner, pair, true), bot);
        }
        vm.revertTo(snap);
    }
}
