// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.24;

library StorkStructs {
    struct TemporalNumericValue {
        uint64 timestampNs;
        int192 quantizedValue;
    }

    struct TemporalNumericValueInput {
        TemporalNumericValue temporalNumericValue;
        bytes32 id;
        bytes32 publisherMerkleRoot;
        bytes32 valueComputeAlgHash;
        bytes32 r;
        bytes32 s;
        uint8 v;
    }
}
