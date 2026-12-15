#!/usr/bin/env python3
"""The probe: evaluate the watch set against your own node, no builder, no signer, no cost.

Statically calls the solver's runtime bytecode with the same calldata the builder would use,
on the head block of your local node. The cheapest possible smoke test: it answers "is the
wiring right and what does the compute say about the market as it is" before any admission or
deployment question arises. On a quiet market the answer is a revert with NoProfit(), and that
is the correct answer.

Usage: python3 ops/probe.py [watchset.json]
  BEX_RPC_HTTP  mainnet JSON-RPC (default http://127.0.0.1:8545)
"""
import json, os, sys
import requests
from eth_abi import encode
from eth_utils import keccak

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
RPC = os.environ.get("BEX_RPC_HTTP", "http://127.0.0.1:8545")
SPLIT_MAIN = "0x2ed6c4B5dA6378c7897AC67Ba9e43102Feb694EE"

solver_hex = open(os.path.join(ROOT, "contracts", "out-runtime", "solver.hex")).read().strip()
solver_bytes = bytes.fromhex(solver_hex[2:] if solver_hex.startswith("0x") else solver_hex)

watch_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "example-watchset.json")
entries = [tuple(e[k] for k in ("split", "accounts", "percent_allocations", "distributor_fee")) for e in json.load(open(watch_path))]

SOLVE_SIG = "solve(((address,address[],uint32[],uint32)[],uint256,uint256,uint256,uint256,address,bytes32))"
probe_addr = "0x0000000000000000000000000000000000000001"
tag = b"\x00" * 32
# the same economics ops/run.sh writes into watchset.toml: floor 0.002 ETH, 1 gwei model,
# 250k execute gas, 5000 bps builder share
params = (entries, 2_000_000_000_000_000, 1_000_000_000, 250_000, 5000, probe_addr, tag)
enc = encode(["((address,address[],uint32[],uint32)[],uint256,uint256,uint256,uint256,address,bytes32)"], [params])
calldata = "0x" + (keccak(text=SOLVE_SIG)[:4] + enc).hex()

# install the solver at a throwaway address via eth_call state override
override_addr = "0x" + keccak(text="claims-probe")[-20:].hex()
body = {
    "jsonrpc": "2.0", "id": 1, "method": "eth_call",
    "params": [
        {"to": override_addr, "data": calldata},
        "latest",
        {override_addr: {"code": "0x" + solver_bytes.hex()}},
    ],
}
r = requests.post(RPC, json=body, timeout=30).json()
ERRORS = {"0xe39aafee": "NoProfit()", "0x019af637": "BadParams()",
          "0xf896186e": "ProfitBelowPlan()", "0x2171b80b": "BadPlan()",
          "0xecd588fb": "InclusionBarUnpayable()"}
if "result" in r and r["result"] != "0x":
    print(f"SOLVE RETURNED A PLAN ({len(r['result'])//2 - 1} bytes): a split is claimable right now")
    print("the next step is simulate, not probe: ops/run.sh simulate")
elif "error" in r:
    data = r["error"].get("data", "") or ""
    sel = data[:10] if isinstance(data, str) else ""
    print(f"solver reverted: {sel} = {ERRORS.get(sel, r['error'].get('message', 'unknown'))}")
    if sel == "0xe39aafee":
        print("correct: no watched split clears the floor, and doing nothing is what a quiet")
        print("market is for. for the money path, run the deposit replay: python3 ops/replay.py")
else:
    print("unexpected response:", json.dumps(r)[:300])
