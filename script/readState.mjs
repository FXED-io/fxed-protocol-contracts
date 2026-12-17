/**
 * Read-only snapshot of the live Arbitrum engine and vault, plus a Safe
 * Transaction Builder batch for the redeploy. No private key. No broadcast.
 *
 *   node contracts/script/readState.mjs
 *
 * NEW_ENGINE in the Safe JSON is a placeholder. Replace it after the deploy.
 */
import { encodeFunctionData, createPublicClient, http, toBytes, toHex } from 'viem'
import { arbitrum } from 'viem/chains'
import { writeFileSync, mkdirSync } from 'node:fs'

function symToBytes32(sym) {
  const bytes = toBytes(sym)
  const padded = new Uint8Array(32)
  padded.set(bytes.slice(0, 32))
  return toHex(padded)
}

const RPC = process.env.ARB_RPC_URL || 'https://arb1.arbitrum.io/rpc'
const ENGINE = '0x793d062b53331Fa02A2397b1E72e3D7e8Bb77aA0'
const VAULT = '0xf01737A20468b8e05990dCC1CfCF16AE3efa2979'
const STORK = '0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62'
const NEW_ENGINE = '0x1111111111111111111111111111111111111111'

const PAIRS = [
  ['EUR/USD', 200], ['GBP/USD', 200], ['USD/JPY', 200], ['USD/CHF', 200],
  ['AUD/USD', 200], ['USD/CAD', 200], ['NZD/USD', 200], ['XAU/USD', 200],
  ['XAG/USD', 200], ['BTC/USD', 50], ['ETH/USD', 50], ['NVDA/USD', 20],
  ['TSLA/USD', 20], ['AAPL/USD', 20], ['SPY/USD', 20], ['QQQ/USD', 20],
  ['COIN/USD', 20], ['SPCX/USD', 20], ['ANT/USD', 20],
]

const engineAbi = [
  { type: 'function', name: 'owner', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'operator', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'vault', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'oracle', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'posStorage', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'feeManager', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'minMargin', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'maxLeverage', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'liquidationThresholdBps', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'feeBps', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'protocolShareBps', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'validPairs', stateMutability: 'view', inputs: [{ type: 'bytes32' }], outputs: [{ type: 'bool' }] },
  { type: 'function', name: 'totalLongOI', stateMutability: 'view', inputs: [{ type: 'bytes32' }], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'totalShortOI', stateMutability: 'view', inputs: [{ type: 'bytes32' }], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'setOperator', stateMutability: 'nonpayable', inputs: [{ type: 'address' }], outputs: [] },
  { type: 'function', name: 'addLiquidator', stateMutability: 'nonpayable', inputs: [{ type: 'address' }], outputs: [] },
  { type: 'function', name: 'setParams', stateMutability: 'nonpayable', inputs: [{ type: 'uint256' }, { type: 'uint256' }, { type: 'uint256' }, { type: 'uint256' }, { type: 'uint256' }], outputs: [] },
  { type: 'function', name: 'setPriceBound', stateMutability: 'nonpayable', inputs: [{ type: 'uint256' }, { type: 'uint256' }, { type: 'uint256' }], outputs: [] },
  { type: 'function', name: 'setPair', stateMutability: 'nonpayable', inputs: [{ type: 'bytes32' }, { type: 'bool' }], outputs: [] },
  { type: 'function', name: 'setPairLeverageCap', stateMutability: 'nonpayable', inputs: [{ type: 'bytes32' }, { type: 'uint256' }], outputs: [] },
  { type: 'function', name: 'seedOpenInterest', stateMutability: 'nonpayable', inputs: [{ type: 'bytes32' }, { type: 'uint256' }, { type: 'uint256' }], outputs: [] },
]
const vaultAbi = [
  { type: 'function', name: 'owner', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'perpEngine', stateMutability: 'view', inputs: [], outputs: [{ type: 'address' }] },
  { type: 'function', name: 'paused', stateMutability: 'view', inputs: [], outputs: [{ type: 'bool' }] },
  { type: 'function', name: 'totalAssets', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'totalSupply', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'totalMarginLiability', stateMutability: 'view', inputs: [], outputs: [{ type: 'uint256' }] },
  { type: 'function', name: 'setPerpEngine', stateMutability: 'nonpayable', inputs: [{ type: 'address' }], outputs: [] },
]

const client = createPublicClient({ chain: arbitrum, transport: http(RPC) })
const read = (address, abi, functionName, args) => client.readContract({ address, abi, functionName, args })

const pairs = []
for (const [sym, cap] of PAIRS) {
  const id = symToBytes32(sym)
  const [valid, longOI, shortOI] = await Promise.all([
    read(ENGINE, engineAbi, 'validPairs', [id]),
    read(ENGINE, engineAbi, 'totalLongOI', [id]),
    read(ENGINE, engineAbi, 'totalShortOI', [id]),
  ])
  pairs.push({ sym, cap, id, valid, longOI: longOI.toString(), shortOI: shortOI.toString() })
}

const [owner, operator, vault, oracle, posStorage, feeManager, minMargin, maxLeverage, liq, fee, share, vOwner, vEngine, paused, assets, supply, liability] = await Promise.all([
  read(ENGINE, engineAbi, 'owner'),
  read(ENGINE, engineAbi, 'operator'),
  read(ENGINE, engineAbi, 'vault'),
  read(ENGINE, engineAbi, 'oracle'),
  read(ENGINE, engineAbi, 'posStorage'),
  read(ENGINE, engineAbi, 'feeManager'),
  read(ENGINE, engineAbi, 'minMargin'),
  read(ENGINE, engineAbi, 'maxLeverage'),
  read(ENGINE, engineAbi, 'liquidationThresholdBps'),
  read(ENGINE, engineAbi, 'feeBps'),
  read(ENGINE, engineAbi, 'protocolShareBps'),
  read(VAULT, vaultAbi, 'owner'),
  read(VAULT, vaultAbi, 'perpEngine'),
  read(VAULT, vaultAbi, 'paused'),
  read(VAULT, vaultAbi, 'totalAssets'),
  read(VAULT, vaultAbi, 'totalSupply'),
  read(VAULT, vaultAbi, 'totalMarginLiability'),
])

const state = {
  rpc: RPC,
  readAt: new Date().toISOString(),
  engine: ENGINE,
  stork: STORK,
  owner, operator, vault, oracle, posStorage, feeManager,
  minMargin: minMargin.toString(),
  maxLeverage: maxLeverage.toString(),
  liquidationThresholdBps: liq.toString(),
  feeBps: fee.toString(),
  protocolShareBps: share.toString(),
  vaultState: {
    owner: vOwner,
    perpEngine: vEngine,
    paused,
    totalAssets: assets.toString(),
    totalSupply: supply.toString(),
    totalMarginLiability: liability.toString(),
  },
  pairs,
  note: 'Open positions are stored per trader in PositionStorage and are not enumerable from a single call. Open interest above is the engine counter, in USDC 6-decimal notional.',
}

const tx = (to, abi, functionName, args) => ({
  to,
  value: '0',
  data: encodeFunctionData({ abi, functionName, args }),
  contractMethod: { name: functionName, inputs: abi.find(x => x.name === functionName).inputs.map((t, i) => ({ name: `arg${i}`, type: t.type })) },
  contractInputsValues: Object.fromEntries(args.map((a, i) => [`arg${i}`, typeof a === 'bigint' ? a.toString() : a])),
})

const transactions = [
  tx(NEW_ENGINE, engineAbi, 'setOperator', [operator]),
  tx(NEW_ENGINE, engineAbi, 'addLiquidator', [operator]),
  tx(NEW_ENGINE, engineAbi, 'setParams', [minMargin, maxLeverage, liq, fee, share]),
  tx(NEW_ENGINE, engineAbi, 'setPriceBound', [100n, 60n, 50n]),
]
for (const p of pairs) {
  const id = p.id
  transactions.push(tx(NEW_ENGINE, engineAbi, 'setPair', [id, true]))
  transactions.push(tx(NEW_ENGINE, engineAbi, 'setPairLeverageCap', [id, BigInt(p.cap)]))
  if (p.longOI !== '0' || p.shortOI !== '0') {
    transactions.push(tx(NEW_ENGINE, engineAbi, 'seedOpenInterest', [id, BigInt(p.longOI), BigInt(p.shortOI)]))
  }
}
transactions.push(tx(VAULT, vaultAbi, 'setPerpEngine', [NEW_ENGINE]))

const safe = {
  version: '1.0',
  chainId: '42161',
  createdAt: Date.now(),
  meta: {
    name: 'FXED PerpEngine redeploy',
    description: 'Placeholder NEW_ENGINE is 0x1111…1111. Replace every occurrence with the deployed engine before signing. setStorkFeed is not included: the owner must add those calls with Stork encoded_asset_id values. Do not broadcast from this repo.',
  },
  transactions,
}

mkdirSync(new URL('../docs/', import.meta.url), { recursive: true })
writeFileSync(new URL('../docs/onchain-state.json', import.meta.url), JSON.stringify(state, null, 2))
writeFileSync(new URL('../docs/safe-redeploy.json', import.meta.url), JSON.stringify(safe, null, 2))
console.log(JSON.stringify({ owner, operator, vaultEngine: vEngine, paused, assets: assets.toString(), supply: supply.toString(), pairs: pairs.filter(p => p.valid || p.longOI !== '0') }, null, 2))
