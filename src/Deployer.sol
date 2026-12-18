// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vault} from "./Vault.sol";
import {PerpEngine} from "./PerpEngine.sol";
import {PerpTradeModule} from "./PerpTradeModule.sol";
import {PositionStorage} from "./PositionStorage.sol";
import {FeeManager} from "./FeeManager.sol";
import {StorkPublisher} from "./StorkPublisher.sol";
import {DelegateRegistry} from "./DelegateRegistry.sol";
import {FxTimelock} from "./FxTimelock.sol";
import {Markets} from "./Markets.sol";
import {OfficialLeverage} from "./OfficialLeverage.sol";

error DeployError_ZeroAddress();
error DeployError_SameRole();
error DeployError_Delay();
error DeployError_Create();
error DeployError_Wiring();
error DeployError_Launcher();
error DeployError_Hash();
error DeployError_Aborted();

/// @notice Throwaway deploy contract. The script passes each child's creation code in
///         calldata. This contract CREATEs them and wires them, so its runtime does not
///         embed Vault, PerpEngine, or the trade module.
/// @dev One call to `deploy` does the whole system. Arbitrum's sequencer rejects a
///      transaction larger than 95,000 bytes, and the engine creation code alone is
///      about 43 KB, so `DeployFresh` uses `begin` then `finish` instead. The gas EOA
///      is only `launcher`: it may call those two functions and `abort`, and is never an owner,
///      operator, keeper, guardian, writer, or the insurance or protocol recipient. Between the two transactions this
///      contract owns the children. It has no other admin entry point. `launcher`,
///      `expectedSafe`, and `expectedGuardian` are fixed in the constructor, so a
///      third party cannot front-run `begin`. The vault is created paused and is
///      unpaused only in `finish`, after the engine is wired. `abort` hands the
///      children to the timelocks and leaves the vault paused. `finish` reverts
///      unless the engine creation code matches the hash committed in `begin`.
contract Deployer {
    address public constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address public constant STORK = 0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62;

    uint256 public constant OWNER_MIN_DELAY = 3 days;
    uint256 public constant CRITICAL_DELAY = 14 days;
    /// @notice Matches the engine's net-exposure cap (80% of NAV) so the two checks agree.
    uint16 public constant MARKET_NET_BPS = 8_000;
    uint16 public constant MARKET_SIDE_BPS = 8_000;

    struct Deployment {
        Vault vault;
        PositionStorage store;
        FeeManager fees;
        PerpEngine engine;
        PerpTradeModule module;
        StorkPublisher publisher;
        FxTimelock timelock;
        FxTimelock criticalTimelock;
        DelegateRegistry delegates;
    }

    /// @notice Creation code only. Constructor arguments are appended here.
    struct InitCode {
        bytes timelock;
        bytes delegates;
        bytes fees;
        bytes store;
        bytes vault;
        bytes engine;
        bytes publisher;
    }

    struct Plan {
        address safe;
        address operator;
        address keeper;
        address guardian;
        address quote;
        address storkOracle;
        address insurance;
        address protocol;
        uint256 ownerDelay;
        bytes32 engineCodeHash;
        bytes32 timelockCodeHash;
        bytes32 delegatesCodeHash;
        bytes32 feesCodeHash;
        bytes32 storeCodeHash;
        bytes32 vaultCodeHash;
        bytes32 publisherCodeHash;
        address timelock;
        address criticalTimelock;
        address delegates;
        address fees;
        address store;
        address vault;
        address publisher;
        address engine;
    }

    /// @notice Gas EOA allowed to call begin, finish, deploy, and abort. Not an admin of any child.
    address public immutable launcher;
    /// @notice Main Safe. `begin` and `deploy` revert if the argument differs.
    address public immutable expectedSafe;
    /// @notice Pause Safe. `begin` and `deploy` revert if the argument differs.
    address public immutable expectedGuardian;

    function coreVault() external view returns (address) {
        return _plan.vault;
    }

    /// @notice Addresses created by `begin`. `engine` stays zero until `finish`.
    function children()
        external
        view
        returns (
            address timelock,
            address criticalTimelock,
            address delegates,
            address fees,
            address store,
            address vault,
            address publisher,
            address engine
        )
    {
        Plan storage p = _plan;
        return (p.timelock, p.criticalTimelock, p.delegates, p.fees, p.store, p.vault, p.publisher, p.engine);
    }

    /// @notice keccak256 of the creation codes committed by `begin` or `deploy`.
    function codeHashes()
        external
        view
        returns (
            bytes32 timelock,
            bytes32 delegates,
            bytes32 fees,
            bytes32 store,
            bytes32 vault,
            bytes32 publisher,
            bytes32 engine
        )
    {
        Plan storage p = _plan;
        return (p.timelockCodeHash, p.delegatesCodeHash, p.feesCodeHash, p.storeCodeHash, p.vaultCodeHash, p.publisherCodeHash, p.engineCodeHash);
    }

    constructor(address launcher_, address safe_, address guardian_) {
        if (launcher_ == address(0) || safe_ == address(0) || guardian_ == address(0)) revert DeployError_ZeroAddress();
        if (launcher_ == safe_ || launcher_ == guardian_ || safe_ == guardian_) revert DeployError_SameRole();
        launcher = launcher_;
        expectedSafe = safe_;
        expectedGuardian = guardian_;
    }

    bool public spawned;
    bool public finished;
    bool public aborted;
    Plan private _plan;

    /// @notice One transaction. Used by tests. `DeployFresh` uses `begin` and `finish`.
    function deploy(
        address safe,
        address operator,
        address keeper,
        address guardian,
        uint256 ownerDelay,
        address quote,
        address storkOracle,
        address insurance,
        address protocol,
        InitCode calldata code
    ) external returns (Deployment memory d) {
        if (msg.sender != launcher) revert DeployError_Launcher();
        if (code.engine.length == 0) revert DeployError_Create();
        _open(safe, operator, keeper, guardian, ownerDelay, quote, storkOracle, insurance, protocol, keccak256(code.engine));
        _spawnCore(code);
        d = _spawnEngineAndWire(code.engine);
        finished = true;
    }

    /// @notice First transaction. Creates every child except the engine and commits
    ///         `keccak256` of the engine creation code that `finish` must use.
    ///         `code.engine` must be empty so this calldata stays under the sequencer cap.
    function begin(
        address safe,
        address operator,
        address keeper,
        address guardian,
        uint256 ownerDelay,
        address quote,
        address storkOracle,
        address insurance,
        address protocol,
        bytes32 engineCodeHash,
        InitCode calldata code
    ) external {
        if (msg.sender != launcher) revert DeployError_Launcher();
        if (code.engine.length != 0) revert DeployError_Create();
        if (engineCodeHash == bytes32(0)) revert DeployError_Hash();
        _open(safe, operator, keeper, guardian, ownerDelay, quote, storkOracle, insurance, protocol, engineCodeHash);
        _spawnCore(code);
    }

    /// @notice Second transaction. Only `launcher` can call it, and only with the
    ///         creation code committed in `begin`. Then this contract has no role.
    function finish(bytes calldata engineCode) external returns (Deployment memory d) {
        if (msg.sender != launcher || !spawned || finished || aborted) revert DeployError_Launcher();
        if (keccak256(engineCode) != _plan.engineCodeHash) revert DeployError_Hash();
        d = _spawnEngineAndWire(engineCode);
        finished = true;
    }

    /// @notice Launcher only. Gives the children to the timelocks and leaves the vault paused.
    ///         No engine is deployed. The launcher is not an owner afterwards.
    function abort() external {
        if (msg.sender != launcher || !spawned || finished || aborted) revert DeployError_Launcher();
        aborted = true;
        Plan storage p = _plan;
        Vault vault = Vault(p.vault);
        if (!vault.paused()) vault.pause();
        FeeManager fees = FeeManager(p.fees);
        StorkPublisher publisher = StorkPublisher(p.publisher);
        DelegateRegistry delegates = DelegateRegistry(p.delegates);
        PositionStorage store = PositionStorage(p.store);
        FxTimelock timelock = FxTimelock(payable(p.timelock));
        FxTimelock critical = FxTimelock(payable(p.criticalTimelock));
        address lock = address(timelock);
        vault.transferOwnership(lock);
        fees.transferOwnership(lock);
        publisher.transferOwnership(lock);
        delegates.transferOwnership(lock);
        store.proposeOwner(address(critical));
        timelock.acceptOwnership(address(vault));
        timelock.acceptOwnership(address(fees));
        timelock.acceptOwnership(address(publisher));
        timelock.acceptOwnership(address(delegates));
        critical.acceptOwnership(address(store));
        vault.proposeCriticalAdmin(address(critical));
        critical.acceptCriticalAdmin(address(vault));
        if (
            vault.owner() != lock || fees.owner() != lock || publisher.owner() != lock || delegates.owner() != lock
                || store.owner() != address(critical) || vault.criticalAdmin() != address(critical) || !vault.paused()
                || vault.guardian() != expectedGuardian || timelock.safe() != expectedSafe || critical.safe() != expectedSafe
        ) revert DeployError_Wiring();
        if (vault.owner() == launcher || vault.owner() == address(this)) revert DeployError_Aborted();
    }

    function _open(
        address safe,
        address operator,
        address keeper,
        address guardian,
        uint256 ownerDelay,
        address quote,
        address storkOracle,
        address insurance,
        address protocol,
        bytes32 engineCodeHash
    ) private {
        if (msg.sender != launcher || spawned || aborted) revert DeployError_Launcher();
        if (safe != expectedSafe || guardian != expectedGuardian) revert DeployError_Launcher();
        if (
            operator == address(0) || quote == address(0) || storkOracle == address(0) || insurance == address(0)
                || protocol == address(0)
        ) revert DeployError_ZeroAddress();
        if (ownerDelay < OWNER_MIN_DELAY) revert DeployError_Delay();
        if (safe == operator || safe == keeper || operator == keeper || operator == guardian || keeper == guardian) {
            revert DeployError_SameRole();
        }
        if (launcher == operator || launcher == keeper || launcher == insurance || launcher == protocol) {
            revert DeployError_SameRole();
        }
        // Every chain: the quote token and Stork must already be deployed. Arbitrum One
        // is pinned to native USDC and the official Stork. Other chains pass their own.
        if (quote.code.length == 0 || storkOracle.code.length == 0) revert DeployError_ZeroAddress();
        if (block.chainid == 42161 && (quote != USDC || storkOracle != STORK)) revert DeployError_ZeroAddress();
        _plan.safe = safe;
        _plan.operator = operator;
        _plan.keeper = keeper;
        _plan.guardian = guardian;
        _plan.quote = quote;
        _plan.storkOracle = storkOracle;
        _plan.insurance = insurance;
        _plan.protocol = protocol;
        _plan.ownerDelay = ownerDelay;
        _plan.engineCodeHash = engineCodeHash;
    }

    function _spawnCore(InitCode calldata code) private {
        Plan storage p = _plan;
        p.timelock = _create(bytes.concat(code.timelock, abi.encode(p.safe, p.ownerDelay)));
        p.criticalTimelock = _create(bytes.concat(code.timelock, abi.encode(p.safe, CRITICAL_DELAY)));
        p.delegates = _create(bytes.concat(code.delegates, abi.encode(address(this))));
        p.fees = _create(bytes.concat(code.fees, abi.encode(address(this))));
        p.store = _create(bytes.concat(code.store, abi.encode(address(this))));
        p.vault = _create(
            bytes.concat(code.vault, abi.encode(IERC20(p.quote), p.guardian, p.insurance, p.protocol, CRITICAL_DELAY))
        );
        p.publisher = _create(bytes.concat(code.publisher, abi.encode(address(this), p.storkOracle, p.operator, p.keeper)));
        p.timelockCodeHash = keccak256(code.timelock);
        p.delegatesCodeHash = keccak256(code.delegates);
        p.feesCodeHash = keccak256(code.fees);
        p.storeCodeHash = keccak256(code.store);
        p.vaultCodeHash = keccak256(code.vault);
        p.publisherCodeHash = keccak256(code.publisher);
        // Deposits and new margin stay closed until finish wires the engine and unpauses.
        Vault(p.vault).pause();
        spawned = true;
    }

    function _spawnEngineAndWire(bytes calldata engineCode) private returns (Deployment memory d) {
        Plan storage p = _plan;
        d.timelock = FxTimelock(payable(p.timelock));
        d.criticalTimelock = FxTimelock(payable(p.criticalTimelock));
        d.delegates = DelegateRegistry(p.delegates);
        d.fees = FeeManager(p.fees);
        d.store = PositionStorage(p.store);
        d.vault = Vault(p.vault);
        d.publisher = StorkPublisher(p.publisher);
        d.engine = PerpEngine(
            p.engine = _create(
                bytes.concat(
                    engineCode,
                    abi.encode(
                        p.vault,
                        p.store,
                        p.fees,
                        uint256(10e6),
                        uint256(200),
                        uint256(1500),
                        uint256(10),
                        uint256(3000),
                        p.operator,
                        p.storkOracle,
                        uint256(100),
                        uint256(60),
                        uint256(50)
                    )
                )
            )
        );
        d.module = PerpTradeModule(d.engine.tradeModule());
        d.delegates.setEngine(address(d.engine));
        d.engine.setDelegateRegistry(address(d.delegates));

        d.store.setWriter(address(d.engine), true);
        d.engine.addLiquidator(p.keeper);
        d.engine.setGuardian(p.guardian);
        d.engine.setGlobalRisk(5_000_000e6, 8_000, 9_000, 5);

        // This contract is the temporary owner, and only until this function returns.
        // No USDC has been deposited. The gas EOA is `launcher`, not the owner.
        d.vault.setOperator(p.operator);
        d.vault.setPerpEngine(address(d.engine));
        d.vault.setOpenPnlSource(address(d.engine));

        Markets.Market[19] memory markets = Markets.all();
        for (uint256 i = 0; i < markets.length; i++) {
            d.engine.setPair(markets[i].pair, true);
            d.engine.setPairLeverageCap(markets[i].pair, markets[i].cap);
            d.engine.setStorkFeed(markets[i].pair, markets[i].storkId);
            d.engine.setPairRisk(markets[i].pair, 25_000_000e6, 25_000_000e6, 25_000_000e6, 0);
            // One step must stay inside the distance to liquidation at the class max leverage
            // (15% maintenance: about 42 bps at 200x, 170 bps at 50x, 425 bps at 20x).
            uint256 jumpBps = 400;
            if (markets[i].cap == OfficialLeverage.FX_METALS) jumpBps = 40;
            else if (markets[i].cap == OfficialLeverage.CRYPTO) jumpBps = 150;
            d.engine.setPairJump(markets[i].pair, jumpBps);
            d.vault.setMarketCap(markets[i].pair, true, MARKET_NET_BPS, MARKET_SIDE_BPS);
        }

        address lock = address(d.timelock);
        d.vault.unpause();
        d.vault.transferOwnership(lock);
        d.fees.transferOwnership(lock);
        d.engine.transferOwnership(lock);
        d.publisher.transferOwnership(lock);
        d.delegates.transferOwnership(lock);
        // A storage writer can rewrite size and entry. That role sits with the 14-day timelock,
        // next to setPositionStorage on the engine.
        d.store.proposeOwner(address(d.criticalTimelock));
        d.timelock.acceptOwnership(address(d.vault));
        d.timelock.acceptOwnership(address(d.fees));
        d.timelock.acceptOwnership(address(d.engine));
        d.timelock.acceptOwnership(address(d.publisher));
        d.timelock.acceptOwnership(address(d.delegates));
        d.criticalTimelock.acceptOwnership(address(d.store));

        d.vault.proposeCriticalAdmin(address(d.criticalTimelock));
        d.criticalTimelock.acceptCriticalAdmin(address(d.vault));
        d.engine.proposeCriticalAdmin(address(d.criticalTimelock));
        d.criticalTimelock.acceptCriticalAdmin(address(d.engine));

        if (
            d.engine.owner() != lock || d.vault.owner() != lock || d.fees.owner() != lock
                || d.publisher.owner() != lock || d.delegates.owner() != lock
                || d.store.owner() != address(d.criticalTimelock) || d.engine.criticalAdmin() != address(d.criticalTimelock)
                || d.vault.criticalAdmin() != address(d.criticalTimelock) || d.engine.guardian() != p.guardian
                || d.vault.guardian() != p.guardian || d.engine.operator() != p.operator
                || address(d.engine.tradeModule()) != address(d.module) || d.timelock.safe() != p.safe
                || d.criticalTimelock.safe() != p.safe || d.vault.perpEngine() != address(d.engine)
                || address(d.vault.openPnlSource()) != address(d.engine) || d.vault.paused()
        ) revert DeployError_Wiring();
        if (d.engine.owner() == launcher || d.vault.owner() == address(this) || d.store.writers(address(this))) {
            revert DeployError_Wiring();
        }
    }

    function _create(bytes memory initCode) private returns (address addr) {
        if (initCode.length == 0) revert DeployError_Create();
        assembly ("memory-safe") {
            addr := create(0, add(initCode, 0x20), mload(initCode))
        }
        if (addr == address(0)) revert DeployError_Create();
    }
}
