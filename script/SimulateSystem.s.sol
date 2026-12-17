// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import "forge-std/console2.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Deployer} from "../src/Deployer.sol";
import {SystemDeploy} from "./SystemDeploy.sol";
import {PerpEngine} from "../src/PerpEngine.sol";
import {Vault} from "../src/Vault.sol";
import {Markets} from "../src/Markets.sol";
import {IStork} from "../src/stork/IStork.sol";
import {StorkStructs} from "../src/stork/StorkStructs.sol";

/// Dry run of the v2 system. Do not pass --broadcast.
/// `forge script script/SimulateSystem.s.sol`
/// The assertions are the same story as test/E2ESimulation.t.sol.
contract SimulateSystem is Script {
    uint256 constant KEY = 0xA11CE;

    function run() external {
        vm.warp(1_700_000_000);
        MockUsdc usdc = new MockUsdc();
        MockStork stork = new MockStork();
        address safe = address(0xE8a7072397d8877511343B5AF17199dc266501Fa);
        address guardian = address(0x6A2D);
        address operator = address(0xA11CE0);
        address keeper = address(0xBEEF);
        address insurance = safe;
        address protocol = safe;
        Deployer.Deployment memory d = SystemDeploy.fresh(new Deployer(address(this), safe, guardian), 
            safe, operator, keeper, guardian, 3 days, address(usdc), address(stork), insurance, protocol
        );
        require(d.vault.owner() == address(d.timelock), "owner timelock");
        require(d.vault.criticalAdmin() == address(d.criticalTimelock), "critical timelock");
        require(d.criticalTimelock.minDelay() > d.vault.MAX_LOCK() + d.vault.QUEUE_DELAY_HIGH(), "lps can exit first");

        address lp = address(0x1A9);
        address trader = vm.addr(KEY);
        usdc.mint(lp, 1_000_000e6);
        vm.startPrank(lp);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.deposit(1_000_000e6, lp);
        vm.stopPrank();
        require(d.vault.balanceOf(d.vault.DEAD()) == d.vault.DEAD_SHARES(), "dead shares");

        usdc.mint(trader, 20_000e6);
        vm.startPrank(trader);
        usdc.approve(address(d.vault), type(uint256).max);
        d.vault.depositMargin(20_000e6);
        vm.stopPrank();

        Markets.Market memory eur = Markets.all()[0];
        Markets.Market memory btc = Markets.all()[9];
        Markets.Market memory nvda = Markets.all()[11];
        uint256 n = 1;
        _open(d, stork, operator, trader, eur, true, 500e6, 20, 1.1e18, n++);
        _open(d, stork, operator, trader, btc, false, 500e6, 10, 100_000e18, n++);
        _open(d, stork, operator, trader, nvda, true, 400e6, 5, 140e18, n++);
        _close(d, stork, operator, trader, eur, true, 5_000, 1.1e18, n++);
        _close(d, stork, operator, trader, btc, false, 10_000, 99_000e18, n++);
        _close(d, stork, operator, trader, nvda, true, 10_000, 136e18, n++);

        (uint256 size, uint256 entry, uint256 margin,,,,) = d.store.getPosition(trader, eur.pair, true);
        uint256 soft = uint256(int256(entry) + (int256(margin) * -9000 / 10_000) * 1e6 / int256(size));
        _align(d, eur.pair, soft);
        stork.set(eur.storkId, int192(uint192(soft)) * 1e10);
        vm.prank(keeper);
        d.engine.liquidate(trader, eur.pair, true);

        _open(d, stork, operator, trader, nvda, true, 300e6, 10, 140e18, n++);
        (, entry,,,,,) = d.store.getPosition(trader, nvda.pair, true);
        _align(d, nvda.pair, entry / 2);
        stork.set(nvda.storkId, int192(uint192(entry / 2)) * 1e10);
        uint256 ins = d.vault.insuranceBalance();
        uint256 prot = d.vault.accruedProtocolFees();
        vm.prank(keeper);
        d.engine.liquidate(trader, nvda.pair, true);
        require(d.vault.insuranceBalance() == ins, "gap loss is not an insurance fee");
        require(d.vault.accruedProtocolFees() == prot, "gap loss is not a protocol fee");
        require(d.engine.totalExposure() == 0 && d.vault.totalGrossOI() == 0, "flat book");

        vm.warp(block.timestamp + 4 days + 1);
        vm.startPrank(lp);
        uint256 id = d.vault.requestRedeem(d.vault.balanceOf(lp) / 5, lp, lp);
        vm.warp(block.timestamp + 1 days);
        uint256 paid = d.vault.claim(id);
        vm.stopPrank();
        require(paid > 0, "lp claim");

        uint256 fees = d.vault.accruedProtocolFees();
        require(fees > 0, "fees accrued");
        bytes memory data = abi.encodeWithSelector(Vault.withdrawProtocolFees.selector);
        vm.prank(safe);
        bytes32 op = d.timelock.schedule(address(d.vault), 0, data, bytes32(0), bytes32("fees"), 3 days);
        vm.warp(block.timestamp + 3 days);
        vm.prank(safe);
        d.timelock.execute(address(d.vault), 0, data, bytes32(0), bytes32("fees"));
        require(op != bytes32(0), "scheduled");
        require(usdc.balanceOf(safe) == fees, "safe received protocol fees only");
        require(d.vault.insuranceBalance() > 0, "insurance stayed in the vault");

        uint256 bal = usdc.balanceOf(address(d.vault));
        uint256 hard = d.vault.totalMarginLiability() + d.vault.accruedProtocolFees() + d.vault.insuranceBalance();
        require(bal >= hard, "solvent");
        uint256 cash = bal - hard;
        uint256 queued = d.vault.queuedPayoutTotal();
        require(d.vault.realizedNav() == (cash > queued ? cash - queued : 0), "nav");
        console2.log("simulation ok");
        console2.log("vault USDC", bal);
        console2.log("trader margin", d.vault.totalMarginLiability());
        console2.log("insurance", d.vault.insuranceBalance());
        console2.log("lp claim", paid);
    }

    function _align(Deployer.Deployment memory d, bytes32 pair, uint256 mid) internal {
        uint256 wait = d.engine.jumpDelay(pair, mid);
        if (wait != 0 && wait != type(uint256).max) vm.warp(block.timestamp + wait);
    }

    function _open(
        Deployer.Deployment memory d,
        MockStork stork,
        address operator,
        address trader,
        Markets.Market memory m,
        bool isLong,
        uint256 margin,
        uint256 lev,
        int192 px,
        uint256 nonce
    ) internal {
        stork.set(m.storkId, px);
        PerpEngine.Trade memory t = _order(trader, m.pair, isLong, false, margin, lev, 0, nonce);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _close(
        Deployer.Deployment memory d,
        MockStork stork,
        address operator,
        address trader,
        Markets.Market memory m,
        bool isLong,
        uint256 frac,
        int192 px,
        uint256 nonce
    ) internal {
        stork.set(m.storkId, px);
        PerpEngine.Trade memory t = _order(trader, m.pair, isLong, true, 0, 0, frac, nonce);
        bytes memory sig = _sign(d, t);
        vm.prank(operator);
        d.engine.openOrUpdatePosition(t, sig);
    }

    function _order(
        address trader,
        bytes32 pair,
        bool isLong,
        bool isClose,
        uint256 margin,
        uint256 lev,
        uint256 frac,
        uint256 nonce
    ) internal view returns (PerpEngine.Trade memory t) {
        t.trader = trader;
        t.pair = pair;
        t.margin = margin;
        t.leverage = lev;
        t.isLong = isLong;
        t.isClose = isClose;
        t.fractionBps = frac;
        t.nonce = nonce;
        t.deadline = block.timestamp + 1 hours;
        t.issuedAt = block.timestamp;
        t.acceptablePrice = (isLong != isClose) ? type(uint256).max : 1;
    }

    function _sign(Deployer.Deployment memory d, PerpEngine.Trade memory t) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(KEY, d.engine.hashTrade(t));
        return abi.encodePacked(r, s, v);
    }
}

contract MockUsdc is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract MockStork is IStork {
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
