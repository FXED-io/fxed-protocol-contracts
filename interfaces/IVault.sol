// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {IERC4626} from "@openzeppelin/contracts/interfaces/IERC4626.sol";

/// @notice USDC margin vault used by the PerpEngine.
/// @dev The engine is the only caller of the margin and open-interest functions.
///      LP deposits and the withdrawal queue are on the vault itself.
///      Removed from the previous interface (nothing in the engine called them):
///      `setOperator`, `setPerpEngine`, `setFeeRecipient`, `setLockDuration`,
///      `quoteToken`, `settleFundingPnl`, `coverBadDebt`, `totalLockedMargin`.
interface IVault is IERC4626 {
    function marginBalances(address user) external view returns (uint256 available, uint256 locked);

    function usedInitialMargin(address user) external view returns (uint256);

    function getAccountState(address user) external view returns (uint256 collateral, uint256 usedInitial);

    function lockMargin(address user, uint256 amount) external;

    function unlockMargin(address user, uint256 amount) external;

    function collectFeeFromAvailable(address user, uint256 amount) external;

    function payFeeFromCollateral(address user, uint256 amount) external;

    function increaseUsedInitial(address user, uint256 amount) external;

    function decreaseUsedInitial(address user, uint256 amount) external;

    function deductLocked(address user, uint256 amount, uint256 protocolCut, uint256 lpCut) external;

    /// @notice Apply a PnL to available margin. Wins that the vault cannot pay are queued, never reverted.
    function realizePnl(address user, int256 pnl) external;

    /// @notice Settle a close. Releases `releaseLocked` (0 for cross margin), applies `pnl`,
    ///         and charges `fee` capped by the remaining equity. Never reverts for a shortfall:
    ///         the loss is capped at the posted margin, and an unpaid win is queued as a claim.
    function settleClose(address user, uint256 releaseLocked, int256 pnl, uint256 fee, uint256 maxProfit)
        external
        returns (uint256 credited, uint256 feeCharged, uint256 queued);

    /// @notice Replace the vault's copy of one market's open interest. Reductions always succeed.
    function onOpenInterestChange(bytes32 market, uint256 newLong, uint256 newShort) external;

    /// @notice USDC that must stay in the vault to cover the max profit of open positions.
    function setPayoutReserve(uint256 reserve) external;

    /// @notice Book `amount` of USDC already inside the vault into the insurance bucket.
    ///         Used for the liquidation penalty. It does not transfer tokens out.
    function accrueInsurance(address user, uint256 amount) external;

    /// @notice Guardian pause, also callable by the engine so one guardian call can pause both.
    function pause() external;

    function paused() external view returns (bool);
}
