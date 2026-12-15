#!/usr/bin/env python3
"""Check the shipping artifacts that script/build.sh writes, and print their sizes and hashes.

For each contract this repo ships: the compiler settings it was built with, its ABI against the pin in docs/abi/,
and the EIP-170 and EIP-3860 size limits. The core's book, extension and sentinel (built by the core's own project)
are listed too, sizes and hashes only. `runtime_hash` is the first 16 hex digits of the sha256 of the deployed
bytecode's hex string, as the README's table records it. Any mismatch fails.
"""
import hashlib
import json
from pathlib import Path

ROOT = next(p for p in Path(__file__).resolve().parents if (p / "foundry.toml").exists())
SOLC = "0.8.38+commit.1835d247"
EIP170_RUNTIME = 24_576
EIP3860_INITCODE = 49_152

# (contract, build directory, optimizer runs): the router and OloFlashUncross ship from the hirun profile; Broker,
# FlipStrategy and their factories from the broker profile (foundry.toml).
OURS = [
    ("OloRouter", "out-hirun", 20_000),
    ("OloFlashUncross", "out-hirun", 20_000),
    ("Broker", "out-broker", 120),
    ("BrokerFactory", "out-broker", 120),
    ("FlipStrategy", "out-broker", 120),
    ("FlipStrategyFactory", "out-broker", 120),
]
CORE = [
    ("OloBook", "lib/v1-core/out-hirun"),
    ("OloBookExt", "lib/v1-core/out-hirun"),
    ("OloSentinel", "lib/v1-core/out-sentinel"),
]


def load(contract, out):
    return json.loads((ROOT / out / f"{contract}.sol" / f"{contract}.json").read_text())


def row(contract, out, artifact):
    runtime = artifact["deployedBytecode"]["object"]
    initcode = artifact["bytecode"]["object"]
    size = len(runtime.removeprefix("0x")) // 2
    init_size = len(initcode.removeprefix("0x")) // 2
    assert size <= EIP170_RUNTIME, (contract, "EIP-170", size)
    assert init_size <= EIP3860_INITCODE, (contract, "EIP-3860", init_size)
    return {
        "contract": contract,
        "artifact": f"{out}/{contract}.sol/{contract}.json",
        "runtime_bytes": size,
        "eip170_margin": EIP170_RUNTIME - size,
        "initcode_bytes": init_size,
        "runtime_hash": hashlib.sha256(runtime.encode()).hexdigest()[:16],
    }


rows = []
for contract, out, runs in OURS:
    artifact = load(contract, out)
    metadata = artifact["metadata"]
    if isinstance(metadata, str):
        metadata = json.loads(metadata)
    settings = metadata["settings"]
    assert metadata["compiler"]["version"] == SOLC, (contract, metadata["compiler"]["version"])
    assert settings["optimizer"] == {"enabled": True, "runs": runs}, (contract, settings["optimizer"])
    assert settings["viaIR"] and settings["evmVersion"] == "cancun", contract
    pin = json.loads((ROOT / "docs" / "abi" / f"{contract}.abi.json").read_text())
    assert artifact["abi"] == pin, f"{contract}: the ABI differs from docs/abi/{contract}.abi.json"
    rows.append(row(contract, out, artifact))
for contract, out in CORE:
    rows.append(row(contract, out, load(contract, out)))

print(json.dumps({"compiler": SOLC, "artifacts": rows}, indent=2))
