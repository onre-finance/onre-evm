// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {LibOnReAccessControl} from "../libraries/LibOnReAccessControl.sol";
import {LibOnReRoles} from "../libraries/LibOnReRoles.sol";

contract OnReAccessControlFacet is IAccessControl {
    /// @notice For `UPGRADER_ROLE`, true for `upgrader()` alone (on a Diamond not yet migrated to
    /// the single upgrader, for the old role holders).
    function hasRole(bytes32 role, address account) external view override returns (bool) {
        return LibOnReAccessControl._hasRole(role, account);
    }

    /// @notice `UPGRADER_ROLE` reports `DEFAULT_ADMIN_ROLE` as its admin, but the boss cannot grant,
    /// revoke or take it over: it changes only through the upgrader transfer.
    function getRoleAdmin(bytes32 role) external view override returns (bytes32) {
        return LibOnReAccessControl._getRoleAdmin(role);
    }

    function grantRole(bytes32 role, address account) external override {
        LibOnReAccessControl._grantRole(role, account);
    }

    function revokeRole(bytes32 role, address account) external override {
        LibOnReAccessControl._revokeRole(role, account);
    }

    function renounceRole(bytes32 role, address callerConfirmation) external override {
        LibOnReAccessControl._renounceRole(role, callerConfirmation);
    }

    function boss() external view returns (address) {
        return LibOnReAccessControl._boss();
    }

    function pendingBoss() external view returns (address) {
        return LibOnReAccessControl._pendingBoss();
    }

    function beginBossTransfer(address newBoss) external {
        LibOnReAccessControl._beginBossTransfer(newBoss);
    }

    function cancelBossTransfer() external {
        LibOnReAccessControl._cancelBossTransfer();
    }

    function acceptBossTransfer() external {
        LibOnReAccessControl._acceptBossTransfer();
    }

    /// @notice The single account allowed to cut the Diamond; it alone holds `UPGRADER_ROLE`.
    function upgrader() external view returns (address) {
        return LibOnReAccessControl._upgrader();
    }

    function pendingUpgrader() external view returns (address) {
        return LibOnReAccessControl._pendingUpgrader();
    }

    /// @notice Starts handing the upgrader over; only the current upgrader may call it, and
    /// `newUpgrader` becomes the upgrader only once it calls `acceptUpgraderTransfer`.
    /// Replaces any pending transfer.
    function beginUpgraderTransfer(address newUpgrader) external {
        LibOnReAccessControl._beginUpgraderTransfer(newUpgrader);
    }

    function cancelUpgraderTransfer() external {
        LibOnReAccessControl._cancelUpgraderTransfer();
    }

    function acceptUpgraderTransfer() external {
        LibOnReAccessControl._acceptUpgraderTransfer();
    }

    function DEFAULT_ADMIN_ROLE() external pure returns (bytes32) {
        return LibOnReRoles.DEFAULT_ADMIN_ROLE;
    }

    function ADMIN_ROLE() external pure returns (bytes32) {
        return LibOnReRoles.ADMIN_ROLE;
    }

    function WORKER_ROLE() external pure returns (bytes32) {
        return LibOnReRoles.WORKER_ROLE;
    }

    function UPGRADER_ROLE() external pure returns (bytes32) {
        return LibOnReRoles.UPGRADER_ROLE;
    }
}
