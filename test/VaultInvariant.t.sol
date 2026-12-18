// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/PerpEngine.sol";
import "../src/Vault.sol";
import "../src/FxTimelock.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract InvUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract InvStork is IStork {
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

/// Stateful checks. The default profile is short. `FOUNDRY_PROFILE=deep` raises runs and depth.
contract VaultInvariant is Test {
    InvHandler handler;

    function setUp() public {
        vm.warp(1_700_000_000);
        InvUsdc usdc = new InvUsdc();
        InvStork stork = new InvStork();
        address operator = makeAddr("operator");
        address safe = makeAddr("safe");
        address guardian = makeAddr("guardian");
        Deployer.Deployment memory d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), 
            safe, operator, makeAddr("keeper"), guardian, 3 days, address(usdc), address(stork), guardian, safe
        );
        handler = new InvHandler(usdc, stork, d, operator, safe, guardian);
        handler.seed();
        targetContract(address(handler));
        bytes4[] memory sels = new bytes4[](8);
        sels[0] = InvHandler.openPosition.selector;
        sels[1] = InvHandler.closePosition.selector;
        sels[2] = InvHandler.partialClose.selector;
        sels[3] = InvHandler.liquidatePosition.selector;
        sels[4] = InvHandler.donate.selector;
        sels[5] = InvHandler.lpFlow.selector;
        sels[6] = InvHandler.claimQueued.selector;
        sels[7] = InvHandler.pauseRoundtrip.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: sels}));
    }

    function invariant_usdcIsConserved() public view {
        assertEq(handler.outstanding(), handler.minted());
    }

    function invariant_vaultCoversHardLiabilities() public view {
        assertTrue(handler.vault().isSolvent());
        uint256 bal = handler.usdc().balanceOf(address(handler.vault()));
        uint256 hard = handler.vault().totalMarginLiability() + handler.vault().accruedProtocolFees()
            + handler.vault().insuranceBalance();
        assertLe(hard, bal);
    }

    function invariant_bucketsMatchTheBalance() public view {
        Vault vault = handler.vault();
        uint256 bal = handler.usdc().balanceOf(address(vault));
        uint256 hard = vault.totalMarginLiability() + vault.accruedProtocolFees() + vault.insuranceBalance();
        uint256 cash = bal > hard ? bal - hard : 0;
        uint256 queued = vault.queuedPayoutTotal();
        assertEq(vault.realizedNav(), cash > queued ? cash - queued : 0);
    }

    /// Claims we could pay right now, plus hard liabilities, fit in the USDC balance.
    function invariant_claimsAndQueueFitInUsdc() public view {
        assertTrue(handler.promisesFit());
    }

    function invariant_flatBookHasZeroOpenInterest() public view {
        if (handler.opens() != 0) return;
        assertEq(handler.engine().totalExposure(), 0);
        assertEq(handler.vault().totalGrossOI(), 0);
        assertEq(handler.engine().reservedPayout(), 0);
        assertEq(handler.vault().payoutReserve(), 0);
        Markets.Market[19] memory markets = Markets.all();
        uint8[4] memory ids = [0, 7, 9, 14];
        for (uint256 i = 0; i < ids.length; i++) {
            (uint256 lo, uint256 sh) = handler.engine().getOpenInterest(markets[ids[i]].pair);
            assertEq(lo, 0);
            assertEq(sh, 0);
        }
    }

    function invariant_sharePriceIsNotZero() public view {
        if (handler.vault().totalSupply() == 0) return;
        assertGt(handler.vault().convertToShares(1e6), 0);
    }

    function invariant_donationDoesNotSteal() public view {
        assertFalse(handler.donationManipulated());
    }

    function invariant_liquidationIsNotRicherThanClose() public view {
        assertFalse(handler.liqRicher());
    }

    function invariant_signedCloseSettles() public view {
        assertFalse(handler.unexpectedCloseRevert());
    }

    /// A reserve increase must fit in NAV. A later mark can drop NAV below an existing reserve.
    function invariant_newReserveFitsInNav() public view {
        assertFalse(handler.reserveBrokeNav());
        assertEq(handler.vault().payoutReserve(), handler.engine().reservedPayout());
    }

    function invariant_queueClaimWorksWhenCashCoversIt() public view {
        assertFalse(handler.queueStuck());
    }

    function invariant_guardianCannotUnpause() public view {
        assertFalse(handler.guardianUnpaused());
    }

    function invariant_openSlotsMatchTheBook() public view {
        assertTrue(handler.slotsMatchBook());
    }
}

contract InvHandler is Test {
    struct Slot {
        address trader;
        uint256 key;
        bytes32 pair;
        bytes32 feed;
        bool isLong;
        bool open;
    }

    InvUsdc public usdc;
    InvStork stork;
    Vault public vault;
    PerpEngine public engine;
    FxTimelock timelock;
    address operator;
    address keeper;
    address safe;
    address guardian;
    address public lp;
    address[4] public traders;
    uint256[4] public keys;
    Slot[8] public slots;
    uint256[4] public nonces;
    uint256 public minted;
    uint256 public opens;
    uint256 public scheduleNonce;
    bool public donationManipulated;
    bool public liqRicher;
    bool public unexpectedCloseRevert;
    bool public reserveBrokeNav;
    bool public queueStuck;
    bool public guardianUnpaused;
    uint256 public lastReserve;

    constructor(
        InvUsdc _usdc,
        InvStork _stork,
        Deployer.Deployment memory d,
        address _operator,
        address _safe,
        address _guardian
    ) {
        usdc = _usdc;
        stork = _stork;
        vault = d.vault;
        engine = d.engine;
        timelock = d.timelock;
        operator = _operator;
        keeper = address(uint160(uint256(keccak256("keeper"))));
        safe = _safe;
        guardian = _guardian;
        lp = makeAddr("lp");
        keys[0] = 0xA11CE;
        keys[1] = 0xB0B;
        keys[2] = 0xC0C;
        keys[3] = 0xD0D;
        for (uint256 i = 0; i < 4; i++) traders[i] = vm.addr(keys[i]);
        // The operator is a liquidator. The deployer's keeper address is not visible here.
        keeper = _operator;
    }

    function seed() external {
        _mintTo(lp, 2_000_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(2_000_000e6, lp);
        vm.stopPrank();
        for (uint256 i = 0; i < 4; i++) {
            _mintTo(traders[i], 200_000e6);
            vm.startPrank(traders[i]);
            usdc.approve(address(vault), type(uint256).max);
            vault.depositMargin(200_000e6);
            vm.stopPrank();
            nonces[i] = 1;
        }
        lastReserve = vault.payoutReserve();
        _noteReserve();
    }

    function openPosition(uint256 traderId, uint256 marketId, uint256 margin, uint256 lev, bool isLong) external {
        traderId = bound(traderId, 0, 3);
        marketId = bound(marketId, 0, 3);
        margin = bound(margin, 10e6, 25e6);
        (bytes32 pair, bytes32 feed, uint256 cap) = _market(marketId);
        lev = bound(lev, 1, cap);
        uint256 slotId = _freeSlot(traders[traderId], pair, isLong);
        if (slotId == type(uint256).max) return;
        uint256 before = vault.payoutReserve();
        try this.extOpen(traderId, pair, feed, isLong, margin, lev) {
            slots[slotId] = Slot(traders[traderId], keys[traderId], pair, feed, isLong, true);
            opens += 1;
            if (vault.payoutReserve() > vault.totalAssets() && vault.payoutReserve() > before) reserveBrokeNav = true;
        } catch {}
        _noteReserve();
    }

    function closePosition(uint256 slotId, uint256 moveBps, bool gap) external {
        slotId = bound(slotId, 0, 7);
        if (!slots[slotId].open) return;
        moveBps = bound(moveBps, 0, 8_000);
        int192 px = _price(slotId, moveBps, gap);
        try this.extClose(slotId, px, 10_000) {
            slots[slotId].open = false;
            if (opens > 0) opens -= 1;
        } catch {
            unexpectedCloseRevert = true;
        }
        _noteReserve();
    }

    function partialClose(uint256 slotId, uint256 frac) external {
        slotId = bound(slotId, 0, 7);
        if (!slots[slotId].open) return;
        frac = bound(frac, 1, 9_000);
        int192 px = _price(slotId, 100, false);
        try this.extClose(slotId, px, frac) {} catch {
            // A fraction that rounds to 0 or to the whole size is rejected. That is not a stuck close.
        }
        _noteReserve();
    }

    function liquidatePosition(uint256 slotId, uint256 moveBps) external {
        slotId = bound(slotId, 0, 7);
        if (!slots[slotId].open) return;
        moveBps = bound(moveBps, 50, 9_000);
        int192 px = _price(slotId, moveBps, moveBps > 3_000);
        uint256 snap = vm.snapshotState();
        bool closed;
        bool closeFailed;
        uint256 closedFree;
        try this.extClose(slotId, px, 10_000) {
            closed = true;
            closedFree = _avail(slots[slotId].trader);
        } catch {
            closeFailed = true;
        }
        vm.revertToState(snap);
        if (closeFailed) unexpectedCloseRevert = true;
        try this.extLiq(slotId, px) {
            if (closed && _avail(slots[slotId].trader) > closedFree) liqRicher = true;
            slots[slotId].open = false;
            if (opens > 0) opens -= 1;
        } catch {}
        _noteReserve();
    }

    function donate(uint256 amount) external {
        amount = bound(amount, 1, 50_000e6);
        if (usdc.balanceOf(lp) < amount || vault.balanceOf(lp) == 0) return;
        uint256 donorBefore = vault.convertToAssets(vault.balanceOf(lp));
        address other = traders[0];
        uint256 otherShares = vault.balanceOf(other);
        uint256 otherBefore = otherShares == 0 ? 0 : vault.convertToAssets(otherShares);
        vm.prank(lp);
        usdc.transfer(address(vault), amount);
        uint256 donorAfter = vault.convertToAssets(vault.balanceOf(lp));
        if (donorAfter > donorBefore + amount + 1) donationManipulated = true;
        if (otherShares != 0) {
            uint256 otherAfter = vault.convertToAssets(vault.balanceOf(other));
            if (otherAfter + 1 < otherBefore) donationManipulated = true;
        }
    }

    function lpFlow(uint256 shareBps) external {
        shareBps = bound(shareBps, 1, 2_000);
        if (block.timestamp < vault.unlockTime(lp)) {
            vm.warp(vault.unlockTime(lp) + 1);
            _refresh();
        }
        uint256 shares = vault.balanceOf(lp) * shareBps / 10_000;
        if (shares == 0) return;
        vm.prank(lp);
        try vault.requestRedeem(shares, lp, lp) returns (uint256 id) {
            vm.warp(block.timestamp + 3 days + 1);
            _refresh();
            vm.prank(lp);
            try vault.claim(id) {} catch {}
        } catch {}
        _noteReserve();
    }

    function claimQueued(uint256) external {
        uint256 n = vault.payoutCount();
        uint256 room = _room();
        for (uint256 i = 0; i < n && i < 8; i++) {
            Vault.Payout memory p = vault.getPayout(i);
            if (!p.open || p.amount > room) continue;
            vm.prank(p.user);
            try vault.claimPayout(i) {
                room = _room();
            } catch {
                queueStuck = true;
            }
        }
    }

    function pauseRoundtrip() external {
        if (!engine.opensPaused()) {
            vm.prank(guardian);
            engine.pauseOpens();
        }
        if (!vault.paused()) {
            vm.prank(guardian);
            vault.pause();
        }
        vm.prank(guardian);
        try engine.unpauseOpens() {
            guardianUnpaused = true;
        } catch {}
        vm.prank(guardian);
        try vault.unpause() {
            guardianUnpaused = true;
        } catch {}
        _timelock(address(engine), abi.encodeWithSelector(PerpEngine.unpauseOpens.selector));
        _timelock(address(vault), abi.encodeWithSelector(Vault.unpause.selector));
        _refresh();
    }

    function extOpen(uint256 traderId, bytes32 pair, bytes32 feed, bool isLong, uint256 margin, uint256 lev) external {
        _align(pair, 1.2e8);
        stork.set(feed, 1.2e18);
        PerpEngine.Trade memory t = _order(traderId, pair, isLong, false, margin, lev, 0);
        bytes memory sig = _sign(traderId, t);
        vm.prank(operator);
        engine.openOrUpdatePosition(t, sig);
    }

    function extClose(uint256 slotId, int192 px, uint256 frac) external {
        Slot memory s = slots[slotId];
        _align(s.pair, uint256(uint192(px)) / 1e10);
        stork.set(s.feed, px);
        PerpEngine.Trade memory t = _order(_traderIndex(s.trader), s.pair, s.isLong, true, 0, 0, frac);
        bytes memory sig = _sign(_traderIndex(s.trader), t);
        vm.prank(operator);
        engine.openOrUpdatePosition(t, sig);
    }

    function extLiq(uint256 slotId, int192 px) external {
        _align(slots[slotId].pair, uint256(uint192(px)) / 1e10);
        stork.set(slots[slotId].feed, px);
        vm.prank(keeper);
        engine.liquidate(slots[slotId].trader, slots[slotId].pair, slots[slotId].isLong);
    }

    function promisesFit() external view returns (bool) {
        uint256 bal = usdc.balanceOf(address(vault));
        uint256 hard = vault.totalMarginLiability() + vault.accruedProtocolFees() + vault.insuranceBalance();
        if (hard > bal) return false;
        uint256 cash = bal - hard;
        uint256 queued = vault.queuedPayoutTotal();
        uint256 fundedQueue = queued > cash ? cash : queued;
        uint256 redeems = _liveRedeems();
        uint256 afterQueue = cash - fundedQueue;
        uint256 fundedRedeems = redeems > afterQueue ? afterQueue : redeems;
        return hard + fundedQueue + fundedRedeems <= bal;
    }

    function outstanding() external view returns (uint256 sum) {
        sum = usdc.balanceOf(address(vault)) + usdc.balanceOf(lp) + usdc.balanceOf(safe) + usdc.balanceOf(guardian)
            + usdc.balanceOf(address(this));
        for (uint256 i = 0; i < 4; i++) sum += usdc.balanceOf(traders[i]);
    }

    function slotsMatchBook() external view returns (bool) {
        bytes32[4] memory ids;
        uint256 n;
        for (uint256 i = 0; i < 8; i++) {
            if (!slots[i].open) continue;
            bool seen;
            for (uint256 j = 0; j < n; j++) {
                if (ids[j] == slots[i].pair) seen = true;
            }
            if (!seen) ids[n++] = slots[i].pair;
        }
        for (uint256 p = 0; p < n; p++) {
            uint256 longSize;
            uint256 shortSize;
            for (uint256 i = 0; i < 8; i++) {
                if (!slots[i].open || slots[i].pair != ids[p]) continue;
                (uint256 size,,,,,,) = engine.posStorage().getPosition(slots[i].trader, slots[i].pair, slots[i].isLong);
                if (slots[i].isLong) longSize += size;
                else shortSize += size;
            }
            (uint256 bLong, uint256 bShort,,,,,,,,,) = engine.book(ids[p]);
            if (bLong != longSize || bShort != shortSize) return false;
        }
        return true;
    }

    function _liveRedeems() internal view returns (uint256 owed) {
        uint256 n = vault.requestCount();
        uint256 cap = n > 8 ? n - 8 : 0;
        for (uint256 i = cap; i < n; i++) {
            Vault.Request memory r = vault.getRequest(i);
            if (!r.open) continue;
            uint256 nowAssets = vault.convertToAssets(r.shares);
            uint256 pay = nowAssets < r.assetsAtRequest ? nowAssets : r.assetsAtRequest;
            owed += pay;
        }
    }

    function _room() internal view returns (uint256) {
        uint256 bal = usdc.balanceOf(address(vault));
        uint256 hard = vault.totalMarginLiability() + vault.accruedProtocolFees() + vault.insuranceBalance();
        if (bal <= hard) return 0;
        uint256 cash = bal - hard;
        return cash > vault.payoutReserve() ? cash - vault.payoutReserve() : 0;
    }

    function _noteReserve() internal {
        uint256 r = vault.payoutReserve();
        if (r > lastReserve && r > vault.totalAssets()) reserveBrokeNav = true;
        lastReserve = r;
    }

    function _market(uint256 id) internal pure returns (bytes32 pair, bytes32 feed, uint256 cap) {
        Markets.Market[19] memory markets = Markets.all();
        uint256 idx = id == 0 ? 0 : id == 1 ? 7 : id == 2 ? 9 : 14;
        pair = markets[idx].pair;
        feed = markets[idx].storkId;
        cap = markets[idx].cap;
    }

    function _freeSlot(address trader, bytes32 pair, bool isLong) internal view returns (uint256) {
        for (uint256 i = 0; i < 8; i++) {
            if (slots[i].open && slots[i].trader == trader && slots[i].pair == pair && slots[i].isLong == isLong) {
                return type(uint256).max;
            }
        }
        for (uint256 i = 0; i < 8; i++) if (!slots[i].open) return i;
        return type(uint256).max;
    }

    function _price(uint256 slotId, uint256 moveBps, bool gap) internal view returns (int192) {
        (uint256 size, uint256 entry,,,,,) = engine.posStorage().getPosition(slots[slotId].trader, slots[slotId].pair, slots[slotId].isLong);
        if (size == 0 || entry == 0) return int192(uint192(1.2e8)) * 1e10;
        uint256 bps = gap ? 5_000 : (10_000 > moveBps ? 10_000 - moveBps : 1);
        if (!slots[slotId].isLong && !gap) bps = 10_000 + moveBps;
        if (!slots[slotId].isLong && gap) bps = 15_000;
        return int192(uint192(entry * bps / 10_000)) * 1e10;
    }

    function _order(uint256 traderId, bytes32 pair, bool isLong, bool isClose, uint256 margin, uint256 lev, uint256 frac)
        internal
        returns (PerpEngine.Trade memory t)
    {
        t.trader = traders[traderId];
        t.pair = pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = isLong;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = nonces[traderId]++;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = (isLong != isClose) ? type(uint256).max : 1;
    }

    function _sign(uint256 traderId, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(keys[traderId], engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }

    function _traderIndex(address trader) internal view returns (uint256) {
        for (uint256 i = 0; i < 4; i++) if (traders[i] == trader) return i;
        return 0;
    }

    function _avail(address trader) internal view returns (uint256 avail) {
        (avail,) = vault.marginBalances(trader);
    }

    function _mintTo(address to, uint256 amount) internal {
        usdc.mint(to, amount);
        minted += amount;
    }

    function _align(bytes32 pair, uint256 mid) internal {
        uint256 wait = engine.jumpDelay(pair, mid);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
    }

    function _refresh() internal {
        Markets.Market[19] memory markets = Markets.all();
        uint8[4] memory ids = [0, 7, 9, 14];
        for (uint256 i = 0; i < 4; i++) stork.set(markets[ids[i]].storkId, 1.2e18);
    }

    function _timelock(address target, bytes memory data) internal {
        bytes32 salt = keccak256(abi.encodePacked("inv", scheduleNonce++));
        vm.prank(safe);
        timelock.schedule(target, 0, data, bytes32(0), salt, 3 days);
        vm.warp(block.timestamp + 3 days);
        _refresh();
        vm.prank(safe);
        timelock.execute(target, 0, data, bytes32(0), salt);
    }
}
