#!/usr/bin/env python3
"""The deposit replay: the recipe's end-to-end demonstration against the live builder.

Two runs per invocation:

  ACT 1 - the market as it is. The request with no override: the compute evaluates the watch
          set on the quiet market and correctly refuses. Most of a claims bot's life is
          exactly this silence - splits sit unfunded until someone deposits - and it is worth
          seeing once.

  ACT 2 - the deposit injected. A state override writes a balance onto the watched split
          inside the simulation, the compute prices the bounty on that state, and the
          execute simulates the full atomic path: distributeETH, internal fee credit,
          withdraw sweep, builder paid, remainder to the operator.

Nothing deploys, nothing lands on chain, the simulations cost nothing. The injected balance
is theatre in size but exact in mechanism: the same state override a builder applies is the
same override an attacker could apply to any simulation - which is why the executor's own
floor and SplitMain's own hash check are the load-bearing parts, not the compute's opinion.

Usage:
  python3 ops/replay.py [watchset.json]

  watchset.json: a JSON list of split entries {"split","accounts","percent_allocations",
  "distributor_fee"}, exactly the shape watchset/generate.py emits. Default:
  ops/example-watchset.json.

Environment:
  BEX_SIGNER_FILE   JSON file with the signer key in "private_key" (required)
  BEX_RPC_HTTP      mainnet JSON-RPC (default http://127.0.0.1:4000/rpc/ethereum)
  BEX_ENDPOINT      builder endpoint (default https://rpc.eurekabuilder.xyz)

Needs: python3 with eth_abi, eth_account, eth_utils, requests - pip install eth-abi eth-account eth-utils requests
"""
import json, os, sys, uuid
import requests
from eth_abi import encode
from eth_account import Account
from eth_account.messages import encode_defunct
from eth_utils import keccak

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)

RPC = os.environ.get("BEX_RPC_HTTP", "http://127.0.0.1:4000/rpc/ethereum")
ENDPOINT = os.environ.get("BEX_ENDPOINT", "https://rpc.eurekabuilder.xyz")

DEPOSIT_WEI = 50 * 10**18  # the injected deposit: 50 ETH on the watched split

def load_hex(name):
    return open(os.path.join(ROOT, "contracts", "out-runtime", name)).read().strip()

solver_hex = load_hex("solver.hex")
executor_hex = load_hex("executor.hex")

signer_file = os.environ.get("BEX_SIGNER_FILE")
if not signer_file:
    sys.exit("set BEX_SIGNER_FILE to a JSON file with the signer key in \"private_key\"")
acct = Account.from_key(json.load(open(signer_file))["private_key"])
signer = acct.address

watch_path = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "example-watchset.json")
raw_entries = json.load(open(watch_path))
entries = [tuple(e[k] for k in ("split", "accounts", "percent_allocations", "distributor_fee")) for e in raw_entries]
print(f"signer {signer} - watch set {len(entries)} splits from {os.path.basename(watch_path)}")

def hx(b):
    return b if b.startswith("0x") else "0x" + b

def rpc(method, params):
    r = requests.post(RPC, json={"jsonrpc": "2.0", "id": 1, "method": method, "params": params}, timeout=15)
    return r.json()

def send(method, params):
    body = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params}
    raw = json.dumps(body, separators=(",", ":")).encode()
    digest = "0x" + keccak(raw).hex()
    sig = acct.sign_message(encode_defunct(text=digest)).signature.hex()
    r = requests.post(ENDPOINT, data=raw, headers={
        "content-type": "application/json",
        "X-Flashbots-Signature": f"{signer}:0x{sig}",
    }, timeout=30)
    return r.json()

# the request, exactly as the bot builds it: shard "claim-0", code target and uuid derived
# per (signer, shard, target) the way request.rs derives them, executor at a fresh address
# whose code arrives through stateOverrides (nothing is deployed for a simulation).
SOLVE_SIG = "solve(((address,address[],uint32[],uint32)[],uint256,uint256,uint256,uint256,address,bytes32))"
EXEC_SEL = "0xb3ac74bf"  # execute((address,address[],uint32[],uint32,uint256,uint256,address,bytes32))

def code_target(target_block):
    enc = encode(["string", "address", "string", "uint256"],
                 ["bex-claims", signer, "claim-0", target_block])
    return "0x" + keccak(enc)[-20:].hex()

def executor_target(target_block):
    return "0x" + keccak(f"claims-replay-exec:{signer}:{target_block}".encode())[-20:].hex()

def request_uuid(target_block):
    return str(uuid.uuid5(uuid.NAMESPACE_OID, f"{signer.lower()}:claim-0"))

def solve_params(entries, recipient, tag):
    return (entries, 2_000_000_000_000_000, 1_000_000_000, 250_000, 5000, recipient, tag)

def request(entries, recipient, tag, target_block, overrides=None):
    params = solve_params(entries, recipient, tag)
    enc = encode(["((address,address[],uint32[],uint32)[],uint256,uint256,uint256,uint256,address,bytes32)"], [params])
    solve_cd = "0x" + (keccak(text=SOLVE_SIG)[:4] + enc).hex()
    req = {
        "targetBlock": target_block,
        "replacementUuid": request_uuid(target_block),
        "replacementSeqNumber": target_block,
        "bex": {
            "compute": {"to": code_target(target_block),
                        "calldata": solve_cd,
                        "code": "0x" + bytes.fromhex(solver_hex[2:] if solver_hex.startswith("0x") else solver_hex).hex()},
            "execute": {"to": executor_target(target_block),
                        "selector": EXEC_SEL, "prefixArgs": "0x",
                        "appendComputeResult": True},
        },
    }
    if overrides:
        req["stateOverrides"] = overrides
    # execute target needs the executor code too, under the same override map
    return req

def with_executor_code(req):
    ov = req.setdefault("stateOverrides", {})
    ov[req["bex"]["execute"]["to"]] = {
        "code": "0x" + bytes.fromhex(executor_hex[2:] if executor_hex.startswith("0x") else executor_hex).hex()
    }
    return req

def act(name, req):
    r = send("bex_simulate", [req])
    if "error" in r:
        print(f"--- {name}: endpoint error {json.dumps(r['error'])[:300]}")
        return {}
    res = r.get("result", {})
    status = "accepted" if res.get("accepted") else "rejected"
    issues = ",".join(res.get("issues", []))
    comp = res.get("compute", {})
    exe = res.get("execute", {})
    print(f"--- {name}: {status} [{issues}]")
    print(f"    compute gas {comp.get('gasUsed','-')}  execute gas {exe.get('gasUsed','-')}  coinbase {exe.get('coinbaseProfitWei','-')}")
    for k in ("compute", "execute"):
        rd = res.get(k, {}).get("revertData")
        if rd:
            print(f"    {k} revert {rd[:20]}...")
    return res

head = int(rpc("eth_blockNumber", [])["result"], 16)
target = head + 1
tag = b"\x00" * 12 + bytes.fromhex(signer[2:])
recip = signer

print("\nACT 1 - the market as it is (quiet splits, honest refusal expected)")
entries_plain = entries
act("quiet", with_executor_code(request(entries_plain, recip, tag, target)))

print("\nACT 2 - the deposit injected (50 ETH onto the first watched split)")
first = entries[0][0]
overrides = {
    first: {"balance": hex(DEPOSIT_WEI)},
}
act("funded", with_executor_code(request(entries_plain, recip, tag, target, overrides)))
