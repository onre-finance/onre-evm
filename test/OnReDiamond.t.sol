// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Test} from "forge-std/Test.sol";
import {OnReDiamondInit} from "../src/diamond/OnReDiamondInit.sol";
import {Diamond} from "../src/diamond/contracts/Diamond.sol";
import {DiamondCutFacet} from "../src/diamond/contracts/facets/DiamondCutFacet.sol";
import {IDiamondCut} from "../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {IManagedToken} from "../src/IManagedToken.sol";
import {LibDiamond} from "../src/diamond/contracts/libraries/LibDiamond.sol";
import {LibOnReStorage} from "../src/diamond/LibOnReStorage.sol";
import {DiamondProxy} from "../src/generated/DiamondProxy.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {
    ApproverAlreadyExistsError,
    BossRoleManagedSeparatelyError,
    BothApproversFilledError,
    NoChangeError,
    NotPendingBossError,
    NotPendingUpgraderError,
    UnsupportedRoleError,
    UpgraderRoleManagedSeparatelyError,
    ZeroAddressError
} from "../src/types/OnReAppErrors.sol";
import {
    BossTransferCancelled,
    BossTransferStarted,
    BossTransferred,
    UpgraderTransferCancelled,
    UpgraderTransferStarted,
    UpgraderTransferred
} from "../src/types/OnReAppEvents.sol";
import {OnReAccessControlFacet} from "../src/facets/OnReAccessControlFacet.sol";
import {LibOnReAccessControl} from "../src/libraries/LibOnReAccessControl.sol";
import {InitializeParams, MarketStats, ManagedTokenConfig} from "../src/types/OnReTypes.sol";
import {OnReDiamondTestHelper} from "./helpers/OnReDiamondTestHelper.sol";

contract OnReDiamondTest is Test, OnReDiamondTestHelper {
    address private boss = makeAddr("boss");
    address private admin = makeAddr("admin");
    address private worker = makeAddr("worker");
    address private upgrader = makeAddr("upgrader");
    address private other = makeAddr("other");
    IDiamondProxy private app;

    function setUp() public {
        InitializeParams memory params = InitializeParams({
            boss: boss, admin: admin, worker: worker, upgrader: upgrader, approvers: new address[](0)
        });
        app = _deployDiamondApp(params);
    }

    function test_ProxyRejectsZeroBootstrapUpgrader() public {
        vm.expectRevert(DiamondProxy.BootstrapUpgraderIsZero.selector);
        new DiamondProxy(address(0));
    }

    function test_AtomicDeploymentInstallsStandardAndApplicationFacets() public view {
        IDiamondLoupe loupe = IDiamondLoupe(address(app));
        assertEq(loupe.facetAddresses().length, 13);
        assertEq(loupe.facets().length, 13);
        assertTrue(loupe.facetAddress(IDiamondProxy.deployManagedToken.selector) != address(0));
        assertTrue(loupe.facetAddress(IDiamondProxy.registerManagedToken.selector) != address(0));
        assertTrue(loupe.facetAddress(IDiamondProxy.initializeBuffer.selector) != address(0));
        assertTrue(loupe.facetAddress(IDiamondProxy.marketStats.selector) != address(0));
        assertNotEq(
            loupe.facetAddress(IDiamondProxy.registerManagedToken.selector),
            loupe.facetAddress(IDiamondProxy.marketStats.selector)
        );
        assertEq(loupe.facetFunctionSelectors(loupe.facetAddress(IDiamondProxy.marketStats.selector)).length, 1);

        IERC165 erc165 = IERC165(address(app));
        assertTrue(erc165.supportsInterface(type(IERC165).interfaceId));
        assertTrue(erc165.supportsInterface(type(IDiamondCut).interfaceId));
        assertTrue(erc165.supportsInterface(type(IDiamondLoupe).interfaceId));
        assertTrue(erc165.supportsInterface(type(IAccessControl).interfaceId));
        // The mutable application ABI is discovered through the loupe. Only stable
        // standard interfaces are advertised through ERC-165. The boss-transfer
        // surface is no longer advertised: it had no standard id, and a stored
        // ERC-165 flag cannot track a selector set that a cut can change.
        assertFalse(erc165.supportsInterface(type(IDiamondProxy).interfaceId));
        assertFalse(erc165.supportsInterface(0xffffffff));
    }

    function test_DiamondCutAddsReplacesAndRemovesSelector() public {
        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        _cut(address(v1), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");
        assertEq(DiamondTestFacetV1(address(app)).version(), 1);

        DiamondTestFacetV2 v2 = new DiamondTestFacetV2();
        _cut(address(v2), IDiamondCut.FacetCutAction.Replace, DiamondTestFacetV2.version.selector, address(0), "");
        assertEq(DiamondTestFacetV2(address(app)).version(), 2);
        assertEq(IDiamondLoupe(address(app)).facetAddress(DiamondTestFacetV2.version.selector), address(v2));

        _cut(address(0), IDiamondCut.FacetCutAction.Remove, DiamondTestFacetV2.version.selector, address(0), "");
        vm.expectRevert(abi.encodeWithSelector(Diamond.FunctionNotFound.selector, DiamondTestFacetV2.version.selector));
        DiamondTestFacetV2(address(app)).version();
    }

    function test_DiamondCutSelectorCannotBeRemovedButCanBeSafelyReplaced() public {
        IDiamondLoupe loupe = IDiamondLoupe(address(app));
        address originalFacet = loupe.facetAddress(IDiamondCut.diamondCut.selector);

        vm.expectRevert(
            abi.encodeWithSelector(LibDiamond.FunctionIsImmutable.selector, IDiamondCut.diamondCut.selector)
        );
        _cut(address(0), IDiamondCut.FacetCutAction.Remove, IDiamondCut.diamondCut.selector, address(0), "");
        assertEq(loupe.facetAddress(IDiamondCut.diamondCut.selector), originalFacet);

        DiamondCutFacet replacement = new DiamondCutFacet();
        _cut(address(replacement), IDiamondCut.FacetCutAction.Replace, IDiamondCut.diamondCut.selector, address(0), "");
        assertEq(loupe.facetAddress(IDiamondCut.diamondCut.selector), address(replacement));
        assertTrue(IERC165(address(app)).supportsInterface(type(IDiamondCut).interfaceId));

        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        _cut(address(v1), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");
        assertEq(DiamondTestFacetV1(address(app)).version(), 1);
    }

    function test_AccessControlGrantRevokeAndRenounceUsesOpenZeppelinSemantics() public {
        bytes32 defaultAdminRole = app.DEFAULT_ADMIN_ROLE();
        bytes32 adminRole = app.ADMIN_ROLE();
        bytes32 workerRole = app.WORKER_ROLE();
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        assertEq(defaultAdminRole, bytes32(0));
        assertEq(app.getRoleAdmin(adminRole), defaultAdminRole);
        assertEq(app.getRoleAdmin(workerRole), defaultAdminRole);
        assertEq(app.getRoleAdmin(upgraderRole), defaultAdminRole);
        assertTrue(app.hasRole(defaultAdminRole, boss));
        assertTrue(app.hasRole(adminRole, admin));
        assertTrue(app.hasRole(workerRole, worker));
        assertTrue(app.hasRole(upgraderRole, upgrader));
        assertFalse(app.hasRole(upgraderRole, boss));
        assertEq(app.upgrader(), upgrader);
        assertEq(app.pendingUpgrader(), address(0));

        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleGranted(adminRole, other, boss);
        vm.prank(boss);
        app.grantRole(adminRole, other);
        assertTrue(app.hasRole(adminRole, other));

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, defaultAdminRole)
        );
        vm.prank(other);
        app.grantRole(workerRole, other);

        vm.expectRevert(IAccessControl.AccessControlBadConfirmation.selector);
        vm.prank(other);
        app.renounceRole(adminRole, boss);

        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleRevoked(adminRole, other, other);
        vm.prank(other);
        app.renounceRole(adminRole, other);
        assertFalse(app.hasRole(adminRole, other));

        vm.prank(boss);
        app.grantRole(adminRole, other);
        vm.prank(boss);
        app.revokeRole(adminRole, other);
        assertFalse(app.hasRole(adminRole, other));

        vm.prank(boss);
        app.revokeRole(adminRole, other);
        assertFalse(app.hasRole(adminRole, other));

        bytes32 unsupportedRole = keccak256("unsupported");
        vm.expectRevert(abi.encodeWithSelector(UnsupportedRoleError.selector, unsupportedRole));
        vm.prank(boss);
        app.grantRole(unsupportedRole, other);
        vm.expectRevert(abi.encodeWithSelector(UnsupportedRoleError.selector, unsupportedRole));
        vm.prank(boss);
        app.revokeRole(unsupportedRole, other);
        vm.expectRevert(abi.encodeWithSelector(UnsupportedRoleError.selector, unsupportedRole));
        vm.prank(other);
        app.renounceRole(unsupportedRole, other);
    }

    function test_BossIsSingletonAndTransfersWithTwoStepAcceptance() public {
        bytes32 defaultAdminRole = app.DEFAULT_ADMIN_ROLE();
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        address replacementBoss = makeAddr("replacementBoss");

        assertEq(app.boss(), boss);
        assertEq(app.pendingBoss(), address(0));

        vm.expectRevert(BossRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.grantRole(defaultAdminRole, other);
        vm.expectRevert(BossRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.revokeRole(defaultAdminRole, boss);
        vm.expectRevert(BossRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.renounceRole(defaultAdminRole, boss);

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, defaultAdminRole)
        );
        vm.prank(other);
        app.beginBossTransfer(other);

        vm.expectRevert(ZeroAddressError.selector);
        vm.prank(boss);
        app.beginBossTransfer(address(0));
        vm.expectRevert(NoChangeError.selector);
        vm.prank(boss);
        app.beginBossTransfer(boss);
        vm.prank(boss);
        app.beginBossTransfer(upgrader);
        assertEq(app.pendingBoss(), upgrader);
        vm.prank(boss);
        app.cancelBossTransfer();

        vm.expectEmit(true, true, false, false, address(app));
        emit BossTransferStarted(boss, other);
        vm.prank(boss);
        app.beginBossTransfer(other);
        assertEq(app.pendingBoss(), other);

        vm.expectRevert(NoChangeError.selector);
        vm.prank(boss);
        app.beginBossTransfer(other);

        vm.expectEmit(true, true, false, false, address(app));
        emit BossTransferCancelled(boss, other);
        vm.expectEmit(true, true, false, false, address(app));
        emit BossTransferStarted(boss, replacementBoss);
        vm.prank(boss);
        app.beginBossTransfer(replacementBoss);
        assertEq(app.pendingBoss(), replacementBoss);

        vm.expectEmit(true, true, false, false, address(app));
        emit BossTransferCancelled(boss, replacementBoss);
        vm.prank(boss);
        app.cancelBossTransfer();
        assertEq(app.pendingBoss(), address(0));

        vm.expectRevert(NoChangeError.selector);
        vm.prank(boss);
        app.cancelBossTransfer();

        vm.prank(boss);
        app.beginBossTransfer(other);
        vm.expectRevert(abi.encodeWithSelector(NotPendingBossError.selector, replacementBoss));
        vm.prank(replacementBoss);
        app.acceptBossTransfer();

        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleRevoked(defaultAdminRole, boss, other);
        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleGranted(defaultAdminRole, other, other);
        vm.expectEmit(true, true, false, false, address(app));
        emit BossTransferred(boss, other);
        vm.prank(other);
        app.acceptBossTransfer();

        assertEq(app.boss(), other);
        assertEq(app.pendingBoss(), address(0));
        assertFalse(app.hasRole(defaultAdminRole, boss));
        assertTrue(app.hasRole(defaultAdminRole, other));
        // The boss transfer leaves the upgrader alone.
        assertEq(app.upgrader(), upgrader);
        assertTrue(app.hasRole(upgraderRole, upgrader));
        assertFalse(app.hasRole(upgraderRole, other));

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, boss, defaultAdminRole)
        );
        vm.prank(boss);
        app.beginBossTransfer(replacementBoss);
    }

    function test_DiamondCutIsUpgraderOnlyAndRejectsDuplicateSelector() public {
        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        bytes4[] memory selectors = _singleSelector(DiamondTestFacetV1.version.selector);
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(v1), action: IDiamondCut.FacetCutAction.Add, functionSelectors: selectors
        });

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, app.UPGRADER_ROLE())
        );
        vm.prank(other);
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");

        vm.prank(upgrader);
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");

        vm.expectRevert(
            abi.encodeWithSelector(LibDiamond.FunctionAlreadyExists.selector, DiamondTestFacetV1.version.selector)
        );
        vm.prank(upgrader);
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
    }

    function test_FailedCutInitializerRollsBackSelectorAddition() public {
        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        RevertingDiamondInit revertingInit = new RevertingDiamondInit();

        vm.expectRevert(RevertingDiamondInit.ExpectedRevert.selector);
        _cut(
            address(v1),
            IDiamondCut.FacetCutAction.Add,
            DiamondTestFacetV1.version.selector,
            address(revertingInit),
            abi.encodeCall(RevertingDiamondInit.init, ())
        );

        assertEq(IDiamondLoupe(address(app)).facetAddress(DiamondTestFacetV1.version.selector), address(0));
    }

    function test_DiamondCutValidatesFacetAndSelectorActions() public {
        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();

        vm.expectRevert(LibDiamond.EmptyFacetSelectors.selector);
        _rawCut(address(v1), IDiamondCut.FacetCutAction.Add, new bytes4[](0), address(0), "");
        vm.expectRevert(LibDiamond.EmptyFacetSelectors.selector);
        _rawCut(address(v1), IDiamondCut.FacetCutAction.Replace, new bytes4[](0), address(0), "");
        vm.expectRevert(LibDiamond.EmptyFacetSelectors.selector);
        _rawCut(address(0), IDiamondCut.FacetCutAction.Remove, new bytes4[](0), address(0), "");

        vm.expectRevert(LibDiamond.FacetAddressIsZero.selector);
        _cut(address(0), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");

        vm.expectRevert(abi.encodeWithSelector(LibDiamond.FacetHasNoCode.selector, other));
        _cut(other, IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");

        vm.expectRevert(
            abi.encodeWithSelector(LibDiamond.FunctionDoesNotExist.selector, DiamondTestFacetV1.version.selector)
        );
        _cut(address(v1), IDiamondCut.FacetCutAction.Replace, DiamondTestFacetV1.version.selector, address(0), "");

        vm.expectRevert(
            abi.encodeWithSelector(LibDiamond.FunctionDoesNotExist.selector, DiamondTestFacetV1.version.selector)
        );
        _cut(address(0), IDiamondCut.FacetCutAction.Remove, DiamondTestFacetV1.version.selector, address(0), "");

        _cut(address(v1), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");

        vm.expectRevert(
            abi.encodeWithSelector(
                LibDiamond.FunctionAlreadyUsesFacet.selector, DiamondTestFacetV1.version.selector, address(v1)
            )
        );
        _cut(address(v1), IDiamondCut.FacetCutAction.Replace, DiamondTestFacetV1.version.selector, address(0), "");

        vm.expectRevert(abi.encodeWithSelector(LibDiamond.RemoveFacetAddressMustBeZero.selector, address(v1)));
        _cut(address(v1), IDiamondCut.FacetCutAction.Remove, DiamondTestFacetV1.version.selector, address(0), "");
    }

    function test_DiamondCutValidatesInitializerPairAndCode() public {
        vm.expectRevert(
            abi.encodeWithSelector(LibDiamond.InvalidInitialization.selector, address(0), bytes("not-empty"))
        );
        _initializeOnly(address(0), "not-empty");

        RevertingDiamondInit init = new RevertingDiamondInit();
        vm.expectRevert(abi.encodeWithSelector(LibDiamond.InvalidInitialization.selector, address(init), bytes("")));
        _initializeOnly(address(init), "");

        vm.expectRevert(abi.encodeWithSelector(LibDiamond.FacetHasNoCode.selector, other));
        _initializeOnly(other, hex"01");
    }

    function test_InitializerIsOneTimeAndAllowsSeparateApplicationAdmin() public {
        OnReDiamondInit init = new OnReDiamondInit();
        InitializeParams memory params = _defaultParams(boss);

        vm.expectRevert(NoChangeError.selector);
        _initializeOnly(address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.admin = other;
        address separate = _initializeBareDiamond(address(init), abi.encodeCall(OnReDiamondInit.init, (params)));
        assertEq(separate.code.length > 0, true);
    }

    function test_ProxyConstructorMakesTheDeployerTheUpgrader() public {
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        vm.expectEmit(true, true, true, true);
        emit IAccessControl.RoleGranted(upgraderRole, address(this), address(this));
        vm.expectEmit(true, true, false, false);
        emit UpgraderTransferred(address(0), address(this));
        DiamondProxy bare = new DiamondProxy(address(this));

        // The bare proxy has no access-control facet yet, so read its storage.
        assertEq(_accessControlWord(address(bare), 3), uint256(uint160(address(this))));
        assertEq(_accessControlWord(address(bare), 4), 0);
        // It installs the current `DiamondCutFacet`, whose check reads the upgrader slot.
        address cutFacet = IDiamondLoupe(address(bare)).facetAddress(IDiamondCut.diamondCut.selector);
        assertEq(cutFacet.codehash, keccak256(type(DiamondCutFacet).runtimeCode));
        // Its only cut authority is the deployer.
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, other, upgraderRole)
        );
        vm.prank(other);
        IDiamondCut(address(bare)).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    function test_InitializerHandsTheBootstrapUpgraderToTheConfiguredOne() public {
        // `app` was deployed by this contract, so this contract was the bootstrap upgrader set
        // by the proxy constructor and signed the first cut, exactly as the Gemforge deploy
        // wallet does. The initializer must have replaced it with the configured upgrader.
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        assertFalse(app.hasRole(upgraderRole, address(this)));
        assertTrue(app.hasRole(upgraderRole, upgrader));
        assertEq(app.upgrader(), upgrader);
        assertEq(app.pendingUpgrader(), address(0));

        InitializeParams memory params = _defaultParams(boss);
        DiamondProxy bare = new DiamondProxy(address(this));
        OnReDiamondInit init = new OnReDiamondInit();
        vm.expectEmit(true, true, true, true, address(bare));
        emit IAccessControl.RoleRevoked(upgraderRole, address(this), address(this));
        vm.expectEmit(true, true, true, true, address(bare));
        emit IAccessControl.RoleGranted(upgraderRole, params.upgrader, address(this));
        vm.expectEmit(true, true, false, false, address(bare));
        emit UpgraderTransferred(address(this), params.upgrader);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));
        assertEq(_accessControlWord(address(bare), 3), uint256(uint160(params.upgrader)));

        // A deployer that is itself the configured upgrader stays the upgrader.
        params = InitializeParams({
            boss: boss, admin: admin, worker: worker, upgrader: address(this), approvers: new address[](0)
        });
        IDiamondProxy retained = _deployDiamondApp(params);
        assertTrue(retained.hasRole(upgraderRole, address(this)));
        assertEq(retained.upgrader(), address(this));
    }

    function test_InitializerDropsATransferTheBootstrapUpgraderStarted() public {
        // The bootstrap upgrader installs the transfer functions in an earlier cut and nominates
        // someone before the initializing cut.
        DiamondProxy bare = new DiamondProxy(address(this));
        IDiamondProxy bareApp = IDiamondProxy(address(bare));
        bytes4[] memory selectors = new bytes4[](3);
        selectors[0] = IDiamondProxy.beginUpgraderTransfer.selector;
        selectors[1] = IDiamondProxy.acceptUpgraderTransfer.selector;
        selectors[2] = IDiamondProxy.pendingUpgrader.selector;
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(new OnReAccessControlFacet()),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: selectors
        });
        IDiamondCut(address(bare)).diamondCut(cut, address(0), "");
        bareApp.beginUpgraderTransfer(other);
        assertEq(bareApp.pendingUpgrader(), other);

        InitializeParams memory params = _defaultParams(boss);
        vm.expectEmit(true, true, false, false, address(bare));
        emit UpgraderTransferCancelled(address(this), other);
        vm.expectEmit(true, true, false, false, address(bare));
        emit UpgraderTransferred(address(this), params.upgrader);
        _cutBare(bare, address(new OnReDiamondInit()), abi.encodeCall(OnReDiamondInit.init, (params)));

        assertEq(bareApp.pendingUpgrader(), address(0));
        assertEq(_accessControlWord(address(bare), 3), uint256(uint160(params.upgrader)));
        vm.expectRevert(abi.encodeWithSelector(NotPendingUpgraderError.selector, other));
        vm.prank(other);
        bareApp.acceptUpgraderTransfer();
    }

    function test_UpgraderRoleIsAnsweredFromTheSlotOnly() public {
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        // An old role entry outside the slot, such as a migration can leave behind, counts for
        // nothing: no role, no cut.
        bytes32 otherEntry = keccak256(
            abi.encode(other, keccak256(abi.encode(upgraderRole, LibOnReAccessControl.ACCESS_CONTROL_STORAGE_POSITION)))
        );
        vm.store(address(app), otherEntry, bytes32(uint256(1)));
        assertFalse(app.hasRole(upgraderRole, other));
        _expectCutUnauthorized(other);

        // A pending nominee holds nothing until it accepts.
        address nominee = makeAddr("nominee");
        vm.prank(upgrader);
        app.beginUpgraderTransfer(nominee);
        assertFalse(app.hasRole(upgraderRole, nominee));
        _expectCutUnauthorized(nominee);
        assertTrue(app.hasRole(upgraderRole, upgrader));
    }

    function test_AccessControlStorageLayoutIsAppendOnly() public {
        address replacementBoss = makeAddr("replacementBoss");
        address replacementUpgrader = makeAddr("replacementUpgrader");
        vm.prank(boss);
        app.beginBossTransfer(replacementBoss);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(replacementUpgrader);

        // The role mapping is word 0; boss and pending boss keep words 1 and 2, and the upgrader
        // and pending upgrader are appended as words 3 and 4.
        assertEq(_accessControlWord(address(app), 1), uint256(uint160(boss)));
        assertEq(_accessControlWord(address(app), 2), uint256(uint160(replacementBoss)));
        assertEq(_accessControlWord(address(app), 3), uint256(uint160(upgrader)));
        assertEq(_accessControlWord(address(app), 4), uint256(uint160(replacementUpgrader)));
        bytes32 roleEntry = keccak256(
            abi.encode(
                upgrader,
                keccak256(abi.encode(app.UPGRADER_ROLE(), LibOnReAccessControl.ACCESS_CONTROL_STORAGE_POSITION))
            )
        );
        assertEq(uint256(vm.load(address(app), roleEntry)), 1);
    }

    function test_UpgraderIsSingletonAndTransfersWithTwoStepAcceptance() public {
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        address replacement = makeAddr("replacementUpgrader");

        // Only the upgrader starts or cancels a transfer; the boss has no say.
        address[2] memory outsiders = [boss, other];
        for (uint256 i; i < outsiders.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, outsiders[i], upgraderRole
                )
            );
            vm.prank(outsiders[i]);
            app.beginUpgraderTransfer(outsiders[i]);
        }

        vm.expectRevert(ZeroAddressError.selector);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(address(0));
        vm.expectRevert(NoChangeError.selector);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(upgrader);
        vm.expectRevert(NoChangeError.selector);
        vm.prank(upgrader);
        app.cancelUpgraderTransfer();
        vm.expectRevert(abi.encodeWithSelector(NotPendingUpgraderError.selector, other));
        vm.prank(other);
        app.acceptUpgraderTransfer();

        vm.expectEmit(true, true, false, false, address(app));
        emit UpgraderTransferStarted(upgrader, other);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(other);
        assertEq(app.pendingUpgrader(), other);
        // A pending upgrader holds nothing yet.
        assertFalse(app.hasRole(upgraderRole, other));
        assertEq(app.upgrader(), upgrader);
        _expectCutUnauthorized(other);

        vm.expectRevert(NoChangeError.selector);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(other);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, boss, upgraderRole)
        );
        vm.prank(boss);
        app.cancelUpgraderTransfer();

        vm.expectEmit(true, true, false, false, address(app));
        emit UpgraderTransferCancelled(upgrader, other);
        vm.expectEmit(true, true, false, false, address(app));
        emit UpgraderTransferStarted(upgrader, replacement);
        vm.prank(upgrader);
        app.beginUpgraderTransfer(replacement);
        assertEq(app.pendingUpgrader(), replacement);
        vm.expectRevert(abi.encodeWithSelector(NotPendingUpgraderError.selector, other));
        vm.prank(other);
        app.acceptUpgraderTransfer();

        vm.expectEmit(true, true, false, false, address(app));
        emit UpgraderTransferCancelled(upgrader, replacement);
        vm.prank(upgrader);
        app.cancelUpgraderTransfer();
        assertEq(app.pendingUpgrader(), address(0));
        // A cancelled transfer cannot be accepted.
        vm.expectRevert(abi.encodeWithSelector(NotPendingUpgraderError.selector, replacement));
        vm.prank(replacement);
        app.acceptUpgraderTransfer();

        vm.prank(upgrader);
        app.beginUpgraderTransfer(replacement);
        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleRevoked(upgraderRole, upgrader, replacement);
        vm.expectEmit(true, true, true, true, address(app));
        emit IAccessControl.RoleGranted(upgraderRole, replacement, replacement);
        vm.expectEmit(true, true, false, false, address(app));
        emit UpgraderTransferred(upgrader, replacement);
        vm.prank(replacement);
        app.acceptUpgraderTransfer();

        assertEq(app.upgrader(), replacement);
        assertEq(app.pendingUpgrader(), address(0));
        assertFalse(app.hasRole(upgraderRole, upgrader));
        assertTrue(app.hasRole(upgraderRole, replacement));
        vm.expectRevert(abi.encodeWithSelector(NotPendingUpgraderError.selector, replacement));
        vm.prank(replacement);
        app.acceptUpgraderTransfer();

        // The previous upgrader lost every upgrader power, cut included.
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, upgrader, upgraderRole)
        );
        vm.prank(upgrader);
        app.beginUpgraderTransfer(other);
        _expectCutUnauthorized(upgrader);
        // The boss is unaffected by the upgrader transfer.
        assertEq(app.boss(), boss);
        assertTrue(app.hasRole(app.DEFAULT_ADMIN_ROLE(), boss));
    }

    function test_GenericRoleApiCannotChangeTheUpgrader() public {
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        // The boss is the role's nominal admin but can neither grant nor revoke it.
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.grantRole(upgraderRole, other);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.grantRole(upgraderRole, boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(boss);
        app.revokeRole(upgraderRole, upgrader);
        // The upgrader can neither renounce nor grant itself a second holder.
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(upgrader);
        app.renounceRole(upgraderRole, upgrader);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(upgrader);
        app.grantRole(upgraderRole, other);
        // Not even with a pending transfer.
        vm.prank(upgrader);
        app.beginUpgraderTransfer(other);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(other);
        app.renounceRole(upgraderRole, other);

        assertEq(app.upgrader(), upgrader);
        assertTrue(app.hasRole(upgraderRole, upgrader));
        assertFalse(app.hasRole(upgraderRole, other));
        assertFalse(app.hasRole(upgraderRole, boss));
        assertEq(app.getRoleAdmin(upgraderRole), app.DEFAULT_ADMIN_ROLE());
    }

    function test_InitializerRejectsInvalidAddressesAndApprovers() public {
        OnReDiamondInit init = new OnReDiamondInit();
        InitializeParams memory params = _defaultParams(boss);
        // Every attempt below reverts, so the diamond's state is untouched and one
        // bare proxy serves for all of them.
        DiamondProxy bare = new DiamondProxy(address(this));

        params.worker = address(0);
        vm.expectRevert(ZeroAddressError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.admin = address(0);
        params.worker = makeAddr("validWorker");
        vm.expectRevert(ZeroAddressError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.admin = admin;
        params.boss = address(0);
        vm.expectRevert(ZeroAddressError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.boss = boss;
        params.upgrader = address(0);
        vm.expectRevert(ZeroAddressError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.upgrader = upgrader;
        params.approvers = new address[](3);
        params.approvers[0] = makeAddr("approverA");
        params.approvers[1] = makeAddr("approverB");
        params.approvers[2] = makeAddr("approverC");
        vm.expectRevert(BothApproversFilledError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        params.approvers = new address[](1);
        params.approvers[0] = address(0);
        vm.expectRevert(ZeroAddressError.selector);
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));

        address duplicateApprover = makeAddr("duplicateApprover");
        params.approvers = new address[](2);
        params.approvers[0] = duplicateApprover;
        params.approvers[1] = duplicateApprover;
        vm.expectRevert(abi.encodeWithSelector(ApproverAlreadyExistsError.selector, duplicateApprover));
        _cutBare(bare, address(init), abi.encodeCall(OnReDiamondInit.init, (params)));
    }

    function test_RemovingNonLastSelectorsAndFacetsPreservesLoupeBookkeeping() public {
        DiamondMultiSelectorFacet multi = new DiamondMultiSelectorFacet();
        bytes4[] memory multiSelectors = new bytes4[](2);
        multiSelectors[0] = DiamondMultiSelectorFacet.first.selector;
        multiSelectors[1] = DiamondMultiSelectorFacet.second.selector;
        _rawCut(address(multi), IDiamondCut.FacetCutAction.Add, multiSelectors, address(0), "");

        DiamondTestFacetV1 trailingFacet = new DiamondTestFacetV1();
        _cut(
            address(trailingFacet), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), ""
        );

        _cut(address(0), IDiamondCut.FacetCutAction.Remove, DiamondMultiSelectorFacet.first.selector, address(0), "");
        assertEq(DiamondMultiSelectorFacet(address(app)).second(), 2);
        assertEq(IDiamondLoupe(address(app)).facetAddress(DiamondMultiSelectorFacet.second.selector), address(multi));

        _cut(address(0), IDiamondCut.FacetCutAction.Remove, DiamondMultiSelectorFacet.second.selector, address(0), "");
        assertEq(DiamondTestFacetV1(address(app)).version(), 1);
        assertEq(IDiamondLoupe(address(app)).facetAddress(DiamondTestFacetV1.version.selector), address(trailingFacet));
    }

    function test_ReplacementFacetReadsExistingNamespacedApplicationState() public {
        NineDecimalToken token = new NineDecimalToken();
        vm.prank(boss);
        app.registerManagedToken(address(token));

        StorageAwareMarketStatsFacet replacement = new StorageAwareMarketStatsFacet();
        _cut(
            address(replacement), IDiamondCut.FacetCutAction.Replace, IDiamondProxy.marketStats.selector, address(0), ""
        );

        MarketStats memory stats = app.marketStats(address(token));
        assertEq(stats.tvl, 1);
        assertEq(stats.nav, 9);
    }

    function test_UpgraderTransferMovesDiamondCutAuthority() public {
        bytes32 upgraderRole = app.UPGRADER_ROLE();
        vm.prank(upgrader);
        app.beginUpgraderTransfer(other);
        vm.prank(other);
        app.acceptUpgraderTransfer();

        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, upgrader, upgraderRole)
        );
        _cut(address(v1), IDiamondCut.FacetCutAction.Add, DiamondTestFacetV1.version.selector, address(0), "");

        bytes4[] memory selectors = _singleSelector(DiamondTestFacetV1.version.selector);
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(v1), action: IDiamondCut.FacetCutAction.Add, functionSelectors: selectors
        });
        vm.prank(other);
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
        assertEq(DiamondTestFacetV1(address(app)).version(), 1);
    }

    function test_DiamondCutEmitsStandardEvent() public {
        DiamondTestFacetV1 v1 = new DiamondTestFacetV1();
        bytes4[] memory selectors = _singleSelector(DiamondTestFacetV1.version.selector);
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(v1), action: IDiamondCut.FacetCutAction.Add, functionSelectors: selectors
        });

        vm.expectEmit(false, false, false, true, address(app));
        emit IDiamondCut.DiamondCut(cut, address(0), "");
        vm.prank(upgrader);
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
    }

    function test_UnknownSelectorReverts() public {
        bytes4 unknownSelector = bytes4(keccak256("unknown()"));
        vm.expectRevert(abi.encodeWithSelector(Diamond.FunctionNotFound.selector, unknownSelector));
        IDiamondUnknown(address(app)).unknown();
    }

    function _cut(
        address facet,
        IDiamondCut.FacetCutAction action,
        bytes4 selector,
        address init,
        bytes memory initCalldata
    ) private {
        _rawCut(facet, action, _singleSelector(selector), init, initCalldata);
    }

    function _rawCut(
        address facet,
        IDiamondCut.FacetCutAction action,
        bytes4[] memory selectors,
        address init,
        bytes memory initCalldata
    ) private {
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({facetAddress: facet, action: action, functionSelectors: selectors});
        vm.prank(upgrader);
        IDiamondCut(address(app)).diamondCut(cut, init, initCalldata);
    }

    /// @dev Deploys a bare diamond the way Gemforge does — proxy constructor
    /// installs the core facets and makes this contract the bootstrap
    /// upgrader — then runs only the initializer through the first cut.
    function _initializeBareDiamond(address init, bytes memory initCalldata) private returns (address) {
        DiamondProxy bare = new DiamondProxy(address(this));
        _cutBare(bare, init, initCalldata);
        return address(bare);
    }

    function _cutBare(DiamondProxy bare, address init, bytes memory initCalldata) private {
        IDiamondCut(address(bare)).diamondCut(new IDiamondCut.FacetCut[](0), init, initCalldata);
    }

    function _initializeOnly(address init, bytes memory initCalldata) private {
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](0);
        vm.prank(upgrader);
        IDiamondCut(address(app)).diamondCut(cut, init, initCalldata);
    }

    function _expectCutUnauthorized(address account) private {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, account, app.UPGRADER_ROLE()
            )
        );
        vm.prank(account);
        IDiamondCut(address(app)).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    /// @dev Reads word `index` of the Diamond's ERC-7201 access-control struct.
    function _accessControlWord(address diamond, uint256 index) private view returns (uint256) {
        return uint256(vm.load(diamond, bytes32(uint256(LibOnReAccessControl.ACCESS_CONTROL_STORAGE_POSITION) + index)));
    }

    function _singleSelector(bytes4 selector) private pure returns (bytes4[] memory selectors) {
        selectors = new bytes4[](1);
        selectors[0] = selector;
    }

    function _defaultParams(address initialBoss) private returns (InitializeParams memory params) {
        params = InitializeParams({
            boss: initialBoss,
            admin: makeAddr("initAdmin"),
            worker: makeAddr("initWorker"),
            upgrader: makeAddr("initUpgrader"),
            approvers: new address[](0)
        });
    }
}

contract DiamondTestFacetV1 {
    function version() external pure returns (uint256) {
        return 1;
    }
}

contract DiamondTestFacetV2 {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract DiamondMultiSelectorFacet {
    function first() external pure returns (uint256) {
        return 1;
    }

    function second() external pure returns (uint256) {
        return 2;
    }
}

contract StorageAwareMarketStatsFacet {
    function marketStats(address token) external view returns (MarketStats memory stats) {
        ManagedTokenConfig storage config = LibOnReStorage._appStorage().managedTokenConfigs[token];
        stats.tvl = config.enabled ? 1 : 0;
        stats.nav = config.decimals;
    }
}

contract NineDecimalToken {
    function decimals() external pure returns (uint8) {
        return 9;
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IManagedToken).interfaceId;
    }
}

contract RevertingDiamondInit {
    error ExpectedRevert();

    function init() external pure {
        revert ExpectedRevert();
    }
}

interface IDiamondUnknown {
    function unknown() external;
}
