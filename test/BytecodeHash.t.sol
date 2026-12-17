// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import {BytecodeLock} from "../script/BytecodeLock.sol";

contract BytecodeHashTest is Test {
    function test_compilerOutputMatchesPinnedHashes() public view {
        BytecodeLock.assertPinned();
    }
}
