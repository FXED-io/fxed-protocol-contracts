// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

interface IFeeManager {
    function getOpenFee(
        uint256 margin
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut);

    function getCloseFee(
        uint256 notional
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut);

    function getWithdrawalFee(
        uint256 amount
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut);

    function getFundingFee(
        int256 fundingPnl
    )
        external
        view
        returns (int256 netFundingAfterFee, uint256 protocolCut, uint256 lpCut);
}
