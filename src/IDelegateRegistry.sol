// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IDelegateRegistry {
    function onTrade(
        address trader,
        address bot,
        bytes32 pair,
        uint256 margin,
        uint256 leverage,
        bool isClose
    ) external;

    function release(address trader, address bot, uint256 notional) external;
}
