// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {OfficialLeverage} from "./OfficialLeverage.sol";

/// The 19 official markets and the public Stork encoded_asset_id for each.
/// Caps: fx and metals 200, crypto 50, equities and indices 20.
library Markets {
    struct Market {
        bytes32 pair;
        bytes32 storkId;
        uint256 cap;
    }

    function all() internal pure returns (Market[19] memory m) {
        m[0] = Market(bytes32("EUR/USD"), 0x0730076c3c0f5da594eb635c5d5a22116233bdb2a9c2977279cc348b8b8ce917, OfficialLeverage.FX_METALS);
        m[1] = Market(bytes32("GBP/USD"), 0xd30842147b60fe333c2700bcae5eee6815b8529847955d19522858806bca8217, OfficialLeverage.FX_METALS);
        m[2] = Market(bytes32("USD/JPY"), 0x3d6c40e9d821c10e442cb3fc6cb1c589ffd8b906e734a1ab3b3f7d213ac395d6, OfficialLeverage.FX_METALS);
        m[3] = Market(bytes32("USD/CHF"), 0xd85af9ebd6fec6b317a7ac07f6d6455c4fc915cc8e1cfe19471faca002582907, OfficialLeverage.FX_METALS);
        m[4] = Market(bytes32("AUD/USD"), 0x5577fa17b1be8ae0f1517fe1864ea534d6992f3721000cdb6585b11e7046d5ec, OfficialLeverage.FX_METALS);
        m[5] = Market(bytes32("USD/CAD"), 0xa36f6cf3195abb4e93bf276660acee423f78878e6cfdbad0eab36e455afca97e, OfficialLeverage.FX_METALS);
        m[6] = Market(bytes32("NZD/USD"), 0x5c83ff2c5c301789d772187c9178d16ea59290f8db90b5ee5a640c330cdaf110, OfficialLeverage.FX_METALS);
        m[7] = Market(bytes32("XAU/USD"), 0xc3115c83d119881161234ddc44cd5b95ad7957e3b53fdf8582490bf085c02642, OfficialLeverage.FX_METALS);
        m[8] = Market(bytes32("XAG/USD"), 0xf7b9ccde762b27e0ef3a208f3613f82cb7fffc18646c6b6cecf036a943d53ec0, OfficialLeverage.FX_METALS);
        m[9] = Market(bytes32("BTC/USD"), 0x7404e3d104ea7841c3d9e6fd20adfe99b4ad586bc08d8f3bd3afef894cf184de, OfficialLeverage.CRYPTO);
        m[10] = Market(bytes32("ETH/USD"), 0x59102b37de83bdda9f38ac8254e596f0d9ac61d2035c07936675e87342817160, OfficialLeverage.CRYPTO);
        m[11] = Market(bytes32("NVDA/USD"), 0x330dedadc778267efdf9369690c6589819b18bc9453f48a8dd39bb471b43f707, OfficialLeverage.EQUITIES);
        m[12] = Market(bytes32("TSLA/USD"), 0x55b2de304b2cfec1ee419167fbeedd571caad94f0a06274a3f8979d95b699e3c, OfficialLeverage.EQUITIES);
        m[13] = Market(bytes32("AAPL/USD"), 0x319ced1b5cab064d81727bd77d4a1c64bbf86ca43e18c4c7a9c5e965b2ab2785, OfficialLeverage.EQUITIES);
        m[14] = Market(bytes32("SPY/USD"), 0xdf6e85f9466945c064322ad5e0758cc638da98e9e6e9cc2adf5d2e65052643c7, OfficialLeverage.EQUITIES);
        m[15] = Market(bytes32("QQQ/USD"), 0x228399d820fe09cc6ae6b4d7cff79cb5a271c86f6a8760f9cb3a4c404aed8ed9, OfficialLeverage.EQUITIES);
        m[16] = Market(bytes32("COIN/USD"), 0x8fb8291c1a7ba902592896cd54fba620da95efc350da37f2ed6ac29dade0d067, OfficialLeverage.EQUITIES);
        m[17] = Market(bytes32("SPCX/USD"), 0xbf36964a58c9352b9de58627994531f0739cbadc31e4edbba52b5e3625df22c5, OfficialLeverage.EQUITIES);
        m[18] = Market(bytes32("ANT/USD"), 0x99bdfad5fa0e47d02d3da37ce8008bf10d84720d20b0bdbd188e3b7d136b7ef7, OfficialLeverage.EQUITIES);
    }
}
