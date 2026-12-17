// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

error FeeError_ZeroAmount();
error FeeError_InvalidBps();

/// @notice A fee above 1% of the base (100 bps) is rejected. The 3-day owner of this contract
///         must not be able to set a confiscatory fee. Swapping the contract itself is a
///         14-day action on the engine.

contract FeeManager is Ownable2Step {
    uint256 public openFeeBps;
    uint256 public closeFeeBps;
    uint256 public withdrawalFeeBps;
    uint256 public protocolShareBps;
    uint256 public constant MAX_FEE_BPS = 100;

    event OpenFeeBpsSet(uint256 bps);
    event CloseFeeBpsSet(uint256 bps);
    event WithdrawalFeeBpsSet(uint256 bps);
    event ProtocolShareBpsSet(uint256 bps);

    constructor(address initialOwner) Ownable(initialOwner) {
        openFeeBps = 10;
        closeFeeBps = 10;
        withdrawalFeeBps = 10;
        protocolShareBps = 3000;
    }

    function _split(
        uint256 amount
    ) internal view returns (uint256 protocolCut, uint256 lpCut) {
        if (amount == 0) return (0, 0);
        protocolCut = (amount * protocolShareBps) / 10000;
        lpCut = amount - protocolCut;
    }

    function _setOpenFeeBps(uint256 bps) internal {
        if (bps > MAX_FEE_BPS) revert FeeError_InvalidBps();
        openFeeBps = bps;
        emit OpenFeeBpsSet(bps);
    }

    function _setCloseFeeBps(uint256 bps) internal {
        if (bps > MAX_FEE_BPS) revert FeeError_InvalidBps();
        closeFeeBps = bps;
        emit CloseFeeBpsSet(bps);
    }

    function _setWithdrawalFeeBps(uint256 bps) internal {
        if (bps > MAX_FEE_BPS) revert FeeError_InvalidBps();
        withdrawalFeeBps = bps;
        emit WithdrawalFeeBpsSet(bps);
    }

    function _setProtocolShareBps(uint256 bps) internal {
        if (bps > 10000) revert FeeError_InvalidBps();
        protocolShareBps = bps;
        emit ProtocolShareBpsSet(bps);
    }

    function setOpenFeeBps(uint256 bps) external onlyOwner {
        _setOpenFeeBps(bps);
    }

    function setCloseFeeBps(uint256 bps) external onlyOwner {
        _setCloseFeeBps(bps);
    }

    function setWithdrawalFeeBps(uint256 bps) external onlyOwner {
        _setWithdrawalFeeBps(bps);
    }

    function setProtocolShareBps(uint256 bps) external onlyOwner {
        _setProtocolShareBps(bps);
    }

    function getOpenFee(
        uint256 margin
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut) {
        if (margin == 0) revert FeeError_ZeroAmount();
        fee = (margin * openFeeBps) / 10000;
        (protocolCut, lpCut) = _split(fee);
    }

    function getCloseFee(
        uint256 notional
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut) {
        if (notional == 0) revert FeeError_ZeroAmount();
        fee = (notional * closeFeeBps) / 10000;
        (protocolCut, lpCut) = _split(fee);
    }

    function getWithdrawalFee(
        uint256 amount
    ) external view returns (uint256 fee, uint256 protocolCut, uint256 lpCut) {
        if (amount == 0) revert FeeError_ZeroAmount();
        fee = (amount * withdrawalFeeBps) / 10000;
        (protocolCut, lpCut) = _split(fee);
    }
}
