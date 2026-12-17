// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";

/// Bounded model of Vault.settleClose and the liquidation-versus-close rule.
/// Not a Certora run: Halmos is not installed here. The loops exhaust a small
/// integer grid, and the fuzz profile covers the wide range.
contract SettlementMathTest is Test {
    function test_exhaustiveSettlementGrid() public pure {
        for (uint256 margin = 0; margin <= 8; margin++) {
            for (int256 pnl = -4; pnl <= 12; pnl++) {
                for (uint256 fee = 0; fee <= 6; fee++) {
                    for (uint256 cap = 0; cap <= 8; cap++) {
                        for (uint256 lpCash = 0; lpCash <= 8; lpCash++) {
                            for (uint256 ins = 0; ins <= 4; ins++) {
                                _check(margin, pnl, fee, cap, lpCash, ins, margin * 3, 5);
                            }
                        }
                    }
                }
            }
        }
    }

    function testFuzz_settlementConserves(
        uint256 margin, int256 pnl, uint256 fee, uint256 cap, uint256 lpCash, uint256 ins, uint256 notional, uint256 penaltyBps
    ) public pure {
        margin = bound(margin, 0, 1e12);
        pnl = bound(pnl, -int256(1e12), int256(1e12));
        fee = bound(fee, 0, 1e12);
        cap = bound(cap, 0, 1e12);
        lpCash = bound(lpCash, 0, 1e12);
        ins = bound(ins, 0, 1e12);
        notional = bound(notional, 0, 1e12);
        penaltyBps = bound(penaltyBps, 0, 100);
        _check(margin, pnl, fee, cap, lpCash, ins, notional, penaltyBps);
    }

    function _check(
        uint256 margin, int256 pnl, uint256 fee, uint256 cap, uint256 lpCash, uint256 ins, uint256 notional, uint256 penaltyBps
    ) internal pure {
        (uint256 credited, uint256 charged, uint256 queued, uint256 fromLp, uint256 fromIns) = _settle(margin, pnl, fee, cap, lpCash, ins);
        assertLe(charged, fee);
        assertLe(fromLp, lpCash);
        assertLe(fromIns, ins);
        assertLe(credited + charged, margin + fromLp + fromIns + 1);
        uint256 equity = margin;
        if (pnl > 0) {
            uint256 applied = uint256(pnl) > cap ? cap : uint256(pnl);
            assertEq(fromLp + fromIns + queued, applied);
            equity += fromLp + fromIns;
        } else if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            equity = loss >= margin ? 0 : margin - loss;
            assertEq(queued, 0);
            assertEq(fromLp, 0);
            assertEq(fromIns, 0);
        }
        assertEq(credited + charged, equity);
        assertLe(charged, equity);

        if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            uint256 eq = loss >= margin ? 0 : margin - loss;
            uint256 penalty = (notional * penaltyBps) / 10_000;
            uint256 total = fee + penalty;
            if (total > eq) total = eq;
            uint256 closeCharged = fee > total ? total : fee;
            uint256 penaltyCharged = total - closeCharged;
            assertLe(closeCharged + penaltyCharged, eq);
            assertLe(eq - total, eq > fee ? eq - fee : 0);
            assertLe(penaltyCharged, penalty);
        }
    }

    function _settle(uint256 margin, int256 pnl, uint256 fee, uint256 cap, uint256 lpCash, uint256 ins)
        internal
        pure
        returns (uint256 credited, uint256 charged, uint256 queued, uint256 fromLp, uint256 fromIns)
    {
        uint256 equity = margin;
        if (pnl > 0) {
            uint256 applied = uint256(pnl) > cap ? cap : uint256(pnl);
            fromLp = applied < lpCash ? applied : lpCash;
            uint256 need = applied - fromLp;
            fromIns = need < ins ? need : ins;
            queued = applied - fromLp - fromIns;
            equity += fromLp + fromIns;
        } else if (pnl < 0) {
            uint256 loss = uint256(-pnl);
            equity = loss >= margin ? 0 : margin - loss;
        }
        charged = fee < equity ? fee : equity;
        credited = equity - charged;
    }
}
