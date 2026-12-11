#!/usr/bin/env bash
# Verifies the upgrade TimelockController on the chain's Etherscan explorer (API v2, one key for all chains).
#
# Env:
#   ETHERSCAN_API_KEY   Etherscan API key
#   RPC_URL             RPC of the chain the timelock is on
#   UPGRADE_TIMELOCK    deployed timelock address
#   UPGRADE_SQUADS      upgrade multisig passed as proposer and executor at deployment
#   TIMELOCK_ADMIN      admin passed at deployment (0x0000000000000000000000000000000000000000 for none)
#   TIMELOCK_MIN_DELAY  optional; delay passed at deployment (default: read from the timelock)
set -euo pipefail

: "${ETHERSCAN_API_KEY:?set ETHERSCAN_API_KEY}"
: "${RPC_URL:?set RPC_URL}"
: "${UPGRADE_TIMELOCK:?set UPGRADE_TIMELOCK}"
: "${UPGRADE_SQUADS:?set UPGRADE_SQUADS}"
: "${TIMELOCK_ADMIN:?set TIMELOCK_ADMIN (zero address for none)}"

cd "$(dirname "$0")/.."

chain_id=$(cast chain-id --rpc-url "$RPC_URL")
min_delay=${TIMELOCK_MIN_DELAY:-$(cast call "$UPGRADE_TIMELOCK" "getMinDelay()(uint256)" --rpc-url "$RPC_URL" | awk '{print $1}')}

proposer_role=$(cast keccak "PROPOSER_ROLE")
is_proposer=$(cast call "$UPGRADE_TIMELOCK" "hasRole(bytes32,address)(bool)" "$proposer_role" "$UPGRADE_SQUADS" --rpc-url "$RPC_URL")
[ "$is_proposer" = "true" ] || { echo "UPGRADE_SQUADS is not a proposer of UPGRADE_TIMELOCK" >&2; exit 1; }

# Same arguments DeployUpgradeTimelock passes: (minDelay, [squads], [squads], admin).
args=$(cast abi-encode "constructor(uint256,address[],address[],address)" \
  "$min_delay" "[$UPGRADE_SQUADS]" "[$UPGRADE_SQUADS]" "$TIMELOCK_ADMIN")

echo "chain $chain_id, timelock $UPGRADE_TIMELOCK, squads $UPGRADE_SQUADS, admin $TIMELOCK_ADMIN, minDelay $min_delay"

forge verify-contract "$UPGRADE_TIMELOCK" \
  lib/openzeppelin-contracts/contracts/governance/TimelockController.sol:TimelockController \
  --chain "$chain_id" \
  --verifier etherscan \
  --etherscan-api-key "$ETHERSCAN_API_KEY" \
  --compiler-version 0.8.35 \
  --constructor-args "$args" \
  --watch
