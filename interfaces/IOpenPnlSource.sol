// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @notice Vault-side unrealized PnL across open positions.
/// @dev Positive when traders are losing (the vault is up). Units are USDC (6 decimals).
///      `updatedAt` is the oldest mark timestamp used. Zero means the mark is unusable.
interface IOpenPnlSource {
    function vaultOpenPnl() external view returns (int256 pnl, uint256 updatedAt);
}
