#!/usr/bin/env bash
# After `make deploy-allowance-aevum`: prepares the real-testnet demo.
#   - makes fresh keys for the agent, the relayer and two demo merchants (never printed),
#   - writes them with the vault address into examples/.env (the fork one is kept as examples/.env.fork),
#   - writes the vault address and deploy block into web/.env.local.
# Run again with the same VAULT and it keeps the keys it made before.
#
#   bash tools/aevum-setup.sh <AgentAllowance address> <deployBlock>
set -euo pipefail
cd "$(dirname "$0")/.."

VAULT=${1:-}
BLOCK=${2:-}
AEVUM_RPC=https://rpc-test.qday.info
if [[ ! "$VAULT" =~ ^0x[0-9a-fA-F]{40}$ || ! "$BLOCK" =~ ^[0-9]+$ ]]; then
  echo "Usage: bash tools/aevum-setup.sh <AgentAllowance address> <deployBlock>"
  exit 1
fi
if [ "$(cast codesize "$VAULT" --rpc-url "$AEVUM_RPC")" = "0" ]; then
  echo "No contract at $VAULT on Aevum testnet. Check the address printed by make deploy-allowance-aevum."
  exit 1
fi

set_kv() {
  local file=$1 key=$2 value=$3 tmp
  touch "$file"
  tmp=$(mktemp)
  grep -v "^${key}=" "$file" > "$tmp" || true
  echo "${key}=${value}" >> "$tmp"
  mv "$tmp" "$file"
}
get_kv() { grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2- || true; }
new_key() { cast wallet new --json | python3 -c "import sys,json; print(json.load(sys.stdin)[0]['private_key'])"; }

ENV=examples/.env
# Keep the fork setup around, and start a clean file for Aevum.
if [ -f "$ENV" ] && [ "$(get_kv "$ENV" RPC_URL)" != "$AEVUM_RPC" ]; then
  mv "$ENV" examples/.env.fork
  echo "Saved the fork settings to examples/.env.fork"
fi

for name in AGENT_KEY RELAYER_KEY MERCHANT_1_KEY MERCHANT_2_KEY; do
  [ -n "$(get_kv "$ENV" "$name")" ] || set_kv "$ENV" "$name" "$(new_key)"
done
chmod 600 "$ENV"
addr() { cast wallet address "$(get_kv "$ENV" "$1")"; }
AGENT=$(addr AGENT_KEY)
RELAYER=$(addr RELAYER_KEY)
M1=$(addr MERCHANT_1_KEY)
M2=$(addr MERCHANT_2_KEY)

set_kv "$ENV" RPC_URL "$AEVUM_RPC"
set_kv "$ENV" ALLOWANCE_ADDRESS "$VAULT"
set_kv "$ENV" MERCHANT "$M1"

set_kv web/.env.local NEXT_PUBLIC_NETWORKS "aevum,fork"
set_kv web/.env.local NEXT_PUBLIC_ALLOWANCE_AEVUM "$VAULT"
set_kv web/.env.local NEXT_PUBLIC_ALLOWANCE_BLOCK_AEVUM "$BLOCK"

cat <<EOF

Aevum demo ready. Keys are in examples/.env (never commit it). Addresses:
  Agent      $AGENT
  Relayer    $RELAYER   (needs a little tQDAY for gas)
  Merchant 1 $M1   ("Data API")
  Merchant 2 $M2   ("LLM API")

Next:
  1. Fund the relayer:  cast send $RELAYER --value 0.05ether --account deployer --legacy --rpc-url $AEVUM_RPC
  2. Restart the web app (make dev), pick "Aevum testnet", deposit 1 tUSD8,
     and create the agent with the Agent address and both merchants above.
  3. Pay:  pnpm example agent
EOF
