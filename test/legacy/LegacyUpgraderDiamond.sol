// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Diamond} from "../../src/diamond/contracts/Diamond.sol";
import {DiamondLoupeFacet} from "../../src/diamond/contracts/facets/DiamondLoupeFacet.sol";
import {IDiamondCut} from "../../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {LibDiamond} from "../../src/diamond/contracts/libraries/LibDiamond.sol";
import {LibOnReStorage} from "../../src/diamond/LibOnReStorage.sol";
import {LibOnReRoles} from "../../src/libraries/LibOnReRoles.sol";
import {
    BossRoleManagedSeparatelyError,
    NoChangeError,
    UnsupportedRoleError,
    ZeroAddressError
} from "../../src/types/OnReAppErrors.sol";
import {InitializeParams} from "../../src/types/OnReTypes.sol";

/// @notice The Diamond's access control before the single upgrader, reduced to what decides who
/// may cut: `UPGRADER_ROLE` is an ordinary role the boss grants and revokes, and the proxy
/// constructor and initializer hand the bootstrap grant to the configured upgrader. Live Diamonds
/// run this code, so tests build a Diamond from it to rehearse the migration cut. It writes the
/// same ERC-7201 namespace as `LibOnReAccessControl`, whose struct only appends to this one.
library LegacyLibOnReAccessControl {
    struct RoleData {
        mapping(address account => bool) hasRole;
        bytes32 adminRole;
    }

    /// @custom:storage-location erc7201:onre.storage.AccessControl
    struct AccessControlStorage {
        mapping(bytes32 role => RoleData) roles;
        address boss;
        address pendingBoss;
    }

    bytes32 internal constant ACCESS_CONTROL_STORAGE_POSITION =
        0xc22d749a08533429f9f6342546255c4b448fe8fd084608530dff3c1a7e045100;

    function _accessControlStorage() internal pure returns (AccessControlStorage storage s) {
        bytes32 position = ACCESS_CONTROL_STORAGE_POSITION;
        assembly ("memory-safe") {
            s.slot := position
        }
    }

    function _hasRole(bytes32 role, address account) internal view returns (bool) {
        return _accessControlStorage().roles[role].hasRole[account];
    }

    function _checkRole(bytes32 role) internal view {
        if (!_hasRole(role, msg.sender)) {
            revert IAccessControl.AccessControlUnauthorizedAccount(msg.sender, role);
        }
    }

    function _grantRole(bytes32 role, address account) internal {
        _requireGrantable(role);
        _checkRole(_accessControlStorage().roles[role].adminRole);
        _grantRoleUnchecked(role, account);
    }

    function _revokeRole(bytes32 role, address account) internal {
        _requireGrantable(role);
        _checkRole(_accessControlStorage().roles[role].adminRole);
        _revokeRoleUnchecked(role, account);
    }

    function _renounceRole(bytes32 role, address callerConfirmation) internal {
        _requireGrantable(role);
        if (callerConfirmation != msg.sender) revert IAccessControl.AccessControlBadConfirmation();
        _revokeRoleUnchecked(role, callerConfirmation);
    }

    function _initialize(address initialBoss, address admin, address worker, address upgrader) internal {
        _accessControlStorage().boss = initialBoss;
        _grantRoleUnchecked(LibOnReRoles.DEFAULT_ADMIN_ROLE, initialBoss);
        _grantRoleUnchecked(LibOnReRoles.ADMIN_ROLE, admin);
        _grantRoleUnchecked(LibOnReRoles.WORKER_ROLE, worker);
        _grantRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, upgrader);
    }

    function _requireGrantable(bytes32 role) private pure {
        if (!LibOnReRoles._isSupportedRole(role)) revert UnsupportedRoleError(role);
        if (role == LibOnReRoles.DEFAULT_ADMIN_ROLE) revert BossRoleManagedSeparatelyError();
    }

    function _grantRoleUnchecked(bytes32 role, address account) internal {
        AccessControlStorage storage s = _accessControlStorage();
        if (!s.roles[role].hasRole[account]) {
            s.roles[role].hasRole[account] = true;
            emit IAccessControl.RoleGranted(role, account, msg.sender);
        }
    }

    function _revokeRoleUnchecked(bytes32 role, address account) internal {
        AccessControlStorage storage s = _accessControlStorage();
        if (s.roles[role].hasRole[account]) {
            s.roles[role].hasRole[account] = false;
            emit IAccessControl.RoleRevoked(role, account, msg.sender);
        }
    }
}

/// @notice The generic role API of the access-control facet before the single upgrader.
contract LegacyOnReAccessControlFacet {
    function hasRole(bytes32 role, address account) external view returns (bool) {
        return LegacyLibOnReAccessControl._hasRole(role, account);
    }

    function getRoleAdmin(bytes32 role) external view returns (bytes32) {
        return LegacyLibOnReAccessControl._accessControlStorage().roles[role].adminRole;
    }

    function grantRole(bytes32 role, address account) external {
        LegacyLibOnReAccessControl._grantRole(role, account);
    }

    function revokeRole(bytes32 role, address account) external {
        LegacyLibOnReAccessControl._revokeRole(role, account);
    }

    function renounceRole(bytes32 role, address callerConfirmation) external {
        LegacyLibOnReAccessControl._renounceRole(role, callerConfirmation);
    }

    function boss() external view returns (address) {
        return LegacyLibOnReAccessControl._accessControlStorage().boss;
    }

    function UPGRADER_ROLE() external pure returns (bytes32) {
        return LibOnReRoles.UPGRADER_ROLE;
    }

    function selectors() external pure returns (bytes4[] memory result) {
        result = new bytes4[](7);
        result[0] = this.hasRole.selector;
        result[1] = this.getRoleAdmin.selector;
        result[2] = this.grantRole.selector;
        result[3] = this.revokeRole.selector;
        result[4] = this.renounceRole.selector;
        result[5] = this.boss.selector;
        result[6] = this.UPGRADER_ROLE.selector;
    }
}

/// @notice `OnReDiamondInit.init` before the single upgrader: grants the configured upgrader the
/// role, then revokes the deployer's bootstrap grant.
contract LegacyOnReDiamondInit {
    function init(InitializeParams calldata params) external {
        LibOnReStorage.AppStorage storage s = LibOnReStorage._appStorage();
        if (s.initialized) revert NoChangeError();
        if (
            params.boss == address(0) || params.admin == address(0) || params.worker == address(0)
                || params.upgrader == address(0)
        ) {
            revert ZeroAddressError();
        }
        s.initialized = true;
        LegacyLibOnReAccessControl._initialize(params.boss, params.admin, params.worker, params.upgrader);
        LibDiamond.DiamondStorage storage ds = LibDiamond._diamondStorage();
        ds.supportedInterfaces[type(IAccessControl).interfaceId] = true;
        if (msg.sender != params.upgrader) {
            LegacyLibOnReAccessControl._revokeRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, msg.sender);
        }
    }
}

/// @notice `DiamondCutFacet` before the single upgrader: its check reads the role entry, so every
/// holder of the ordinary role may cut. Live Diamonds keep this facet until a cut replaces it.
contract LegacyDiamondCutFacet is IDiamondCut {
    function diamondCut(FacetCut[] calldata cut, address init, bytes calldata initCalldata) external override {
        LegacyLibOnReAccessControl._checkRole(LibOnReRoles.UPGRADER_ROLE);
        LibDiamond._diamondCut(cut, init, initCalldata);
    }
}

/// @notice The Gemforge proxy before the single upgrader: grants its deployer the bootstrap role.
contract LegacyDiamondProxy is Diamond {
    constructor(address bootstrapUpgrader) payable {
        LegacyLibOnReAccessControl._grantRoleUnchecked(LibOnReRoles.UPGRADER_ROLE, bootstrapUpgrader);

        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](2);
        bytes4[] memory f0 = new bytes4[](1);
        f0[0] = IDiamondCut.diamondCut.selector;
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(new LegacyDiamondCutFacet()),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: f0
        });
        bytes4[] memory f1 = new bytes4[](5);
        f1[0] = IDiamondLoupe.facets.selector;
        f1[1] = IDiamondLoupe.facetFunctionSelectors.selector;
        f1[2] = IDiamondLoupe.facetAddresses.selector;
        f1[3] = IDiamondLoupe.facetAddress.selector;
        f1[4] = IERC165.supportsInterface.selector;
        cut[1] = IDiamondCut.FacetCut({
            facetAddress: address(new DiamondLoupeFacet()),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: f1
        });
        LibDiamond._diamondCut(cut, address(0), "");
    }
}
