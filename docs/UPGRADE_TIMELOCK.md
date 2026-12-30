# Upgrade timelock

Moves the Diamond's `UPGRADER_ROLE` from the upgrade Safe to an
OpenZeppelin `TimelockController`. The upgrade Safe is the timelock's only proposer,
canceller and executor. A separate admin multisig (`TIMELOCK_ADMIN`) can change
those roles instantly but cannot skip the current delay.

```sh
export ONRE_ENV=base-sepolia            # or ethereum-mainnet-test / -live
export UPGRADE_SAFE=0x...               # current upgrade multisig
export TIMELOCK_MIN_DELAY=3600          # seconds
export TIMELOCK_ADMIN=0x...             # admin Safe; 0x0000000000000000000000000000000000000000 for none
# optional: export TIMELOCK_SALT=0x...  # bytes32, default 0
pnpm build
```

## 1. Deploy the timelock (any wallet)

```sh
forge script script/DeployUpgradeTimelock.s.sol --rpc-url $RPC_URL --broadcast --account <keystore>
ETHERSCAN_API_KEY=... UPGRADE_TIMELOCK=0x... RPC_URL=$RPC_URL scripts/verify-upgrade-timelock.sh
```

The deployer gets no role. The address is CREATE2-derived from the env values,
so step 2 can prove the constructor arguments.

## 2. Hand over the role (boss)

```sh
forge script script/HandOverUpgraderToTimelock.s.sol --rpc-url $RPC_URL
```

Execute the printed `grantRole` and `revokeRole` from the boss multisig, as one
batch. Rerun the script afterwards: it prints "Already handed over".

The script only knows about `UPGRADE_SAFE` and `PREVIOUS_UPGRADER`, so that
message does not prove nobody else holds the role. Confirm it from the
Diamond's role events: every address granted `UPGRADER_ROLE` except the
timelock must also appear as revoked.

```sh
ROLE=$(cast keccak "ONRE_UPGRADER_ROLE")
cast logs --rpc-url $RPC_URL --from-block <diamond deploy block> --address <diamond> \
  "RoleGranted(bytes32 indexed,address indexed,address indexed)" $ROLE
cast logs --rpc-url $RPC_URL --from-block <diamond deploy block> --address <diamond> \
  "RoleRevoked(bytes32 indexed,address indexed,address indexed)" $ROLE
```

To replace an existing timelock, also set `PREVIOUS_UPGRADER=<old timelock>`:
the batch then revokes the role from it too.

## 3. Every upgrade (upgrade Safe)

```sh
export UPGRADE_TIMELOCK=0x...                      # from step 1
export UPGRADE_CALLDATA=0x...                      # Diamond calldata from Gemforge
export UPGRADE_SALT=$(cast keccak "2026-12-09 market-maker NAV bound")  # unique label per upgrade
forge script script/ScheduleTimelockUpgrade.s.sol --rpc-url $RPC_URL
```

The salt identifies the operation: `execute` must reuse the salt and calldata
that were scheduled, and the same cut needs a new salt to run again. It is not
secret; any unique `bytes32` works, and a readable label is easiest to keep.

The upgrade Safe sends `schedule` now and `execute` after the printed timestamp. To
execute later, rerun the script with the same env: it then prints only
`execute`. The script simulates both against current state, so a passing run
means the cut applies (on-chain `schedule` itself checks nothing). To abort,
the upgrade Safe calls `cancel(operationId)` on the timelock.

## Timelock admin

The admin holds the timelock's `DEFAULT_ADMIN_ROLE`, alongside the timelock itself.

- **Instant:** grant or revoke proposer, executor and canceller, or grant itself
  `CANCELLER_ROLE` and `cancel` a pending upgrade. To replace a lost or
  compromised upgrade Safe, move all three roles: a multisig left with
  `CANCELLER_ROLE` can still block every upgrade, and step 3 requires the
  upgrade multisig to hold all three.
- **Only after the current delay:** anything that goes through the timelock.
  The admin can make itself proposer and executor, so it can schedule an
  upgrade of its own or an `updateDelay`, but each waits out the delay in force
  when it was scheduled, and is visible on chain for that long.
- **Never:** call `updateDelay` directly (only the timelock can call it on
  itself), schedule below the current delay, or execute before an operation is
  ready.

The admin is therefore the top-level key for upgrades; the delay is what gives
everyone else time to react.

Use a separate multisig from the upgrade Safe. A 6/6 threshold makes the admin unusable if
any single signer is lost.

## Notes

- The boss can still grant `UPGRADER_ROLE` to anyone without delay.
- Managed tokens have their own `UPGRADER_ROLE`, which stays with each token admin.
