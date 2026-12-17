// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/Deployer.sol";
import {SystemDeploy} from "../script/SystemDeploy.sol";
import {PerpEngine} from "../src/PerpEngine.sol";
import {FxTimelock} from "../src/FxTimelock.sol";
import {DelegateRegistry} from "../src/DelegateRegistry.sol";
import {FeeManager} from "../src/FeeManager.sol";
import {PositionStorage} from "../src/PositionStorage.sol";
import {Vault} from "../src/Vault.sol";
import {StorkPublisher} from "../src/StorkPublisher.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";

contract SplitQuote is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}
    function decimals() public pure override returns (uint8) { return 6; }
    function mint(address to, uint256 amount) external { _mint(to, amount); }
}

contract SplitStork {}

/// The production path is two transactions. The gas EOA is only `launcher`.
contract SplitDeployTest is Test {
    function test_twoTransactionsNeverGiveTheEoaAdmin() public {
        SplitQuote usdc = new SplitQuote();
        address stork = address(new SplitStork());
        address safe = makeAddr("safe");
        address guardian = makeAddr("guardian");
        address operator = makeAddr("operator");
        address keeper = makeAddr("keeper");
        address gas = makeAddr("gas");
        vm.prank(gas);
        Deployer deployer = new Deployer(gas, safe, guardian);
        Deployer.InitCode memory code = _code();
        code.engine = type(PerpEngine).creationCode;

        vm.prank(gas);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, address(usdc), stork, safe, safe, code);

        assertEq(deployer.launcher(), gas);
        assertTrue(deployer.spawned());
        assertFalse(deployer.finished());
        Vault vault = Vault(deployer.coreVault());
        assertEq(vault.owner(), address(deployer));
        vm.expectRevert();
        vm.prank(gas);
        vault.setOperator(gas);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DeployError_Launcher.selector);
        deployer.finish(type(PerpEngine).creationCode);

        vm.prank(gas);
        vm.expectRevert(DeployError_Hash.selector);
        deployer.finish(hex"01");

        vm.prank(gas);
        Deployer.Deployment memory d = deployer.finish(type(PerpEngine).creationCode);
        assertTrue(deployer.finished());
        assertEq(d.engine.owner(), address(d.timelock));
        assertEq(d.vault.owner(), address(d.timelock));
        assertEq(d.engine.criticalAdmin(), address(d.criticalTimelock));
        assertEq(d.vault.guardian(), guardian);
        assertEq(deployer.launcher(), gas);
        vm.prank(gas);
        vm.expectRevert();
        d.engine.setParams(10e6, 200, 1500, 10, 3000);
        vm.prank(address(deployer));
        vm.expectRevert();
        d.engine.setParams(10e6, 200, 1500, 10, 3000);
        assertFalse(d.vault.paused());
        assertTrue(d.vault.owner() != gas && d.vault.owner() != address(deployer));
        assertTrue(d.vault.criticalAdmin() != gas && d.engine.owner() != gas);
    }

    function test_strangerCannotBeginOrFinish() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address operator = makeAddr("operator");
        address keeper = makeAddr("keeper");
        address quote = address(new SplitQuote());
        address stork = address(new SplitStork());
        address stranger = makeAddr("stranger");
        address otherSafe = makeAddr("other-safe");
        vm.prank(stranger);
        vm.expectRevert(DeployError_Launcher.selector);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, quote, stork, safe, safe, code);
        vm.prank(gas);
        vm.expectRevert(DeployError_Launcher.selector);
        SystemDeploy.begin(deployer, otherSafe, operator, keeper, guardian, 3 days, quote, stork, safe, safe, code);
    }

    function test_depositsRevertBetweenBeginAndFinish() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        SplitQuote usdc = new SplitQuote();
        address stork = address(new SplitStork());
        vm.prank(gas);
        SystemDeploy.begin(deployer, safe, makeAddr("operator"), makeAddr("keeper"), guardian, 3 days, address(usdc), stork, safe, safe, code);
        Vault vault = Vault(deployer.coreVault());
        assertTrue(vault.paused());
        address lp = makeAddr("lp");
        usdc.mint(lp, 100e6);
        vm.startPrank(lp);
        usdc.approve(address(vault), type(uint256).max);
        // ERC-4626 checks maxDeposit, which is 0 while paused, before _deposit.
        vm.expectRevert();
        vault.deposit(100e6, lp);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vault.depositMargin(100e6);
        vm.stopPrank();

        (bytes32 timelock, bytes32 delegates, bytes32 fees, bytes32 store, bytes32 vaultHash, bytes32 publisher, bytes32 engine) =
            deployer.codeHashes();
        assertEq(timelock, keccak256(type(FxTimelock).creationCode));
        assertEq(delegates, keccak256(type(DelegateRegistry).creationCode));
        assertEq(fees, keccak256(type(FeeManager).creationCode));
        assertEq(store, keccak256(type(PositionStorage).creationCode));
        assertEq(vaultHash, keccak256(type(Vault).creationCode));
        assertEq(publisher, keccak256(type(StorkPublisher).creationCode));
        assertEq(engine, keccak256(type(PerpEngine).creationCode));

        code.engine = type(PerpEngine).creationCode;
        vm.prank(gas);
        deployer.finish(code.engine);
        assertFalse(vault.paused());
        vm.prank(lp);
        vault.deposit(100e6, lp);
        assertGt(vault.balanceOf(lp), 0);
    }

    function test_abortHandsChildrenToTheTimelocksAndLeavesNoEoaRole() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address operator = makeAddr("operator");
        address keeper = makeAddr("keeper");
        address quote = address(new SplitQuote());
        address stork = address(new SplitStork());
        vm.prank(gas);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, quote, stork, safe, safe, code);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(DeployError_Launcher.selector);
        deployer.abort();

        vm.prank(gas);
        deployer.abort();
        assertTrue(deployer.aborted());
        (
            address timelock,
            address critical,
            address delegates,
            address fees,
            address store,
            address vaultAddr,
            address publisher,
            address engine
        ) = deployer.children();
        Vault vault = Vault(vaultAddr);
        assertTrue(vault.paused());
        assertEq(engine, address(0));
        assertEq(vault.owner(), timelock);
        assertEq(FeeManager(fees).owner(), timelock);
        assertEq(StorkPublisher(publisher).owner(), timelock);
        assertEq(DelegateRegistry(delegates).owner(), timelock);
        assertEq(PositionStorage(store).owner(), critical);
        assertEq(vault.criticalAdmin(), critical);
        assertEq(vault.guardian(), guardian);
        assertEq(FxTimelock(payable(timelock)).safe(), safe);
        assertEq(FxTimelock(payable(critical)).safe(), safe);
        assertTrue(timelock != gas && critical != gas && timelock != address(deployer));
        vm.prank(gas);
        vm.expectRevert();
        vault.unpause();
        vm.prank(address(deployer));
        vm.expectRevert();
        vault.unpause();
        vm.prank(gas);
        vm.expectRevert(DeployError_Launcher.selector);
        deployer.finish(type(PerpEngine).creationCode);
    }

    function test_launcherCannotBeInsuranceOrProtocol() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address operator = makeAddr("operator");
        address keeper = makeAddr("keeper");
        address quote = address(new SplitQuote());
        address stork = address(new SplitStork());
        vm.prank(gas);
        vm.expectRevert(DeployError_SameRole.selector);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, quote, stork, gas, safe, code);
        vm.prank(gas);
        vm.expectRevert(DeployError_SameRole.selector);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, quote, stork, safe, gas, code);
    }

    function test_mainnetPinsMatchDeployerConstants() public {
        (Deployer deployer,,,,) = _ready();
        assertEq(deployer.USDC(), 0xaf88d065e77c8cC2239327C5EDb3A432268e5831);
        assertEq(deployer.STORK(), 0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62);
    }

    function test_quoteWithoutCodeReverts() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address stork = address(new SplitStork());
        vm.prank(gas);
        vm.expectRevert(DeployError_ZeroAddress.selector);
        SystemDeploy.begin(
            deployer, safe, makeAddr("operator"), makeAddr("keeper"), guardian, 3 days, makeAddr("bare-quote"), stork, safe, safe, code
        );
    }

    function test_arbitrumOneStorkMustBeOfficial() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address usdc = deployer.USDC();
        vm.etch(usdc, hex"6001");
        address stork = address(new SplitStork());
        address operator = makeAddr("operator");
        address keeper = makeAddr("keeper");
        vm.chainId(42161);
        vm.prank(gas);
        vm.expectRevert(DeployError_ZeroAddress.selector);
        SystemDeploy.begin(deployer, safe, operator, keeper, guardian, 3 days, usdc, stork, safe, safe, code);
    }

    function test_arbitrumOneQuoteMustBeNativeUsdc() public {
        (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas) = _ready();
        code.engine = type(PerpEngine).creationCode;
        address quote = address(new SplitQuote());
        address stork = address(new SplitStork());
        vm.chainId(42161);
        vm.prank(gas);
        vm.expectRevert(DeployError_ZeroAddress.selector);
        SystemDeploy.begin(
            deployer, safe, makeAddr("operator"), makeAddr("keeper"), guardian, 3 days, quote, stork, safe, safe, code
        );
    }

    function _ready()
        internal
        returns (Deployer deployer, Deployer.InitCode memory code, address safe, address guardian, address gas)
    {
        safe = makeAddr("safe");
        guardian = makeAddr("guardian");
        gas = makeAddr("gas");
        vm.prank(gas);
        deployer = new Deployer(gas, safe, guardian);
        code = _code();
    }

    function _code() internal pure returns (Deployer.InitCode memory code) {
        code.timelock = type(FxTimelock).creationCode;
        code.delegates = type(DelegateRegistry).creationCode;
        code.fees = type(FeeManager).creationCode;
        code.store = type(PositionStorage).creationCode;
        code.vault = type(Vault).creationCode;
        code.publisher = type(StorkPublisher).creationCode;
    }
}
