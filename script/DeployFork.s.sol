// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import "../src/Deployer.sol";
import "../src/DelegateRegistry.sol";
import "../src/FeeManager.sol";
import "../src/FxTimelock.sol";
import "../src/PerpEngine.sol";
import "../src/PositionStorage.sol";
import "../src/StorkPublisher.sol";
import "../src/Vault.sol";
import "./SystemDeploy.sol";

/// The live Stork deployment returns NotFound for the EURUSD asset id.
/// This stub returns one fresh price for every id so the engine can fill on the fork.
contract ForkStork {
    struct TemporalNumericValue {
        uint64 timestampNs;
        int192 quantizedValue;
    }

    function getTemporalNumericValueV1(bytes32) external view returns (TemporalNumericValue memory value) {
        value.timestampNs = uint64(block.timestamp * 1_000_000_000);
        value.quantizedValue = 1.089e18;
    }
}

/// Local anvil fork only. The shell script refuses to call this unless the
/// RPC is 127.0.0.1. The key is an anvil throwaway, never a production key.
/// begin then finish. On chain 42161 the Deployer accepts only the official
/// Stork address. That contract has no fresh FX print. The script deploys a
/// one-price stub and logs it. The local e2e copies that code onto the official
/// address with anvil_setCode. A real deploy does not.
contract DeployFork is Script {
    // Same values as Deployer.USDC and Deployer.STORK. Those constants are not
    // visible to a script, and begin checks them on chain id 42161.
    address internal constant NATIVE_USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant OFFICIAL_STORK = 0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62;

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_KEY");
        address operator = vm.envAddress("OPERATOR_ADDRESS");
        address keeper = vm.envAddress("KEEPER_ADDRESS");
        address safe = vm.envAddress("SAFE_ADDRESS");
        address guardian = vm.envAddress("GUARDIAN_ADDRESS");
        address launcher = vm.addr(pk);
        bytes memory engineCode = type(PerpEngine).creationCode;
        vm.startBroadcast(pk);
        ForkStork stub = new ForkStork();
        Deployer dep = new Deployer(launcher, safe, guardian);
        Deployer.InitCode memory code = Deployer.InitCode({
            timelock: type(FxTimelock).creationCode,
            delegates: type(DelegateRegistry).creationCode,
            fees: type(FeeManager).creationCode,
            store: type(PositionStorage).creationCode,
            vault: type(Vault).creationCode,
            engine: engineCode,
            publisher: type(StorkPublisher).creationCode
        });
        SystemDeploy.begin(
            dep, safe, operator, keeper, guardian, 3 days,
            NATIVE_USDC, OFFICIAL_STORK, safe, safe, code
        );
        Deployer.Deployment memory d = SystemDeploy.finish(dep, engineCode);
        vm.stopBroadcast();
        console2.log("FXED_ENGINE", address(d.engine));
        console2.log("FXED_VAULT", address(d.vault));
        console2.log("FXED_STORE", address(d.store));
        console2.log("FXED_FEES", address(d.fees));
        console2.log("FXED_ORACLE", address(d.publisher));
        console2.log("FXED_REGISTRY", address(d.delegates));
        console2.log("FXED_STORK", OFFICIAL_STORK);
        console2.log("FXED_STORK_STUB", address(stub));
    }
}
