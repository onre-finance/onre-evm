// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {SafeScript} from "./SafeScript.sol";

/// Shared parameters and checks for the upgrade timelock.
/// The timelock is deployed with CREATE2 from (UPGRADE_SAFE, TIMELOCK_MIN_DELAY, TIMELOCK_ADMIN, TIMELOCK_SALT),
/// so its address proves its constructor arguments: the upgrade multisig is the only proposer, canceller and
/// executor, and TIMELOCK_ADMIN (a separate multisig, or zero for none) is the only external admin.
abstract contract UpgradeTimelockScript is SafeScript {
    struct TimelockParams {
        address safe;
        uint256 minDelay;
        address admin;
        bytes32 salt;
    }

    function _loadTimelockParams() internal view returns (TimelockParams memory p) {
        p.safe = vm.envAddress("UPGRADE_SAFE");
        p.minDelay = vm.envUint("TIMELOCK_MIN_DELAY");
        // Required on purpose: pass 0x0000000000000000000000000000000000000000 to deploy without an admin.
        p.admin = vm.envAddress("TIMELOCK_ADMIN");
        p.salt = vm.envOr("TIMELOCK_SALT", bytes32(0));
        require(p.safe != address(0), "UPGRADE_SAFE not set");
        require(p.safe.code.length != 0, "UPGRADE_SAFE has no code on this chain");
        require(p.minDelay != 0, "TIMELOCK_MIN_DELAY must be non-zero");
        if (p.admin != address(0)) {
            require(p.admin.code.length != 0, "TIMELOCK_ADMIN has no code on this chain");
            require(p.admin != p.safe, "TIMELOCK_ADMIN must differ from UPGRADE_SAFE");
        }
    }

    function _timelockCreationCode(TimelockParams memory p) internal pure returns (bytes memory) {
        address[] memory onlySafe = new address[](1);
        onlySafe[0] = p.safe;
        return
            abi.encodePacked(type(TimelockController).creationCode, abi.encode(p.minDelay, onlySafe, onlySafe, p.admin));
    }

    function _timelockAddress(TimelockParams memory p) internal pure returns (address) {
        return vm.computeCreate2Address(p.salt, keccak256(_timelockCreationCode(p)), CREATE2_FACTORY);
    }

    /// Requires a deployed timelock built from these parameters: the CREATE2 address fixes its roles.
    function _requireTimelock(TimelockParams memory p) internal view returns (TimelockController timelock) {
        timelock = TimelockController(payable(_timelockAddress(p)));
        require(address(timelock).code.length != 0, "Timelock not deployed for these parameters");
        _requireSafeOnly(timelock, p.safe);
        if (p.admin != address(0)) {
            require(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), p.admin), "TIMELOCK_ADMIN is not timelock admin");
        }
    }

    function _requireSafeOnly(TimelockController timelock, address upgradeSafe) internal view {
        require(timelock.hasRole(timelock.PROPOSER_ROLE(), upgradeSafe), "upgrade safe is not proposer");
        require(timelock.hasRole(timelock.CANCELLER_ROLE(), upgradeSafe), "upgrade safe is not canceller");
        require(timelock.hasRole(timelock.EXECUTOR_ROLE(), upgradeSafe), "upgrade safe is not executor");
        require(!timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)), "timelock execution is open");
        require(
            timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(timelock)), "timelock does not administer itself"
        );
    }
}
