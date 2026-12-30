// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {UpgradeTimelockScript} from "./base/UpgradeTimelockScript.sol";

/// Each later upgrade. Wraps the Diamond calldata Gemforge produces (e.g. diamondCut) into the upgrade
/// multisig's timelock `schedule` and `execute` transactions. Simulates both, warping past the delay, so
/// the cut is proven to apply against current chain state. Does not broadcast.
///
/// Env: ONRE_ENV, UPGRADE_TIMELOCK, UPGRADE_CALLDATA (hex), UPGRADE_SALT (unique per upgrade).
contract ScheduleTimelockUpgrade is UpgradeTimelockScript {
    function run() external {
        Environment memory env = _loadEnvironment();
        TimelockController timelock = TimelockController(payable(vm.envAddress("UPGRADE_TIMELOCK")));
        bytes memory data = vm.envBytes("UPGRADE_CALLDATA");
        bytes32 salt = vm.envBytes32("UPGRADE_SALT");
        require(address(timelock).code.length != 0, "UPGRADE_TIMELOCK has no code");
        require(data.length >= 4, "UPGRADE_CALLDATA not set");

        // The upgrade multisig is the timelock's proposer and executor.
        address upgradeSafe = vm.envAddress("UPGRADE_SAFE");
        _requireSafeOnly(timelock, upgradeSafe);
        _init(env.diamond, upgradeSafe);

        bytes32 id = timelock.hashOperation(env.diamond, 0, data, bytes32(0), salt);
        require(!timelock.isOperationDone(id), "operation already executed; use a new UPGRADE_SALT");

        if (!timelock.isOperation(id)) {
            _call(
                address(timelock),
                "schedule (send now)",
                abi.encodeCall(
                    TimelockController.schedule, (env.diamond, 0, data, bytes32(0), salt, timelock.getMinDelay())
                )
            );
        }

        uint256 readyAt = timelock.getTimestamp(id);
        _log("Operation id", id);
        _log("Executable at (unix)", readyAt);

        if (block.timestamp < readyAt) vm.warp(readyAt);
        _call(
            address(timelock),
            "execute (send at or after the timestamp above)",
            abi.encodeCall(TimelockController.execute, (env.diamond, 0, data, bytes32(0), salt))
        );
        _printTxs();
    }
}
