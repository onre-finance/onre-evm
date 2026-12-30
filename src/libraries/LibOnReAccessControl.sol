// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {
    BossTransferCancelled,
    BossTransferStarted,
    BossTransferred,
    UpgraderTransferCancelled,
    UpgraderTransferStarted,
    UpgraderTransferred
} from "../types/OnReAppEvents.sol";
import {
    BossRoleManagedSeparatelyError,
    NoChangeError,
    NotPendingBossError,
    NotPendingUpgraderError,
    UnsupportedRoleError,
    UpgraderRoleManagedSeparatelyError,
    ZeroAddressError
} from "../types/OnReAppErrors.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";

/// @notice Diamond-native role storage with the OpenZeppelin IAccessControl surface.
/// @dev Uses a dedicated ERC-7201 namespace so every facet observes the same roles.
/// `DEFAULT_ADMIN_ROLE` and `UPGRADER_ROLE` each have exactly one holder, stored in `boss` and
/// `upgrader`, and change hands only through a two-step transfer. The generic grant, revoke and
/// renounce functions cannot change either role. `UPGRADER_ROLE` is answered from the `upgrader`
/// slot alone; its role entries are only kept in step so the role events stay readable.
library LibOnReAccessControl {
    struct RoleData {
        mapping(address account => bool) hasRole;
        bytes32 adminRole;
    }

    /// @custom:storage-location erc7201:onre.storage.AccessControl
    struct AccessControlStorage {
        mapping(bytes32 role => RoleData) roles;
        address boss;
        address pendingBoss;
        address upgrader;
        address pendingUpgrader;
    }

    // keccak256(abi.encode(uint256(keccak256("onre.storage.AccessControl")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 internal constant ACCESS_CONTROL_STORAGE_POSITION =
        0xc22d749a08533429f9f6342546255c4b448fe8fd084608530dff3c1a7e045100;

    function _accessControlStorage() internal pure returns (AccessControlStorage storage s) {
        bytes32 position = ACCESS_CONTROL_STORAGE_POSITION;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            s.slot := position
        }
    }

    function _hasRole(bytes32 role, address account) internal view returns (bool) {
        AccessControlStorage storage s = _accessControlStorage();
        if (role == LibOnReRoles.UPGRADER_ROLE) {
            address upgrader = s.upgrader;
            // The slot is zero only on a Diamond deployed before the single upgrader, until the cut
            // that migrates it: there the old role entries still decide, as they did before.
            if (upgrader != address(0)) return account == upgrader;
        }
        return s.roles[role].hasRole[account];
    }

    function _checkRole(bytes32 role) internal view {
        _checkRole(role, msg.sender);
    }

    function _checkRole(bytes32 role, address account) internal view {
        if (!_hasRole(role, account)) {
            revert IAccessControl.AccessControlUnauthorizedAccount(account, role);
        }
    }

    function _getRoleAdmin(bytes32 role) internal view returns (bytes32) {
        return _accessControlStorage().roles[role].adminRole;
    }

    function _boss() internal view returns (address) {
        return _accessControlStorage().boss;
    }

    function _pendingBoss() internal view returns (address) {
        return _accessControlStorage().pendingBoss;
    }

    function _upgrader() internal view returns (address) {
        return _accessControlStorage().upgrader;
    }

    function _pendingUpgrader() internal view returns (address) {
        return _accessControlStorage().pendingUpgrader;
    }

    function _grantRole(bytes32 role, address account) internal {
        _requireSupportedRole(role);
        _requireGenericRole(role);
        _checkRole(_getRoleAdmin(role));
        _grantRoleUnchecked(role, account);
    }

    function _revokeRole(bytes32 role, address account) internal {
        _requireSupportedRole(role);
        _requireGenericRole(role);
        _checkRole(_getRoleAdmin(role));
        _revokeRoleUnchecked(role, account);
    }

    function _renounceRole(bytes32 role, address callerConfirmation) internal {
        _requireSupportedRole(role);
        _requireGenericRole(role);
        if (callerConfirmation != msg.sender) {
            revert IAccessControl.AccessControlBadConfirmation();
        }
        _revokeRoleUnchecked(role, callerConfirmation);
    }

    /// @dev Replaces the bootstrap upgrader set by the proxy constructor with the configured
    /// one, and drops any transfer the bootstrap upgrader started. This and the constructor are
    /// the only one-step assignments of the upgrader.
    function _initialize(address initialBoss, address admin, address worker, address upgrader) internal {
        _accessControlStorage().boss = initialBoss;
        _grantRoleUnchecked(LibOnReRoles.DEFAULT_ADMIN_ROLE, initialBoss);
        _grantRoleUnchecked(LibOnReRoles.ADMIN_ROLE, admin);
        _grantRoleUnchecked(LibOnReRoles.WORKER_ROLE, worker);
        _clearPendingUpgrader();
        _setUpgrader(upgrader);
    }

    /// @dev Called by the proxy constructor so that the deployer can sign the first cut.
    function _initializeBootstrapUpgrader(address bootstrapUpgrader) internal {
        _setUpgrader(bootstrapUpgrader);
    }

    /// @dev Runs inside the cut that installs the single upgrader on a Diamond whose
    /// `UPGRADER_ROLE` was an ordinary role. The cut's executor, which must hold an old role entry,
    /// becomes the upgrader; from then on only the slot authorizes. `otherHolders` only clears the
    /// other old entries so the role events read correctly: an address without one is skipped,
    /// and an entry left in place authorizes nothing. No transfer can be pending while the slot
    /// is zero, since only the upgrader can start one.
    function _migrateUpgrader(address[] calldata otherHolders) internal {
        AccessControlStorage storage s = _accessControlStorage();
        if (s.upgrader != address(0)) revert NoChangeError();
        // With the slot still zero, this reads the old role entries.
        _checkRole(LibOnReRoles.UPGRADER_ROLE);

        uint256 length = otherHolders.length;
        for (uint256 i = 0; i < length; ++i) {
            address holder = otherHolders[i];
            if (holder != msg.sender) _revokeRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, holder);
        }
        s.upgrader = msg.sender;
        emit UpgraderTransferred(address(0), msg.sender);
    }

    function _beginBossTransfer(address newBoss) internal {
        _checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        if (newBoss == address(0)) revert ZeroAddressError();

        AccessControlStorage storage s = _accessControlStorage();
        if (newBoss == s.boss || newBoss == s.pendingBoss) revert NoChangeError();

        address previousPendingBoss = s.pendingBoss;
        if (previousPendingBoss != address(0)) {
            emit BossTransferCancelled(s.boss, previousPendingBoss);
        }
        s.pendingBoss = newBoss;
        emit BossTransferStarted(s.boss, newBoss);
    }

    function _cancelBossTransfer() internal {
        _checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);

        AccessControlStorage storage s = _accessControlStorage();
        address cancelledPendingBoss = s.pendingBoss;
        if (cancelledPendingBoss == address(0)) revert NoChangeError();

        s.pendingBoss = address(0);
        emit BossTransferCancelled(s.boss, cancelledPendingBoss);
    }

    function _acceptBossTransfer() internal {
        AccessControlStorage storage s = _accessControlStorage();
        address newBoss = s.pendingBoss;
        if (msg.sender != newBoss) revert NotPendingBossError(msg.sender);

        address previousBoss = s.boss;
        s.pendingBoss = address(0);
        s.boss = newBoss;
        _revokeRoleUnchecked(LibOnReRoles.DEFAULT_ADMIN_ROLE, previousBoss);
        _grantRoleUnchecked(LibOnReRoles.DEFAULT_ADMIN_ROLE, newBoss);
        emit BossTransferred(previousBoss, newBoss);
    }

    function _beginUpgraderTransfer(address newUpgrader) internal {
        _checkUpgrader();
        if (newUpgrader == address(0)) revert ZeroAddressError();

        AccessControlStorage storage s = _accessControlStorage();
        if (newUpgrader == s.upgrader || newUpgrader == s.pendingUpgrader) revert NoChangeError();

        address previousPendingUpgrader = s.pendingUpgrader;
        if (previousPendingUpgrader != address(0)) {
            emit UpgraderTransferCancelled(s.upgrader, previousPendingUpgrader);
        }
        s.pendingUpgrader = newUpgrader;
        emit UpgraderTransferStarted(s.upgrader, newUpgrader);
    }

    function _cancelUpgraderTransfer() internal {
        _checkUpgrader();
        if (_accessControlStorage().pendingUpgrader == address(0)) revert NoChangeError();
        _clearPendingUpgrader();
    }

    function _acceptUpgraderTransfer() internal {
        AccessControlStorage storage s = _accessControlStorage();
        address newUpgrader = s.pendingUpgrader;
        if (msg.sender != newUpgrader) revert NotPendingUpgraderError(msg.sender);

        s.pendingUpgrader = address(0);
        _setUpgrader(newUpgrader);
    }

    /// @dev Unlike `_checkRole(UPGRADER_ROLE)`, never falls back to the old role entries.
    function _checkUpgrader() private view {
        if (msg.sender != _accessControlStorage().upgrader) {
            revert IAccessControl.AccessControlUnauthorizedAccount(msg.sender, LibOnReRoles.UPGRADER_ROLE);
        }
    }

    function _clearPendingUpgrader() private {
        AccessControlStorage storage s = _accessControlStorage();
        address cancelledPendingUpgrader = s.pendingUpgrader;
        if (cancelledPendingUpgrader == address(0)) return;
        s.pendingUpgrader = address(0);
        emit UpgraderTransferCancelled(s.upgrader, cancelledPendingUpgrader);
    }

    /// @dev Moves the upgrader slot and its role entry together.
    function _setUpgrader(address newUpgrader) private {
        AccessControlStorage storage s = _accessControlStorage();
        address previousUpgrader = s.upgrader;
        if (newUpgrader == previousUpgrader) return;
        s.upgrader = newUpgrader;
        _revokeRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, previousUpgrader);
        _grantRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, newUpgrader);
        emit UpgraderTransferred(previousUpgrader, newUpgrader);
    }

    function _requireSupportedRole(bytes32 role) private pure {
        if (!LibOnReRoles._isSupportedRole(role)) revert UnsupportedRoleError(role);
    }

    function _requireGenericRole(bytes32 role) private pure {
        if (role == LibOnReRoles.DEFAULT_ADMIN_ROLE) {
            revert BossRoleManagedSeparatelyError();
        }
        if (role == LibOnReRoles.UPGRADER_ROLE) {
            revert UpgraderRoleManagedSeparatelyError();
        }
    }

    function _grantRoleUnchecked(bytes32 role, address account) internal returns (bool granted) {
        AccessControlStorage storage s = _accessControlStorage();
        if (!s.roles[role].hasRole[account]) {
            s.roles[role].hasRole[account] = true;
            emit IAccessControl.RoleGranted(role, account, msg.sender);
            granted = true;
        }
    }

    function _revokeRoleUnchecked(bytes32 role, address account) internal returns (bool revoked) {
        AccessControlStorage storage s = _accessControlStorage();
        if (s.roles[role].hasRole[account]) {
            s.roles[role].hasRole[account] = false;
            emit IAccessControl.RoleRevoked(role, account, msg.sender);
            revoked = true;
        }
    }
}
