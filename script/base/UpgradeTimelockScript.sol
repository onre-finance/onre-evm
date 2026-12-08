// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {SafeScript} from "./SafeScript.sol";

/// Shared parameters and checks for the Diamond upgrade timelock.
/// The timelock is deployed with CREATE2 from (UPGRADE_SQUADS, TIMELOCK_MIN_DELAY, TIMELOCK_SALT), so its
/// address proves its constructor arguments: the upgrade multisig is the only proposer, canceller and
/// executor, and there is no external admin.
abstract contract UpgradeTimelockScript is SafeScript {
    struct TimelockParams {
        address squads;
        uint256 minDelay;
        bytes32 salt;
    }

    function _loadTimelockParams() internal view returns (TimelockParams memory p) {
        p.squads = vm.envAddress("UPGRADE_SQUADS");
        p.minDelay = vm.envUint("TIMELOCK_MIN_DELAY");
        p.salt = vm.envOr("TIMELOCK_SALT", bytes32(0));
        require(p.squads != address(0), "UPGRADE_SQUADS not set");
        require(p.squads.code.length != 0, "UPGRADE_SQUADS has no code on this chain");
        require(p.minDelay != 0, "TIMELOCK_MIN_DELAY must be non-zero");
    }

    function _timelockCreationCode(TimelockParams memory p) internal pure returns (bytes memory) {
        address[] memory onlySquads = new address[](1);
        onlySquads[0] = p.squads;
        return abi.encodePacked(
            type(TimelockController).creationCode, abi.encode(p.minDelay, onlySquads, onlySquads, address(0))
        );
    }

    function _timelockAddress(TimelockParams memory p) internal pure returns (address) {
        return vm.computeCreate2Address(p.salt, keccak256(_timelockCreationCode(p)), CREATE2_FACTORY);
    }

    /// Requires a deployed timelock whose only privileged account is the upgrade multisig.
    function _requireTimelock(TimelockParams memory p) internal view returns (TimelockController timelock) {
        timelock = TimelockController(payable(_timelockAddress(p)));
        require(address(timelock).code.length != 0, "Timelock not deployed for these parameters");
        _requireSquadsOnly(timelock, p.squads);
    }

    function _requireSquadsOnly(TimelockController timelock, address squads) internal view {
        require(timelock.hasRole(timelock.PROPOSER_ROLE(), squads), "squads is not proposer");
        require(timelock.hasRole(timelock.CANCELLER_ROLE(), squads), "squads is not canceller");
        require(timelock.hasRole(timelock.EXECUTOR_ROLE(), squads), "squads is not executor");
        require(!timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)), "timelock execution is open");
        require(
            timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), address(timelock)), "timelock does not administer itself"
        );
    }
}
