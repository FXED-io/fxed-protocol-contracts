// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/Markets.sol";
import "../src/stork/IStork.sol";
import "../src/stork/StorkStructs.sol";
import "../src/StorkPublisher.sol";

/// Reads the live Stork contract on an Arbitrum fork. FORK_URL is required.
contract ForkStorkTest is Test {
    address constant STORK = 0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62;
    IStork stork = IStork(STORK);

    modifier forked() {
        string memory url = vm.envOr("FORK_URL", string(""));
        if (bytes(url).length == 0) revert("FORK_URL is required; fork tests do not skip");
        if (block.chainid != 42161) vm.createSelectFork(url);
        _;
    }

    function test_noOfficialFeedIsFresh() public forked {
        Markets.Market[19] memory markets = Markets.all();
        uint256 fresh;
        for (uint256 i = 0; i < markets.length; i++) {
            try stork.getTemporalNumericValueV1(markets[i].storkId) returns (IStork.TemporalNumericValue memory v) {
                if (uint256(v.timestampNs) + 60 * 1_000_000_000 >= block.timestamp * 1_000_000_000) fresh++;
            } catch {}
        }
        assertEq(fresh, 0);
    }

    function test_publisherPaysTheRealFeeAndABadSignatureReverts() public forked {
        uint256 unit = stork.singleUpdateFeeInWei();
        assertGt(unit, 0);
        StorkPublisher publisher = new StorkPublisher(address(this), STORK, address(this), address(this));
        StorkStructs.TemporalNumericValueInput[] memory one = new StorkStructs.TemporalNumericValueInput[](1);
        one[0].id = Markets.all()[9].storkId;
        one[0].temporalNumericValue.timestampNs = uint64(block.timestamp * 1_000_000_000);
        one[0].temporalNumericValue.quantizedValue = 100_000e18;
        one[0].v = 27;
        StorkStructs.TemporalNumericValueInput[] memory two = new StorkStructs.TemporalNumericValueInput[](2);
        two[0] = one[0];
        two[1] = one[0];
        two[1].id = Markets.all()[0].storkId;
        assertEq(stork.getUpdateFeeV1(one), unit);
        assertEq(stork.getUpdateFeeV1(two), unit * 2);

        vm.expectRevert();
        publisher.push{value: unit - 1}(one);

        // The live verifier rejects the dummy signature (selector 0xf645eedf on this
        // deployment) and the fee is not taken, because the call reverts.
        uint256 before = address(this).balance;
        vm.expectRevert();
        publisher.push{value: unit}(one);
        assertEq(address(this).balance, before);
    }

    receive() external payable {}
}
