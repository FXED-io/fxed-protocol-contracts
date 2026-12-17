// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {FxTimelock} from "../src/FxTimelock.sol";
import {DelegateRegistry} from "../src/DelegateRegistry.sol";
import {FeeManager} from "../src/FeeManager.sol";
import {PositionStorage} from "../src/PositionStorage.sol";
import {Vault} from "../src/Vault.sol";
import {PerpEngine} from "../src/PerpEngine.sol";
import {PerpTradeModule} from "../src/PerpTradeModule.sol";
import {StorkPublisher} from "../src/StorkPublisher.sol";
import {Deployer} from "../src/Deployer.sol";

/// @notice Compares compiler bytecode with contracts/deploy/expected-hashes.json.
///         Creation hashes are what `Deployer` receives. Runtime hashes are
///         `type(C).runtimeCode` (immutables still zero). Deployed extcodehash
///         matches the runtime hash only for contracts without immutables.
library BytecodeLock {
    Vm private constant VM = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));
    string internal constant FILE = "deploy/expected-hashes.json";

    error BytecodeLock_Mismatch(string kind, string name, bytes32 expected, bytes32 actual);

    function assertPinned() internal view {
        string memory json = VM.readFile(FILE);
        _creation(json, "FxTimelock", type(FxTimelock).creationCode);
        _creation(json, "DelegateRegistry", type(DelegateRegistry).creationCode);
        _creation(json, "FeeManager", type(FeeManager).creationCode);
        _creation(json, "PositionStorage", type(PositionStorage).creationCode);
        _creation(json, "Vault", type(Vault).creationCode);
        _creation(json, "PerpEngine", type(PerpEngine).creationCode);
        _creation(json, "PerpTradeModule", type(PerpTradeModule).creationCode);
        _creation(json, "StorkPublisher", type(StorkPublisher).creationCode);
        _creation(json, "Deployer", type(Deployer).creationCode);
        // Runtime hashes live in the same file and are checked by
        // script/bytecode-hashes.py. type(C).runtimeCode is unavailable here
        // for contracts that contain immutables.
    }

    function _creation(string memory json, string memory name, bytes memory code) private view {
        _eq(json, "creation", name, code);
    }

    function _eq(string memory json, string memory kind, string memory name, bytes memory code) private view {
        bytes32 expected = VM.parseJsonBytes32(json, string.concat(".", kind, ".", name));
        bytes32 actual = keccak256(code);
        if (expected != actual) revert BytecodeLock_Mismatch(kind, name, expected, actual);
    }
}
