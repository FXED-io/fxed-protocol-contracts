// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IStork} from "./stork/IStork.sol";
import {StorkStructs} from "./stork/StorkStructs.sol";

error PublisherError_NotPublisher();
error PublisherError_Fee(uint256 required, uint256 sent);
error PublisherError_ZeroAddress();

/// Operator or keeper submits a signed Stork update and pays exactly the fee
/// Stork quotes. The contract keeps no ETH and holds no other role.
contract StorkPublisher is Ownable2Step {
    IStork public immutable stork;
    address public operator;
    address public keeper;

    event Pushed(address indexed sender, uint256 updates, uint256 fee);

    constructor(address initialOwner, address _stork, address _operator, address _keeper) Ownable(initialOwner) {
        if (_stork == address(0) || _operator == address(0) || _keeper == address(0)) revert PublisherError_ZeroAddress();
        stork = IStork(_stork);
        operator = _operator;
        keeper = _keeper;
    }

    function setOperator(address _operator) external onlyOwner {
        if (_operator == address(0)) revert PublisherError_ZeroAddress();
        operator = _operator;
    }

    function setKeeper(address _keeper) external onlyOwner {
        if (_keeper == address(0)) revert PublisherError_ZeroAddress();
        keeper = _keeper;
    }

    function push(StorkStructs.TemporalNumericValueInput[] calldata updates) external payable {
        if (msg.sender != operator && msg.sender != keeper && msg.sender != owner()) revert PublisherError_NotPublisher();
        uint256 fee = stork.getUpdateFeeV1(updates);
        if (msg.value != fee) revert PublisherError_Fee(fee, msg.value);
        stork.updateTemporalNumericValuesV1{value: fee}(updates);
        emit Pushed(msg.sender, updates.length, fee);
    }
}
