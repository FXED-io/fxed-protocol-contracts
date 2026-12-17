# FXED smart contracts

Solidity source of the FXED protocol contracts deployed on **Arbitrum One** (chain 42161) on 8 December 2026.
FXED is an on-chain perpetuals platform for forex, metals and indices. USDC stays in the user's own wallet and the vault is the counterparty.

## Deployed contracts (Arbitrum One)

| Contract | Address | Sourcify |
|---|---|---|
| PerpEngine | [0x42E7a86583040629C733472d202a6b64b2685E03](https://arbiscan.io/address/0x42E7a86583040629C733472d202a6b64b2685E03) | [exact match](https://repo.sourcify.dev/42161/0x42E7a86583040629C733472d202a6b64b2685E03) |
| PerpTradeModule | [0x4A98785d03Fc03e198B170db6fa1853b834813Bf](https://arbiscan.io/address/0x4A98785d03Fc03e198B170db6fa1853b834813Bf) | [exact match](https://repo.sourcify.dev/42161/0x4A98785d03Fc03e198B170db6fa1853b834813Bf) |
| Vault (vFX) | [0x8C5625cD464bb717445b817Aba462607D002223e](https://arbiscan.io/address/0x8C5625cD464bb717445b817Aba462607D002223e) | [exact match](https://repo.sourcify.dev/42161/0x8C5625cD464bb717445b817Aba462607D002223e) |
| PositionStorage | [0xbbBB94305C3AB5de04f0C5f306eb5D53cB49228F](https://arbiscan.io/address/0xbbBB94305C3AB5de04f0C5f306eb5D53cB49228F) | [exact match](https://repo.sourcify.dev/42161/0xbbBB94305C3AB5de04f0C5f306eb5D53cB49228F) |
| FeeManager | [0x9c0BDeEB512F390274dbB46504417D3aEc57Ab53](https://arbiscan.io/address/0x9c0BDeEB512F390274dbB46504417D3aEc57Ab53) | [exact match](https://repo.sourcify.dev/42161/0x9c0BDeEB512F390274dbB46504417D3aEc57Ab53) |
| StorkPublisher | [0x8776F2caEADd0F86A8bEDA6c0A3721e2a54aE0ba](https://arbiscan.io/address/0x8776F2caEADd0F86A8bEDA6c0A3721e2a54aE0ba) | [exact match](https://repo.sourcify.dev/42161/0x8776F2caEADd0F86A8bEDA6c0A3721e2a54aE0ba) |
| DelegateRegistry | [0xb543c472788c8aa34080F37895fE20594955E183](https://arbiscan.io/address/0xb543c472788c8aa34080F37895fE20594955E183) | [exact match](https://repo.sourcify.dev/42161/0xb543c472788c8aa34080F37895fE20594955E183) |
| Owner timelock (Timelock3d, FxTimelock) | [0x3E3541960318120fB15E4BE508265b2E7e7B347a](https://arbiscan.io/address/0x3E3541960318120fB15E4BE508265b2E7e7B347a) | [exact match](https://repo.sourcify.dev/42161/0x3E3541960318120fB15E4BE508265b2E7e7B347a) |
| Critical timelock (Timelock14d, FxTimelock) | [0x69A25D53f91179B46f3d8Ba530be2d0B155028e6](https://arbiscan.io/address/0x69A25D53f91179B46f3d8Ba530be2d0B155028e6) | [exact match](https://repo.sourcify.dev/42161/0x69A25D53f91179B46f3d8Ba530be2d0B155028e6) |
| Deployer (deploy-only) | [0xb00204A911eCb94A052738C93810bf9CC440499C](https://arbiscan.io/address/0xb00204A911eCb94A052738C93810bf9CC440499C) | [exact match](https://repo.sourcify.dev/42161/0xb00204A911eCb94A052738C93810bf9CC440499C) |

External contracts: native USDC `0xaf88d065e77c8cC2239327C5EDb3A432268e5831`, Stork `0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62`.
Governance Safes: main Safe `0xE8a7072397d8877511343B5AF17199dc266501Fa`, Guardian Safe `0x2d629dF1882893DB9138D7F426b52fEB9c7b95C6`.

All ten contracts were verified on Sourcify on 17 December 2026 with an exact match on both creation and runtime bytecode.
Deployment record: [`deployments/arbitrum-one.json`](deployments/arbitrum-one.json).

## Build

Pinned toolchain: Foundry v1.10.1, solc 0.8.24, optimizer enabled with 200 runs, via IR, EVM version Cancun.
Dependencies: forge-std v1.17.0 and OpenZeppelin Contracts v5.6.0 (vendored under `lib/`).

```bash
forge build
FORK_URL=https://arb1.arbitrum.io/rpc forge test
```

Check the deployed bytecode against the pinned hashes:

```bash
python3 script/verify-deployed.py --rpc-url https://arb1.arbitrum.io/rpc deployments/arbitrum-one.json
```

## Audit status

**Not audited.** No external audit report has been published for these contracts. Do not treat them as audited until a dated report is published.

## License

MIT. `src/stork/StorkStructs.sol` is Apache-2.0 (from Stork). Vendored libraries keep their own licenses (forge-std: MIT or Apache-2.0; OpenZeppelin Contracts: MIT).
