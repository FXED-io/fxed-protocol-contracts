# Vault deployment checklist

No transaction in this repo is broadcast. The owner Safe is `0xE8a7072397d8877511343B5AF17199dc266501Fa`. It is the timelock proposer, executor, and canceller, the fee treasury, and the only address that can withdraw protocol fees after the delay.

## Before broadcast

1. Confirm the Safe owners and threshold on Arbitrum One. Do not reuse the old owner key.
2. Choose the guardian (a second Safe or a hardware wallet). It can pause opens and a single market. It cannot unpause, move funds, or change parameters.
3. Generate the operator and keeper keys off the repo (server or KMS). Fund the gas EOA, the operator, and the keeper with a little ETH.
4. Simulate `contracts/script/DeployFresh.s.sol` with `SAFE_ADDRESS=0xE8a7072397d8877511343B5AF17199dc266501Fa`, a different `GUARDIAN_SAFE`, `OPERATOR_ADDRESS`, `KEEPER_ADDRESS`, and `TIMELOCK_DELAY` of at least 3 days. The critical delay is 14 days. Protocol fees and insurance both pay the main Safe.
5. Read the broadcast simulation log. The timelock accepts ownership inside the deploy transaction.

## What the deploy sets

- Open fee 0.10% of margin, close fee 0.10% of notional, protocol share 30% and LP share 70%.
- 20% of the protocol fee is reserved in the insurance fund. The rest is withdrawable by the timelock to the Safe.
- Liquidation when equity is at or below 15% of margin. Leverage caps: FX and metals 200, crypto 50, equities and indices 20.
- Stork prices. The fill is that verified mid. Opens pay a fixed 0.10% spread. Closes and liquidations use the mid. The operator does not choose a price. A fill worse than the signed `acceptablePrice` reverts. The Stork timestamp must be at or after the signed `issuedAt`.
- Per-market open-interest cap 25,000,000 USDC per side and in total. Max position notional 5,000,000 USDC. Net exposure 80% of TVL. Global open interest 90% of TVL. A zero value disables a cap; these are not zero.
- LP instant withdraw is off. A redeem request waits 1 day and is priced at claim time. A withdrawal that would push locked margin above 80% of TVL reverts. Deposits also stay locked for 4 days.
- Share accounting uses the ERC-4626 virtual offset so a donation cannot zero the next depositor.
- `DelegateRegistry` is deployed and owned by the timelock. A trader may name a bot key. The bot signs the same Trade, with `trader` set to the owner. The bot cannot withdraw or name another bot. Opens must fit the bot's leverage, margin, notional, market list, and expiry. Closes in an allowed market still work after those limits are tightened. The typed data is `DelegatePermit` under the domain `{ name: "FXED Delegates", version: "1", chainId: 42161, verifyingContract: <DelegateRegistry> }`.

## After the addresses exist

1. Set `FXED_*_ADDRESS` and `NEXT_PUBLIC_*_ADDRESS`, including the timelock and this Safe as the treasury.
2. Later parameter changes are a Safe `schedule` on the timelock, a wait, then `execute`. Cancel is `cancel(bytes32)` before execute. See `contracts/docs/safe-timelock.json`.
3. `vault.snapshot()` and `engine.marketState(pair)` feed the public vault page. Aggregate unrealized PnL is `quotePnl` per position; the contracts do not store an index of every trader.
