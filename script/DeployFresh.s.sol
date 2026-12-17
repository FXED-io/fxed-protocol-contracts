// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import {Deployer} from "../src/Deployer.sol";
import {SystemDeploy} from "./SystemDeploy.sol";
import {BytecodeLock} from "./BytecodeLock.sol";
import {FxTimelock} from "../src/FxTimelock.sol";
import {DelegateRegistry} from "../src/DelegateRegistry.sol";
import {FeeManager} from "../src/FeeManager.sol";
import {PositionStorage} from "../src/PositionStorage.sol";
import {Vault} from "../src/Vault.sol";
import {PerpEngine} from "../src/PerpEngine.sol";
import {StorkPublisher} from "../src/StorkPublisher.sol";

/// Fresh system deploy. Each contract is created from its own init code, passed into
/// a tiny Deployer that only wires and checks roles. The broadcasting EOA pays gas and
/// is never an owner, operator, keeper, guardian, or writer. Ownership is accepted by
/// the timelock inside the second transaction. The Safe schedules and executes later changes.
/// See contracts/docs/redeploy-runbook.md.
///
/// Do not pass --broadcast until SAFE_ADDRESS and GUARDIAN_SAFE are real
/// and OPERATOR_ADDRESS / KEEPER_ADDRESS are the new keys. GUARDIAN_SAFE is a
/// second Safe. It is not the main Safe. Protocol fees and insurance both
/// withdraw to the main Safe, through the timelock. This script reads no
/// private key. Foundry uses the key you pass on the CLI only if you choose
/// to broadcast, and that key must be the throwaway gas EOA.
contract DeployFresh is Script {
    /// Same values as `Deployer.USDC` and `Deployer.STORK`. The type-level constants
    /// are not visible to this script, so they are repeated here. `begin` checks the
    /// contract constants on chain id 42161.
    address internal constant NATIVE_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant OFFICIAL_STORK = 0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62;

    function run() external {
        // Both addresses are required. Foundry reverts when either variable is unset.
        address safe = vm.envAddress("SAFE_ADDRESS");
        address guardian = vm.envAddress("GUARDIAN_SAFE");
        if (safe == address(0)) revert("set SAFE_ADDRESS to the FXED Safe");
        if (guardian == address(0)) revert("set GUARDIAN_SAFE");
        if (guardian == safe) revert("GUARDIAN_SAFE must be a different Safe from SAFE_ADDRESS");
        address operator = vm.envAddress("OPERATOR_ADDRESS");
        address keeper = vm.envAddress("KEEPER_ADDRESS");
        uint256 delay = vm.envOr("TIMELOCK_DELAY", uint256(3 days));
        if (delay < 3 days) revert("TIMELOCK_DELAY must be at least 3 days");
        // One treasury: the main Safe receives both protocol fees and insurance withdrawals.
        address insurance = safe;
        address protocol = safe;
        // Revert before any transaction if the compiler output is not the pinned build.
        BytecodeLock.assertPinned();
        bytes memory engineCode = type(PerpEngine).creationCode;
        Deployer.InitCode memory code = Deployer.InitCode({
            timelock: type(FxTimelock).creationCode,
            delegates: type(DelegateRegistry).creationCode,
            fees: type(FeeManager).creationCode,
            store: type(PositionStorage).creationCode,
            vault: type(Vault).creationCode,
            engine: engineCode,
            publisher: type(StorkPublisher).creationCode
        });
        address quote;
        address stork;
        if (block.chainid == 42161) {
            // Unset means the official contracts. A different value reverts.
            quote = vm.envOr("QUOTE_TOKEN", NATIVE_USDC);
            stork = vm.envOr("STORK_ADDRESS", OFFICIAL_STORK);
            if (quote != NATIVE_USDC) revert("QUOTE_TOKEN must be native USDC on Arbitrum One");
            if (stork != OFFICIAL_STORK) revert("STORK_ADDRESS must be the official Stork on Arbitrum One");
        } else {
            quote = vm.envAddress("QUOTE_TOKEN");
            stork = vm.envAddress("STORK_ADDRESS");
            if (quote == address(0) || stork == address(0)) revert("set QUOTE_TOKEN and STORK_ADDRESS");
        }
        vm.startBroadcast();
        // The engine creation code is only in finish. The gas EOA is `launcher`.
        Deployer dep = new Deployer(msg.sender, safe, guardian);
        SystemDeploy.begin(dep, safe, operator, keeper, guardian, delay, quote, stork, insurance, protocol, code);
        SystemDeploy.finish(dep, engineCode);
        vm.stopBroadcast();
    }
}
