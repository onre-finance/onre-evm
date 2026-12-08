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
/// Env: ONRE_ENV, UPGRADE_SQUADS, TIMELOCK_MIN_DELAY, optional TIMELOCK_SALT (same values as step 1).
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
        if (app.hasRole(upgraderRole, p.squads)) {
            _diamondCall(
                "revokeRole(UPGRADER_ROLE, squads)", abi.encodeCall(IDiamondProxy.revokeRole, (upgraderRole, p.squads))
            );
        }

        require(app.hasRole(upgraderRole, address(timelock)), "timelock is not upgrader");
        require(!app.hasRole(upgraderRole, p.squads), "squads is still upgrader");

        _log("Timelock", address(timelock));
        _log("Upgrade squads", p.squads);
        if (_txs.length == 0) console.log("Already handed over; nothing to send.");
        else _printTxs();
    }
}
