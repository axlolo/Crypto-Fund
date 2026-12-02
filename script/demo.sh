#!/usr/bin/env bash
#
# Walks through one investor's life in the fund against a live deployment:
# onboarding, subscription, a blocked transfer, a NAV increase, redemption,
# and finally a freeze plus forced transfer.
#
# Local:    anvil &  then  forge script script/Deploy.s.sol --rpc-url localhost \
#             --broadcast --private-key <anvil key 0>  then  ./script/demo.sh
# Testnet:  RPC_URL=... OPS_KEY=... ALICE_KEY=... BOB_KEY=... ./script/demo.sh
#
# OPS_KEY must hold every operator role (the Deploy script's default). ALICE_KEY
# and BOB_KEY need a little ETH for gas.

set -euo pipefail
cd "$(dirname "$0")/.."

RPC_URL=${RPC_URL:-http://127.0.0.1:8545}
CHAIN_ID=$(cast chain-id --rpc-url "$RPC_URL")
DEPLOYMENT="deployments/$CHAIN_ID.json"
[[ -f $DEPLOYMENT ]] || { echo "No $DEPLOYMENT found. Run script/Deploy.s.sol first."; exit 1; }

# Defaults are anvil's public dev keys (accounts 0, 1, 2). Never use these anywhere real.
OPS_KEY=${OPS_KEY:-0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80}
ALICE_KEY=${ALICE_KEY:-0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d}
BOB_KEY=${BOB_KEY:-0x5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a}

OPS=$(cast wallet address "$OPS_KEY")
ALICE=$(cast wallet address "$ALICE_KEY")
BOB=$(cast wallet address "$BOB_KEY")

USDC=$(jq -r .usdc "$DEPLOYMENT")
REGISTRY=$(jq -r .registry "$DEPLOYMENT")
TOKEN=$(jq -r .token "$DEPLOYMENT")
FUND=$(jq -r .fund "$DEPLOYMENT")

# --- helpers ---------------------------------------------------------------

bold=$(tput bold 2>/dev/null || true)
dim=$(tput dim 2>/dev/null || true)
reset=$(tput sgr0 2>/dev/null || true)

step() { echo; echo "${bold}== $* ${reset}"; }
say() { echo "   $*"; }

send() {
  local key=$1; shift
  cast send --rpc-url "$RPC_URL" --private-key "$key" "$@" > /dev/null
}

call() { cast call --rpc-url "$RPC_URL" "$@" | awk '{print $1}'; }

# Simulates a call that should fail and prints the decoded reason. A real
# transaction would fail the same way during gas estimation and never get mined.
expect_revert() {
  local from=$1; shift
  local out
  if out=$(cast call --rpc-url "$RPC_URL" --from "$from" "$@" 2>&1); then
    echo "   !! expected this to revert, but it succeeded"; exit 1
  fi
  say "${dim}reverted:${reset} ${bold}$(echo "$out" | head -1 | sed 's/^Error: execution reverted: //')${reset}"
}

usdc() { cast format-units "$1" 6; }
price() { printf '$%.4f' "$(cast format-units "$1" 18)"; }
shares() { cast format-units "$1" 18; }

balances() {
  say "Alice: $(usdc "$(call "$USDC" 'balanceOf(address)(uint256)' "$ALICE")") USDC," \
      "$(shares "$(call "$TOKEN" 'balanceOf(address)(uint256)' "$ALICE")") shares"
  say "Bob:   $(usdc "$(call "$USDC" 'balanceOf(address)(uint256)' "$BOB")") USDC," \
      "$(shares "$(call "$TOKEN" 'balanceOf(address)(uint256)' "$BOB")") shares"
}

# NAV updates are rate limited, so wait out the interval. On anvil, skip time
# forward instead of sleeping.
wait_for_next_nav() {
  local interval
  interval=$(call "$FUND" 'minNavUpdateInterval()(uint32)')
  if [[ $CHAIN_ID == 31337 ]]; then
    cast rpc --rpc-url "$RPC_URL" evm_increaseTime $((interval + 1)) > /dev/null
    cast rpc --rpc-url "$RPC_URL" evm_mine > /dev/null
  else
    say "${dim}(waiting ${interval}s for the NAV update interval)${reset}"
    sleep $((interval + 2))
  fi
}

last_request_id() { echo $(( $(call "$FUND" 'requestCount()(uint256)') - 1 )); }

nav() { call "$FUND" 'nav()(uint256)'; }

# Expiry one year out, using chain time rather than the local clock.
EXPIRY=$(( $(cast block latest --rpc-url "$RPC_URL" -f timestamp) + 365 * 24 * 3600 ))

# Reset Bob so the demo can be re-run against the same deployment.
send "$OPS_KEY" "$TOKEN" 'setFrozen(address,bool)' "$BOB" false
send "$OPS_KEY" "$REGISTRY" 'revokeInvestor(address)' "$BOB"

echo "${bold}Permissioned fund demo${reset} on chain $CHAIN_ID"
say "Fund     $FUND"
say "Shares   $TOKEN"
say "Alice    $ALICE"
say "Bob      $BOB"

# ---------------------------------------------------------------------------
step "1. Compliance onboards Alice. Bob has not been through KYC."
send "$OPS_KEY" "$REGISTRY" 'setInvestor(address,bytes2,uint64)' "$ALICE" 0x5553 "$EXPIRY"   # "US"
say "Alice verified: $(call "$REGISTRY" 'isVerified(address)(bool)' "$ALICE")"
say "Bob verified:   $(call "$REGISTRY" 'isVerified(address)(bool)' "$BOB")"

# ---------------------------------------------------------------------------
step "2. Alice subscribes 1,000 USDC. The money goes into escrow, not into shares yet."
send "$OPS_KEY" "$USDC" 'mint(address,uint256)' "$ALICE" 1000000000   # test USDC faucet
send "$ALICE_KEY" "$USDC" 'approve(address,uint256)' "$FUND" 1000000000
send "$ALICE_KEY" "$FUND" 'requestSubscribe(uint256)' 1000000000
SUB_ID=$(last_request_id)
say "Request #$SUB_ID pending. Escrowed USDC: $(usdc "$(call "$FUND" 'pendingSubscriptionUsdc()(uint256)')")"

# ---------------------------------------------------------------------------
step "3. The transfer agent tries to fill it at the NAV that was already public."
say "Forward pricing: an order only fills at a NAV struck after it was placed."
expect_revert "$OPS" "$FUND" 'process(uint256[])' "[$SUB_ID]"

# ---------------------------------------------------------------------------
step "4. NAV agent strikes today's NAV, then the transfer agent settles."
wait_for_next_nav
send "$OPS_KEY" "$FUND" 'postNav(uint256)' "$(nav)"
say "NAV posted: $(price "$(nav)")"
send "$OPS_KEY" "$FUND" 'process(uint256[])' "[$SUB_ID]"
balances

# ---------------------------------------------------------------------------
step "5. Alice tries to send 100 shares to Bob."
expect_revert "$ALICE" "$TOKEN" 'transfer(address,uint256)' "$BOB" 100000000000000000000
say "Compliance onboards Bob, and the same transfer goes through."
send "$OPS_KEY" "$REGISTRY" 'setInvestor(address,bytes2,uint64)' "$BOB" 0x4742 "$EXPIRY"   # "GB"
send "$ALICE_KEY" "$TOKEN" 'transfer(address,uint256)' "$BOB" 100000000000000000000
balances

# ---------------------------------------------------------------------------
step "6. The fund's T-bills earn 1%. Interest comes back and the NAV goes up."
send "$OPS_KEY" "$USDC" 'mint(address,uint256)' "$FUND" 10000000   # custodian returns interest
wait_for_next_nav
OLD_NAV=$(nav)
say "A fat-fingered 5% jump is rejected by the deviation check:"
expect_revert "$OPS" "$FUND" 'postNav(uint256)' $(( OLD_NAV / 100 * 105 ))
NEW_NAV=$(( OLD_NAV / 100 * 101 ))
send "$OPS_KEY" "$FUND" 'postNav(uint256)' "$NEW_NAV"
say "NAV: $(price "$OLD_NAV") -> $(price "$NEW_NAV")"

# ---------------------------------------------------------------------------
step "7. Alice redeems 900 shares. They're escrowed, then burned at the next NAV."
send "$ALICE_KEY" "$TOKEN" 'approve(address,uint256)' "$FUND" 900000000000000000000
send "$ALICE_KEY" "$FUND" 'requestRedeem(uint256)' 900000000000000000000
RED_ID=$(last_request_id)
say "Request #$RED_ID pending. Escrowed shares: $(shares "$(call "$FUND" 'pendingRedemptionShares()(uint256)')")"
wait_for_next_nav
send "$OPS_KEY" "$FUND" 'postNav(uint256)' "$NEW_NAV"
BEFORE=$(call "$USDC" 'balanceOf(address)(uint256)' "$ALICE")
send "$OPS_KEY" "$FUND" 'process(uint256[])' "[$RED_ID]"
AFTER=$(call "$USDC" 'balanceOf(address)(uint256)' "$ALICE")
say "Paid out $(usdc $((AFTER - BEFORE))) USDC for 900 shares at $(price "$NEW_NAV")"
balances

# ---------------------------------------------------------------------------
step "8. Bob reports his keys stolen. The token agent freezes him and recovers the shares."
send "$OPS_KEY" "$TOKEN" 'setFrozen(address,bool)' "$BOB" true
say "Whoever has Bob's key can't move the shares:"
expect_revert "$BOB" "$TOKEN" 'transfer(address,uint256)' "$ALICE" 1
send "$OPS_KEY" "$TOKEN" 'forcedTransfer(address,address,uint256,bytes32)' "$BOB" "$ALICE" \
  "$(call "$TOKEN" 'balanceOf(address)(uint256)' "$BOB")" "$(cast format-bytes32-string 'stolen keys')"
say "Forced transfer back to Alice (standing in for Bob's new wallet):"
balances

echo
say "Total shares outstanding: $(shares "$(call "$TOKEN" 'totalSupply()(uint256)')")"
say "Fund cash available:      $(usdc "$(call "$FUND" 'availableLiquidity()(uint256)')") USDC"
