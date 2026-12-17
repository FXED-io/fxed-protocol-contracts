// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {StorkStructs} from "./StorkStructs.sol";

interface IStork {
    struct TemporalNumericValue {
        uint64 timestampNs;
        int192 quantizedValue;
    }

    function getTemporalNumericValueV1(bytes32 id) external view returns (TemporalNumericValue memory value);

    function getTemporalNumericValueUnsafeV1(bytes32 id) external view returns (TemporalNumericValue memory value);

    function getUpdateFeeV1(StorkStructs.TemporalNumericValueInput[] calldata updateData) external view returns (uint256 feeAmount);

    function updateTemporalNumericValuesV1(StorkStructs.TemporalNumericValueInput[] calldata updateData) external payable;

    function singleUpdateFeeInWei() external view returns (uint256);
}
