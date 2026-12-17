// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import "../src/PerpEngine.sol";

/// Prints the deploy shape. It never calls vm.startBroadcast and it never
/// reads a private key. Do not add a broadcast. The owner deploys from a
/// fresh EOA with `forge script` only after reviewing contracts/docs.
contract DeployEngine is Script {
    function run() external pure {
        // Constructor, in order:
        // vault, positionStorage, feeManager,
        // minMargin, maxLeverage, liquidationThresholdBps, feeBps, protocolShareBps,
        // operator, stork, maxDeviationBps, maxStaleness, maxSpreadBps
        //
        // The legacy Oracle is not part of this deploy. Trades read Stork.
        // Previous deployment, not the live one. The live map is
        // contracts/deployments/arbitrum-one.json. This script does not deploy.
        //   vault            0xf01737A20468b8e05990dCC1CfCF16AE3efa2979 (previous)
        //   positionStorage  0x84e8a3Db7ff8A4a5A4f8CfC142b203EA62180F35 (previous)
        //   feeManager       0x02F49ca022fC6B6b945540a7B5f5124C28647eCe (previous)
        //   stork            0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62
        // Suggested bounds: deviation 100 bps, staleness 60 seconds (max 5 minutes), spread 50 bps.
        // minMargin / fee / threshold are copied from the live engine by
        // contracts/script/readState.mjs. Nothing here sends a transaction.
    }
}
