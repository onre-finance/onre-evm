// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A fee config can be bound once to the input-token decimals its minimum fee is
/// denominated in; a bound config only serves offers whose input token has those decimals.
/// @dev The base setup shares `feeConfigId` between 6-decimal USD offers and a 9-decimal
/// managed-token worker offer, so it starts as an unbound config used across decimals.
contract OnReFeeConfigDecimalsTest is OnReAppTestBase {
    /// @dev `feeConfigs` is the fourth member of `LibOnReStorage.AppStorage`.
    uint256 private constant FEE_CONFIGS_MEMBER_INDEX = 3;

    bytes32 private freshFeeConfigId;

    function setUp() public override {
        super.setUp();
        freshFeeConfigId = app.createFeeConfig(10, 50, 1_000, feeVaultId);
    }

    function test_NewConfigIsUnboundAndSetterStoresAndEmits() public {
        assertEq(app.getFeeConfig(freshFeeConfigId).tokenDecimals, 0);

        vm.expectEmit(address(app));
        emit FeeConfigTokenDecimalsSet(freshFeeConfigId, 6);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);

        FeeConfig memory fee = app.getFeeConfig(freshFeeConfigId);
        assertEq(fee.tokenDecimals, 6);
        assertEq(fee.basisPoints, 50);
        assertEq(fee.minimumFeeAmount, 1_000);
        assertEq(fee.feeVaultId, feeVaultId);
        assertTrue(fee.enabled);
        assertTrue(fee.exists);
    }

    function test_OnlyDefaultAdminBindsAnExistingConfig() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(user);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(admin);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);

        bytes32 missing = keccak256("missing fee config");
        vm.expectRevert(abi.encodeWithSelector(FeeConfigNotFoundError.selector, missing));
        app.setFeeConfigTokenDecimals(missing, 6);
    }

    function test_ZeroAndOutOfRangeDecimalsAreRejected() public {
        vm.expectRevert(InvalidDecimalsError.selector);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 0);
        vm.expectRevert(InvalidDecimalsError.selector);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 19);
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 18);
    }

    function test_BindingIsSetOnce() public {
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);

        vm.expectRevert(abi.encodeWithSelector(FeeConfigTokenDecimalsAlreadySetError.selector, freshFeeConfigId, 6));
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);
        vm.expectRevert(abi.encodeWithSelector(FeeConfigTokenDecimalsAlreadySetError.selector, freshFeeConfigId, 6));
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 9);
        assertEq(app.getFeeConfig(freshFeeConfigId).tokenDecimals, 6);
    }

    function test_UpdateFeeConfigKeepsTheBinding() public {
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);

        vm.expectEmit(address(app));
        emit FeeConfigUpdated(freshFeeConfigId, 75, 2_000, feeVaultId);
        app.updateFeeConfig(freshFeeConfigId, 75, 2_000, feeVaultId);
        app.setFeeConfigEnabled(freshFeeConfigId, false);
        app.setFeeConfigEnabled(freshFeeConfigId, true);

        FeeConfig memory fee = app.getFeeConfig(freshFeeConfigId);
        assertEq(fee.tokenDecimals, 6);
        assertEq(fee.basisPoints, 75);
        assertEq(fee.minimumFeeAmount, 2_000);
    }

    function test_UnboundConfigServesOffersOfAnyInputDecimals() public {
        assertEq(app.getFeeConfig(feeConfigId).tokenDecimals, 0);
        // 6-decimal input.
        assertEq(app.previewExecution(permissionlessOfferId, 100e6).feeAmount, 1e6);
        _fundAndApproveUsd(user, 100e6);
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6)), 99e9);
        // 9-decimal input.
        assertEq(app.previewExecution(workerOfferId, 100e9).feeAmount, 1e9);
        assertEq(_requestAndFillSell(1, 100e9), 99e6);
    }

    function test_BoundConfigGatesOfferCreation() public {
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 9);
        MakeOfferConfigParams memory params = MakeOfferConfigParams({
            tokenIn: address(usd),
            tokenOut: address(managedToken),
            instanceId: 30,
            access: OfferAccess.Permissionless,
            execution: OfferExecution.Instant,
            quoterId: navQuoterId,
            feeConfigId: freshFeeConfigId,
            proceedsVaultId: proceedsVaultId,
            sourceVaultId: bytes32(0),
            destinationVaultId: liquidityVaultId,
            haircutVaultId: bytes32(0),
            pricerId: bytes32(0)
        });
        vm.expectRevert(abi.encodeWithSelector(FeeConfigTokenDecimalsMismatchError.selector, freshFeeConfigId, 9, 6));
        app.makeOfferConfig(params);

        // A 9-decimal input token matches.
        params.tokenIn = address(managedToken);
        params.tokenOut = address(usd);
        (params.sourceVaultId, params.destinationVaultId) = (liquidityVaultId, bytes32(0));
        bytes32 sellOfferId = app.makeOfferConfig(params);
        assertEq(app.getOfferConfig(sellOfferId).feeConfigId, freshFeeConfigId);
    }

    function test_BoundConfigGatesReferenceUpdates() public {
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 9);
        vm.expectRevert(abi.encodeWithSelector(FeeConfigTokenDecimalsMismatchError.selector, freshFeeConfigId, 9, 6));
        app.updateOfferConfigReferences(
            permissionlessOfferId,
            navPermissionlessQuoterId,
            freshFeeConfigId,
            proceedsVaultId,
            bytes32(0),
            liquidityVaultId,
            bytes32(0)
        );

        app.updateOfferConfigReferences(
            workerOfferId, navQuoterId, freshFeeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        assertEq(app.getOfferConfig(workerOfferId).feeConfigId, freshFeeConfigId);
    }

    function test_BindingAConfigInUseStopsMismatchedOffersOnEveryExecutionPath() public {
        bytes32 workerBuyId = _makeWorkerBuy(40, OfferAccess.Permissionless);
        bytes32 permissionedWorkerBuyId = _makeWorkerBuy(41, OfferAccess.Permissioned);
        _fundAndApproveUsd(user, 300e6);
        vm.prank(user);
        bytes32 pendingRequest = app.createFulfillmentRequest(workerBuyId, 1, 100e6);

        // The matching 9-decimal worker sell, priced before binding.
        ExecutionAccounting memory sellBefore = app.previewExecution(workerOfferId, 100e9);

        // The setter does not look at offers already using the config.
        app.setFeeConfigTokenDecimals(feeConfigId, 9);
        bytes memory mismatch = abi.encodeWithSelector(FeeConfigTokenDecimalsMismatchError.selector, feeConfigId, 9, 6);

        // Instant take, permissionless and permissioned.
        vm.expectRevert(mismatch);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6));
        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: uint64(block.timestamp + 1 hours)});
        bytes memory signature = _signApproval(approval);
        vm.expectRevert(mismatch);
        vm.prank(user);
        app.takeOffer(_permissionedTakeOfferParams(permissionedOfferId, 100e6, approval, signature));

        // Preview.
        vm.expectRevert(mismatch);
        app.previewExecution(permissionlessOfferId, 100e6);
        vm.expectRevert(mismatch);
        app.previewExecution(workerBuyId, 100e6);

        // Worker request creation, without and with approval.
        vm.expectRevert(mismatch);
        vm.prank(user);
        app.createFulfillmentRequest(workerBuyId, 2, 100e6);
        vm.expectRevert(mismatch);
        vm.prank(user);
        app.createFulfillmentRequestWithApproval(permissionedWorkerBuyId, 1, 100e6, approval, signature);

        // Worker fill of a request escrowed before binding.
        vm.expectRevert(mismatch);
        vm.prank(worker);
        app.fulfillWorkerRequest(pendingRequest, 100e6);
        // Its input is not stuck: cancellation does not read the fee config.
        uint256 userUsdBefore = usd.balanceOf(user);
        vm.prank(user);
        app.cancelFulfillmentRequest(pendingRequest);
        assertEq(usd.balanceOf(user), userUsdBefore + 100e6);

        // The matching offer keeps trading with identical amounts.
        ExecutionAccounting memory sellAfter = app.previewExecution(workerOfferId, 100e9);
        assertEq(sellAfter.feeAmount, sellBefore.feeAmount);
        assertEq(sellAfter.netInputAmount, sellBefore.netInputAmount);
        assertEq(sellAfter.amountOut, sellBefore.amountOut);
        assertEq(sellAfter.price, sellBefore.price);
        assertEq(_requestAndFillSell(1, 100e9), sellBefore.amountOut);

        // Pointing the mismatched offer at an unbound config restores it.
        bytes32 usdFeeConfigId = app.createFeeConfig(11, 100, 0, feeVaultId);
        app.updateOfferConfigReferences(
            permissionlessOfferId,
            navPermissionlessQuoterId,
            usdFeeConfigId,
            proceedsVaultId,
            bytes32(0),
            liquidityVaultId,
            bytes32(0)
        );
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6)), 99e9);
    }

    function test_BindingUsesANewSlotAfterTheExistingFeeConfigSlots() public {
        bytes32 base = keccak256(abi.encode(freshFeeConfigId, uint256(APP_STORAGE_LOCATION) + FEE_CONFIGS_MEMBER_INDEX));
        bytes32 slot0 = bytes32(feeVaultId);
        // Slot 1: feeConfigId (instance 10), basisPoints, enabled, exists.
        bytes32 slot1 = bytes32(uint256(10) | uint256(50) << 64 | uint256(1) << 80 | uint256(1) << 88);
        bytes32 slot2 = bytes32(uint256(1_000));

        assertEq(vm.load(address(app), base), slot0);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 1)), slot1);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 2)), slot2);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 3)), bytes32(0));

        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);
        assertEq(vm.load(address(app), base), slot0);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 1)), slot1);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 2)), slot2);
        assertEq(vm.load(address(app), bytes32(uint256(base) + 3)), bytes32(uint256(6)));
    }

    function test_GetFeeConfigAppendsOneTrailingWord() public {
        app.setFeeConfigTokenDecimals(freshFeeConfigId, 6);
        (bool ok, bytes memory data) =
            address(app).staticcall(abi.encodeWithSelector(app.getFeeConfig.selector, freshFeeConfigId));
        assertTrue(ok);
        assertEq(data.length, 7 * 32);
        (
            bytes32 vaultId,
            uint64 instanceId,
            uint16 basisPoints,
            bool enabled,
            bool exists,
            uint256 minimum,
            uint8 dec
        ) = abi.decode(data, (bytes32, uint64, uint16, bool, bool, uint256, uint8));
        assertEq(vaultId, feeVaultId);
        assertEq(instanceId, 10);
        assertEq(basisPoints, 50);
        assertTrue(enabled);
        assertTrue(exists);
        assertEq(minimum, 1_000);
        assertEq(dec, 6);
    }

    function test_BoundMinimumFeeChargesTheSameAsUnbound() public {
        // 10 bps of 100 USD is 0.1 USD, below the 2 USD floor, so the floor is charged.
        bytes32 floorFeeConfigId = app.createFeeConfig(12, 10, 2e6, feeVaultId);
        app.updateOfferConfigReferences(
            permissionlessOfferId,
            navPermissionlessQuoterId,
            floorFeeConfigId,
            proceedsVaultId,
            bytes32(0),
            liquidityVaultId,
            bytes32(0)
        );
        uint256 snapshot = vm.snapshotState();
        (ExecutionAccounting memory unboundPreview, uint256 unboundOut, uint256 unboundFees) = _takeAndRecord(100e6);
        assertEq(unboundPreview.feeAmount, 2e6);
        assertEq(unboundPreview.netInputAmount, 98e6);
        assertEq(unboundOut, 98e9);
        assertEq(unboundFees, 2e6);

        vm.revertToState(snapshot);
        app.setFeeConfigTokenDecimals(floorFeeConfigId, 6);
        (ExecutionAccounting memory boundPreview, uint256 boundOut, uint256 boundFees) = _takeAndRecord(100e6);
        assertEq(abi.encode(boundPreview), abi.encode(unboundPreview));
        assertEq(boundOut, unboundOut);
        assertEq(boundFees, unboundFees);
    }

    function _takeAndRecord(uint256 amount)
        private
        returns (ExecutionAccounting memory preview, uint256 amountOut, uint256 feeVaultBalance)
    {
        preview = app.previewExecution(permissionlessOfferId, amount);
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        amountOut = app.takeOffer(_takeOfferParams(permissionlessOfferId, amount));
        assertEq(amountOut, preview.amountOut);
        feeVaultBalance = app.configurableVaultBalance(feeVaultId, address(usd));
    }

    function _makeWorkerBuy(uint64 instanceId, OfferAccess access) private returns (bytes32) {
        return app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(usd),
                tokenOut: address(managedToken),
                instanceId: instanceId,
                access: access,
                execution: OfferExecution.Worker,
                quoterId: navQuoterId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: bytes32(0),
                destinationVaultId: liquidityVaultId,
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );
    }

    function _requestAndFillSell(uint64 requestId, uint256 amount) private returns (uint256 amountOut) {
        _depositLiquidity(amount / 1e3);
        managedToken.mint(user, amount);
        vm.startPrank(user);
        managedToken.approve(address(app), amount);
        bytes32 requestKey = app.createFulfillmentRequest(workerOfferId, requestId, amount);
        vm.stopPrank();
        vm.prank(worker);
        amountOut = app.fulfillWorkerRequest(requestKey, amount);
    }
}
