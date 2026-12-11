// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {StdStyle, console} from "forge-std/Script.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {DiamondCutFacet} from "../src/diamond/contracts/facets/DiamondCutFacet.sol";
import {IDiamondCut} from "../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {OnReUpgraderMigrationInit} from "../src/diamond/OnReUpgraderMigrationInit.sol";
import {OnReAccessControlFacet} from "../src/facets/OnReAccessControlFacet.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {SafeScript} from "./base/SafeScript.sol";

/// Run with ONRE_ENV, --rpc-url, and
/// --sig "run(bytes,address,address[])" <cutCalldata> <executor> "[<holder>,...]".
/// Turns the cut that installs the single upgrader into one that also migrates it, for a Diamond
/// whose UPGRADER_ROLE is still an ordinary role. `cutCalldata` is the `Tx data` that
/// `gemforge deploy <target>` prints (manualCut), after it has deployed the new facets.
/// `executor` is the account that will execute the cut and become the single upgrader, e.g. the
/// upgrade timelock. `otherHolders` lists the other current UPGRADER_ROLE holders, from the
/// Diamond's RoleGranted / RoleRevoked history, so the cut clears their entries; it is not what
/// makes the cut safe, since afterwards only the upgrader slot authorizes.
/// Gemforge never replaces the core `diamondCut` selector, and the deployed DiamondCutFacet checks
/// the old role entries, so the script adds a Replace of `diamondCut` with the current facet,
/// unless an earlier cut already routed `diamondCut` to it (the migration initializer itself
/// reverts unless `diamondCut` runs the current facet code).
/// Records as Safe transactions: deploying that DiamondCutFacet and OnReUpgraderMigrationInit
/// through the CREATE2 factory if needed, and, if the executor does not hold the role yet, the boss
/// grant that the pre-migration Diamond still allows (the Safe must be the boss). Then simulates the
/// cut as the executor, proves the result (only the executor can cut, the boss can no longer grant
/// or revoke the role, the upgrader cannot renounce it, and the access-control and cut selectors
/// run the current code), and prints the cut transaction for the executor to submit (through the
/// timelock's schedule and execute when the executor is a timelock).
contract PrepareUpgraderMigrationCut is SafeScript {
    using StdStyle for *;

    bytes32 internal constant MIGRATION_INIT_SALT = keccak256("onre.OnReUpgraderMigrationInit");
    bytes32 internal constant CUT_FACET_SALT = keccak256("onre.DiamondCutFacet");
    bytes32 private constant UPGRADER_ROLE = keccak256("ONRE_UPGRADER_ROLE");
    // No key controls this address; it stands in for any account the boss might grant the role.
    address private constant PROBE = address(uint160(uint256(keccak256("onre.upgrader-migration.probe"))));

    function run(bytes calldata cutCalldata, address executor, address[] calldata otherHolders)
        external
        returns (bytes memory migrationCutCalldata)
    {
        Environment memory env = _loadEnvironment();
        _init(env.diamond, env.safe);
        require(executor != address(0), "Executor not set");
        IDiamondCut.FacetCut[] memory gemforgeCut = _gemforgeCut(cutCalldata);
        require(_upgrader() == address(0), "Diamond already has a single upgrader");

        IDiamondProxy app = IDiamondProxy(diamond);
        address boss = app.boss();
        for (uint256 i; i < otherHolders.length; ++i) {
            require(otherHolders[i] != executor, "Executor listed as another holder");
            _log(app.hasRole(UPGRADER_ROLE, otherHolders[i]) ? "Revokes" : "Holds no entry, skipped", otherHolders[i]);
        }
        if (!app.hasRole(UPGRADER_ROLE, executor)) {
            _diamondCall(
                "grantRole UPGRADER_ROLE to the executor",
                abi.encodeCall(IDiamondProxy.grantRole, (UPGRADER_ROLE, executor))
            );
        }

        address cutFacet = _deploy("DiamondCutFacet", CUT_FACET_SALT, type(DiamondCutFacet).creationCode);
        migrationCutCalldata = _migrationCut(gemforgeCut, cutFacet, otherHolders);
        _simulate(executor, migrationCutCalldata);
        _verify(app, executor, boss, otherHolders, cutFacet);

        _log("DiamondCutFacet", cutFacet);
        _printTxs();
        console.log("");
        console.log("Migration cut, to be executed by the executor".yellow().bold());
        console.log("  from: ".dim(), executor.cyan());
        console.log("  to:   ".dim(), diamond.cyan());
        console.log("  value:".dim(), uint256(0).cyan());
        console.log("  data: ".dim(), migrationCutCalldata.greenBytes());
    }

    function _gemforgeCut(bytes calldata cutCalldata) private pure returns (IDiamondCut.FacetCut[] memory cut) {
        require(bytes4(cutCalldata) == IDiamondCut.diamondCut.selector, "Not diamondCut calldata");
        address init;
        bytes memory initCalldata;
        (cut, init, initCalldata) = abi.decode(cutCalldata[4:], (IDiamondCut.FacetCut[], address, bytes));
        require(init == address(0) && initCalldata.length == 0, "Cut already runs an initializer");
        require(!_touches(cut, IDiamondCut.diamondCut.selector), "Cut already changes diamondCut");
    }

    /// @dev Gemforge's cut, plus the Replace of `diamondCut` unless an earlier cut already routed it
    /// to `cutFacet`, with the migration as its init.
    function _migrationCut(IDiamondCut.FacetCut[] memory gemforgeCut, address cutFacet, address[] calldata otherHolders)
        private
        returns (bytes memory)
    {
        address migrationInit =
            _deploy("OnReUpgraderMigrationInit", MIGRATION_INIT_SALT, type(OnReUpgraderMigrationInit).creationCode);
        _log("Migration initializer", migrationInit);
        IDiamondCut.FacetCut[] memory cut = _withCutFacet(gemforgeCut, cutFacet);
        return abi.encodeCall(
            IDiamondCut.diamondCut,
            (cut, migrationInit, abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (otherHolders)))
        );
    }

    function _simulate(address executor, bytes memory migrationCutCalldata) private {
        vm.prank(executor);
        (bool ok, bytes memory ret) = diamond.call(migrationCutCalldata);
        if (!ok) {
            console.log("Migration cut simulation failed".bold().red());
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    /// @dev Runs on the simulated post-cut state. Every probe below must revert; one that succeeds
    /// fails the script, so its state change never reaches a printed transaction.
    function _verify(
        IDiamondProxy app,
        address executor,
        address boss,
        address[] calldata otherHolders,
        address cutFacet
    ) private {
        require(app.upgrader() == executor && app.pendingUpgrader() == address(0), "Upgrader not migrated");
        require(app.hasRole(UPGRADER_ROLE, executor), "Executor does not hold UPGRADER_ROLE");

        require(
            !_succeeds(boss, abi.encodeCall(IAccessControl.grantRole, (UPGRADER_ROLE, PROBE))),
            "Boss can still grant UPGRADER_ROLE"
        );
        require(
            !_succeeds(boss, abi.encodeCall(IAccessControl.revokeRole, (UPGRADER_ROLE, executor))),
            "Boss can still revoke UPGRADER_ROLE"
        );
        require(
            !_succeeds(executor, abi.encodeCall(IAccessControl.renounceRole, (UPGRADER_ROLE, executor))),
            "Upgrader can still renounce UPGRADER_ROLE"
        );
        require(!_canCut(PROBE) && (boss == executor || !_canCut(boss)), "A non-upgrader can still cut");
        for (uint256 i; i < otherHolders.length; ++i) {
            require(!app.hasRole(UPGRADER_ROLE, otherHolders[i]), "Listed holder still has UPGRADER_ROLE");
            require(!_canCut(otherHolders[i]), "Listed holder can still cut");
        }

        IDiamondLoupe loupe = IDiamondLoupe(diamond);
        address cutTarget = loupe.facetAddress(IDiamondCut.diamondCut.selector);
        require(
            cutTarget == cutFacet && cutTarget.codehash == keccak256(type(DiamondCutFacet).runtimeCode),
            "diamondCut does not run the current DiamondCutFacet"
        );
        address accessControl = loupe.facetAddress(IDiamondProxy.upgrader.selector);
        require(
            accessControl != address(0)
                && accessControl.codehash == keccak256(type(OnReAccessControlFacet).runtimeCode),
            "upgrader() does not run the current OnReAccessControlFacet"
        );
        bytes4[9] memory selectors = [
            IAccessControl.hasRole.selector,
            IAccessControl.getRoleAdmin.selector,
            IAccessControl.grantRole.selector,
            IAccessControl.revokeRole.selector,
            IAccessControl.renounceRole.selector,
            IDiamondProxy.pendingUpgrader.selector,
            IDiamondProxy.beginUpgraderTransfer.selector,
            IDiamondProxy.cancelUpgraderTransfer.selector,
            IDiamondProxy.acceptUpgraderTransfer.selector
        ];
        for (uint256 i; i < selectors.length; ++i) {
            require(
                loupe.facetAddress(selectors[i]) == accessControl,
                "An access-control selector does not run the current OnReAccessControlFacet"
            );
        }
    }

    function _succeeds(address sender, bytes memory data) private returns (bool ok) {
        vm.prank(sender);
        (ok,) = diamond.call(data);
    }

    function _canCut(address sender) private returns (bool) {
        return _succeeds(
            sender, abi.encodeCall(IDiamondCut.diamondCut, (new IDiamondCut.FacetCut[](0), address(0), bytes("")))
        );
    }

    /// @dev Reads `upgrader()` raw: before the cut the Diamond has no such selector.
    function _upgrader() private view returns (address) {
        (bool ok, bytes memory data) = diamond.staticcall(abi.encodeCall(IDiamondProxy.upgrader, ()));
        return ok && data.length == 32 ? abi.decode(data, (address)) : address(0);
    }

    /// @dev Appends the Replace of `diamondCut`, unless an earlier cut already routed it to
    /// `cutFacet`: a Replace to the same facet would revert with `FunctionAlreadyUsesFacet`.
    function _withCutFacet(IDiamondCut.FacetCut[] memory cut, address cutFacet)
        private
        view
        returns (IDiamondCut.FacetCut[] memory result)
    {
        if (IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector) == cutFacet) {
            console.log("diamondCut already runs the current DiamondCutFacet: no Replace added".yellow());
            return cut;
        }
        result = new IDiamondCut.FacetCut[](cut.length + 1);
        for (uint256 i; i < cut.length; ++i) {
            result[i] = cut[i];
        }
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = IDiamondCut.diamondCut.selector;
        result[cut.length] = IDiamondCut.FacetCut({
            facetAddress: cutFacet, action: IDiamondCut.FacetCutAction.Replace, functionSelectors: selectors
        });
    }

    function _touches(IDiamondCut.FacetCut[] memory cut, bytes4 selector) private pure returns (bool) {
        for (uint256 i; i < cut.length; ++i) {
            for (uint256 j; j < cut[i].functionSelectors.length; ++j) {
                if (cut[i].functionSelectors[j] == selector) return true;
            }
        }
        return false;
    }

    function _deploy(string memory name, bytes32 salt, bytes memory creationCode) private returns (address deployed) {
        deployed = vm.computeCreate2Address(salt, keccak256(creationCode), CREATE2_FACTORY);
        if (deployed.code.length != 0) return deployed;
        _call(CREATE2_FACTORY, string.concat("deploy ", name, " (CREATE2)"), abi.encodePacked(salt, creationCode));
        require(deployed.code.length != 0, string.concat(name, " deployment simulation failed"));
    }
}
