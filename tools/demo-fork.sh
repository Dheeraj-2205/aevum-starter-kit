#!/usr/bin/env bash
# Sets up the Agent Allowance demo on `make fork` in one go:
#   1. deploys AgentAllowance (real tUSD8 on the fork)
#   2. writes its address into web/.env.local and examples/.env (other lines are kept)
#   3. gives OWNER test tUSD8 + gas on the fork
# Only for `make fork`: the agent and relayer keys it writes are anvil's PUBLIC test keys.
set -euo pipefail
cd "$(dirname "$0")/.."

FORK_RPC=${FORK_RPC:-http://127.0.0.1:8555}
OWNER=${OWNER:-}
MNEMONIC="test test test test test test test test test test test junk"
MERCHANT_1=0x1111111111111111111111111111111111111111
MERCHANT_2=0x3333333333333333333333333333333333333333

if [ "$(cast chain-id --rpc-url "$FORK_RPC" 2>/dev/null)" != "440050" ]; then
  echo "The fork isn't running. Start it in another terminal first: make fork"
  exit 1
fi

# set_kv FILE KEY VALUE: replace KEY=... in FILE, or add it. Never prints the value.
set_kv() {
  local file=$1 key=$2 value=$3 tmp
  touch "$file"
  tmp=$(mktemp)
  grep -v "^${key}=" "$file" > "$tmp" || true
  echo "${key}=${value}" >> "$tmp"
  mv "$tmp" "$file"
}

echo "1/3 Deploying AgentAllowance to the fork…"
OUT=$(make --no-print-directory deploy-allowance-fork 2>&1) || { echo "$OUT"; exit 1; }
VAULT=$(echo "$OUT" | awk '/^  AgentAllowance/{print $2}')
BLOCK=$(echo "$OUT" | awk '/^  deployBlock/{print $2}')
echo "    AgentAllowance $VAULT (block $BLOCK)"

echo "2/3 Writing web/.env.local and examples/.env…"
if ! grep -q "^NEXT_PUBLIC_NETWORKS=" web/.env.local 2>/dev/null; then
  set_kv web/.env.local NEXT_PUBLIC_NETWORKS "fork,aevum"
fi
set_kv web/.env.local NEXT_PUBLIC_ALLOWANCE_FORK "$VAULT"
set_kv web/.env.local NEXT_PUBLIC_ALLOWANCE_BLOCK_FORK "$BLOCK"

set_kv examples/.env RPC_URL "$FORK_RPC"
set_kv examples/.env ALLOWANCE_ADDRESS "$VAULT"
set_kv examples/.env MERCHANT "$MERCHANT_1"
set_kv examples/.env AGENT_KEY "$(cast wallet private-key --mnemonic "$MNEMONIC" --mnemonic-index 4)"
set_kv examples/.env RELAYER_KEY "$(cast wallet private-key --mnemonic "$MNEMONIC" --mnemonic-index 2)"
AGENT=$(cast wallet address --mnemonic "$MNEMONIC" --mnemonic-index 4)

if [ -n "$OWNER" ]; then
  echo "3/3 Giving $OWNER 10 tUSD8 and 10 tQDAY on the fork…"
  make --no-print-directory deal TO="$OWNER" AMOUNT=10 > /dev/null
else
  echo "3/3 Skipped funding: run with OWNER=0xYourWallet to get test tUSD8 on the fork."
fi

cat <<EOF

Done. Now:
  • Restart the web app (Ctrl+C, then: make dev), so it picks up the new address.
  • Open http://localhost:3000/agents, pick "Local fork" in the header, connect your wallet.
  • Deposit, then create an agent with:
      Agent address  $AGENT
      Merchants      $MERCHANT_1
                     $MERCHANT_2
  • Make the agent pay:  pnpm example agent
EOF
