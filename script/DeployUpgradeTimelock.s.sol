// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {StdStyle, console} from "forge-std/Script.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {UpgradeTimelockScript} from "./base/UpgradeTimelockScript.sol";

/// Step 1. Deploys the upgrade timelock through the CREATE2 factory. Any wallet may broadcast it: the
/// deployer receives no role. Idempotent: an existing timelock at the derived address is only checked.
///
/// Env: ONRE_ENV, UPGRADE_SQUADS, TIMELOCK_MIN_DELAY, TIMELOCK_ADMIN (zero address for none), optional TIMELOCK_SALT.
/// Run with --rpc-url and, to send, --broadcast plus a signer (--account / --private-key).
contract DeployUpgradeTimelock is UpgradeTimelockScript {
    using StdStyle for *;

    function run() external returns (TimelockController timelock) {
        Environment memory env = _loadEnvironment();
        TimelockParams memory p = _loadTimelockParams();

        IDiamondProxy app = IDiamondProxy(env.diamond);
        if (!app.hasRole(app.UPGRADER_ROLE(), p.squads)) {
            console.log(
                "Note: UPGRADE_SQUADS does not hold UPGRADER_ROLE (expected when replacing a timelock)".yellow()
            );
        }

        address expected = _timelockAddress(p);
        if (expected.code.length == 0) {
            address[] memory onlySquads = new address[](1);
            onlySquads[0] = p.squads;
            vm.startBroadcast();
            timelock = new TimelockController{salt: p.salt}(p.minDelay, onlySquads, onlySquads, p.admin);
            vm.stopBroadcast();
            require(address(timelock) == expected, "unexpected timelock address");
        } else {
            console.log("Timelock already deployed".yellow());
        }

        timelock = _requireTimelock(p);
        require(timelock.getMinDelay() == p.minDelay, "unexpected timelock delay");

        _log("Upgrade squads", p.squads);
        _log("Min delay (s)", p.minDelay);
        _log("Timelock admin", p.admin);
        _log("Timelock", address(timelock));
    }
}
