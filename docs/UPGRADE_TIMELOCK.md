# Upgrade timelock

Moves the Diamond's `UPGRADER_ROLE` from the upgrade multisig (Squads) to an
OpenZeppelin `TimelockController`. Squads is the timelock's only proposer,
canceller and executor; the timelock has no external admin.

```sh
export ONRE_ENV=base-sepolia            # or ethereum-mainnet-test / -live
export UPGRADE_SQUADS=0x...             # current upgrade multisig
export TIMELOCK_MIN_DELAY=3600          # seconds
# optional: export TIMELOCK_SALT=0x...  # bytes32, default 0
pnpm build
```

## 1. Deploy the timelock (any wallet)

```sh
forge script script/DeployUpgradeTimelock.s.sol --rpc-url $RPC_URL --broadcast --account <keystore>
ETHERSCAN_API_KEY=... UPGRADE_TIMELOCK=0x... scripts/verify-upgrade-timelock.sh
```

The deployer gets no role. The address is CREATE2-derived from the env values,
so step 2 can prove the constructor arguments.

## 2. Hand over the role (boss)

```sh
forge script script/HandOverUpgraderToTimelock.s.sol --rpc-url $RPC_URL
```

Execute the printed `grantRole` and `revokeRole` from the boss multisig, as one
batch. Rerun the script afterwards: it prints "Already handed over".

## 3. Every upgrade (Squads)

```sh
export UPGRADE_TIMELOCK=0x...                      # from step 1
export UPGRADE_CALLDATA=0x...                      # Diamond calldata from Gemforge
export UPGRADE_SALT=$(cast keccak "2026-12-09 market-maker NAV bound")  # unique label per upgrade
forge script script/ScheduleTimelockUpgrade.s.sol --rpc-url $RPC_URL
```

The salt identifies the operation: `execute` must reuse the salt and calldata
that were scheduled, and the same cut needs a new salt to run again. It is not
secret; any unique `bytes32` works, and a readable label is easiest to keep.

Squads sends `schedule` now and `execute` after the printed timestamp. To
execute later, rerun the script with the same env: it then prints only
`execute`. The script simulates both against current state, so a passing run
means the cut applies (on-chain `schedule` itself checks nothing). To abort,
Squads calls `cancel(operationId)` on the timelock.

## Notes

- The boss can still grant `UPGRADER_ROLE` to anyone without delay.
- Managed tokens have their own `UPGRADER_ROLE`, which stays with each token admin.
