#!/usr/bin/env python3
"""Compare extcodehash of deployed contracts with the pinned runtime hashes.

Contracts with immutables embed constructor values in the runtime code, so the
on-chain code is compared after those slots are set back to zero, which is how
`forge inspect <name> deployedBytecode` records them.

    python3 script/verify-deployed.py --rpc-url https://arb1.arbitrum.io/rpc addresses.json

addresses.json maps the pinned name to one or more deployed addresses. Two
timelocks share the FxTimelock bytecode:

    {
      "Deployer": "0xDeployer",
      "roles": {
        "launcher": "0xThrowawayGasEoa",
        "safe": "0xFxedSafe",
        "guardian": "0xPauseSafe"
      },
      "FxTimelock": ["0xOwnerTimelock", "0xCriticalTimelock"],
      "Vault": "0x...",
      "PerpEngine": "0x...",
      "PerpTradeModule": "0x...",
      "PositionStorage": "0x...",
      "FeeManager": "0x...",
      "StorkPublisher": "0x...",
      "DelegateRegistry": "0x..."
    }

`Deployer` is one address. `roles` is required. `FxTimelock` is the owner timelock, then the critical timelock, in that order. The script reads code and view calls. It does not send a transaction.
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HASHES = ROOT / "deploy" / "expected-hashes.json"
NATIVE_USDC = "0xaf88d065e77c8cC2239327C5EDb3A432268e5831"
ZERO = "0x" + "0" * 40
CHILD_LABELS = (
    "timelock",
    "criticalTimelock",
    "delegates",
    "fees",
    "store",
    "vault",
    "publisher",
    "engine",
)
ARTIFACTS = {
    "FxTimelock": "out/FxTimelock.sol/FxTimelock.json",
    "DelegateRegistry": "out/DelegateRegistry.sol/DelegateRegistry.json",
    "FeeManager": "out/FeeManager.sol/FeeManager.json",
    "PositionStorage": "out/PositionStorage.sol/PositionStorage.json",
    "Vault": "out/Vault.sol/Vault.json",
    "PerpEngine": "out/PerpEngine.sol/PerpEngine.json",
    "PerpTradeModule": "out/PerpTradeModule.sol/PerpTradeModule.json",
    "StorkPublisher": "out/StorkPublisher.sol/StorkPublisher.json",
    "Deployer": "out/Deployer.sol/Deployer.json",
}


def keccak(code: str) -> str:
    return subprocess.check_output(["cast", "keccak", code], cwd=ROOT, text=True).strip()


def on_chain_code(rpc: str, address: str) -> str:
    return subprocess.check_output(["cast", "code", address, "--rpc-url", rpc], cwd=ROOT, text=True).strip()


def zero_immutables(code: str, refs: dict) -> str:
    raw = bytearray.fromhex(code[2:] if code.startswith("0x") else code)
    for slots in refs.values():
        for slot in slots:
            start = int(slot["start"])
            length = int(slot["length"])
            raw[start : start + length] = b"\x00" * length
    return "0x" + raw.hex()


def artifact_runtime(name: str) -> tuple[str, dict]:
    doc = json.loads((ROOT / ARTIFACTS[name]).read_text())
    deployed = doc["deployedBytecode"]
    if isinstance(deployed, str):
        return deployed, {}
    return deployed["object"], deployed.get("immutableReferences") or {}


OFFICIAL_STORK = "0xacC0a0cF13571d30B4b8637996F5D6D774d4fd62"


def cast_call(rpc: str, address: str, sig: str) -> str:
    return subprocess.check_output(
        ["cast", "call", address, sig, "--rpc-url", rpc],
        cwd=ROOT,
        text=True,
        stderr=subprocess.PIPE,
    ).strip()


def call_or_none(rpc: str, address: str, sig: str, bad: list, label: str) -> str | None:
    try:
        return cast_call(rpc, address, sig)
    except subprocess.CalledProcessError as exc:
        detail = (exc.stderr or exc.stdout or "").strip().splitlines()
        text = detail[-1] if detail else "cast call failed"
        bad.append(f"{label} on {address} failed: {text}")
        return None


def same(left: str, right: str) -> bool:
    return left.lower() == right.lower()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--rpc-url", required=True)
    parser.add_argument("addresses")
    args = parser.parse_args()
    pinned = json.loads(HASHES.read_text())
    expected = pinned["runtime"]
    creation = pinned["creation"]
    listed = json.loads(Path(args.addresses).read_text())
    bad = []
    deployer = listed.get("Deployer")
    if not isinstance(deployer, str) or not deployer.startswith("0x"):
        bad.append("addresses.json Deployer must be one address; the creation-code check does not run without it")
        deployer = None
    roles = listed.get("roles")
    if not isinstance(roles, dict) or any(not isinstance(roles.get(key), str) for key in ("launcher", "safe", "guardian")):
        bad.append("addresses.json roles must be an object with launcher, safe, and guardian addresses")
        roles = None
    if deployer is not None:
        hashes = call_or_none(
            args.rpc_url,
            deployer,
            "codeHashes()(bytes32,bytes32,bytes32,bytes32,bytes32,bytes32,bytes32)",
            bad,
            "Deployer codeHashes()",
        )
        raw = hashes.split() if hashes is not None else None
        names = [
            "FxTimelock",
            "DelegateRegistry",
            "FeeManager",
            "PositionStorage",
            "Vault",
            "StorkPublisher",
            "PerpEngine",
        ]
        if raw is None:
            pass
        elif len(raw) != len(names):
            bad.append(f"Deployer codeHashes() returned {len(raw)} words")
        else:
            for name, got in zip(names, raw):
                if not same(got, creation[name]):
                    bad.append(f"Deployer codeHashes {name} {got} != {creation[name]}")
                else:
                    print(f"ok creation {name} {got}")
        if roles is not None:
            for getter, key in (("launcher()", "launcher"), ("expectedSafe()", "safe"), ("expectedGuardian()", "guardian")):
                got = call_or_none(args.rpc_url, deployer, f"{getter}(address)", bad, f"Deployer {getter}")
                if got is None:
                    continue
                if not same(got, roles[key]):
                    bad.append(f"Deployer {getter} {got} != roles.{key} {roles[key]}")
                else:
                    print(f"ok {getter} {got}")
        children_raw = call_or_none(
            args.rpc_url,
            deployer,
            "children()(address,address,address,address,address,address,address,address)",
            bad,
            "Deployer children()",
        )
        children = children_raw.split() if children_raw is not None else []
        timelocks = listed.get("FxTimelock")
        if not isinstance(timelocks, list) or len(timelocks) != 2 or any(not isinstance(item, str) for item in timelocks):
            bad.append("FxTimelock must be [owner timelock, critical timelock]")
            timelocks = None
        if children_raw is not None and len(children) != len(CHILD_LABELS):
            bad.append(f"Deployer children() returned {len(children)} words")
        elif timelocks is not None:
            expected_children = [
                timelocks[0],
                timelocks[1],
                listed.get("DelegateRegistry"),
                listed.get("FeeManager"),
                listed.get("PositionStorage"),
                listed.get("Vault"),
                listed.get("StorkPublisher"),
                listed.get("PerpEngine"),
            ]
            for label, exp, got in zip(CHILD_LABELS, expected_children, children):
                if label == "engine" and same(got, ZERO):
                    if isinstance(exp, str):
                        bad.append(f"children().engine is zero but addresses.json lists PerpEngine {exp}")
                    else:
                        print("ok child engine absent")
                    continue
                if not isinstance(exp, str) or not same(exp, got):
                    bad.append(f"children().{label} {got} != addresses.json {exp}")
                else:
                    print(f"ok child {label} {got}")
            vault_addr = listed.get("Vault") if isinstance(listed.get("Vault"), str) else children[CHILD_LABELS.index("vault")]
            chain = subprocess.check_output(["cast", "chain-id", "--rpc-url", args.rpc_url], cwd=ROOT, text=True).strip()
            if not isinstance(vault_addr, str) or not vault_addr.startswith("0x"):
                bad.append("Vault must be one address before asset, insurance, and protocol checks")
            else:
                asset = call_or_none(args.rpc_url, vault_addr, "asset()(address)", bad, "vault.asset()")
                if asset is not None and chain == "42161" and not same(asset, NATIVE_USDC):
                    bad.append(f"vault.asset() {asset} != native USDC {NATIVE_USDC}")
                elif asset is not None and chain == "42161":
                    print(f"ok vault.asset {asset}")
                elif asset is not None:
                    code = on_chain_code(args.rpc_url, asset)
                    if code in ("0x", "0x0", ""):
                        bad.append(f"vault.asset() {asset} has no code on chain {chain}")
                    else:
                        print(f"ok vault.asset {asset} on chain {chain}")
                if roles is not None:
                    for getter in ("insuranceFund()", "protocolFeeRecipient()"):
                        got = call_or_none(args.rpc_url, vault_addr, f"{getter}(address)", bad, f"vault.{getter}")
                        if got is None:
                            continue
                        if not same(got, roles["safe"]):
                            bad.append(f"vault.{getter} {got} != main Safe {roles['safe']}")
                        else:
                            print(f"ok vault.{getter} {got}")
            publisher = listed.get("StorkPublisher")
            if isinstance(publisher, str):
                stork = call_or_none(args.rpc_url, publisher, "stork()(address)", bad, "publisher.stork()")
                if stork is not None and chain == "42161" and not same(stork, OFFICIAL_STORK):
                    bad.append(f"publisher.stork() {stork} != official Stork {OFFICIAL_STORK}")
                elif stork is not None and chain == "42161":
                    print(f"ok publisher.stork {stork}")
                elif stork is not None:
                    code = on_chain_code(args.rpc_url, stork)
                    if code in ("0x", "0x0", ""):
                        bad.append(f"publisher.stork() {stork} has no code on chain {chain}")
                    else:
                        print(f"ok publisher.stork {stork} on chain {chain}")
            else:
                bad.append("StorkPublisher must be one address so the Stork check can run")
    for name, value in listed.items():
        if name not in ARTIFACTS:
            if name not in ("roles", "meta"):
                bad.append(f"unknown addresses.json key {name}")
            continue
        if name == "Deployer" and not isinstance(value, str):
            continue
        addrs = value if isinstance(value, list) else [value]
        _, refs = artifact_runtime(name)
        for addr in addrs:
            code = on_chain_code(args.rpc_url, addr)
            if code in ("0x", "0x0", ""):
                bad.append(f"{name} {addr} has no code")
                continue
            normalized = zero_immutables(code, refs) if refs else code
            got = keccak(normalized)
            if got != expected[name]:
                bad.append(f"{name} {addr} extcodehash {got} != {expected[name]}")
            else:
                print(f"ok {name} {addr} {got}")
    if bad:
        print("\n".join(bad), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
