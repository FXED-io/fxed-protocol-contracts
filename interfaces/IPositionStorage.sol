// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IPositionStorage {
    function setPosition(
        address user,
        bytes32 pair,
        uint256 size,
        uint256 entryPrice,
        uint256 margin,
        uint256 leverage,
        bool isLong,
        bool isCross
    ) external;

    function clearPosition(address user, bytes32 pair, bool isLong) external;

    function getPosition(
        address user,
        bytes32 pair,
        bool isLongPosition
    )
        external
        view
        returns (
            uint256 size,
            uint256 entryPrice,
            uint256 margin,
            uint256 leverage,
            bool isLong,
            bool active,
            bool isCross
        );
}
