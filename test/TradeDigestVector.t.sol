// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/PerpEngine.sol";

/// Locks the Trade digest the frontend and the backend both sign.
/// Engine address in the vector is fixed so the digest does not depend on
/// where this test deploys a contract.
contract TradeDigestVectorTest is Test {
    address constant ENGINE = 0x1111111111111111111111111111111111111111;
    bytes32 constant EUR = 0x4555522f55534400000000000000000000000000000000000000000000000000;
    bytes32 constant NVDA = 0x4e5644412f555344000000000000000000000000000000000000000000000000;
    bytes32 constant DIGEST = 0xaab03fc0c79624d7166011e74178a3131259d15f03621258153c478e6b0f9324;

    function _digest(address engine, PerpEngine.Trade memory t) internal pure returns (bytes32) {
        bytes32 typeHash = keccak256(
            "Trade(address trader,bytes32 pair,uint256 margin,uint256 leverage,bool isLong,bool isClose,uint256 fractionBps,uint256 takeProfit,uint256 stopLoss,uint256 nonce,uint256 deadline,uint256 acceptablePrice,uint256 issuedAt)"
        );
        bytes32 structHash = keccak256(abi.encode(
            typeHash, t.trader, t.pair, t.margin, t.leverage, t.isLong, t.isClose,
            t.fractionBps, t.takeProfit, t.stopLoss, t.nonce, t.deadline, t.acceptablePrice, t.issuedAt
        ));
        bytes32 domain = keccak256(abi.encode(
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)"),
            keccak256(bytes("FXED")),
            keccak256(bytes("1")),
            uint256(42161),
            engine
        ));
        return keccak256(abi.encodePacked("\x19\x01", domain, structHash));
    }

    function _vector() internal pure returns (PerpEngine.Trade memory t) {
        t.trader = address(0x000000000000000000000000000000000000dEaD);
        t.pair = bytes32("EUR/USD");
        t.margin = 100e6;
        t.leverage = 200;
        t.isLong = true;
        t.isClose = false;
        t.fractionBps = 0;
        t.takeProfit = 0;
        t.stopLoss = 0;
        t.nonce = 1;
        t.deadline = 2_000_000_000;
        t.acceptablePrice = 1.1e8;
        t.issuedAt = 1_700_000_000;
    }

    function test_canonicalTradeDigest() public {
        PerpEngine.Trade memory t = _vector();
        assertEq(t.pair, EUR);
        assertEq(bytes32("NVDA/USD"), NVDA);
        bytes32 digest = _digest(ENGINE, t);
        emit log_named_bytes32("tradeDigest", digest);
        assertEq(digest, DIGEST);
    }

    function test_deployedEngineUsesTheSameTypeAndOrder() public {
        vm.chainId(42161);
        PerpEngine engine = new PerpEngine(
            address(this), address(this), address(this),
            10e6, 200, 1500, 10, 3000, address(this), address(this), 100, 60, 50
        );
        PerpEngine.Trade memory t = _vector();
        assertEq(engine.hashTrade(t), _digest(address(engine), t));
    }
}
