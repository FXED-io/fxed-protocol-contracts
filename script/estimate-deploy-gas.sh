#!/usr/bin/env bash
# Estimate DeployFresh against a local Anvil fork of Arbitrum One.
# Uses eth_estimateGas / the receipt gasUsed of transactions sent only to that
# local fork. It does not broadcast to a public network and it reads no key.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

RPC="${ARBITRUM_RPC_URL:-https://arb1.arbitrum.io/rpc}"
PORT="${ANVIL_PORT:-8545}"
ANVIL="http://127.0.0.1:${PORT}"
SENDER="0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266"
ANVIL_PID=""

cleanup() {
  if [[ -n "${ANVIL_PID}" ]]; then
    kill "${ANVIL_PID}" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

anvil --fork-url "$RPC" --port "$PORT" --silent >/tmp/fxed-anvil-estimate.log 2>&1 &
ANVIL_PID=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  if cast chain-id --rpc-url "$ANVIL" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
cast chain-id --rpc-url "$ANVIL" >/dev/null

CHAIN="$(cast chain-id --rpc-url "$ANVIL")"
SAFE_ADDRESS="${SAFE_ADDRESS:-0xE8a7072397d8877511343B5AF17199dc266501Fa}"
GUARDIAN_SAFE="${GUARDIAN_SAFE:-0x1111111111111111111111111111111111111111}"
OPERATOR_ADDRESS="${OPERATOR_ADDRESS:-0x2222222222222222222222222222222222222222}"
KEEPER_ADDRESS="${KEEPER_ADDRESS:-0x3333333333333333333333333333333333333333}"
if [[ "$CHAIN" != "42161" ]]; then
  : "${QUOTE_TOKEN:?QUOTE_TOKEN is required when the fork is not Arbitrum One}"
  : "${STORK_ADDRESS:?STORK_ADDRESS is required when the fork is not Arbitrum One}"
fi
SAFE_ADDRESS="$SAFE_ADDRESS" \
GUARDIAN_SAFE="$GUARDIAN_SAFE" \
OPERATOR_ADDRESS="$OPERATOR_ADDRESS" \
KEEPER_ADDRESS="$KEEPER_ADDRESS" \
forge script script/DeployFresh.s.sol \
  --fork-url "$ANVIL" \
  --sender "$SENDER" \
  --unlocked \
  --broadcast \
  --non-interactive \
  >/tmp/fxed-estimate-script.log

python3 - << PY
import json, glob, subprocess
paths = [p for p in glob.glob("broadcast/DeployFresh.s.sol/*/run-latest.json") if "/dry-run/" not in p]
doc = json.load(open(paths[-1]))
print(f"transactions {len(doc['transactions'])}")
total = 0
for i, tx in enumerate(doc["transactions"], 1):
    raw = tx["transaction"]
    data = raw.get("input") or "0x"
    nbytes = (len(data) - 2) // 2
    h = tx["hash"]
    rec = subprocess.check_output(["cast", "receipt", h, "gasUsed", "--rpc-url", "${ANVIL}"], text=True).strip()
    gas = int(rec, 16) if rec.startswith("0x") else int(rec)
    total += gas
    name = tx.get("function") or tx.get("transactionType")
    print(f"tx{i} {name} gasUsed={gas} calldataBytes={nbytes} rlpLimit=95000")
print(f"totalGasUsed={total}")
print("blockGasLimit=32000000")
print("sequencerMaxTxDataSize=95000")
addrs = {
    "FxTimelock": [],
    "Deployer": doc["transactions"][0]["contractAddress"],
    "roles": {
        "launcher": "${SENDER}",
        "safe": "${SAFE_ADDRESS}",
        "guardian": "${GUARDIAN_SAFE}",
    },
}
for tx in doc["transactions"]:
    for c in tx.get("additionalContracts") or []:
        name = c.get("contractName")
        addr = c.get("address")
        if name == "FxTimelock":
            addrs["FxTimelock"].append(addr)
        elif name:
            addrs[name] = addr
open("/tmp/fxed-addresses.json","w").write(json.dumps(addrs, indent=2))
print("wrote /tmp/fxed-addresses.json")
PY
python3 script/verify-deployed.py --rpc-url "$ANVIL" /tmp/fxed-addresses.json
echo "forge script log tail:"
tail -15 /tmp/fxed-estimate-script.log
