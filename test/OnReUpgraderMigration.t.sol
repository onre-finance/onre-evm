// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {Diamond} from "../src/diamond/contracts/Diamond.sol";
import {DiamondCutFacet} from "../src/diamond/contracts/facets/DiamondCutFacet.sol";
import {IDiamondCut} from "../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {OnReUpgraderMigrationInit} from "../src/diamond/OnReUpgraderMigrationInit.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {LibDiamondHelper} from "../src/generated/LibDiamondHelper.sol";
import {OnReAccessControlFacet} from "../src/facets/OnReAccessControlFacet.sol";
import {NoChangeError, UpgraderRoleManagedSeparatelyError} from "../src/types/OnReAppErrors.sol";
import {UpgraderTransferred} from "../src/types/OnReAppEvents.sol";
import {InitializeParams} from "../src/types/OnReTypes.sol";
import {OnReDiamondTestDeployer} from "./helpers/OnReDiamondTestHelper.sol";
import {
    LegacyDiamondProxy,
    LegacyOnReAccessControlFacet,
    LegacyOnReDiamondInit
} from "./legacy/LegacyUpgraderDiamond.sol";
import {PrepareUpgraderMigrationCut} from "../script/PrepareUpgraderMigrationCut.s.sol";
import {EnvironmentScript} from "../script/base/EnvironmentScript.sol";

contract PrepareUpgraderMigrationCutHarness is PrepareUpgraderMigrationCut {
    Environment internal environment;

    function configure(Environment memory env) external {
        environment = env;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }

    function transactionData(uint256 index) external view returns (bytes memory) {
        return _txs[index].data;
    }
}

/// @notice The cut that installs the single upgrader on a Diamond deployed with the role-based
/// upgrader. The Diamond is built from the pre-change proxy, cut facet, initializer and
/// access-control code, and the boss grants the role to several accounts, as it could. The
/// executor is a timelock the boss granted the role before the cut; the cut replaces every
/// application facet the way Gemforge resolves it, replaces `diamondCut` with the current
/// `DiamondCutFacet`, and runs `OnReUpgraderMigrationInit.migrateUpgrader`.
contract OnReUpgraderMigrationTest is Test {
    bytes32 private constant UPGRADER_ROLE = keccak256("ONRE_UPGRADER_ROLE");

    address private boss = makeAddr("boss");
    address private admin = makeAddr("admin");
    address private worker = makeAddr("worker");
    address private safe = makeAddr("safe");
    address private hotKey = makeAddr("hotKey");
    address private timelock = makeAddr("timelock");
    address private other = makeAddr("other");

    address private diamond;
    IDiamondProxy private app;
    OnReUpgraderMigrationInit private migration;

    function setUp() public {
        diamond = address(new LegacyDiamondProxy(address(this)));
        app = IDiamondProxy(diamond);
        LegacyOnReAccessControlFacet legacyFacet = new LegacyOnReAccessControlFacet();
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(legacyFacet),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: legacyFacet.selectors()
        });
        InitializeParams memory params =
            InitializeParams({boss: boss, admin: admin, worker: worker, upgrader: safe, approvers: new address[](0)});
        IDiamondCut(diamond)
            .diamondCut(cut, address(new LegacyOnReDiamondInit()), abi.encodeCall(LegacyOnReDiamondInit.init, (params)));

        // Today's state: the boss hands the role to anyone, instantly.
        vm.startPrank(boss);
        app.grantRole(UPGRADER_ROLE, hotKey);
        app.grantRole(UPGRADER_ROLE, timelock);
        vm.stopPrank();
        assertTrue(app.hasRole(UPGRADER_ROLE, safe));
        assertTrue(app.hasRole(UPGRADER_ROLE, hotKey));
        assertTrue(app.hasRole(UPGRADER_ROLE, timelock));
        assertFalse(app.hasRole(UPGRADER_ROLE, address(this)));

        migration = new OnReUpgraderMigrationInit();
    }

    function test_MigrationCutMakesTheExecutorTheSingleUpgrader() public {
        // The holder list from `RoleGranted` / `RoleRevoked` history includes the executor itself,
        // which is skipped.
        address[] memory holders = _addresses(safe, hotKey, timelock);
        address legacyCutFacet = IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector);
        vm.expectEmit(true, true, true, true, diamond);
        emit IAccessControl.RoleRevoked(UPGRADER_ROLE, safe, timelock);
        vm.expectEmit(true, true, true, true, diamond);
        emit IAccessControl.RoleRevoked(UPGRADER_ROLE, hotKey, timelock);
        vm.expectEmit(true, true, false, false, diamond);
        emit UpgraderTransferred(address(0), timelock);
        _migrationCut(timelock, holders);

        assertEq(app.upgrader(), timelock);
        assertEq(app.pendingUpgrader(), address(0));
        assertTrue(app.hasRole(UPGRADER_ROLE, timelock));
        assertFalse(app.hasRole(UPGRADER_ROLE, safe));
        assertFalse(app.hasRole(UPGRADER_ROLE, hotKey));
        // The cut installed the full new application ABI over the legacy facet, and the current
        // `diamondCut` over the legacy one.
        assertEq(app.boss(), boss);
        address cutFacet = IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector);
        assertTrue(cutFacet != legacyCutFacet);
        assertEq(cutFacet.codehash, keccak256(type(DiamondCutFacet).runtimeCode));
        assertEq(IDiamondLoupe(diamond).facetAddress(IDiamondProxy.upgrader.selector) != address(0), true);
        assertEq(
            IDiamondLoupe(diamond).facetAddress(IDiamondProxy.hasRole.selector),
            IDiamondLoupe(diamond).facetAddress(IDiamondProxy.upgrader.selector)
        );

        // The boss can no longer grant, revoke or override the upgrader.
        vm.startPrank(boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        app.grantRole(UPGRADER_ROLE, boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        app.revokeRole(UPGRADER_ROLE, timelock);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, boss, UPGRADER_ROLE)
        );
        app.beginUpgraderTransfer(boss);
        vm.stopPrank();

        // Only the executor cuts now; the former holders cannot.
        _expectCutUnauthorized(safe);
        _expectCutUnauthorized(hotKey);
        vm.prank(timelock);
        IDiamondCut(diamond).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");

        // And the upgrader hands over in two steps, e.g. to the next timelock.
        vm.prank(timelock);
        app.beginUpgraderTransfer(other);
        vm.prank(other);
        app.acceptUpgraderTransfer();
        assertEq(app.upgrader(), other);
        assertFalse(app.hasRole(UPGRADER_ROLE, timelock));
        assertTrue(app.hasRole(UPGRADER_ROLE, other));
        _expectCutUnauthorized(timelock);
    }

    function test_MigrationRunsOnceAndOnlyInsideACut() public {
        _migrationCut(timelock, _addresses(safe, hotKey));

        // A second cut carrying the migration reverts and changes nothing.
        IDiamondCut.FacetCut[] memory none = new IDiamondCut.FacetCut[](0);
        vm.expectRevert(NoChangeError.selector);
        vm.prank(timelock);
        IDiamondCut(diamond)
            .diamondCut(
                none, address(migration), abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (new address[](0)))
            );
        assertEq(app.upgrader(), timelock);

        // The Diamond has no such selector, and the initializer called directly reads its own
        // empty storage, where no facet serves `diamondCut`.
        vm.expectRevert(
            abi.encodeWithSelector(
                Diamond.FunctionNotFound.selector, OnReUpgraderMigrationInit.migrateUpgrader.selector
            )
        );
        OnReUpgraderMigrationInit(diamond).migrateUpgrader(new address[](0));
        vm.expectRevert(
            abi.encodeWithSelector(OnReUpgraderMigrationInit.DiamondCutFacetNotCurrentError.selector, address(0))
        );
        vm.prank(timelock);
        migration.migrateUpgrader(new address[](0));
    }

    /// @dev A hand-assembled cut that installs the new facets and the migration but keeps the
    /// legacy `diamondCut`, which still checks the role entries, would let an unlisted old holder
    /// keep cutting while `upgrader()` names someone else. The initializer refuses it, so the whole
    /// cut reverts and can be retried with the Replace of `diamondCut`.
    function test_MigrationRevertsUnlessDiamondCutRunsTheCurrentFacet() public {
        address legacyCutFacet = IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector);
        IDiamondCut.FacetCut[] memory withoutCutFacet = LibDiamondHelper.deployFacetsAndGetCuts(diamond);
        vm.expectRevert(
            abi.encodeWithSelector(OnReUpgraderMigrationInit.DiamondCutFacetNotCurrentError.selector, legacyCutFacet)
        );
        vm.prank(timelock);
        IDiamondCut(diamond)
            .diamondCut(
                withoutCutFacet,
                address(migration),
                abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (_addresses(safe)))
            );

        // Nothing changed: the legacy facets and every holder are still in place.
        assertEq(IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector), legacyCutFacet);
        assertEq(IDiamondLoupe(diamond).facetAddress(IDiamondProxy.upgrader.selector), address(0));
        assertTrue(app.hasRole(UPGRADER_ROLE, safe));
        assertTrue(app.hasRole(UPGRADER_ROLE, hotKey));

        _migrationCut(timelock, _addresses(safe));
        assertEq(app.upgrader(), timelock);
        _expectCutUnauthorized(hotKey);
    }

    function test_MigrationCannotRunOnADiamondDeployedWithTheSingleUpgrader() public {
        IDiamondProxy fresh = _deployFreshDiamond();
        assertEq(fresh.upgrader(), safe);
        vm.expectRevert(NoChangeError.selector);
        vm.prank(safe);
        IDiamondCut(address(fresh))
            .diamondCut(
                new IDiamondCut.FacetCut[](0),
                address(migration),
                abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (new address[](0)))
            );
    }

    function test_MigrationSkipsListedAddressesWithoutAnEntry() public {
        // The list only clears old entries, so a duplicate, an address that never held the role,
        // or one that renounced while the cut was queued does not block the cut.
        vm.prank(hotKey);
        app.renounceRole(UPGRADER_ROLE, hotKey);
        vm.recordLogs();
        _migrationCut(timelock, _addresses(safe, hotKey, other, safe));

        assertEq(app.upgrader(), timelock);
        assertFalse(app.hasRole(UPGRADER_ROLE, safe));
        assertFalse(app.hasRole(UPGRADER_ROLE, other));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 revoked;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IAccessControl.RoleRevoked.selector) {
                assertEq(logs[i].topics[2], bytes32(uint256(uint160(safe))));
                ++revoked;
            }
        }
        assertEq(revoked, 1);
    }

    /// @dev The holder list is not what makes the cut safe: a holder left out, or one the boss
    /// granted after the list was taken, keeps a stale entry that authorizes nothing, because the
    /// replaced `diamondCut` and every upgrader function read the upgrader slot.
    function test_AnOmittedHolderAndALastMinuteGrantGainNothing() public {
        vm.prank(boss);
        app.grantRole(UPGRADER_ROLE, other);
        _migrationCut(timelock, _addresses(safe));

        assertEq(app.upgrader(), timelock);
        address[2] memory stale = [hotKey, other];
        for (uint256 i; i < stale.length; ++i) {
            assertFalse(app.hasRole(UPGRADER_ROLE, stale[i]));
            _expectCutUnauthorized(stale[i]);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, stale[i], UPGRADER_ROLE
                )
            );
            vm.prank(stale[i]);
            app.beginUpgraderTransfer(stale[i]);
        }
        // Not even through an initializer that would rewrite the slot.
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, UPGRADER_ROLE)
        );
        vm.prank(other);
        IDiamondCut(diamond)
            .diamondCut(
                new IDiamondCut.FacetCut[](0),
                address(migration),
                abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (new address[](0)))
            );
        assertTrue(app.hasRole(UPGRADER_ROLE, timelock));
    }

    function test_WithoutTheMigrationTheLegacyHoldersKeepCuttingAndCanMigrateLater() public {
        // A cut that installs the new facets and `diamondCut` without the initializer leaves no
        // upgrader. The slot is zero, so the old role entries still decide who cuts, as before:
        // the Diamond is not frozen, nobody can start a transfer, the boss can no longer grant,
        // and a later cut by a holder can run the migration.
        IDiamondCut.FacetCut[] memory cut = _upgradeCut();
        vm.prank(timelock);
        IDiamondCut(diamond).diamondCut(cut, address(0), "");
        assertEq(app.upgrader(), address(0));
        assertTrue(app.hasRole(UPGRADER_ROLE, hotKey));
        assertFalse(app.hasRole(UPGRADER_ROLE, boss));
        vm.prank(hotKey);
        IDiamondCut(diamond).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
        _expectCutUnauthorized(boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.grantRole(UPGRADER_ROLE, boss);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, hotKey, UPGRADER_ROLE)
        );
        vm.prank(hotKey);
        app.beginUpgraderTransfer(hotKey);

        vm.prank(timelock);
        IDiamondCut(diamond)
            .diamondCut(
                new IDiamondCut.FacetCut[](0),
                address(migration),
                abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (_addresses(safe, hotKey)))
            );
        assertEq(app.upgrader(), timelock);
        assertFalse(app.hasRole(UPGRADER_ROLE, safe));
        assertFalse(app.hasRole(UPGRADER_ROLE, hotKey));
        _expectCutUnauthorized(hotKey);
    }

    /// @dev The script turns Gemforge's printed cut into the migration cut: here the executor is a
    /// timelock that does not hold the role yet, so the Safe (the boss) grants it first.
    function test_ScriptPreparesAndSimulatesTheMigrationCut() public {
        address newTimelock = makeAddr("newTimelock");
        PrepareUpgraderMigrationCutHarness script = new PrepareUpgraderMigrationCutHarness();
        script.configure(_environment(boss));
        bytes memory gemforgeCut = abi.encodeCall(
            IDiamondCut.diamondCut, (LibDiamondHelper.deployFacetsAndGetCuts(diamond), address(0), bytes(""))
        );

        bytes memory migrationCut = script.run(gemforgeCut, newTimelock, _addresses(safe, hotKey, timelock));

        // Safe transactions: the boss grant, then the cut facet and initializer deployments.
        assertEq(script.transactionCount(), 3);
        assertEq(script.transactionData(0), abi.encodeCall(IDiamondProxy.grantRole, (UPGRADER_ROLE, newTimelock)));
        (IDiamondCut.FacetCut[] memory cut, address init, bytes memory initCalldata) =
            abi.decode(_stripSelector(migrationCut), (IDiamondCut.FacetCut[], address, bytes));
        // The script appends the Replace of `diamondCut` that Gemforge never emits.
        IDiamondCut.FacetCut memory cutFacetReplacement = cut[cut.length - 1];
        assertEq(uint8(cutFacetReplacement.action), uint8(IDiamondCut.FacetCutAction.Replace));
        assertEq(cutFacetReplacement.functionSelectors.length, 1);
        assertEq(cutFacetReplacement.functionSelectors[0], IDiamondCut.diamondCut.selector);
        assertEq(IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector), cutFacetReplacement.facetAddress);
        assertEq(
            initCalldata,
            abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (_addresses(safe, hotKey, timelock)))
        );
        assertGt(init.code.length, 0);
        // The script's simulation executed the cut in this test's chain.
        assertEq(app.upgrader(), newTimelock);
        assertFalse(app.hasRole(UPGRADER_ROLE, safe));
        assertFalse(app.hasRole(UPGRADER_ROLE, hotKey));
        assertFalse(app.hasRole(UPGRADER_ROLE, timelock));
    }

    function test_ScriptRejectsAWrongHolderListOrAMigratedDiamond() public {
        PrepareUpgraderMigrationCutHarness script = new PrepareUpgraderMigrationCutHarness();
        script.configure(_environment(boss));
        bytes memory gemforgeCut = abi.encodeCall(
            IDiamondCut.diamondCut, (LibDiamondHelper.deployFacetsAndGetCuts(diamond), address(0), bytes(""))
        );

        vm.expectRevert("Executor listed as another holder");
        script.run(gemforgeCut, timelock, _addresses(safe, timelock));

        // Gemforge never touches `diamondCut`; a cut that does is not Gemforge's.
        IDiamondCut.FacetCut[] memory withCutFacet = _upgradeCut();
        vm.expectRevert("Cut already changes diamondCut");
        script.run(
            abi.encodeCall(IDiamondCut.diamondCut, (withCutFacet, address(0), bytes(""))), timelock, new address[](0)
        );

        _migrationCut(timelock, _addresses(safe, hotKey));
        vm.expectRevert("Diamond already has a single upgrader");
        script.run(
            abi.encodeCall(IDiamondCut.diamondCut, (new IDiamondCut.FacetCut[](0), address(0), bytes(""))),
            timelock,
            new address[](0)
        );
    }

    /// @dev A cut that adds the upgrader functions but leaves the legacy `grantRole` in place would
    /// let the boss keep granting the role; the script's postconditions reject it.
    function test_ScriptRejectsAPartialCutThatKeepsTheOldGrantRole() public {
        PrepareUpgraderMigrationCutHarness script = new PrepareUpgraderMigrationCutHarness();
        script.configure(_environment(boss));
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = IDiamondProxy.upgrader.selector;
        selectors[1] = IDiamondProxy.pendingUpgrader.selector;
        selectors[2] = IDiamondProxy.beginUpgraderTransfer.selector;
        selectors[3] = IDiamondProxy.cancelUpgraderTransfer.selector;
        selectors[4] = IDiamondProxy.acceptUpgraderTransfer.selector;
        IDiamondCut.FacetCut[] memory partialCut = new IDiamondCut.FacetCut[](1);
        partialCut[0] = IDiamondCut.FacetCut({
            facetAddress: address(new OnReAccessControlFacet()),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: selectors
        });

        vm.expectRevert("Boss can still grant UPGRADER_ROLE");
        script.run(
            abi.encodeCall(IDiamondCut.diamondCut, (partialCut, address(0), bytes(""))),
            timelock,
            _addresses(safe, hotKey)
        );
    }

    /// @dev An earlier cut installed the new facets and routed `diamondCut` to the script's CREATE2
    /// `DiamondCutFacet` without running the migration. The script must not add a second Replace
    /// to the same facet, which would revert with `FunctionAlreadyUsesFacet`.
    function test_ScriptSkipsTheReplaceWhenDiamondCutAlreadyRunsTheCurrentFacet() public {
        address cutFacet = _deployScriptCutFacet();
        IDiamondCut.FacetCut[] memory earlierCut = _upgradeCut(cutFacet);
        vm.prank(timelock);
        IDiamondCut(diamond).diamondCut(earlierCut, address(0), "");
        assertEq(app.upgrader(), address(0));

        PrepareUpgraderMigrationCutHarness script = new PrepareUpgraderMigrationCutHarness();
        script.configure(_environment(boss));
        bytes memory emptyCut =
            abi.encodeCall(IDiamondCut.diamondCut, (new IDiamondCut.FacetCut[](0), address(0), bytes("")));
        bytes memory migrationCut = script.run(emptyCut, timelock, _addresses(safe, hotKey));

        assertEq(_facetCutCount(migrationCut), 0);
        // Only the initializer deployment: the cut facet already exists.
        assertEq(script.transactionCount(), 1);
        assertEq(IDiamondLoupe(diamond).facetAddress(IDiamondCut.diamondCut.selector), cutFacet);
        assertEq(app.upgrader(), timelock);
        _expectCutUnauthorized(hotKey);
    }

    function _facetCutCount(bytes memory cutCalldata) private pure returns (uint256) {
        (IDiamondCut.FacetCut[] memory cut,,) =
            abi.decode(_stripSelector(cutCalldata), (IDiamondCut.FacetCut[], address, bytes));
        return cut.length;
    }

    function _selectors(bytes4 selector) private pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](1);
        selectors[0] = selector;
    }

    function _environment(address safeAccount) private view returns (EnvironmentScript.Environment memory) {
        return EnvironmentScript.Environment({
            chainId: block.chainid, diamond: diamond, safe: safeAccount, settlementAccount: address(0)
        });
    }

    function _stripSelector(bytes memory data) private pure returns (bytes memory body) {
        body = new bytes(data.length - 4);
        for (uint256 i; i < body.length; ++i) {
            body[i] = data[i + 4];
        }
    }

    /// @dev The application facets as Gemforge resolves them, plus the current `diamondCut`.
    function _upgradeCut() private returns (IDiamondCut.FacetCut[] memory) {
        return _upgradeCut(address(new DiamondCutFacet()));
    }

    function _upgradeCut(address cutFacet) private returns (IDiamondCut.FacetCut[] memory cut) {
        IDiamondCut.FacetCut[] memory facets = LibDiamondHelper.deployFacetsAndGetCuts(diamond);
        cut = new IDiamondCut.FacetCut[](facets.length + 1);
        for (uint256 i; i < facets.length; ++i) {
            cut[i] = facets[i];
        }
        bytes4[] memory selectors = _selectors(IDiamondCut.diamondCut.selector);
        cut[facets.length] = IDiamondCut.FacetCut({
            facetAddress: cutFacet, action: IDiamondCut.FacetCutAction.Replace, functionSelectors: selectors
        });
    }

    /// @dev Deploys `DiamondCutFacet` where `PrepareUpgraderMigrationCut` deploys it.
    function _deployScriptCutFacet() private returns (address cutFacet) {
        bytes memory creationCode = type(DiamondCutFacet).creationCode;
        bytes32 salt = keccak256("onre.DiamondCutFacet");
        cutFacet = vm.computeCreate2Address(salt, keccak256(creationCode), CREATE2_FACTORY);
        (bool deployed,) = CREATE2_FACTORY.call(abi.encodePacked(salt, creationCode));
        assertTrue(deployed && cutFacet.code.length != 0);
    }

    function _migrationCut(address executor, address[] memory otherHolders) private {
        IDiamondCut.FacetCut[] memory cut = _upgradeCut();
        vm.prank(executor);
        IDiamondCut(diamond)
            .diamondCut(
                cut, address(migration), abi.encodeCall(OnReUpgraderMigrationInit.migrateUpgrader, (otherHolders))
            );
    }

    function _deployFreshDiamond() private returns (IDiamondProxy) {
        return new OnReDiamondTestDeployer()
            .deploy(
                InitializeParams({
                    boss: boss, admin: admin, worker: worker, upgrader: safe, approvers: new address[](0)
                })
            );
    }

    function _expectCutUnauthorized(address account) private {
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, UPGRADER_ROLE)
        );
        vm.prank(account);
        IDiamondCut(diamond).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    function _addresses(address a) private pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _addresses(address a, address b) private pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }

    function _addresses(address a, address b, address c) private pure returns (address[] memory list) {
        list = new address[](3);
        list[0] = a;
        list[1] = b;
        list[2] = c;
    }

    function _addresses(address a, address b, address c, address d) private pure returns (address[] memory list) {
        list = new address[](4);
        list[0] = a;
        list[1] = b;
        list[2] = c;
        list[3] = d;
    }
}
