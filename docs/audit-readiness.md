# Audit readiness

This is the package an external auditor should start from. It describes the fresh system in this branch. It is not a deployment, and it does not claim the audit has been done.

## Scope

In scope:

- `contracts/src/PerpEngine.sol` — positions, liquidation, Stork price bound, EIP-712 trades, EIP-1271, copy consent, guardian pause, exposure ceiling
- `contracts/src/Vault.sol` — ERC-4626 LP vault and trader margin
- `contracts/src/PositionStorage.sol`, `FeeManager.sol`. The legacy `Oracle.sol` is not deployed and is not in the tree. Trades read Stork.
- `contracts/src/FxTimelock.sol` — delay in front of every owner call
- `contracts/src/StorkPublisher.sol` — paid Stork updates
- `contracts/src/Deployer.sol` and `contracts/script/DeployFresh.s.sol`
- Backend relayer: `backend/src/services/operatorExecutor.ts`, `backend/src/routes/orders.ts`, `backend/src/lib/copyConsent.ts`

Out of scope for the contract audit: the Mongo trading journal, the frontend UI, and the live contracts already on Arbitrum. Those live contracts are not upgraded by this branch. The old owner key is treated as untrusted.

## Ownership

Two timelocks. The 3-day timelock owns Vault, FeeManager, PerpEngine, StorkPublisher, and DelegateRegistry, and it can tighten risk bounds. The 14-day timelock is `criticalAdmin` on the vault and the engine, and it owns position storage. It is the only address that can change the engine, the open-PnL source, the insurance destination, Stork, a feed, the operator, position storage, or the fee contract, and the only address that can loosen a risk bound or add a storage writer. The Safe is the only proposer, canceller, and executor of both. Both delays are fixed at deploy and the critical delay is longer than the maximum LP lock plus the exit queue plus the stale-mark grace.

The guardian can pause the vault and pause opens on the engine, including both in one `pauseSystem()` call. It cannot unpause, change parameters, or move funds. A pause does not block redemption requests. `lockMargin` reverts while the vault is paused. The operator is a relayer on the engine. The vault accepts margin calls only from the PerpEngine.

## Invariants the tests lock

- A trade without a valid user signature does not open. The nonce is consumed only after the signature checks. Deadline, chain id, and `verifyingContract` are inside the EIP-712 digest.
- A contract wallet is accepted only when `isValidSignature` returns `0x1626ba7e`.
- Copy opens require the follower's `CopyConsent`. The operator cannot pick a pair, margin, or leverage outside that consent, and cannot copy once the open count, exposure, or loss cap is spent.
- The guardian cannot move vault funds or change parameters. While opens are paused, a full close still settles.
- An owner call from the Safe reverts. The same call succeeds only after `schedule`, a warp of `minDelay`, and `execute`. `cancel` clears the id.
- `exposureCeiling == 0` disables the cap. A non-zero ceiling rejects new notional above it. There is no long/short imbalance limit. The vault is speculative on purpose.
- Liquidation pays the trader no more than a close at the same price. A gap realizes the full margin to LPs and does not book it as a fee.
- A signed close settles. It does not revert for a short fee or an unpaid win; an unpaid win is a claim.
- USDC in the vault equals trader margin plus protocol fees plus in-vault insurance plus LP cash. Open interest is 0 when the book is flat.
- `executePrice` outside `maxDeviationBps` of the Stork mid, a stale Stork print, or a mark outside the jump band, reverts. `maxStaleness` cannot be set above 5 minutes.

## Known issues for the auditor

- Opens fill at the verified Stork mid plus 0.10%. Closes and liquidations fill at the mid. The signed `acceptablePrice` is the worst fill. `issuedAt` stops an older print.
- `triggerRisk` closes the whole position when the verified price crosses a level the trader signed. It does not take a second signature.
- A close uses `fractionBps` of the position size. `10000` is a full close at the current verified price. The signed `margin` field is ignored on a close.
- Copy consent strings are hashed the EIP-712 way. A consent signed for a different engine address does not verify. Followers re-sign after this deploy.
- The exposure ceiling counts quote-token notional, not the number of positions, and it does not cap one side against the other.
- `FxTimelock` is a small delay contract with the same operation id as OpenZeppelin's `TimelockController`. It is not that contract. It has no admin role. An auditor should review it as original code.
- The old `Order` EIP-712 type is gone. Clients that still sign it cannot trade.
- This environment does not broadcast, and the fork test uses public signed Stork data. It skips when `FORK_URL` is unset or the publisher rejects the fixture.

## What the owner still decides

- The Safe address, the guardian (pause) address, and whether the owner delay stays at 3 days. The critical delay is 14 days.
- Whether the exposure ceiling stays off.
- The operator and keeper key ceremony (server or KMS).
- When to commission the external audit, and whether the auditor should also review the backend relayer.
