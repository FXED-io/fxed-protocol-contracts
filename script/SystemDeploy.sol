// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Deployer} from "../src/Deployer.sol";
import {FxTimelock} from "../src/FxTimelock.sol";
import {DelegateRegistry} from "../src/DelegateRegistry.sol";
import {FeeManager} from "../src/FeeManager.sol";
import {PositionStorage} from "../src/PositionStorage.sol";
import {Vault} from "../src/Vault.sol";
import {PerpEngine} from "../src/PerpEngine.sol";
import {StorkPublisher} from "../src/StorkPublisher.sol";

/// @notice Builds each child's creation code for `Deployer.deploy`. The code lives in the
///         caller (the forge script or a test), not in the Deployer's runtime.
library SystemDeploy {
    function fresh(
        Deployer deployer,
        address safe,
        address operator,
        address keeper,
        address guardian,
        uint256 delay,
        address quote,
        address stork,
        address insurance,
        address protocol
    ) internal returns (Deployer.Deployment memory) {
        return deployer.deploy(
            safe,
            operator,
            keeper,
            guardian,
            delay,
            quote,
            stork,
            insurance,
            protocol,
            Deployer.InitCode({
                timelock: type(FxTimelock).creationCode,
                delegates: type(DelegateRegistry).creationCode,
                fees: type(FeeManager).creationCode,
                store: type(PositionStorage).creationCode,
                vault: type(Vault).creationCode,
                engine: type(PerpEngine).creationCode,
                publisher: type(StorkPublisher).creationCode
            })
        );
    }

    /// @notice First broadcast. Drops the engine creation code so the calldata
    ///         stays under the sequencer cap, and commits its hash.
    function begin(
        Deployer deployer,
        address safe,
        address operator,
        address keeper,
        address guardian,
        uint256 delay,
        address quote,
        address stork,
        address insurance,
        address protocol,
        Deployer.InitCode memory code
    ) internal {
        bytes32 engineHash = keccak256(code.engine);
        code.engine = "";
        deployer.begin(
            safe,
            operator,
            keeper,
            guardian,
            delay,
            quote,
            stork,
            insurance,
            protocol,
            engineHash,
            code
        );
    }

    function finish(Deployer deployer, bytes memory engineCode) internal returns (Deployer.Deployment memory) {
        return deployer.finish(engineCode);
    }
}
