#!/usr/bin/env python3
"""Pin and check keccak256 of creation and runtime bytecode.

Creation hashes are the bytes passed to Deployer (type(C).creationCode).
Runtime hashes are forge's deployed bytecode, with immutables still zero.
Contracts in immutable_runtime do not have extcodehash equal to that runtime
hash until the post-deploy script zeros the immutable slots.

    python3 script/bytecode-hashes.py --write
    python3 script/bytecode-hashes.py --check
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "deploy" / "expected-hashes.json"
NAMES = [
    "FxTimelock",
    "DelegateRegistry",
    "FeeManager",
    "PositionStorage",
    "Vault",
    "PerpEngine",
    "PerpTradeModule",
    "StorkPublisher",
    "Deployer",
]
IMMUTABLE = ["FxTimelock", "Vault", "PerpEngine", "PerpTradeModule", "StorkPublisher"]
TOOLCHAIN = {
    "solc": "0.8.24",
    "evm": "cancun",
    "via_ir": True,
    "optimizer": True,
    "optimizer_runs": 200,
    "foundry": "v1.10.1",
    "foundry_commit": "7c15a1dd0ca75f2b4d6d7961ac55aacbe5cf6378",
    "forge_std": "v1.17.0",
    "forge_std_commit": "f3dae6e6ee381f25eb6a246f7da9b85c91a68219",
    "openzeppelin": "v5.6.0",
    "openzeppelin_commit": "56a3de2cea907c9a500d32e70c275f68393b7ba6",
}


def inspect(name: str, field: str) -> str:
    out = subprocess.check_output(["forge", "inspect", name, field], cwd=ROOT, text=True)
    return out.strip()


def keccak(code: str) -> str:
    out = subprocess.check_output(["cast", "keccak", code], cwd=ROOT, text=True)
    return out.strip()


def current() -> dict:
    creation = {}
    runtime = {}
    for name in NAMES:
        creation[name] = keccak(inspect(name, "bytecode"))
        runtime[name] = keccak(inspect(name, "deployedBytecode"))
    return {
        "toolchain": TOOLCHAIN,
        "creation": creation,
        "runtime": runtime,
        "immutable_runtime": IMMUTABLE,
        "note": (
            "creation is keccak256 of the code passed to Deployer. "
            "runtime is keccak256 of the compiler deployed bytecode, with immutables still zero. "
            "extcodehash matches runtime only when the contract has no immutables. "
            "script/verify-deployed.py zeros immutable slots before comparing."
        ),
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--write", action="store_true")
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    got = current()
    if args.write:
        OUT.parent.mkdir(parents=True, exist_ok=True)
        OUT.write_text(json.dumps(got, indent=2) + "\n")
        print(f"wrote {OUT}")
        return 0
    if not OUT.exists():
        print(f"missing {OUT}; run --write", file=sys.stderr)
        return 1
    exp = json.loads(OUT.read_text())
    bad = []
    for kind in ("creation", "runtime"):
        for name in NAMES:
            if exp[kind][name] != got[kind][name]:
                bad.append(f"{kind}.{name} expected {exp[kind][name]} got {got[kind][name]}")
    if exp.get("toolchain") != got["toolchain"]:
        bad.append("toolchain metadata changed")
    if bad:
        print("\n".join(bad), file=sys.stderr)
        return 1
    print("bytecode hashes match deploy/expected-hashes.json")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
