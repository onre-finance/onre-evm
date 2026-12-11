// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {Vm} from "forge-std/Vm.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import {OnReMath} from "../src/libraries/OnReMath.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A Prop AMM sell without a destination burns only the share of its net managed input it
/// paid for, `ceil(net × paid / raw)`, and keeps the rest in its Haircut vault.
/// @dev The token trades at $1, so 1 token (9 decimals) is worth 1 USD (6 decimals). With the
/// seller's tokens as the whole supply and a 100% curve target on the source vault, a sell of the
/// whole supply prices at a utilization of exactly one, where the curve haircut equals its peg.
contract OnReHaircutVaultTest is OnReAppTestBase {
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;

    bytes32 private propAmmId;
    bytes32 private sellId;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.curvePegHaircutBps = 5_000;
        config.cadenceWaveScaled = 0;
        propAmmId = _createConfiguredPropAmm(0, config);
        sellId = _sellOffer(30, OfferExecution.Instant, propAmmId, bytes32(0), haircutVaultId);
        // A deep source whose curve target is the whole TVL: the wall is the TVL itself.
        app.updateConfigurableVault(liquidityVaultId, vaultDestination, 10_000);
        _depositLiquidity(1_000_000e6);
    }

    /// @dev The example of the Solana design: 100 tokens at $1 with a 50% haircut pay $50, so 50
    /// are burned and 50 kept.
    function test_BurnsHalfAndKeepsHalfAtAFiftyPercentHaircut() public {
        managedToken.mint(user, 100e9);
        ExecutionAccounting memory preview = app.previewExecution(sellId, 100e9);
        assertEq(preview.netInputAmount, 100e9);
        assertEq(preview.amountOut, 50e6);

        vm.prank(user);
        managedToken.approve(address(app), 100e9);
        vm.expectEmit(address(app));
        emit ConfigurableVaultAccrued(haircutVaultId, address(managedToken), 50e9, 50e9);
        vm.expectEmit(address(app));
        emit OfferExecuted(sellId, user, OfferAccess.Permissionless, 100e9, 0, 100e9, 50e6, 1e9, 0, 0);
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(sellId, 100e9)), 50e6);

        assertEq(managedToken.totalSupply(), 50e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 50e9);
        assertEq(managedToken.balanceOf(address(app)), 50e9);
        assertEq(managedToken.balanceOf(user), 0);
        assertEq(usd.balanceOf(user), 50e6);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 1_000_000e6 - 50e6);
    }

    /// @dev 100e9 + 7 base units pay 50e6 of a 100e6 NAV output: the paid share is 50e9 + 3.5
    /// units, so 50e9 + 4 are burned and 50e9 + 3 kept.
    function test_BurnRoundsUpSoNoLessIsBurnedThanWasPaidFor() public {
        uint256 net = 100e9 + 7;
        managedToken.mint(user, net);
        assertEq(app.previewExecution(sellId, net).amountOut, 50e6);

        assertEq(_sell(sellId, net), 50e6);

        uint256 burned = net - managedToken.totalSupply();
        assertEq(burned, 50e9 + 4);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 50e9 + 3);
        uint256 raw = 100e6;
        assertGe(burned * raw, net * 50e6);
        assertLt((burned - 1) * raw, net * 50e6);
    }

    /// @dev The input fee is charged first, in the managed token, into the fee vault; the split
    /// applies to the net input only.
    function test_InputFeeIsChargedBeforeTheSplit() public {
        app.updateFeeConfig(feeConfigId, 100, 0, feeVaultId);
        managedToken.mint(user, 100e9);
        ExecutionAccounting memory preview = app.previewExecution(sellId, 100e9);
        assertEq(preview.feeAmount, 1e9);
        assertEq(preview.netInputAmount, 99e9);
        uint256 raw = OnReMath._calculateRedemptionAssetOutAmount(99e9, preview.price, 9, 6);
        assertEq(raw, 99e6);
        assertLt(preview.amountOut, raw);
        uint256 burned = Math.mulDiv(99e9, preview.amountOut, raw, Math.Rounding.Ceil);

        assertEq(_sell(sellId, 100e9), preview.amountOut);

        assertEq(managedToken.totalSupply(), 100e9 - burned);
        assertEq(app.configurableVaultBalance(feeVaultId, address(managedToken)), 1e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 99e9 - burned);
        assertEq(managedToken.balanceOf(address(app)), 1e9 + 99e9 - burned);
    }

    function test_ZeroHaircutBurnsTheWholeInput() public {
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.curvePegHaircutBps = 0;
        config.cadenceWaveScaled = 0;
        bytes32 flatId = _createConfiguredPropAmm(1, config);
        bytes32 offerId = _sellOffer(31, OfferExecution.Instant, flatId, bytes32(0), haircutVaultId);
        managedToken.mint(user, 100e9);

        assertEq(_sell(offerId, 100e9), 100e6);

        assertEq(managedToken.totalSupply(), 0);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);
        assertEq(managedToken.balanceOf(address(app)), 0);
    }

    function test_NavSellBurnsTheWholeInput() public {
        bytes32 offerId = _sellOffer(31, OfferExecution.Instant, navQuoterId, bytes32(0), bytes32(0));
        managedToken.mint(user, 100e9);

        assertEq(_sell(offerId, 100e9), 100e6);

        assertEq(managedToken.totalSupply(), 0);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);
    }

    /// @dev The NAV output `R` is recomputed at the trade's price, the selected Pricer's, not the
    /// canonical one. The canonical Pricer prices the token at $1, the selected one at $2. With 200
    /// tokens in supply the wall is $200, so 100 tokens sold at $2 ($200 NAV output) price at a
    /// utilization of one: the 50% haircut pays $100, so 50 tokens are burned and 50 kept. At the
    /// canonical price `R` would be $100, and the sell would burn all 100.
    function test_PaidShareUsesTheSelectedPricersPrice() public {
        bytes32 selectedPricerId = app.createPricerInstance(address(managedToken), PricingDenomination.Usd, 1);
        app.addPricingVector(
            selectedPricerId,
            PricingVector({startTime: 1, baseTime: 1, basePrice: 2e9, apr: 0, priceFixDuration: 1 days})
        );
        MakeOfferConfigParams memory params = _params(address(managedToken), address(usd), 32, propAmmId);
        params.sourceVaultId = liquidityVaultId;
        params.haircutVaultId = haircutVaultId;
        params.pricerId = selectedPricerId;
        bytes32 offerId = app.makeOfferConfig(params);
        managedToken.mint(user, 100e9);
        managedToken.mint(makeAddr("holder"), 100e9);

        ExecutionAccounting memory preview = app.previewExecution(offerId, 100e9);
        assertEq(preview.price, 2e9);
        assertEq(preview.amountOut, 100e6);
        assertEq(_sell(offerId, 100e9), 100e6);

        assertEq(usd.balanceOf(user), 100e6);
        assertEq(managedToken.totalSupply(), 200e9 - 50e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 50e9);
        assertEq(managedToken.balanceOf(address(app)), 50e9);
    }

    /// @dev A zero curve haircut does not mean nothing is withheld: once a sell has started the
    /// epoch, an active cadence wave reduces the next sell's output, and the reduced share is kept.
    function test_CadenceWaveWithoutACurveHaircutRetainsTokens() public {
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.curvePegHaircutBps = 0;
        config.cadenceThreshold = 1;
        config.cadenceWaveScaled = 10_000;
        bytes32 cadenceId = _createConfiguredPropAmm(1, config);
        bytes32 offerId = _sellOffer(31, OfferExecution.Instant, cadenceId, bytes32(0), haircutVaultId);
        managedToken.mint(user, 200e9);

        // The first sell of the epoch: no trade yet, so no wave, and everything is burned.
        assertEq(_sell(offerId, 100e9), 100e6);
        assertEq(managedToken.totalSupply(), 100e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);

        ExecutionAccounting memory preview = app.previewExecution(offerId, 100e9);
        uint256 raw = OnReMath._calculateRedemptionAssetOutAmount(100e9, preview.price, 9, 6);
        assertEq(raw, 100e6);
        assertLt(preview.amountOut, raw);
        uint256 burned = Math.mulDiv(100e9, preview.amountOut, raw, Math.Rounding.Ceil);

        assertEq(_sell(offerId, 100e9), preview.amountOut);

        assertEq(managedToken.totalSupply(), 100e9 - burned);
        assertGt(100e9 - burned, 0);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 100e9 - burned);
    }

    /// @dev With a destination the whole net input is kept there, haircut included: no burn and no
    /// Haircut vault.
    function test_SellWithADestinationKeepsTheWholeInputThere() public {
        bytes32 destination = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 5, vaultDestination, 0);
        bytes32 offerId = _sellOffer(31, OfferExecution.Instant, propAmmId, destination, bytes32(0));
        managedToken.mint(user, 100e9);

        assertEq(_sell(offerId, 100e9), 50e6);

        assertEq(managedToken.totalSupply(), 100e9);
        assertEq(app.configurableVaultBalance(destination, address(managedToken)), 100e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);
    }

    /// @dev An offer stored before the Haircut vault existed reads zero in its slot: it keeps
    /// burning its whole net input, as before the upgrade, until the Safe sets a Haircut vault.
    function test_PropAmmSellWithoutAHaircutVaultBurnsAsBefore() public {
        vm.store(address(app), bytes32(_offerSlot(sellId) + 9), bytes32(0));
        assertEq(app.getOfferConfig(sellId).haircutVaultId, bytes32(0));
        managedToken.mint(user, 200e9);
        ExecutionAccounting memory preview = app.previewExecution(sellId, 100e9);

        assertEq(_sell(sellId, 100e9), preview.amountOut);
        assertLt(preview.amountOut, 100e6);
        assertEq(managedToken.totalSupply(), 100e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);

        // The Safe step after the cut: one reference update names the Haircut vault.
        vm.expectEmit(address(app));
        emit OfferConfigReferencesUpdated(
            sellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
        app.updateOfferConfigReferences(
            sellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
        preview = app.previewExecution(sellId, 100e9);
        assertEq(_sell(sellId, 100e9), preview.amountOut);
        uint256 retained = app.configurableVaultBalance(haircutVaultId, address(managedToken));
        assertGt(retained, 0);
        assertEq(managedToken.totalSupply(), retained);
    }

    function test_CreationRequiresAHaircutVaultExactlyOnPropAmmSellsWithoutADestination() public {
        // A Prop AMM sell without a destination must name one.
        MakeOfferConfigParams memory params = _params(address(managedToken), address(usd), 40, propAmmId);
        params.sourceVaultId = liquidityVaultId;
        bytes32 offerId = OnReIds._offerConfigId(address(managedToken), address(usd), 40);
        vm.expectRevert(abi.encodeWithSelector(HaircutVaultRequiredError.selector, offerId));
        app.makeOfferConfig(params);

        // It must be a Haircut vault.
        params.haircutVaultId = liquidityVaultId;
        vm.expectRevert(_wrongKind(liquidityVaultId, ConfigurableVaultKind.Liquidity));
        app.makeOfferConfig(params);
        params.haircutVaultId = feeVaultId;
        vm.expectRevert(_wrongKind(feeVaultId, ConfigurableVaultKind.Fee));
        app.makeOfferConfig(params);
        bytes32 missing = OnReIds._configurableVaultId(ConfigurableVaultKind.Haircut, 99);
        params.haircutVaultId = missing;
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missing));
        app.makeOfferConfig(params);

        // A Prop AMM sell with a destination keeps nothing back.
        params.haircutVaultId = haircutVaultId;
        params.destinationVaultId = liquidityVaultId;
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, offerId));
        app.makeOfferConfig(params);

        // Nor does a NAV sell.
        params.destinationVaultId = bytes32(0);
        params.quoterId = navQuoterId;
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, offerId));
        app.makeOfferConfig(params);

        // Nor does a buy, whatever its quoter.
        bytes32 buyId = OnReIds._offerConfigId(address(usd), address(managedToken), 40);
        MakeOfferConfigParams memory buy = _params(address(usd), address(managedToken), 40, navQuoterId);
        buy.haircutVaultId = haircutVaultId;
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, buyId));
        app.makeOfferConfig(buy);
        buy.quoterId = propAmmId;
        buy.destinationVaultId = liquidityVaultId;
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, buyId));
        app.makeOfferConfig(buy);

        // The creation event carries the Haircut vault, and the offer stores it.
        params.quoterId = propAmmId;
        vm.expectEmit(address(app));
        emit OfferConfigCreated(
            offerId,
            address(managedToken),
            address(usd),
            OfferAccess.Permissionless,
            OfferDirection.ManagedToAsset,
            propAmmId,
            feeConfigId,
            proceedsVaultId,
            liquidityVaultId,
            bytes32(0),
            haircutVaultId
        );
        app.makeOfferConfig(params);
        assertEq(app.getOfferConfig(offerId).haircutVaultId, haircutVaultId);
        assertEq(bytes32(uint256(vm.load(address(app), bytes32(_offerSlot(offerId) + 9)))), haircutVaultId);
    }

    function test_ReferenceUpdatesKeepTheHaircutRule() public {
        bytes32 navSellId = _sellOffer(31, OfferExecution.Instant, navQuoterId, bytes32(0), bytes32(0));
        bytes32 destination = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 5, vaultDestination, 0);

        // Moving a NAV sell to the Prop AMM needs a Haircut vault, unless it has a destination.
        vm.expectRevert(abi.encodeWithSelector(HaircutVaultRequiredError.selector, navSellId));
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        vm.expectRevert(_wrongKind(proceedsVaultId, ConfigurableVaultKind.Proceeds));
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), proceedsVaultId
        );
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, destination, bytes32(0)
        );
        // Dropping the destination then needs the Haircut vault in the same call.
        vm.expectRevert(abi.encodeWithSelector(HaircutVaultRequiredError.selector, navSellId));
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );
        assertEq(app.getOfferConfig(navSellId).haircutVaultId, haircutVaultId);

        // A destination, or a move back to NAV, must clear it.
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, navSellId));
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, destination, haircutVaultId
        );
        vm.expectRevert(abi.encodeWithSelector(UnexpectedHaircutVaultError.selector, navSellId));
        app.updateOfferConfigReferences(
            navSellId, navQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), haircutVaultId
        );

        // Changing only the Haircut vault is a change; repeating it is not.
        bytes32 otherHaircut = app.createConfigurableVault(ConfigurableVaultKind.Haircut, 1, vaultDestination, 0);
        vm.recordLogs();
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), otherHaircut
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], OfferConfigReferencesUpdated.selector);
        assertEq(
            logs[0].data,
            abi.encode(propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), otherHaircut)
        );
        vm.expectRevert(NoChangeError.selector);
        app.updateOfferConfigReferences(
            navSellId, propAmmId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), otherHaircut
        );

        app.updateOfferConfigReferences(
            navSellId, navQuoterId, feeConfigId, proceedsVaultId, liquidityVaultId, bytes32(0), bytes32(0)
        );
        assertEq(app.getOfferConfig(navSellId).haircutVaultId, bytes32(0));
    }

    /// @dev Retained tokens are protocol revenue: only the admin withdraws them, to the vault's
    /// configured destination. The vault holds what offers credited to it, per token.
    function test_OnlyTheAdminWithdrawsTheHaircutVault() public {
        managedToken.mint(user, 100e9);
        _sell(sellId, 100e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 50e9);

        bytes memory unauthorized = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
        );
        vm.expectRevert(unauthorized);
        vm.prank(user);
        app.withdrawConfigurableVault(haircutVaultId, address(managedToken), 1e9);
        vm.expectRevert(unauthorized);
        vm.prank(user);
        app.withdrawAllConfigurableVault(haircutVaultId, address(managedToken));
        // The kill-switch admin is not the boss either.
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(admin);
        app.withdrawConfigurableVault(haircutVaultId, address(managedToken), 1e9);

        // It holds no asset: the sell credited the managed token only.
        vm.expectRevert(ZeroBalanceError.selector);
        app.withdrawAllConfigurableVault(haircutVaultId, address(usd));

        app.withdrawConfigurableVault(haircutVaultId, address(managedToken), 10e9);
        assertEq(managedToken.balanceOf(vaultDestination), 10e9);
        assertEq(app.withdrawAllConfigurableVault(haircutVaultId, address(managedToken)), 40e9);
        assertEq(managedToken.balanceOf(vaultDestination), 50e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 0);
        assertEq(managedToken.balanceOf(address(app)), 0);
    }

    function test_HaircutVaultHasNoRefillSettings() public {
        vm.expectRevert(InvalidBasisPointsError.selector);
        app.createConfigurableVault(ConfigurableVaultKind.Haircut, 1, vaultDestination, 1);
        vm.expectRevert(InvalidBasisPointsError.selector);
        app.updateConfigurableVault(haircutVaultId, vaultDestination, 1);
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidConfigurableVaultKindError.selector,
                haircutVaultId,
                uint8(ConfigurableVaultKind.Liquidity),
                uint8(ConfigurableVaultKind.Haircut)
            )
        );
        app.setLiquidityVaultSettings(haircutVaultId, 1, 0);
        ConfigurableVault memory vault = app.getConfigurableVault(haircutVaultId);
        assertEq(uint8(vault.kind), uint8(ConfigurableVaultKind.Haircut));
        assertEq(uint8(ConfigurableVaultKind.Haircut), 4);
        assertEq(haircutVaultId, OnReIds._configurableVaultId(ConfigurableVaultKind.Haircut, 0));
    }

    function test_PreviewMatchesExecution() public {
        managedToken.mint(user, 1_000e9);
        for (uint256 i; i < 3; ++i) {
            uint256 amount = 37e9 + i * 101e9 + i;
            ExecutionAccounting memory preview = app.previewExecution(sellId, amount);
            vm.prank(user);
            managedToken.approve(address(app), amount);
            vm.expectEmit(address(app));
            emit OfferExecuted(
                sellId,
                user,
                OfferAccess.Permissionless,
                preview.grossInputAmount,
                preview.feeAmount,
                preview.netInputAmount,
                preview.amountOut,
                preview.price,
                preview.liquidityRefillAmount,
                preview.proceedsAmount
            );
            vm.prank(user);
            assertEq(app.takeOffer(_takeOfferParams(sellId, amount)), preview.amountOut);
        }
    }

    function test_WorkerFillBurnsOnlyThePaidShare() public {
        bytes32 workerSellId = _sellOffer(31, OfferExecution.Worker, propAmmId, bytes32(0), haircutVaultId);
        managedToken.mint(user, 100e9);
        vm.startPrank(user);
        managedToken.approve(address(app), 100e9);
        bytes32 request = app.createFulfillmentRequest(workerSellId, 1, 100e9);
        vm.stopPrank();
        assertEq(app.previewExecution(workerSellId, 100e9).amountOut, 50e6);

        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(request, 100e9), 50e6);

        assertEq(managedToken.totalSupply(), 50e9);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 50e9);
        assertEq(usd.balanceOf(user), 50e6);
    }

    /// @dev The burn of the paid share runs the supply callback, so BUFFER accrues exactly as for a
    /// sell that burns everything: same accrual, and the baseline follows the smaller burn. Retained
    /// tokens stay in supply and keep accruing.
    function test_BufferAccruesAtThePaidShareBurn() public {
        bytes32 navSellId = _sellOffer(31, OfferExecution.Instant, navQuoterId, bytes32(0), bytes32(0));
        managedToken.mint(user, 100e9);
        managedToken.mint(address(this), 900e9);
        app.initializeBuffer(address(managedToken));
        managedToken.setBufferController(address(app));
        app.setBufferGrossApr(address(managedToken), 100_000);
        vm.warp(block.timestamp + 30 days);

        uint256 snapshot = vm.snapshotState();
        uint256 supplyBefore = managedToken.totalSupply();
        _sell(navSellId, 100e9);
        uint256 fullBurnAccrual = _bufferMinted();
        assertEq(managedToken.totalSupply(), supplyBefore + fullBurnAccrual - 100e9);
        vm.revertToState(snapshot);

        ExecutionAccounting memory preview = app.previewExecution(sellId, 100e9);
        uint256 raw = OnReMath._calculateRedemptionAssetOutAmount(100e9, preview.price, 9, 6);
        uint256 burned = Math.mulDiv(100e9, preview.amountOut, raw, Math.Rounding.Ceil);
        assertLt(burned, 100e9);
        _sell(sellId, 100e9);
        uint256 accrual = _bufferMinted();
        assertGt(accrual, 0);
        assertEq(accrual, fullBurnAccrual);
        assertEq(managedToken.totalSupply(), supplyBefore + accrual - burned);
        assertEq(app.configurableVaultBalance(haircutVaultId, address(managedToken)), 100e9 - burned);
        BufferState memory state = app.getBufferState(address(managedToken));
        assertEq(state.previousSupply, managedToken.totalSupply());
        assertEq(state.lastAccrualTimestamp, block.timestamp);
    }

    function _bufferMinted() private view returns (uint256) {
        BufferState memory state = app.getBufferState(address(managedToken));
        return app.configurableVaultBalance(state.reserveVaultId, address(managedToken))
            + app.configurableVaultBalance(state.managementFeeVaultId, address(managedToken))
            + app.configurableVaultBalance(state.performanceFeeVaultId, address(managedToken));
    }

    function _sellOffer(
        uint64 instanceId,
        OfferExecution execution,
        bytes32 quoterId,
        bytes32 destinationVaultId,
        bytes32 haircutVault
    ) private returns (bytes32) {
        MakeOfferConfigParams memory params = _params(address(managedToken), address(usd), instanceId, quoterId);
        params.execution = execution;
        params.sourceVaultId = liquidityVaultId;
        params.destinationVaultId = destinationVaultId;
        params.haircutVaultId = haircutVault;
        return app.makeOfferConfig(params);
    }

    function _params(address tokenIn, address tokenOut, uint64 instanceId, bytes32 quoterId)
        private
        view
        returns (MakeOfferConfigParams memory)
    {
        return MakeOfferConfigParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            instanceId: instanceId,
            access: OfferAccess.Permissionless,
            execution: OfferExecution.Instant,
            quoterId: quoterId,
            feeConfigId: feeConfigId,
            proceedsVaultId: proceedsVaultId,
            sourceVaultId: bytes32(0),
            destinationVaultId: bytes32(0),
            haircutVaultId: bytes32(0),
            pricerId: bytes32(0)
        });
    }

    function _sell(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        vm.startPrank(user);
        managedToken.approve(address(app), amount);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
        vm.stopPrank();
    }

    function _wrongKind(bytes32 vaultId, ConfigurableVaultKind actual) private pure returns (bytes memory) {
        return abi.encodeWithSelector(
            InvalidConfigurableVaultKindError.selector, vaultId, uint8(ConfigurableVaultKind.Haircut), uint8(actual)
        );
    }

    function _offerSlot(bytes32 offerId) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(offerId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX)));
    }
}
