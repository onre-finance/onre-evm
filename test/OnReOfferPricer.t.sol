// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Vm} from "forge-std/Vm.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A managed token can have several Pricers and each offer trades at the one it selects,
/// while token-wide values stay on the canonical instance 0.
contract OnReOfferPricerTest is OnReAppTestBase {
    uint64 private constant SECOND_INSTANCE = 1;

    bytes32 private secondPricerId;
    bytes32 private selectedBuyOfferId;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        // The canonical Pricer prices the token at $1; the second instance at $2.
        secondPricerId = app.createPricerInstance(address(managedToken), PricingDenomination.Usd, SECOND_INSTANCE);
        app.addPricingVector(
            secondPricerId, PricingVector({startTime: 1, baseTime: 1, basePrice: 2e9, apr: 0, priceFixDuration: 1 days})
        );
        selectedBuyOfferId = app.makeOfferConfig(_buyOfferParams(9, secondPricerId));
    }

    function test_CanonicalPricerKeepsItsIdAndOtherInstancesGetTheirOwn() public view {
        // The derivation before instance IDs, restated so the pin does not depend on `OnReIds`.
        bytes32 legacyId =
            keccak256(abi.encode(keccak256("onre.pricer"), address(managedToken), PricingDenomination.Usd));
        assertEq(pricerId, legacyId);
        assertEq(OnReIds._pricerId(address(managedToken), PricingDenomination.Usd, 0), legacyId);
        assertEq(OnReIds._usdPricerId(address(managedToken)), legacyId);
        assertEq(
            secondPricerId,
            keccak256(
                abi.encode(keccak256("onre.pricer"), address(managedToken), PricingDenomination.Usd, SECOND_INSTANCE)
            )
        );
        assertEq(app.getPricer(secondPricerId).managedToken, address(managedToken));
    }

    function test_CreatePricerInstanceEmitsBothEventsAndRejectsDuplicates() public {
        bytes32 thirdPricerId = OnReIds._pricerId(address(managedToken), PricingDenomination.Usd, 2);
        vm.expectEmit(address(app));
        emit PricerCreated(thirdPricerId, address(managedToken), PricingDenomination.Usd);
        vm.expectEmit(address(app));
        emit PricerInstanceCreated(thirdPricerId, 2);
        assertEq(app.createPricerInstance(address(managedToken), PricingDenomination.Usd, 2), thirdPricerId);
        assertTrue(app.getPricer(thirdPricerId).enabled);

        vm.expectRevert(abi.encodeWithSelector(PricerAlreadyExistsError.selector, thirdPricerId));
        app.createPricerInstance(address(managedToken), PricingDenomination.Usd, 2);
        // Instance 0 through either entry point is the one canonical Pricer.
        vm.expectRevert(abi.encodeWithSelector(PricerAlreadyExistsError.selector, pricerId));
        app.createPricerInstance(address(managedToken), PricingDenomination.Usd, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(user);
        app.createPricerInstance(address(managedToken), PricingDenomination.Usd, 3);
    }

    function test_CreatePricerStillCreatesTheCanonicalInstance() public {
        ManagedToken otherToken = _deployManagedTokenThroughDiamond(9);
        bytes32 otherPricerId = OnReIds._usdPricerId(address(otherToken));
        vm.expectEmit(address(app));
        emit PricerCreated(otherPricerId, address(otherToken), PricingDenomination.Usd);
        vm.expectEmit(address(app));
        emit PricerInstanceCreated(otherPricerId, 0);
        assertEq(app.createPricer(address(otherToken), PricingDenomination.Usd), otherPricerId);
    }

    function test_OfferTradesAtItsSelectedPricer() public {
        assertEq(app.previewExecution(permissionlessOfferId, 100e6).price, 1e9);
        assertEq(app.previewExecution(selectedBuyOfferId, 100e6).price, 2e9);
        // 100 USD buys 100 tokens at the canonical $1 and 50 tokens at the selected $2.
        assertEq(_buy(permissionlessOfferId, 100e6), 100e9);
        assertEq(_buy(selectedBuyOfferId, 100e6), 50e9);
    }

    function test_TokenWideValuesStayOnTheCanonicalPricer() public {
        _buy(selectedBuyOfferId, 100e6);
        MarketStats memory stats = app.marketStats(address(managedToken));
        assertEq(stats.nav, 1e9);
        assertEq(stats.circulatingSupply, 50e9);
        // TVL values the supply at the canonical $1, not at the $2 the buy traded at.
        assertEq(stats.tvl, 50e9);
    }

    function test_WorkerFillUsesTheSelectedPricer() public {
        _depositLiquidity(300e6);
        managedToken.mint(user, 100e9);
        vm.startPrank(user);
        managedToken.approve(address(app), 100e9);
        bytes32 requestKey = app.createFulfillmentRequest(workerOfferId, 7, 100e9);
        vm.stopPrank();

        // 40 tokens pay 40 USD at the canonical $1, then 60 tokens pay 120 USD at the selected $2.
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestKey, 40e9), 40e6);
        app.setOfferPricer(workerOfferId, secondPricerId);
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestKey, 60e9), 120e6);
    }

    function test_LiquidityRefillTargetUsesTheCanonicalPricer() public {
        managedToken.mint(address(this), 1_000e9);
        bytes32 refillVault = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 1, vaultDestination, 1_000);
        // A share of 10,000 fills the whole deficit before proceeds.
        app.setLiquidityVaultSettings(refillVault, 10_000, 0);
        app.updateOfferConfigReferences(
            selectedBuyOfferId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), refillVault, bytes32(0)
        );

        // 10% of a 1,000 token supply is 100 USD at the canonical $1; at the offer's $2 it would
        // be 200 USD and take the whole payment.
        assertEq(_buy(selectedBuyOfferId, 150e6), 75e9);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 100e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 50e6);
    }

    function test_BufferAccruesAtTheCanonicalPricerAndRequiresIt() public {
        managedToken.mint(address(this), 1_000e9);
        app.initializeBuffer(address(managedToken));
        managedToken.setBufferController(address(app));

        vm.recordLogs();
        assertEq(_buy(selectedBuyOfferId, 100e6), 50e9);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool accrued;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != BufferAccrued.selector) continue;
            accrued = true;
            (,,,,,,,,,, uint256 currentNav,) = abi.decode(
                logs[i].data,
                (
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256,
                    uint256
                )
            );
            assertEq(currentNav, 1e9);
        }
        assertTrue(accrued);

        // With BUFFER active the mint would revert without the canonical Pricer, so the preview
        // and the trade reject it up front.
        app.setPricerEnabled(pricerId, false);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, pricerId));
        app.previewExecution(selectedBuyOfferId, 100e6);
        _fundAndApproveUsd(user, 100e6);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, pricerId));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(selectedBuyOfferId, 100e6));
    }

    function test_GetPricerKeepsItsSelectorAndFiftyFiveWordShape() public view {
        assertEq(app.getPricer.selector, bytes4(0xf1dfcd00));
        (bool ok, bytes memory data) = address(app).staticcall(abi.encodeWithSelector(0xf1dfcd00, secondPricerId));
        assertTrue(ok);
        // Ten five-word vectors, then managedToken, denomination, vectorCount, enabled, exists.
        assertEq(data.length, 55 * 32);
    }

    function test_SetOfferPricerIsStoredEmittedAndReversible() public {
        assertEq(app.getOfferConfig(permissionlessOfferId).pricerId, bytes32(0));

        vm.expectEmit(address(app));
        emit OfferPricerSet(permissionlessOfferId, bytes32(0), secondPricerId);
        app.setOfferPricer(permissionlessOfferId, secondPricerId);
        assertEq(app.getOfferConfig(permissionlessOfferId).pricerId, secondPricerId);
        assertEq(_buy(permissionlessOfferId, 100e6), 50e9);

        vm.expectRevert(NoChangeError.selector);
        app.setOfferPricer(permissionlessOfferId, secondPricerId);

        vm.expectEmit(address(app));
        emit OfferPricerSet(permissionlessOfferId, secondPricerId, bytes32(0));
        app.setOfferPricer(permissionlessOfferId, bytes32(0));
        assertEq(_buy(permissionlessOfferId, 100e6), 100e9);

        vm.expectRevert(NoChangeError.selector);
        app.setOfferPricer(permissionlessOfferId, bytes32(0));

        // Naming the canonical Pricer explicitly is allowed and prices the same.
        app.setOfferPricer(permissionlessOfferId, pricerId);
        assertEq(_buy(permissionlessOfferId, 100e6), 100e9);
    }

    function test_OnlyAdminSetsThePricerOfAnExistingOffer() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(user);
        app.setOfferPricer(permissionlessOfferId, secondPricerId);

        bytes32 missingOfferId = keccak256("missing offer");
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missingOfferId));
        app.setOfferPricer(missingOfferId, secondPricerId);
    }

    function test_SelectedPricerMustExistBeEnabledAndPriceTheOfferToken() public {
        bytes32 missingPricerId = keccak256("missing pricer");
        vm.expectRevert(abi.encodeWithSelector(PricerNotFoundError.selector, missingPricerId));
        app.setOfferPricer(permissionlessOfferId, missingPricerId);

        ManagedToken otherToken = _deployManagedTokenThroughDiamond(9);
        bytes32 otherPricerId = app.createPricer(address(otherToken), PricingDenomination.Usd);
        vm.expectRevert(abi.encodeWithSelector(InvalidOfferPricerError.selector, permissionlessOfferId, otherPricerId));
        app.setOfferPricer(permissionlessOfferId, otherPricerId);

        app.setPricerEnabled(secondPricerId, false);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, secondPricerId));
        app.setOfferPricer(permissionlessOfferId, secondPricerId);
    }

    function test_MakeOfferConfigStoresEmitsAndValidatesThePricer() public {
        bytes32 offerId = OnReIds._offerConfigId(address(usd), address(managedToken), 10);
        vm.expectEmit(address(app));
        emit OfferPricerSet(offerId, bytes32(0), secondPricerId);
        assertEq(app.makeOfferConfig(_buyOfferParams(10, secondPricerId)), offerId);
        assertEq(app.getOfferConfig(offerId).pricerId, secondPricerId);

        bytes32 missingPricerId = keccak256("missing pricer");
        vm.expectRevert(abi.encodeWithSelector(PricerNotFoundError.selector, missingPricerId));
        app.makeOfferConfig(_buyOfferParams(11, missingPricerId));

        ManagedToken otherToken = _deployManagedTokenThroughDiamond(9);
        bytes32 otherPricerId = app.createPricer(address(otherToken), PricingDenomination.Usd);
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidOfferPricerError.selector,
                OnReIds._offerConfigId(address(usd), address(managedToken), 11),
                otherPricerId
            )
        );
        app.makeOfferConfig(_buyOfferParams(11, otherPricerId));
    }

    function test_DisablingAPricerHaltsOnlyTheOffersItPrices() public {
        app.setPricerEnabled(secondPricerId, false);
        _fundAndApproveUsd(user, 100e6);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, secondPricerId));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(selectedBuyOfferId, 100e6));
        assertEq(_buy(permissionlessOfferId, 100e6), 100e9);

        app.setPricerEnabled(secondPricerId, true);
        app.setPricerEnabled(pricerId, false);
        _fundAndApproveUsd(user, 100e6);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, pricerId));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6));
        // Without an initialized BUFFER, an offer on another instance does not need the canonical Pricer.
        assertEq(_buy(selectedBuyOfferId, 100e6), 50e9);
    }

    function test_ReferenceUpdatesRequireTheOfferPricerToBeEnabled() public {
        app.setPricerEnabled(secondPricerId, false);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, secondPricerId));
        app.updateOfferConfigReferences(
            selectedBuyOfferId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0),
            bytes32(0),
            bytes32(0)
        );

        app.setPricerEnabled(pricerId, false);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, pricerId));
        app.updateOfferConfigReferences(
            permissionlessOfferId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );

        app.setPricerEnabled(secondPricerId, true);
        app.updateOfferConfigReferences(
            selectedBuyOfferId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0),
            bytes32(0),
            bytes32(0)
        );
        assertEq(app.getOfferConfig(selectedBuyOfferId).pricerId, secondPricerId);
    }

    function test_PricerIdIsAppendedAfterTheExistingOfferSlots() public view {
        // `offerConfigs` is the seventh member of `LibOnReStorage.AppStorage`; slots 0-5 are pinned
        // in `OnReOfferCompatibility.t.sol` and slot 6 is the pressure link.
        bytes32 base = keccak256(abi.encode(selectedBuyOfferId, uint256(APP_STORAGE_LOCATION) + 6));
        assertEq(vm.load(address(app), bytes32(uint256(base) + 7)), secondPricerId);
    }

    function test_PricerStorageLayoutIsUnchanged() public view {
        // `pricers` is the second member of `AppStorage`. Ten two-slot vectors fill slots 0-19;
        // slot 20 holds managedToken, denomination, vectorCount, enabled, exists and nothing else.
        bytes32 expected = bytes32(
            uint256(uint160(address(managedToken))) | uint256(uint8(PricingDenomination.Usd)) << 160 | uint256(1) << 168
                | uint256(1) << 176 | uint256(1) << 184
        );
        assertEq(_pricerSlot(pricerId, 20), expected);
        assertEq(_pricerSlot(secondPricerId, 20), expected);
    }

    function _pricerSlot(bytes32 id, uint256 offset) private view returns (bytes32) {
        bytes32 base = keccak256(abi.encode(id, uint256(APP_STORAGE_LOCATION) + 1));
        return vm.load(address(app), bytes32(uint256(base) + offset));
    }

    function _buyOfferParams(uint64 instanceId, bytes32 offerPricerId)
        private
        view
        returns (MakeOfferConfigParams memory)
    {
        return MakeOfferConfigParams({
            tokenIn: address(usd),
            tokenOut: address(managedToken),
            instanceId: instanceId,
            access: OfferAccess.Permissionless,
            execution: OfferExecution.Instant,
            quoterId: navQuoterId,
            feeConfigId: feeConfigId,
            proceedsVaultId: proceedsVaultId,
            sourceVaultId: bytes32(0),
            destinationVaultId: bytes32(0),
            haircutVaultId: bytes32(0),
            pricerId: offerPricerId
        });
    }

    function _buy(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
    }
}
