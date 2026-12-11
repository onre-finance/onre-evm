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

/// @notice Each offer names its output custody (source vault) and input custody (destination
/// vault). A buy mints only without a source; a sell burns only without a destination.
/// @dev The token trades at $1 with no fee, so 1 USD (6 decimals) buys 1 token (9 decimals).
contract OnReOfferCustodyTest is OnReAppTestBase {
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;

    bytes32 private custodyVault;
    bytes32 private buyFromSourceId;
    bytes32 private sellToDestinationId;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        custodyVault = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 5, vaultDestination, 0);
        buyFromSourceId =
            _custodyOffer(address(usd), address(managedToken), 20, OfferExecution.Instant, custodyVault, bytes32(0));
        sellToDestinationId = _custodyOffer(
            address(managedToken), address(usd), 21, OfferExecution.Instant, liquidityVaultId, custodyVault
        );
    }

    function test_BuyPaysFromSourceInventoryWithoutMinting() public {
        _stockManaged(custodyVault, 500e9);
        uint256 supplyBefore = managedToken.totalSupply();
        ExecutionAccounting memory preview = app.previewExecution(buyFromSourceId, 100e6);

        assertEq(_buy(buyFromSourceId, 100e6), 100e9);

        assertEq(preview.amountOut, 100e9);
        assertEq(managedToken.totalSupply(), supplyBefore);
        assertEq(managedToken.balanceOf(user), 100e9);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 400e9);
        assertEq(managedToken.balanceOf(address(app)), 400e9);
        // Without a destination the whole net input is proceeds.
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 100e6);
    }

    function test_RevertWhen_SourceInventoryCannotCoverABuy() public {
        _stockManaged(custodyVault, 50e9);
        _fundAndApproveUsd(user, 100e6);
        // Missing inventory never falls back to minting.
        vm.expectRevert(
            abi.encodeWithSelector(
                InsufficientLiquidityError.selector, custodyVault, address(managedToken), 50e9, 100e9
            )
        );
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyFromSourceId, 100e6));
    }

    function test_BuyRefillsTheDestinationAndMintsWithoutASource() public {
        // 1,000 tokens at $1 make a $1,000 TVL; a 10% target is 100 USD.
        managedToken.mint(address(this), 1_000e9);
        app.updateConfigurableVault(custodyVault, vaultDestination, 1_000);
        app.setLiquidityVaultSettings(custodyVault, 10_000, 0);
        bytes32 offerId =
            _custodyOffer(address(usd), address(managedToken), 22, OfferExecution.Instant, bytes32(0), custodyVault);
        uint256 supplyBefore = managedToken.totalSupply();

        _fundAndApproveUsd(user, 150e6);
        vm.expectEmit(address(app));
        emit OfferExecuted(offerId, user, OfferAccess.Permissionless, 150e6, 0, 150e6, 150e9, 1e9, 100e6, 50e6);
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(offerId, 150e6)), 150e9);

        assertEq(app.configurableVaultBalance(custodyVault, address(usd)), 100e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 50e6);
        assertEq(managedToken.totalSupply(), supplyBefore + 150e9);
    }

    function test_OneVaultCanBeSourceAndDestinationOfABuy() public {
        // Balances are kept per token: the vault pays out tokens and takes in USD.
        _stockManaged(custodyVault, 500e9);
        app.updateConfigurableVault(custodyVault, vaultDestination, 1_000);
        app.setLiquidityVaultSettings(custodyVault, 10_000, 0);
        bytes32 offerId =
            _custodyOffer(address(usd), address(managedToken), 22, OfferExecution.Instant, custodyVault, custodyVault);
        uint256 supplyBefore = managedToken.totalSupply();

        // A 500 token supply at $1 sets a 50 USD target.
        assertEq(_buy(offerId, 100e6), 100e9);

        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 400e9);
        assertEq(app.configurableVaultBalance(custodyVault, address(usd)), 50e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 50e6);
        assertEq(managedToken.totalSupply(), supplyBefore);
    }

    function test_SellToDestinationKeepsTheManagedInput() public {
        _depositLiquidity(1_000e6);
        ExecutionAccounting memory preview = app.previewExecution(sellToDestinationId, 100e9);
        managedToken.mint(user, 100e9);
        uint256 supplyBefore = managedToken.totalSupply();

        assertEq(_sell(sellToDestinationId, 100e9), 100e6);

        assertEq(preview.amountOut, 100e6);
        assertEq(managedToken.totalSupply(), supplyBefore);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 100e9);
        assertEq(managedToken.balanceOf(address(app)), 100e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 900e6);
        assertEq(usd.balanceOf(user), 100e6);
    }

    function test_SellBurnsWithoutADestination() public {
        _depositLiquidity(1_000e6);
        bytes32 offerId = _custodyOffer(
            address(managedToken), address(usd), 22, OfferExecution.Instant, liquidityVaultId, bytes32(0)
        );
        managedToken.mint(user, 300e9);
        uint256 supplyBefore = managedToken.totalSupply();

        assertEq(_sell(offerId, 100e9), 100e6);
        assertEq(managedToken.totalSupply(), supplyBefore - 100e9);

        // Setting a destination stops the burn; clearing it brings it back.
        app.updateOfferConfigReferences(
            offerId, navPermissionlessQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, custodyVault, bytes32(0)
        );
        assertEq(_sell(offerId, 100e9), 100e6);
        assertEq(managedToken.totalSupply(), supplyBefore - 100e9);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 100e9);

        app.updateOfferConfigReferences(
            offerId, navPermissionlessQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        assertEq(_sell(offerId, 100e9), 100e6);
        assertEq(managedToken.totalSupply(), supplyBefore - 200e9);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 100e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 700e6);
    }

    function test_RevertWhen_CustodyVaultIsNotLiquidity() public {
        bytes32 buyId = OnReIds._offerConfigId(address(usd), address(managedToken), 30);
        MakeOfferConfigParams memory params = _params(address(usd), address(managedToken), 30, OfferExecution.Instant);
        params.sourceVaultId = proceedsVaultId;
        vm.expectRevert(_wrongKind(proceedsVaultId, ConfigurableVaultKind.Proceeds));
        app.makeOfferConfig(params);

        params.sourceVaultId = bytes32(0);
        params.destinationVaultId = feeVaultId;
        vm.expectRevert(_wrongKind(feeVaultId, ConfigurableVaultKind.Fee));
        app.makeOfferConfig(params);

        bytes32 missingVault = OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 99);
        params.destinationVaultId = missingVault;
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missingVault));
        app.makeOfferConfig(params);

        vm.expectRevert(_wrongKind(proceedsVaultId, ConfigurableVaultKind.Proceeds));
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            proceedsVaultId,
            bytes32(0),
            bytes32(0)
        );
        vm.expectRevert(_wrongKind(feeVaultId, ConfigurableVaultKind.Fee));
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            feeVaultId,
            bytes32(0)
        );
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missingVault));
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            missingVault,
            bytes32(0)
        );

        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, buyId));
        app.getOfferConfig(buyId);
    }

    function test_RevertWhen_SellHasNoSource() public {
        bytes32 sellId = OnReIds._offerConfigId(address(managedToken), address(usd), 30);
        MakeOfferConfigParams memory params = _params(address(managedToken), address(usd), 30, OfferExecution.Instant);
        // A destination does not stand in for the source a sell pays from.
        params.destinationVaultId = custodyVault;
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, sellId));
        app.makeOfferConfig(params);

        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, sellToDestinationId));
        app.updateOfferConfigReferences(
            sellToDestinationId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), custodyVault, bytes32(0)
        );
    }

    function test_CreationStoresAndAnnouncesBothCustodyVaults() public {
        bytes32 offerId = OnReIds._offerConfigId(address(usd), address(managedToken), 31);
        MakeOfferConfigParams memory params = _params(address(usd), address(managedToken), 31, OfferExecution.Instant);
        params.sourceVaultId = custodyVault;
        params.destinationVaultId = liquidityVaultId;

        vm.expectEmit(address(app));
        emit OfferConfigCreated(
            offerId,
            address(usd),
            address(managedToken),
            OfferAccess.Permissionless,
            OfferDirection.AssetToManaged,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );
        vm.expectEmit(address(app));
        emit OfferConfigModeSet(offerId, 31, OfferAccess.Permissionless, OfferExecution.Instant);
        app.makeOfferConfig(params);

        OfferConfig memory offer = app.getOfferConfig(offerId);
        assertEq(offer.sourceVaultId, custodyVault);
        assertEq(offer.destinationVaultId, liquidityVaultId);
    }

    function test_ReferenceUpdateSetsBothCustodyVaults() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(admin);
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );

        bytes32 missingOffer = OnReIds._offerConfigId(address(usd), address(managedToken), 77);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missingOffer));
        app.updateOfferConfigReferences(
            missingOffer,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );

        // Nothing changes: all six arguments match the stored offer.
        vm.expectRevert(NoChangeError.selector);
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            bytes32(0),
            bytes32(0)
        );

        // A destination-only change is a change; the event carries both vaults.
        vm.expectEmit(address(app));
        emit OfferConfigReferencesUpdated(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );
        OfferConfig memory offer = app.getOfferConfig(buyFromSourceId);
        assertEq(offer.sourceVaultId, custodyVault);
        assertEq(offer.destinationVaultId, liquidityVaultId);

        vm.expectRevert(NoChangeError.selector);
        app.updateOfferConfigReferences(
            buyFromSourceId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            custodyVault,
            liquidityVaultId,
            bytes32(0)
        );

        // Every successful update emits exactly one event.
        vm.recordLogs();
        app.updateOfferConfigReferences(
            buyFromSourceId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], OfferConfigReferencesUpdated.selector);
        assertEq(
            logs[0].data,
            abi.encode(navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0))
        );
        offer = app.getOfferConfig(buyFromSourceId);
        assertEq(offer.quoterId, navQuoterId);
        assertEq(offer.sourceVaultId, bytes32(0));
        assertEq(offer.destinationVaultId, liquidityVaultId);

        // Clearing the destination.
        vm.expectEmit(address(app));
        emit OfferConfigReferencesUpdated(
            buyFromSourceId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), bytes32(0), bytes32(0)
        );
        app.updateOfferConfigReferences(
            buyFromSourceId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), bytes32(0), bytes32(0)
        );
        assertEq(app.getOfferConfig(buyFromSourceId).destinationVaultId, bytes32(0));
    }

    function test_WorkerFillsUseTheOffersCustody() public {
        bytes32 workerBuyId =
            _custodyOffer(address(usd), address(managedToken), 23, OfferExecution.Worker, custodyVault, bytes32(0));
        bytes32 workerSellId = _custodyOffer(
            address(managedToken), address(usd), 24, OfferExecution.Worker, liquidityVaultId, custodyVault
        );
        _stockManaged(custodyVault, 500e9);
        _depositLiquidity(1_000e6);
        managedToken.mint(user, 100e9);
        uint256 supplyBefore = managedToken.totalSupply();

        _fundAndApproveUsd(user, 100e6);
        vm.startPrank(user);
        bytes32 buyRequest = app.createFulfillmentRequest(workerBuyId, 1, 100e6);
        managedToken.approve(address(app), 100e9);
        bytes32 sellRequest = app.createFulfillmentRequest(workerSellId, 2, 100e9);
        vm.stopPrank();

        uint256 previewOut = app.previewExecution(workerBuyId, 60e6).amountOut;
        vm.startPrank(worker);
        assertEq(app.fulfillWorkerRequest(buyRequest, 60e6), previewOut);
        assertEq(app.fulfillWorkerRequest(buyRequest, 40e6), 40e9);
        previewOut = app.previewExecution(workerSellId, 100e9).amountOut;
        assertEq(app.fulfillWorkerRequest(sellRequest, 100e9), previewOut);
        vm.stopPrank();

        // The buy was paid from inventory and the sell's input kept: no mint, no burn.
        assertEq(managedToken.totalSupply(), supplyBefore);
        assertEq(managedToken.balanceOf(user), 100e9);
        assertEq(usd.balanceOf(user), 100e6);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 500e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 900e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 100e6);
    }

    function test_PreviewMatchesExecutionOnEveryCustodyPath() public {
        _stockManaged(custodyVault, 500e9);
        _depositLiquidity(1_000e6);
        managedToken.mint(user, 100e9);

        ExecutionAccounting memory buyPreview = app.previewExecution(buyFromSourceId, 75e6);
        assertEq(_buy(buyFromSourceId, 75e6), buyPreview.amountOut);
        ExecutionAccounting memory sellPreview = app.previewExecution(sellToDestinationId, 50e9);
        assertEq(_sell(sellToDestinationId, 50e9), sellPreview.amountOut);
    }

    /// @dev An offer written by the code before custody was split has its liquidity vault in what
    /// is now `sourceVaultId` and nothing after `exists`. A buy written that way has no vault and
    /// keeps minting; a sell keeps paying from that vault and burning.
    function test_LegacyLayoutOffersKeepTheirBehaviour() public {
        MockUsd legacyUsd = new MockUsd();
        _approvePermissionlessSettlementToken(address(legacyUsd));
        bytes32 legacyBuyId = _storeLegacyOffer(address(legacyUsd), address(managedToken), bytes32(0));
        bytes32 legacySellId = _storeLegacyOffer(address(managedToken), address(legacyUsd), liquidityVaultId);

        OfferConfig memory buy = app.getOfferConfig(legacyBuyId);
        assertEq(buy.sourceVaultId, bytes32(0));
        assertEq(buy.destinationVaultId, bytes32(0));
        OfferConfig memory sell = app.getOfferConfig(legacySellId);
        assertEq(sell.sourceVaultId, liquidityVaultId);
        assertEq(sell.destinationVaultId, bytes32(0));

        legacyUsd.mint(address(this), 1_000e6);
        legacyUsd.approve(address(app), 1_000e6);
        app.depositConfigurableVault(liquidityVaultId, address(legacyUsd), 1_000e6);

        uint256 supplyBefore = managedToken.totalSupply();
        legacyUsd.mint(user, 100e6);
        vm.startPrank(user);
        legacyUsd.approve(address(app), 100e6);
        assertEq(app.takeOffer(_takeOfferParams(legacyBuyId, 100e6)), 100e9);
        assertEq(managedToken.totalSupply(), supplyBefore + 100e9);

        managedToken.approve(address(app), 100e9);
        assertEq(app.takeOffer(_takeOfferParams(legacySellId, 100e9)), 100e6);
        vm.stopPrank();
        assertEq(managedToken.totalSupply(), supplyBefore);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(legacyUsd)), 900e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(legacyUsd)), 100e6);
    }

    /// @dev After the upgrade a deployed buy that named a liquidity vault reads it as its source:
    /// it stops minting and pays from that vault's managed inventory, so with none it reverts. Such
    /// an offer has its source cleared and the vault set as its destination with the cut.
    function test_LegacyBuyWithALiquidityVaultReadsItAsItsSource() public {
        MockUsd legacyUsd = new MockUsd();
        _approvePermissionlessSettlementToken(address(legacyUsd));
        bytes32 legacyBuyId = _storeLegacyOffer(address(legacyUsd), address(managedToken), liquidityVaultId);
        OfferConfig memory offer = app.getOfferConfig(legacyBuyId);
        assertEq(offer.sourceVaultId, liquidityVaultId);
        assertEq(offer.destinationVaultId, bytes32(0));

        bytes memory empty = abi.encodeWithSelector(
            InsufficientLiquidityError.selector, liquidityVaultId, address(managedToken), 0, 100e9
        );
        vm.expectRevert(empty);
        app.previewExecution(legacyBuyId, 100e6);
        uint256 supplyBefore = managedToken.totalSupply();
        legacyUsd.mint(user, 100e6);
        vm.startPrank(user);
        legacyUsd.approve(address(app), 100e6);
        vm.expectRevert(empty);
        app.takeOffer(_takeOfferParams(legacyBuyId, 100e6));
        vm.stopPrank();
        assertEq(managedToken.totalSupply(), supplyBefore);
        assertEq(legacyUsd.balanceOf(user), 100e6);

        // The fix done with the cut, in one call: clear the source and keep the vault as the destination.
        app.updateOfferConfigReferences(
            legacyBuyId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0),
            liquidityVaultId,
            bytes32(0)
        );
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(legacyBuyId, 100e6)), 100e9);
        assertEq(managedToken.totalSupply(), supplyBefore + 100e9);
    }

    function test_PreviewRefusesABuyItsSourceCannotPay() public {
        _stockManaged(custodyVault, 50e9);
        assertEq(app.previewExecution(buyFromSourceId, 50e6).amountOut, 50e9);
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, custodyVault, address(managedToken), 50e9, 51e9)
        );
        app.previewExecution(buyFromSourceId, 51e6);
        // Other shapes keep their previews: a minting buy and a NAV sell from an empty source.
        assertEq(app.previewExecution(permissionlessOfferId, 51e6).amountOut, 51e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 0);
        assertEq(app.previewExecution(sellToDestinationId, 51e9).amountOut, 51e6);
    }

    function test_FailedWorkerFillFromSourceRollsBack() public {
        bytes32 workerBuyId =
            _custodyOffer(address(usd), address(managedToken), 23, OfferExecution.Worker, custodyVault, bytes32(0));
        _stockManaged(custodyVault, 50e9);
        _fundAndApproveUsd(user, 100e6);
        vm.prank(user);
        bytes32 request = app.createFulfillmentRequest(workerBuyId, 1, 100e6);

        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, custodyVault, address(managedToken), 50e9, 60e9)
        );
        vm.prank(worker);
        app.fulfillWorkerRequest(request, 60e6);
        assertEq(app.getFulfillmentRequest(request).fulfilledInputAmount, 0);
        assertEq(usd.balanceOf(address(app)), 100e6);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 50e9);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 0);
        assertEq(managedToken.balanceOf(user), 0);

        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(request, 50e6), 50e9);
        assertEq(app.getFulfillmentRequest(request).fulfilledInputAmount, 50e6);
        _stockManaged(custodyVault, 50e9);
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(request, 50e6), 50e9);
        // A filled request is closed.
        vm.expectRevert(abi.encodeWithSelector(FulfillmentRequestNotFoundError.selector, request));
        app.getFulfillmentRequest(request);
        assertEq(managedToken.balanceOf(user), 100e9);
    }

    /// @dev A fill that only moves managed tokens settles BUFFER as a mint or burn would have: the
    /// same accrual over the same time, with the baseline still equal to the supply.
    function test_InventoryBuyAccruesBufferLikeAMintingBuy() public {
        _stockManaged(custodyVault, 500e9);
        _activateBuffer();
        vm.warp(block.timestamp + 30 days);

        uint256 snapshot = vm.snapshotState();
        uint256 supplyBefore = managedToken.totalSupply();
        _buy(permissionlessOfferId, 100e6);
        uint256 mintingAccrual = _bufferMinted();
        assertEq(managedToken.totalSupply(), supplyBefore + mintingAccrual + 100e9);
        vm.revertToState(snapshot);

        _buy(buyFromSourceId, 100e6);
        uint256 inventoryAccrual = _bufferMinted();
        assertGt(inventoryAccrual, 0);
        assertEq(inventoryAccrual, mintingAccrual);
        assertEq(managedToken.totalSupply(), supplyBefore + inventoryAccrual);
        _assertBufferBaseline();
    }

    function test_RetainedInputSellAccruesBufferLikeABurningSell() public {
        bytes32 burningSellId = _custodyOffer(
            address(managedToken), address(usd), 22, OfferExecution.Instant, liquidityVaultId, bytes32(0)
        );
        _depositLiquidity(1_000e6);
        managedToken.mint(user, 100e9);
        _activateBuffer();
        vm.warp(block.timestamp + 30 days);

        uint256 snapshot = vm.snapshotState();
        uint256 supplyBefore = managedToken.totalSupply();
        _sell(burningSellId, 100e9);
        uint256 burningAccrual = _bufferMinted();
        assertEq(managedToken.totalSupply(), supplyBefore + burningAccrual - 100e9);
        vm.revertToState(snapshot);

        _sell(sellToDestinationId, 100e9);
        uint256 retainedAccrual = _bufferMinted();
        assertGt(retainedAccrual, 0);
        assertEq(retainedAccrual, burningAccrual);
        assertEq(managedToken.totalSupply(), supplyBefore + retainedAccrual);
        assertEq(app.configurableVaultBalance(custodyVault, address(managedToken)), 100e9);
        _assertBufferBaseline();
    }

    function test_TransferOnlyFillsAccrueNothingWithoutABuffer() public {
        _stockManaged(custodyVault, 500e9);
        _depositLiquidity(1_000e6);
        managedToken.mint(user, 100e9);
        vm.warp(block.timestamp + 30 days);
        uint256 supplyBefore = managedToken.totalSupply();

        vm.recordLogs();
        _buy(buyFromSourceId, 100e6);
        _sell(sellToDestinationId, 100e9);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != BufferAccrued.selector);
        }
        assertEq(managedToken.totalSupply(), supplyBefore);
    }

    /// @dev The order of `OnReBufferTest`: the baseline is seeded when the gross APR is set.
    function _activateBuffer() private {
        app.initializeBuffer(address(managedToken));
        managedToken.setBufferController(address(app));
        app.setBufferGrossApr(address(managedToken), 100_000);
    }

    function _bufferMinted() private view returns (uint256) {
        BufferState memory state = app.getBufferState(address(managedToken));
        return app.configurableVaultBalance(state.reserveVaultId, address(managedToken))
            + app.configurableVaultBalance(state.managementFeeVaultId, address(managedToken))
            + app.configurableVaultBalance(state.performanceFeeVaultId, address(managedToken));
    }

    function _assertBufferBaseline() private view {
        BufferState memory state = app.getBufferState(address(managedToken));
        assertEq(state.previousSupply, managedToken.totalSupply());
        assertEq(state.lastAccrualTimestamp, block.timestamp);
    }

    function _custodyOffer(
        address tokenIn,
        address tokenOut,
        uint64 instanceId,
        OfferExecution execution,
        bytes32 sourceVaultId,
        bytes32 destinationVaultId
    ) private returns (bytes32) {
        MakeOfferConfigParams memory params = _params(tokenIn, tokenOut, instanceId, execution);
        params.sourceVaultId = sourceVaultId;
        params.destinationVaultId = destinationVaultId;
        return app.makeOfferConfig(params);
    }

    function _params(address tokenIn, address tokenOut, uint64 instanceId, OfferExecution execution)
        private
        view
        returns (MakeOfferConfigParams memory)
    {
        return MakeOfferConfigParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            instanceId: instanceId,
            access: OfferAccess.Permissionless,
            execution: execution,
            quoterId: navPermissionlessQuoterId,
            feeConfigId: feeConfigId,
            proceedsVaultId: proceedsVaultId,
            sourceVaultId: bytes32(0),
            destinationVaultId: bytes32(0),
            haircutVaultId: bytes32(0),
            pricerId: bytes32(0)
        });
    }

    function _stockManaged(bytes32 vaultId, uint256 amount) private {
        managedToken.mint(address(this), amount);
        managedToken.approve(address(app), amount);
        app.depositConfigurableVault(vaultId, address(managedToken), amount);
    }

    function _buy(bytes32 offerId, uint256 amount) private returns (uint256) {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        return app.takeOffer(_takeOfferParams(offerId, amount));
    }

    function _sell(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        vm.startPrank(user);
        managedToken.approve(address(app), amount);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
        vm.stopPrank();
    }

    function _wrongKind(bytes32 vaultId, ConfigurableVaultKind actual) private pure returns (bytes memory) {
        return abi.encodeWithSelector(
            InvalidConfigurableVaultKindError.selector, vaultId, uint8(ConfigurableVaultKind.Liquidity), uint8(actual)
        );
    }

    /// @dev Writes a Permissionless instant offer the way the code before instance IDs did: slots
    /// 0 to 5 only, the flow in the access byte, and an ID hashing the flow where the instance is.
    function _storeLegacyOffer(address tokenIn, address tokenOut, bytes32 liquidityVault)
        private
        returns (bytes32 offerId)
    {
        bool isBuy = tokenOut == address(managedToken);
        offerId = OnReIds._offerConfigId(tokenIn, tokenOut, uint64(uint8(OfferFlow.Permissionless)));
        uint256 base =
            uint256(keccak256(abi.encode(offerId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX)));
        OfferDirection direction = isBuy ? OfferDirection.AssetToManaged : OfferDirection.ManagedToAsset;
        vm.store(
            address(app),
            bytes32(base),
            bytes32(
                uint256(uint160(tokenIn)) | uint256(uint8(OfferFlow.Permissionless)) << 160 | uint256(uint8(direction))
                    << 168
            )
        );
        vm.store(address(app), bytes32(base + 1), navPermissionlessQuoterId);
        vm.store(address(app), bytes32(base + 2), feeConfigId);
        vm.store(address(app), bytes32(base + 3), proceedsVaultId);
        vm.store(address(app), bytes32(base + 4), liquidityVault);
        (uint256 outDecimals, uint256 inDecimals) = isBuy ? (9, 6) : (6, 9);
        vm.store(
            address(app),
            bytes32(base + 5),
            bytes32(uint256(uint160(tokenOut)) | outDecimals << 160 | inDecimals << 168 | 1 << 176 | 1 << 184)
        );
    }
}
