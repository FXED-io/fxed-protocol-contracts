#!/usr/bin/env bash
# Simulate DeployFresh against Arbitrum Sepolia. This does not broadcast.
# The operator adds --broadcast and a throwaway key only after this simulation succeeds.
# See contracts/docs/redeploy-runbook.md step 7.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

RPC="${ARBITRUM_SEPOLIA_RPC_URL:-https://sepolia-rollup.arbitrum.io/rpc}"
# Circle native USDC on Arbitrum Sepolia.
# https://developers.circle.com/stablecoins/usdc-contract-addresses
QUOTE_TOKEN="${QUOTE_TOKEN:-0x75faf114eafb1BDbe2F0316DF893fd58CE46AA4d}"
# Official Stork pull oracle on Arbitrum Sepolia.
# https://docs.stork.network/resources/contract-addresses/evm
STORK_ADDRESS="${STORK_ADDRESS:-0x7Bb9740FdcbD91866CaFEd099C36445Ea8140627}"

: "${SAFE_ADDRESS:?set SAFE_ADDRESS to the rehearsal Safe}"
: "${GUARDIAN_SAFE:?set GUARDIAN_SAFE to the rehearsal pause Safe}"
: "${OPERATOR_ADDRESS:?set OPERATOR_ADDRESS}"
: "${KEEPER_ADDRESS:?set KEEPER_ADDRESS}"

CHAIN="$(cast chain-id --rpc-url "$RPC")"
if [[ "$CHAIN" != "421614" ]]; then
  echo "Arbitrum Sepolia chain id is 421614, the RPC returned ${CHAIN}" >&2
  exit 1
fi

echo "DeployFresh simulation on Arbitrum Sepolia ${RPC}"
echo "QUOTE_TOKEN=${QUOTE_TOKEN}"
echo "STORK_ADDRESS=${STORK_ADDRESS}"
echo "No transaction is broadcast."

QUOTE_TOKEN="$QUOTE_TOKEN" \
STORK_ADDRESS="$STORK_ADDRESS" \
SAFE_ADDRESS="$SAFE_ADDRESS" \
GUARDIAN_SAFE="$GUARDIAN_SAFE" \
OPERATOR_ADDRESS="$OPERATOR_ADDRESS" \
KEEPER_ADDRESS="$KEEPER_ADDRESS" \
forge script script/DeployFresh.s.sol --fork-url "$RPC"
