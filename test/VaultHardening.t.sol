// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import "../src/Vault.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

contract Quote is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract VaultHardeningTest is Test {
    uint256 constant KEY = 0xA11CE;
    Quote usdc;
    Vault vault;
    address engine;
    address insurance;
    address lp = makeAddr("lp");
    address trader;

    function setUp() public {
        vm.warp(1_700_000_000);
        trader = vm.addr(KEY);
        usdc = new Quote();
        insurance = makeAddr("guardian");
        address safe = makeAddr("safe");
        Deployer deployer = new Deployer(address(this), safe, insurance);
        Deployer.Deployment memory d = SystemDeploy.fresh(deployer, 
            safe, makeAddr("operator"), makeAddr("keeper"), insurance,
            3 days, address(usdc), address(new TestStork()), insurance, safe
        );
        vault = d.vault;
        engine = address(d.engine);
    }

    function test_insurancePaysAShortfallBeforeAClaimIsQueued() public {
        usdc.mint(lp, 1_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000e6, lp);
        vm.stopPrank();
        usdc.mint(trader, 2_000e6);
        vm.startPrank(trader);
        usdc.approve(address(vault), type(uint256).max);
        vault.depositMargin(2_000e6);
        vm.stopPrank();
        vm.prank(engine);
        vault.collectFeeFromAvailable(trader, 1_000e6);
        assertEq(vault.insuranceBalance(), 100e6);
        assertEq(usdc.balanceOf(insurance), 0, "insurance stays in the vault");
        // LP cash can cover 100. Insurance is the backstop, not the first payer of an ordinary win.
        uint256 tvlBefore = vault.totalAssets();
        vm.prank(engine);
        vault.realizePnl(trader, int256(100e6));
        assertEq(vault.insuranceBalance(), 100e6);
        assertEq(vault.totalAssets(), tvlBefore - 100e6);

        // A win larger than LP cash draws insurance for the shortfall, then queues the rest.
        uint256 lpCash = vault.realizedNav();
        uint256 win = lpCash + vault.insuranceBalance() + 25e6;
        vm.prank(engine);
        vault.realizePnl(trader, int256(win));
        assertEq(vault.insuranceBalance(), 0);
        assertEq(vault.queuedPayoutTotal(), 25e6);
        assertEq(vault.payoutCount(), 1);
    }

    function test_donationDoesNotZeroTheNextDeposit() public {
        Vault plain = new Vault(usdc, address(this), address(this), address(this), 14 days);
        usdc.mint(address(this), 30_000e6);
        usdc.approve(address(plain), type(uint256).max);
        plain.deposit(1, address(this));
        usdc.transfer(address(plain), 10_000e6);
        vm.prank(lp);
        plain.setDepositorApproval(address(this), true);
        uint256 shares = plain.deposit(10_000e6, lp);
        assertGt(shares, 0);
        vm.warp(block.timestamp + 14 days);
        vm.prank(address(this));
        uint256 id = plain.requestRedeem(plain.balanceOf(address(this)), address(this), address(this));
        vm.warp(block.timestamp + 3 days);
        vm.prank(address(this));
        uint256 attackerAssets = plain.claim(id);
        assertLt(attackerAssets, 10_000e6);
    }

    function test_protocolFeesAndInsuranceAreNotInNav() public {
        usdc.mint(lp, 1_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000e6, lp);
        vm.stopPrank();
        usdc.mint(trader, 100e6);
        vm.startPrank(trader);
        usdc.approve(address(vault), type(uint256).max);
        vault.depositMargin(100e6);
        vm.stopPrank();
        uint256 nav = vault.totalAssets();
        vm.prank(engine);
        vault.collectFeeFromAvailable(trader, 100e6);
        assertEq(vault.totalAssets(), nav + 70e6);
        assertEq(vault.accruedProtocolFees(), 20e6);
        assertEq(vault.insuranceBalance(), 10e6);
    }

    function test_lockThenQueue() public {
        usdc.mint(lp, 5_000e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(5_000e6, lp);
        uint256 shares = vault.balanceOf(lp);
        vm.expectRevert();
        vault.requestRedeem(shares / 2, lp, lp);
        vm.warp(block.timestamp + 4 days + 1);
        uint256 id = vault.requestRedeem(shares / 2, lp, lp);
        vm.expectRevert();
        vault.claim(id);
        vm.warp(block.timestamp + 1 days);
        uint256 assets = vault.claim(id);
        vm.stopPrank();
        assertGt(assets, 0);
        assertEq(vault.requestCount(), 1);
        assertGt(vault.navPerShare(), 0);
        assertEq(vault.maxWithdraw(lp), 0);
    }
}

contract TestStork {
    function getTemporalNumericValueV1(bytes32) external pure returns (uint64, int192) {
        return (0, 0);
    }
}
