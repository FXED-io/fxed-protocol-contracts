// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// Owner-confirmed caps (23 Nov 2026). bytes32 is the ASCII pair id, right-padded,
/// the same encoding the backend sends (`symToBytes32`).
library OfficialLeverage {
    uint256 internal constant FX_METALS = 200;
    uint256 internal constant CRYPTO = 50;
    uint256 internal constant EQUITIES = 20;

    function cap(bytes32 pair) internal pure returns (uint256) {
        if (
            pair == bytes32("EUR/USD") || pair == bytes32("GBP/USD") || pair == bytes32("USD/JPY") ||
            pair == bytes32("USD/CHF") || pair == bytes32("AUD/USD") || pair == bytes32("USD/CAD") ||
            pair == bytes32("NZD/USD") || pair == bytes32("XAU/USD") || pair == bytes32("XAG/USD")
        ) return FX_METALS;
        if (pair == bytes32("BTC/USD") || pair == bytes32("ETH/USD")) return CRYPTO;
        if (
            pair == bytes32("NVDA/USD") || pair == bytes32("TSLA/USD") || pair == bytes32("AAPL/USD") ||
            pair == bytes32("SPY/USD") || pair == bytes32("QQQ/USD") || pair == bytes32("COIN/USD") ||
            pair == bytes32("SPCX/USD") || pair == bytes32("ANT/USD")
        ) return EQUITIES;
        return 0;
    }
}
