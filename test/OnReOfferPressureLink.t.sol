// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A NAV-quoted offer can feed a Prop AMM pair tracker without being priced by its curve.
contract OnReOfferPressureLinkTest is OnReAppTestBase {
    bytes32 private propAmmId;
    bytes32 private navSellOfferId;
    bytes32 private propAmmSellOfferId;

    function setUp() public override {
        super.setUp();
        propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        // Instant sells: instance 1 priced at NAV, instance 7 priced by the Prop AMM curve.
        navSellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, navQuoterId, feeConfigId, liquidityVaultId
        );
        propAmmSellOfferId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(managedToken),
                tokenOut: address(usd),
                instanceId: 7,
                access: OfferAccess.Permissionless,
                execution: OfferExecution.Instant,
                quoterId: propAmmId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: liquidityVaultId,
                destinationVaultId: bytes32(0),
                haircutVaultId: haircutVaultId,
                pricerId: bytes32(0)
            })
        );
        _depositLiquidity(10_000_000);
    }

    function test_LinkIsStoredEmittedAndDetachable() public {
        assertEq(app.getOfferConfig(navSellOfferId).pressureQuoterId, bytes32(0));

        vm.expectEmit(address(app));
        emit OfferPressureQuoterSet(navSellOfferId, bytes32(0), propAmmId);
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        assertEq(app.getOfferConfig(navSellOfferId).pressureQuoterId, propAmmId);

        vm.expectRevert(NoChangeError.selector);
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);

        vm.expectEmit(address(app));
        emit OfferPressureQuoterSet(navSellOfferId, propAmmId, bytes32(0));
        app.setOfferPressureQuoter(navSellOfferId, bytes32(0));
        assertEq(app.getOfferConfig(navSellOfferId).pressureQuoterId, bytes32(0));

        vm.expectRevert(NoChangeError.selector);
        app.setOfferPressureQuoter(navSellOfferId, bytes32(0));
    }

    function test_OnlyAdminSetsTheLinkOnAnExistingOffer() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(user);
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);

        bytes32 missingOfferId = keccak256("missing offer");
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missingOfferId));
        app.setOfferPressureQuoter(missingOfferId, propAmmId);
    }

    function test_LinkMustBeAPropAmmQuoterBoundToTheOfferPair() public {
        bytes32 missingQuoterId = keccak256("missing quoter");
        vm.expectRevert(abi.encodeWithSelector(QuoterNotFoundError.selector, missingQuoterId));
        app.setOfferPressureQuoter(navSellOfferId, missingQuoterId);

        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidQuoterKindError.selector, navQuoterId, uint8(QuoterKind.PropAmm), uint8(QuoterKind.Nav)
            )
        );
        app.setOfferPressureQuoter(navSellOfferId, navQuoterId);

        bytes32 unconfiguredId = app.createQuoter(QuoterKind.PropAmm, 1);
        vm.expectRevert(PropAmmConfigurationRequiredError.selector);
        app.setOfferPressureQuoter(navSellOfferId, unconfiguredId);

        MockUsd otherUsd = new MockUsd();
        app.configurePropAmm(unconfiguredId, address(otherUsd), address(managedToken), _basePropAmmTestConfig());
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidPropAmmPairError.selector, unconfiguredId, address(managedToken), address(usd)
            )
        );
        app.setOfferPressureQuoter(navSellOfferId, unconfiguredId);
    }

    function test_QuoterWithSwappedAssetAndManagedRolesIsRejected() public {
        // A buy offer whose input token is registered as a managed token only after the offer exists.
        ManagedToken laterManaged = _deployToken(address(app));
        bytes32 buyOfferId = _makeOffer(
            address(laterManaged),
            address(managedToken),
            OfferFlow.Permissionless,
            navQuoterId,
            feeConfigId,
            liquidityVaultId
        );
        app.registerManagedToken(address(laterManaged));

        // Same two tokens with the roles reversed: the offer's managed token is this quoter's asset.
        bytes32 swappedId = app.createQuoter(QuoterKind.PropAmm, 1);
        app.configurePropAmm(swappedId, address(managedToken), address(laterManaged), _basePropAmmTestConfig());

        bytes memory pairError = abi.encodeWithSelector(
            InvalidPropAmmPairError.selector, swappedId, address(laterManaged), address(managedToken)
        );
        vm.expectRevert(pairError);
        app.setOfferPressureQuoter(buyOfferId, swappedId);
        vm.expectRevert(pairError);
        app.updateOfferConfigReferences(
            buyOfferId, swappedId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
    }

    function test_PropAmmQuotedOfferMayOnlyNameItsOwnQuoter() public {
        bytes32 otherPropAmmId = _createConfiguredPropAmm(1, _basePropAmmTestConfig());

        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidOfferPressureQuoterError.selector, propAmmSellOfferId, propAmmId, otherPropAmmId
            )
        );
        app.setOfferPressureQuoter(propAmmSellOfferId, otherPropAmmId);

        app.setOfferPressureQuoter(propAmmSellOfferId, propAmmId);
        assertEq(app.getOfferConfig(propAmmSellOfferId).pressureQuoterId, propAmmId);

        // Naming its own quoter changes nothing about where a Prop AMM offer records: one sell, counted once.
        _sell(propAmmSellOfferId, 1_000_000_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellTradeCount, 1);
        assertEq(app.getPropAmmState(propAmmId).currentSellValueStable, 1_000_000);
    }

    function test_SwitchingALinkedNavOfferToAnotherPropAmmQuoterIsRejected() public {
        bytes32 otherPropAmmId = _createConfiguredPropAmm(1, _basePropAmmTestConfig());
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);

        vm.expectRevert(
            abi.encodeWithSelector(InvalidOfferPressureQuoterError.selector, navSellOfferId, otherPropAmmId, propAmmId)
        );
        app.updateOfferConfigReferences(
            navSellOfferId, otherPropAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );

        // The linked quoter itself, or any quoter once detached, is accepted.
        app.updateOfferConfigReferences(
            navSellOfferId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
        app.setOfferPressureQuoter(navSellOfferId, bytes32(0));
        app.updateOfferConfigReferences(
            navSellOfferId, otherPropAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
    }

    function test_UnlinkedNavOfferRecordsNothing() public {
        _sell(navSellOfferId, 1_000_000_000);
        _buy(permissionlessOfferId, 1_000_000);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentSellValueStable, 0);
        assertEq(state.currentSellTradeCount, 0);
        assertEq(state.currentBuyValueStable, 0);
    }

    function test_LinkedNavSellRecordsRawNavOutputAndIsStillPricedAtNav() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        uint256 curveQuoteBefore = app.previewExecution(propAmmSellOfferId, 1_000_000_000).amountOut;

        // 1 managed token (9 decimals) at a NAV of 1 pays exactly 1 USD (6 decimals): no curve haircut.
        assertEq(app.previewExecution(navSellOfferId, 1_000_000_000).amountOut, 1_000_000);
        assertEq(_sell(navSellOfferId, 1_000_000_000), 1_000_000);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentSellValueStable, 1_000_000);
        assertEq(state.currentSellTradeCount, 1);
        assertEq(state.currentBuyValueStable, 0);
        // The NAV sell raised the pressure that the pair's curve-priced offer sees.
        assertLt(app.previewExecution(propAmmSellOfferId, 1_000_000_000).amountOut, curveQuoteBefore);
    }

    function test_LinkedNavSellRecordsOutputOfTheNetInput() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        app.updateFeeConfig(feeConfigId, 1_000, 0, feeVaultId);

        // A 10% input fee leaves 0.9 managed tokens, worth 0.9 USD at NAV.
        assertEq(_sell(navSellOfferId, 1_000_000_000), 900_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellValueStable, 900_000);
    }

    function test_LinkedNavBuyRecordsNetInputAndRelievesSellPressure() public {
        app.setOfferPressureQuoter(permissionlessOfferId, propAmmId);
        _sell(propAmmSellOfferId, 1_000_000_000);
        uint256 pressuredQuote = app.previewExecution(propAmmSellOfferId, 1_000_000_000).amountOut;

        app.updateFeeConfig(feeConfigId, 1_000, 0, feeVaultId);
        // The buy is priced at NAV on its net input: 0.9 USD buys 0.9 managed tokens.
        assertEq(_buy(permissionlessOfferId, 1_000_000), 900_000_000);
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentBuyValueStable, 900_000);
        assertEq(state.currentSellTradeCount, 1);
        assertGt(app.previewExecution(propAmmSellOfferId, 1_000_000_000).amountOut, pressuredQuote);
    }

    function test_DetachingStopsRecordingAndKeepsAccumulatedPressure() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        _sell(navSellOfferId, 1_000_000_000);
        app.setOfferPressureQuoter(navSellOfferId, bytes32(0));
        _sell(navSellOfferId, 1_000_000_000);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentSellValueStable, 1_000_000);
        assertEq(state.currentSellTradeCount, 1);
    }

    function test_LinkedWorkerRequestRecordsEachPartialFill() public {
        app.setOfferPressureQuoter(workerOfferId, propAmmId);
        managedToken.mint(user, 2_000_000_000);
        vm.startPrank(user);
        managedToken.approve(address(app), 2_000_000_000);
        bytes32 requestKey = app.createFulfillmentRequest(workerOfferId, 1, 2_000_000_000);
        vm.stopPrank();
        // Creating the request records nothing; only fills do.
        assertEq(app.getPropAmmState(propAmmId).currentSellTradeCount, 0);

        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestKey, 500_000_000), 500_000);
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestKey, 1_500_000_000), 1_500_000);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentSellValueStable, 2_000_000);
        assertEq(state.currentSellTradeCount, 2);
    }

    function test_LinkSurvivesASwitchBetweenNavQuoters() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        app.updateOfferConfigReferences(
            navSellOfferId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            liquidityVaultId,
            bytes32(0),
            bytes32(0)
        );
        assertEq(app.getOfferConfig(navSellOfferId).quoterId, navPermissionlessQuoterId);
        assertEq(app.getOfferConfig(navSellOfferId).pressureQuoterId, propAmmId);

        _sell(navSellOfferId, 1_000_000_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellValueStable, 1_000_000);
    }

    function test_SwitchingAPropAmmOfferToNavKeepsOnlyAnExplicitLink() public {
        // Implicit link (field left at zero): recording stops once the offer leaves the Prop AMM.
        app.updateOfferConfigReferences(
            propAmmSellOfferId, navQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        _sell(propAmmSellOfferId, 1_000_000_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellTradeCount, 0);

        // Explicit link to its own quoter: it stays, and the offer keeps feeding that tracker at NAV.
        app.updateOfferConfigReferences(
            propAmmSellOfferId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
        app.setOfferPressureQuoter(propAmmSellOfferId, propAmmId);
        app.updateOfferConfigReferences(
            propAmmSellOfferId, navQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        assertEq(_sell(propAmmSellOfferId, 1_000_000_000), 1_000_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellTradeCount, 1);
    }

    function test_DisabledLinkedQuoterKeepsRecordingNavVolume() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        app.setQuoterEnabled(propAmmId, false);
        assertFalse(app.getQuoter(propAmmId).enabled);

        assertEq(_sell(navSellOfferId, 1_000_000_000), 1_000_000);
        assertEq(app.getPropAmmState(propAmmId).currentSellValueStable, 1_000_000);
    }

    function test_LinkIsAppendedAfterTheExistingOfferSlots() public {
        app.setOfferPressureQuoter(navSellOfferId, propAmmId);
        // `offerConfigs` is the seventh member of `LibOnReStorage.AppStorage`; slots 0-5 are pinned
        // in `OnReOfferCompatibility.t.sol`.
        bytes32 base = keccak256(abi.encode(navSellOfferId, uint256(APP_STORAGE_LOCATION) + 6));
        assertEq(vm.load(address(app), bytes32(uint256(base) + 6)), propAmmId);
    }

    function _sell(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        managedToken.mint(user, amount);
        vm.startPrank(user);
        managedToken.approve(address(app), amount);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
        vm.stopPrank();
    }

    function _buy(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
    }
}
