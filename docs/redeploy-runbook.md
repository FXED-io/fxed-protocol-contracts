# Fresh deploy (Vault v2)

Deployed on Arbitrum One on 2026-12-08 from commit `571d142`. The addresses, chain id, and transaction hashes are [`contracts/deployments/arbitrum-one.json`](../deployments/arbitrum-one.json). The Sepolia rehearsal map is [`contracts/deployments/arbitrum-sepolia.json`](../deployments/arbitrum-sepolia.json). `begin` is block `531390006` and `finish` is block `531390139`. Indexers start at the begin block so the setup events are included. Check the bytecode with `python3 script/verify-deployed.py --rpc-url https://arb1.arbitrum.io/rpc deployments/arbitrum-one.json`.

Opens stay unpaused after `finish`. Leave `BOTS_ENABLED` false. `POST /v1/orders` returns 503 `TRADING_PAUSED` while `REAL_TRADING_OPENS` is false, so the smallest open and close come after that flag is true. The same order is in [`docs/deploy/SWITCH-TO-NEW-CONTRACTS.md`](../../docs/deploy/SWITCH-TO-NEW-CONTRACTS.md).

Switch order:

1. Deploy the backend at this commit or later with `FRONTEND_URL=https://app.fxed.xyz`. Leave `REAL_TRADING_OPENS` false and `BOTS_ENABLED` false. `GET /eip712-domain` must return name `FXED`, version `1`, `chainId` `42161` as a number, and `verifyingContract` `0x42E7a86583040629C733472d202a6b64b2685E03`.
2. Deploy the Vite app (`https://app.fxed.xyz`) against that backend.
3. The main Safe `0xE8a7072397d8877511343B5AF17199dc266501Fa` deposits a small USDC seed into the Vault. Approve native USDC to the Vault and call `deposit(assets, receiver, minShares)` with the Safe as receiver and minShares about 1% under `convertToShares`. The first LP deposit mints dead shares, so this seed should be that deposit. Do not send it from this repo. Later deposits from the app use the same 3-arg call. A deposit with `minShares` of 0 skips the slippage check.
4. Set `REAL_TRADING_OPENS=true` on Render. Leave `BOTS_ENABLED` false. `GET /v1/health` must show `realTradingOpens: true`.
5. Do one smallest real open and one close on the long side, and one smallest real open and one close on the short side.
6. If either smoke open or close fails, set `REAL_TRADING_OPENS=false` immediately and redeploy the backend. Closes and liquidations continue.

The main Safe `0xE8a7072397d8877511343B5AF17199dc266501Fa` and the Guardian Safe `0x2d629dF1882893DB9138D7F426b52fEB9c7b95C6` each have two owners and a threshold of 1. Either owner can sign. The owners are the Ledger `0x8F51B99311dCc280c4D5102BFb28a1760143C5d3` and the EOA `0x5EE1e77c913888526359Bffb6B62B2D91e784A92`. A signed timelock call still waits out the 3-day or 14-day delay.

Nothing in this repo broadcasts a transaction or contains a private key. The procedure below is how that deploy was built. The Safe that proposes both timelocks is the FXED Safe on Arbitrum One, `0xE8a7072397d8877511343B5AF17199dc266501Fa`. The Guardian Safe is `0x2d629dF1882893DB9138D7F426b52fEB9c7b95C6`. The operator is `0xdAE6bDb270f1dFff2AfF0Fa46D5112670BB0B9BB`. The keeper is `0x1571a3F9a0FC09cdfb326db42df1C6d89F37194f`.

`SAFE_ADDRESS` is the FXED Safe `0xE8a7072397d8877511343B5AF17199dc266501Fa`. `GUARDIAN_SAFE` is a second Safe and is required. The script reverts if it is missing, zero, or equal to `SAFE_ADDRESS`. `TIMELOCK_DELAY` defaults to 3 days and cannot be shorter. The critical timelock is 14 days. Both delays are confirmed. Protocol fees and insurance withdrawals both pay the main Safe, and only through the timelock.

## What gets deployed

`DeployFresh` passes each contract's creation code into one throwaway `Deployer`. The Deployer runtime does not embed Vault, PerpEngine, or the trade module. It CREATEs them in that same transaction and checks the final roles before returning. The gas EOA is the caller of `deploy`, never the owner of a child.

| Contract | Role |
|---|---|
| Vault | ERC-4626 vFX over Arbitrum USDC. LPs are the only counterparty. Insurance stays inside the vault. |
| FxTimelock (owner) | 3-day delay. Owns ordinary admin: tightening a cap, the lock, unpause, and the protocol-fee pull. |
| FxTimelock (critical) | 14-day delay. The only address that can change the engine, the open-PnL source, or the insurance destination, and the only address that can redirect Stork, the operator, or storage, or loosen a risk bound. It owns position storage. |
| PerpEngine | Signed EIP-712 trades, Stork mids, the jump band, open-PnL source, OI sync into the vault. Open, close, liquidation, and copy execution delegatecall `PerpTradeModule`. That address is immutable. |
| PerpTradeModule | The engine's execution code. It holds no roles and reverts if called directly. |
| PositionStorage, FeeManager, StorkPublisher, DelegateRegistry | The owner timelock accepts the fee manager, the publisher, and the delegate registry. The critical timelock accepts position storage. There is no legacy Oracle. |

The gas EOA is never owner, operator, keeper, guardian, or writer. After `deploy` returns, the Deployer contract has no role. The Safe does not own the contracts. It schedules a call, waits out the delay, and executes it. It can `cancel` before execution.

Initial wiring of `setPerpEngine` and `setOpenPnlSource` happens inside `deploy`, before any USDC is deposited. Every later change to those addresses waits 14 days. 14 days is longer than the maximum LP lock (7 days) plus the exit queue (3 days) plus the stale-mark grace (1 day), so an LP can exit before a critical change takes effect.

The guardian can `pauseSystem()` to pause the vault and new opens in one call. It cannot unpause, change parameters, or move funds. Closes, liquidations, margin withdrawals, redemption requests, and claims keep working. `lockMargin` reverts while the vault is paused.

The operator is a relayer. It submits a trader's EIP-712 `Trade` to the engine. It cannot call the vault. The vault's margin functions accept only the PerpEngine.

## Rules that are now on-chain

- Open fee 0.10% of margin. Close fee 0.10% of notional. Opens fill at the Stork mid plus 0.10%. Closes and liquidations fill at the mid. `maxDeviationBps` rejects a fill that sits further than that from the mid.
- Fee split is 70% LP / 10% insurance / 20% protocol. Insurance is a balance inside the vault, excluded from NAV. It is drawn only when a win is larger than LP cash. The critical timelock can later pull it to `insuranceFund`. Protocol fees are pulled by the owner timelock to `protocolFeeRecipient`.
- Liquidation at 15% of margin. The trader pays the close fee (0.10% of notional) plus `liqPenaltyBps` of that notional (default 5 bps, owner-timelocked, maximum 100). The sum is capped by remaining equity. The close fee is split 70/10/20. The penalty is booked entirely to in-vault insurance. A gap (equity below 0) realizes the whole margin to LPs and books no fee on it.
- A close never reverts because equity is below the fee, or because a win exceeds the daily budget or the cash on hand. The fee is capped by equity. A win above the product cap (`maxProfitMultiple` times margin, default 20, also at most 10% of NAV, and the sum of open caps cannot exceed NAV) is cut and `ProfitCapped` is emitted. A win the vault cannot fund is queued as a claim (`PayoutQueued`) and paid by `claimPayout`. The daily budget applies to new opens only.
- LP withdrawals are a queue. A claim that would spend the payout reserve (the sum of open max-profits) stays open. Direct ERC-4626 `withdraw` / `redeem` stay closed. The 2-arg `deposit` sets the lock.
- Deposits mint 6 extra decimals of shares and, on the first deposit, `DEAD_SHARES` to `0xdead`. Deposits revert when NAV is zero with shares outstanding, or when the share price has collapsed.
- The engine implements `vaultOpenPnl()` from per-market size and quote at the Stork mid, rounded toward a lower NAV. A stale mark blocks deposits. After `staleGrace` (1 day) an exit is priced on realized cash and still cannot spend the payout reserve, so a dead oracle does not trap LPs and does not pay winners' money to LPs.
- The engine calls `onOpenInterestChange` after every open-interest change. The vault's NAV caps and the engine's absolute caps both have to pass. Reductions always pass. Notional is the exact `margin * leverage` credited on the position, so the counters return to 0 when the book is flat.

## What you do

1. Use the FXED Safe above. Do not reuse a previous owner key. Signers should be keys that were not on an old machine.
2. Create a fresh throwaway EOA and fund it with a small amount of ETH for gas. This key is new for this deploy and is discarded after `finish` or `abort`. It must not be a key that was ever a Safe owner, a signer, the operator, or the keeper. A compromised launcher cannot take admin. After `begin`, the only call it can still make is `abort()`, which hands the children to the timelocks and leaves the vault paused. The loss is the gas already spent.
3. Generate the operator and keeper keys on the server or in KMS. Pass only the addresses. Fund the operator with a little ETH for Stork updates and the keeper with a little ETH for liquidations.
4. Confirm the compiler output is the pinned build, then estimate gas on a local fork. Neither command broadcasts.

```bash
cd contracts
python3 script/bytecode-hashes.py --check
bash script/estimate-deploy-gas.sh
```

`bytecode-hashes.py` checks keccak256 of every creation code passed into `Deployer` and of every compiler runtime (`forge inspect deployedBytecode`, immutables still zero). The same creation hashes are checked again inside `DeployFresh` before `vm.startBroadcast`. The pinned values are `deploy/expected-hashes.json`. Toolchain: solc 0.8.24, via IR, optimizer 200 runs, Foundry v1.10.1 (`7c15a1dd0ca75f2b4d6d7961ac55aacbe5cf6378`), forge-std v1.17.0 (`f3dae6e6ee381f25eb6a246f7da9b85c91a68219`), OpenZeppelin v5.6.0 (`56a3de2cea907c9a500d32e70c275f68393b7ba6`) with the two local edits in `docs/audit/OZ_MODIFICATIONS.md`.

`estimate-deploy-gas.sh` forks Arbitrum One in a local Anvil and broadcasts only to that Anvil, using Anvil's default unlocked account. It prints `gasUsed` and calldata size for each transaction. Forge's own "estimated total gas" figure is not the number to use: it does not match `eth_estimateGas` / receipt gas on the fork.

The deploy is three transactions so no call carries both the vault and the engine creation code. `new Deployer(launcher, SAFE_ADDRESS, GUARDIAN_SAFE)` fixes the gas EOA and both Safes as immutables. `begin` and `finish` revert unless `msg.sender` is that launcher and the Safe arguments match the constructor. `begin` creates every child except the engine, stores keccak256 of every creation code (not only the engine), and pauses the vault. `finish` creates the engine, wires it, unpauses the vault, and transfers ownership to the timelocks. The vault accepts no LP deposit and no new margin until that unpause. The gas EOA is `launcher`. It is never an owner. Between the two calls the `Deployer` contract owns the children. If `finish` will not be sent, the launcher calls `abort()`: the children go to the same timelocks, the vault stays paused, and no engine is created. After an abort, do not unpause the vault with the 3-day timelock. The vault has no engine. Leave it paused until the 14-day timelock has set the engine and the open-PnL source. Only then may the 3-day timelock unpause. After `finish` or `abort` the launcher and the Deployer hold no role. On every chain `begin` reverts unless the quote token and the Stork address already have code. On Arbitrum One they must be native USDC (`0xaf88d065e77c8cC2239327C5EDb3A432268e5831`) and the official Stork (`0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62`). `DeployFresh` reads `QUOTE_TOKEN` and `STORK_ADDRESS`. On Arbitrum One an unset variable means those official addresses, and any other value reverts. On every other chain both variables are required. A different engine bytecode in `finish` reverts.

Nitro's sequencer default `max-tx-data-size` is 95,000 bytes (95% of the batch-poster limit, leaving about 5 KB for headers; `execution/gethexec/sequencer.go`). The geth pool cap is 128 KB. The Arbitrum block gas limit is 32,000,000. A single `deploy()` carried about 80 KB of calldata, which is inside 95 KB but close enough that a later compiler change could be rejected. Measured on a local Anvil fork of Arbitrum One (`script/estimate-deploy-gas.sh`, receipt `gasUsed`):

| Transaction | Gas used | Calldata |
|---|---:|---:|
| `new Deployer` | 3,152,962 | 14,857 bytes |
| `begin` | 8,952,020 | 36,964 bytes |
| `finish` | 15,177,837 | 42,596 bytes |

The largest transaction is `finish`: 15.2M gas of 32M, and 42.6 KB of 95 KB. `begin` also stores keccak256 of every creation code and pauses the vault, which is why it is a little above the earlier measurement. Do not collapse the calls back into one transaction without measuring again. Forge's own "estimated total gas" line (about 8.2M for this script) is not the figure to use.

5. Simulate the same script against the fork, still with no broadcast:

```bash
cd contracts
SAFE_ADDRESS=0xE8a7072397d8877511343B5AF17199dc266501Fa \
GUARDIAN_SAFE=0xYourPauseSafe \
OPERATOR_ADDRESS=0xYourOperator \
KEEPER_ADDRESS=0xYourKeeper \
forge script script/DeployFresh.s.sol --fork-url https://arb1.arbitrum.io/rpc
```

`GUARDIAN_SAFE` is a dedicated pause Safe. Its address is not chosen yet. It must not be the main Safe, the operator, or the keeper. It can pause and nothing else. Unpause waits on the 3-day owner timelock. Protocol fees and insurance both withdraw to the main Safe: protocol fees through the 3-day timelock, insurance through the 14-day timelock.

6. Dry-run the trading day locally. This script does not broadcast:

```bash
forge script script/SimulateSystem.s.sol
```

The same scenario, with wei-level balance checks, is `forge test --match-contract E2ESimulation -vv`.

7. Before any mainnet broadcast, simulate the same script on Arbitrum Sepolia, then broadcast it yourself with the throwaway key. This step is mandatory. Circle native USDC on Arbitrum Sepolia is `0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d` ([Circle USDC contract addresses](https://developers.circle.com/stablecoins/usdc-contract-addresses)). The official Stork pull oracle on Arbitrum Sepolia is `0x7Bb9740FdcbD91866CaFEd099C36445Ea8140627` ([Stork EVM contract addresses](https://docs.stork.network/resources/contract-addresses/evm)). Chain id 421614. The mainnet USDC `0xaf88d065e77c8cC2239327C5EDb3A432268e5831` has no code there. The simulation below does not broadcast. Watch it succeed, then repeat the same variables with `--broadcast` and the throwaway key, watch both transactions land, and run the extcodehash check below against the Sepolia RPC. Only after that succeeds do you broadcast to Arbitrum One. The agent that prepared this branch does not send either transaction.

```bash
cd contracts
SAFE_ADDRESS=0xYourSepoliaSafe \
GUARDIAN_SAFE=0xYourSepoliaPauseSafe \
OPERATOR_ADDRESS=0xYourOperator \
KEEPER_ADDRESS=0xYourKeeper \
QUOTE_TOKEN=0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d \
STORK_ADDRESS=0x7Bb9740FdcbD91866CaFEd099C36445Ea8140627 \
bash script/rehearse-sepolia.sh
```

The broadcast you run, after that simulation, is the same variables with:

```bash
forge script script/DeployFresh.s.sol \
  --rpc-url https://sepolia-rollup.arbitrum.io/rpc \
  --private-key "$DEPLOYER_KEY" \
  --broadcast
```

8. When the Sepolia proof is the one you want, broadcast to Arbitrum One from the throwaway EOA. Pass that key only on the command line of the machine that holds it.

```bash
SAFE_ADDRESS=0xE8a7072397d8877511343B5AF17199dc266501Fa \
GUARDIAN_SAFE=0xYourPauseSafe \
OPERATOR_ADDRESS=0xYourOperator \
KEEPER_ADDRESS=0xYourKeeper \
forge script script/DeployFresh.s.sol \
  --rpc-url https://arb1.arbitrum.io/rpc \
  --private-key "$DEPLOYER_KEY" \
  --broadcast
```

9. Seed the vault from the Safe with a small USDC deposit and leave it there. The first deposit mints the dead shares. Do this only after `finish`, so the Deployer never holds a share. A deposit between `begin` and `finish` reverts because the vault is paused. If you stop after `begin`, call `abort()` from the same throwaway gas EOA. That hands the children to the timelocks and leaves the vault paused. Do not send USDC to a vault that was aborted. After an abort, the 3-day timelock must not unpause the vault until the 14-day timelock has set the engine and the open-PnL source. Unpausing earlier would open deposits on a vault with no engine.
10. This bytecode check is mandatory, on Sepolia before mainnet and again on Arbitrum One after the broadcast. Check the bytecode, then the roles.

Write the deployed addresses to `addresses.json` using the names in `script/verify-deployed.py`. Two timelocks share `FxTimelock`:

```bash
cd contracts
python3 script/verify-deployed.py --rpc-url https://arb1.arbitrum.io/rpc addresses.json
```

The script reads code only. `addresses.json` must include `Deployer` as one address and a `roles` object with `launcher`, `safe`, and `guardian`. The script fails if either is missing or is a list. It checks `launcher()`, `expectedSafe()`, and `expectedGuardian()`, compares `children()` with the addresses in the file, and checks `codeHashes()` against `deploy/expected-hashes.json`. For contracts with immutables it zeros those slots, using `immutableReferences` in the Forge artifact, and then checks keccak256 of the runtime. On chain id 42161, `vault.asset()` must be native USDC and `StorkPublisher.stork()` must be the official Stork. On any other chain, including the Sepolia rehearsal, both must be contracts and those mainnet equalities are not applied. `insuranceFund()` and `protocolFeeRecipient()` must be the main Safe. A call that cannot be decoded, including a wrong Vault address, is reported as a failed check. Do not treat the deploy as finished if this command exits non-zero.

On Arbiscan and on Sourcify, verify with the standard JSON input produced by `forge build --build-info`. The input is `contracts/out/build-info/*.json`. Submit that compiler input, solc 0.8.24, optimizer on, 200 runs, via IR, Cancun. Sourcify and Arbiscan recompile and match the immutables from the constructor arguments. Do not paste a flattened source that drops the metadata hash.

Also check on Arbiscan: `owner()` is the 3-day timelock, `criticalAdmin()` is the 14-day timelock, `guardian()` is the pause key, `perpEngine()` and `openPnlSource()` are the new engine, `tradeModule()` is the module whose code was just verified, both timelocks' `safe()` is the FXED Safe, and every market is listed on the vault.
11. Point the backend and the frontend at the new addresses. The EIP-712 domain name is `FXED`, version `1`, and `verifyingContract` is the new engine. Old signatures will not verify.

```
FXED_PERP_ENGINE_ADDRESS=
FXED_VAULT_ADDRESS=
FXED_POSITION_STORAGE_ADDRESS=
FXED_FEE_MANAGER_ADDRESS=
FXED_ORACLE_ADDRESS=
NEXT_PUBLIC_PERP_ENGINE_ADDRESS=
NEXT_PUBLIC_VAULT_ADDRESS=
NEXT_PUBLIC_FEE_MANAGER_ADDRESS=
NEXT_PUBLIC_POSITION_STORAGE_ADDRESS=
```

New events the indexers should read: `FeeSplit`, `PayoutQueued`, `PayoutClaimed`, `ProfitCapped`, `FeeCapped`, `BadDebtAbsorbed`, `InsuranceDrawn`, `OpenInterestUpdated`, `PayoutReserveSet`, `RedeemRequested`, `RedeemClaimed`.

12. Follow the switch order at the top of this file: backend with `FRONTEND_URL=https://app.fxed.xyz`, Vite app, main Safe seed deposit, `REAL_TRADING_OPENS=true`, then the smallest long and short open and close. `BOTS_ENABLED` stays false. If a smoke open or close fails, set `REAL_TRADING_OPENS=false` immediately. Opens on the engine stay unpaused. The operator posts a fresh signed Stork update for a pair before the first trade on that pair.

## Old system

Do not point this engine at the live vault, and do not send the live vault's `setPerpEngine` at a new engine. LPs who want the new system redeem from the live vault and deposit here themselves. There is no migration of shares.
