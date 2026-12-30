// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {console} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {UpgradeTimelockScript} from "./base/UpgradeTimelockScript.sol";

/// Step 2. Prints the boss transactions that move the Diamond's UPGRADER_ROLE from the upgrade multisig
/// to the timelock. Grant comes before revoke so the Diamond always has an upgrader. Execute both from
/// the boss multisig, ideally as one batch. Does not broadcast.
///
/// Env: ONRE_ENV, UPGRADE_SAFE, TIMELOCK_MIN_DELAY, TIMELOCK_ADMIN, optional TIMELOCK_SALT (same values as
/// step 1), optional PREVIOUS_UPGRADER (e.g. a timelock being replaced) to revoke as well.
contract HandOverUpgraderToTimelock is UpgradeTimelockScript {
    function run() external {
        Environment memory env = _loadEnvironment();
        TimelockParams memory p = _loadTimelockParams();
        TimelockController timelock = _requireTimelock(p);

        IDiamondProxy app = IDiamondProxy(env.diamond);
        _init(env.diamond, app.boss());
        bytes32 upgraderRole = app.UPGRADER_ROLE();

        if (!app.hasRole(upgraderRole, address(timelock))) {
            _diamondCall(
                "grantRole(UPGRADER_ROLE, timelock)",
                abi.encodeCall(IDiamondProxy.grantRole, (upgraderRole, address(timelock)))
            );
        }
        if (app.hasRole(upgraderRole, p.safe)) {
            _diamondCall(
                "revokeRole(UPGRADER_ROLE, upgrade safe)",
                abi.encodeCall(IDiamondProxy.revokeRole, (upgraderRole, p.safe))
            );
        }

        address previous = vm.envOr("PREVIOUS_UPGRADER", address(0));
        if (previous != address(0) && previous != address(timelock) && app.hasRole(upgraderRole, previous)) {
            _diamondCall(
                "revokeRole(UPGRADER_ROLE, previous upgrader)",
                abi.encodeCall(IDiamondProxy.revokeRole, (upgraderRole, previous))
            );
        }

        require(app.hasRole(upgraderRole, address(timelock)), "timelock is not upgrader");
        require(!app.hasRole(upgraderRole, p.safe), "upgrade safe is still upgrader");
        if (previous != address(0) && previous != address(timelock)) {
            require(!app.hasRole(upgraderRole, previous), "previous upgrader still holds the role");
        }

        _log("Timelock", address(timelock));
        _log("Upgrade Safe", p.safe);
        if (_txs.length == 0) console.log("Already handed over; nothing to send.");
        else _printTxs();
    }
}
