#!/usr/bin/env bash
# Run the bot with a bot.toml written from env vars.
#
# Usage:
#   ops/run.sh probe             # solve the watch set at latest on your node: no builder, no signer
#   ops/run.sh simulate          # dry-run every shard once with bex_simulate
#   ops/run.sh run [SECONDS]     # send; stop after SECONDS (ctrl-c stops it too)
#
# The script writes $BEX_WORKDIR/bot.toml from the env below, then runs the bot with it.
# Required:
#   BEX_RPC_HTTP        Ethereum mainnet JSON-RPC URL
#   BEX_PENDING_CAP     (run) the pending limit the builder admitted your signer with. The builder accepts
#                       requests above it and drops them without an error.
#   BEX_SIGNER_FILE     (simulate, run) JSON file with the signer key in "private_key" (hex). The key
#                       goes only into the bot's environment. If not set, the bot reads BEX_SIGNER_KEY itself.
# Optional (default):
#   BEX_RPC_WS          WS URL for newHeads (none: poll BEX_RPC_HTTP)
#   BEX_ENDPOINT        builder BEX endpoint (https://rpc.eurekabuilder.xyz)
#   BEX_BIN             bot binary (target/release/bex-liquidation)
#   BEX_WATCHSET        watch set file (watchset/watchset.toml)
#   BEX_SOLVER_CODE     solver runtime code, code mode (contracts/out-runtime/solver.hex)
#   BEX_EXECUTOR_CODE   executor runtime code, for simulate before deployment (contracts/out-runtime/executor.hex)
#   BEX_EXECUTOR        the deployed executor (required for run until one exists)
#   BEX_PAYOUT_ADDRESS  who gets the profit after the builder's share (the signer address)
#   BEX_BUILDER_SHARE_BPS  share of the profit that goes to block.coinbase, bps (5000)
#   BEX_BATCH_SIZE      positions per request (1: the gas ceiling says so - see the README)
#   BEX_MIN_PROFIT_WEI  lower bound of the profit floor (2000000000000000)
#   BEX_WORKDIR         bot.toml and runtime state (ops/work)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-}
DURATION=${2:-}
case $MODE in
  probe | simulate | run) ;;
  *) echo "usage: ops/run.sh probe | ops/run.sh simulate | ops/run.sh run [SECONDS]" >&2; exit 2 ;;
esac
: "${BEX_RPC_HTTP:?set BEX_RPC_HTTP to an Ethereum mainnet JSON-RPC URL}"
if [ "$MODE" = run ]; then
  : "${BEX_PENDING_CAP:?set BEX_PENDING_CAP to your admitted per-signer pending limit}"
  : "${BEX_EXECUTOR:?set BEX_EXECUTOR to a deployed LiquidationExecutor - none is shared yet}"
fi

# probe is the python static-call against your own node: no bot.toml, no signer, no builder.
if [ "$MODE" = probe ]; then
  exec python3 "$ROOT/ops/probe.py"
fi

# bot.toml resolves relative paths against its own directory: make every path absolute.
abs() { case $1 in /*) echo "$1" ;; *) echo "$PWD/$1" ;; esac; }
BIN=$(abs "${BEX_BIN:-$ROOT/target/release/bex-liquidation}")
WATCHSET=$(abs "${BEX_WATCHSET:-$ROOT/watchset/watchset.toml}")
SOLVER_CODE=$(abs "${BEX_SOLVER_CODE:-$ROOT/contracts/out-runtime/solver.hex}")
EXECUTOR_CODE=$(abs "${BEX_EXECUTOR_CODE:-$ROOT/contracts/out-runtime/executor.hex}")
WORKDIR=$(abs "${BEX_WORKDIR:-$ROOT/ops/work}")
[ -x "$BIN" ] || { echo "no bot binary at $BIN: cargo build -p bex-liquidation --release" >&2; exit 1; }
[ -f "$SOLVER_CODE" ] || {
  echo "no solver code at $SOLVER_CODE: run forge script script/RuntimeCode.s.sol in contracts/" >&2
  exit 1
}
[ -f "$WATCHSET" ] || { echo "no watch set at $WATCHSET" >&2; exit 1; }

# The values go into bot.toml as they are: refuse any that would break a TOML string or number.
for v in BEX_ENDPOINT BEX_RPC_HTTP BEX_RPC_WS BEX_EXECUTOR BEX_PAYOUT_ADDRESS SOLVER_CODE EXECUTOR_CODE WORKDIR; do
  case ${!v:-} in *[\"\\]* | *$'\n'* | *$'\r'*) echo "$v must not hold \", \\ or a line break" >&2; exit 2 ;; esac
done
for v in BEX_BUILDER_SHARE_BPS BEX_PENDING_CAP BEX_BATCH_SIZE BEX_MIN_PROFIT_WEI; do
  case ${!v:-0} in *[!0-9]*) echo "$v must be a decimal number" >&2; exit 2 ;; esac
done
case $DURATION in *[!0-9]* | 0*) echo "run SECONDS must be a positive whole number" >&2; exit 2 ;; esac

# bot.toml can hold RPC URLs with keys: only this user can read it.
mkdir -p "$WORKDIR"
umask 077
CONFIG=$WORKDIR/bot.toml
rm -f "$CONFIG" # a file from an older run keeps its old mode: make a new one
{
  echo "endpoints = [\"${BEX_ENDPOINT:-https://rpc.eurekabuilder.xyz}\"]"
  echo "rpc_http = \"$BEX_RPC_HTTP\""
  [ -z "${BEX_RPC_WS:-}" ] || echo "rpc_ws = \"$BEX_RPC_WS\""
  echo "solver_code = \"$SOLVER_CODE\""
  # simulate evaluates through a state override before any deployment; run needs the real one.
  if [ "$MODE" = simulate ] && [ -f "$EXECUTOR_CODE" ] && [ -z "${BEX_EXECUTOR:-}" ]; then
    echo "executor_code = \"$EXECUTOR_CODE\""
    echo "executor = \"0x0000000000000000000000000000000000000001\""
  else
    echo "executor = \"$BEX_EXECUTOR\""
  fi
  echo "signer_key_env = \"BEX_SIGNER_KEY\""
  echo "builder_share_bps = ${BEX_BUILDER_SHARE_BPS:-5000}"
  [ -z "${BEX_PAYOUT_ADDRESS:-}" ] || echo "payout_address = \"$BEX_PAYOUT_ADDRESS\""
  echo "min_profit_wei = \"${BEX_MIN_PROFIT_WEI:-2000000000000000}\""
  [ -z "${BEX_PENDING_CAP:-}" ] || echo "pending_cap = $BEX_PENDING_CAP"
  echo "batch_size = ${BEX_BATCH_SIZE:-1}"
  echo "send_delay_ms = 200"
} >"$CONFIG"

# A record of what ran, without URLs or keys.
command -v sha256sum >/dev/null || sha256sum() { shasum -a 256 "$@"; } # macOS
echo "$(date -u +%FT%TZ) mode $MODE binary $(sha256sum "$BIN" | cut -c1-12)" \
  "watchset $(sha256sum "$WATCHSET" | cut -c1-12) solver $(sha256sum "$SOLVER_CODE" | cut -c1-12)" >>"$WORKDIR/runs.log"

CMD=("$BIN" "$MODE" --config "$CONFIG" --watchset "$WATCHSET")
if [ "$MODE" = simulate ]; then
  CMD+=(--override-code)
fi
if [ "$MODE" = run ] && [ -n "$DURATION" ]; then
  CMD=("$(command -v timeout || echo gtimeout)" --preserve-status -s INT "$DURATION" "${CMD[@]}")
fi

if [ -z "${BEX_SIGNER_FILE:-}" ]; then
  exec "${CMD[@]}"
fi
# Python reads the key and starts the bot with it in the environment: the key never passes
# through a shell variable, an argument or the terminal.
exec python3 -I -c '
import json, os, sys
path, cmd = sys.argv[1], sys.argv[2:]
try:
    key = json.load(open(path))["private_key"]
except (OSError, ValueError, KeyError, TypeError) as e:
    sys.exit(f"{path}: no \"private_key\" in the signer JSON: {e}")
os.environ["BEX_SIGNER_KEY"] = key
os.execvp(cmd[0], cmd)
' "$BEX_SIGNER_FILE" "${CMD[@]}"
