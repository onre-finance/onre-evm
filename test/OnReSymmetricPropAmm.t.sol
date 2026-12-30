// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A Prop AMM prices buys on its curve too, as on Solana: against the asset balance of the
/// buy's destination vault, with buy pressure and buy cadence of its own.
/// @dev Most tests trade a 6-decimal managed token at a NAV of 1 against 6-decimal USD, so a buy's
/// NAV output equals its net input and the Solana vectors, which pass the same value for both,
/// apply unchanged. Expected values come from `onre-sol` (`execution/prop_amm.rs` tests) or from a
/// reference of its `quote` and `record`.
contract OnReSymmetricPropAmmTest is OnReAppTestBase {
    /// @dev `propAmmStates` is the thirteenth member of `LibOnReStorage.AppStorage`, `offerConfigs` the seventh.
    uint256 private constant PROP_AMM_STATES_MEMBER_INDEX = 12;
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;

    ManagedToken private m6;
    bytes32 private sellVaultId;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        m6 = _deployManagedTokenThroughDiamond(6);
        _createUsdPricer(address(m6), 1e9);
        // A second Liquidity vault, so sells can pay from custody the buys do not price against.
        sellVaultId = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 1, vaultDestination, 0);
    }

    // ---------------------------------------------------------------------------------------------
    // Curve

    /// @dev Solana `curve_matches_reference_golden_vectors`, quoted as buys and as sells.
    function test_BuyCurveMatchesSolanaGoldenVectors() public {
        PropAmmConfig memory config = _config(100, 25_000, 2, 0, 1, 700);
        bytes32 quoterId = _propAmm(1, address(usd), address(m6), config);
        bytes32 buyId = _buyOffer(address(usd), address(m6), 1, quoterId, liquidityVaultId);
        bytes32 sellId = _sellOffer(address(m6), address(usd), 1, quoterId, liquidityVaultId);
        _depositUsd(liquidityVaultId, 10_000_000);

        uint256[4] memory raw = [uint256(100_000), 5_000_000, 5_000_000, 5_000_000];
        uint32[4] memory exponent = [uint32(25_000), 25_000, 10_000, 20_000];
        uint256[4] memory expected = [uint256(99_999), 4_938_128, 4_825_000, 4_912_500];
        for (uint256 i; i < raw.length; ++i) {
            if (config.curveExponentScaled != exponent[i]) {
                config.curveExponentScaled = exponent[i];
                app.configurePropAmm(quoterId, address(usd), address(m6), config);
            }
            assertEq(app.previewExecution(buyId, raw[i]).amountOut, expected[i], "buy");
            assertEq(app.previewExecution(sellId, raw[i]).amountOut, expected[i], "sell");
        }
    }

    /// @dev Solana `both_directions_have_identical_factors_and_epoch_behavior`: a buy against
    /// mirrored state quotes exactly what a sell does, inside the epoch, after its scheduled end
    /// while the previous net decays, and once history has expired; recording the opposite
    /// direction rolls both alike.
    function test_BuyAndSellAreMirrorImagesAcrossEpochs() public {
        (bytes32 sellQuoterId, bytes32 sellId, bytes32 reliefBuyId) = _solanaFixture(2);
        (bytes32 buyQuoterId, bytes32 reliefSellId, bytes32 buyId) = _solanaFixture(3);
        _depositUsd(liquidityVaultId, 1_000);
        _seed(sellQuoterId, 100, 0, 20, 0, 100, 2, 0);
        _seed(buyQuoterId, 0, 100, 0, 20, 100, 0, 2);

        uint256[7] memory times = [uint256(100), 199, 200, 250, 299, 300, 450];
        uint256[7] memory expected = [uint256(43), 44, 49, 49, 49, 49, 49];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            assertEq(app.previewExecution(sellId, 50).amountOut, expected[i], "sell");
            assertEq(app.previewExecution(buyId, 50).amountOut, expected[i], "buy");
        }

        vm.warp(200);
        _buy(reliefBuyId, 1_000);
        _sell(reliefSellId, address(m6), 1_000);
        PropAmmState memory sellSide = app.getPropAmmState(sellQuoterId);
        PropAmmState memory buySide = app.getPropAmmState(buyQuoterId);
        assertEq(sellSide.previousNetSellValueStable, 100);
        assertEq(buySide.previousNetBuyValueStable, 100);
        assertEq(sellSide.previousNetBuyValueStable, 0);
        assertEq(buySide.previousNetSellValueStable, 0);
        assertEq(sellSide.currentBuyTradeCount, 1);
        assertEq(buySide.currentSellTradeCount, 1);
        assertEq(sellSide.currentSellTradeCount, 0);
        assertEq(buySide.currentBuyTradeCount, 0);
        assertEq(sellSide.epochStart, 200);
        assertEq(buySide.epochStart, 200);
        _topUpUsd(liquidityVaultId, 1_000);
        assertEq(app.previewExecution(sellId, 50).amountOut, 49);
        assertEq(app.previewExecution(buyId, 50).amountOut, 49);
    }

    /// @dev Five buys against a 10 USD destination: each pays less than NAV and less than the one
    /// before as buy pressure and buy cadence grow; a sell then relieves the buy pressure.
    function test_BuyCurveFallsBelowNavAsBuyPressureGrows() public {
        bytes32 quoterId = _propAmm(4, address(usd), address(m6), _config(86_400, 20_000, 4, 20_000, 20_000, 3_000));
        bytes32 buyId = _buyOffer(address(usd), address(m6), 4, quoterId, liquidityVaultId);
        bytes32 sellId = _sellOffer(address(m6), address(usd), 4, quoterId, sellVaultId);
        _depositUsd(liquidityVaultId, 10_000_000);
        _depositUsd(sellVaultId, 10_000_000);

        uint256[4] memory expected = [uint256(995_679), 905_723, 798_742, 681_415];
        for (uint256 i; i < expected.length; ++i) {
            uint256 preview = app.previewExecution(buyId, 1_000_000).amountOut;
            assertEq(preview, expected[i]);
            assertLt(preview, 1_000_000, "not below NAV");
            if (i < 3) assertEq(_buy(buyId, 1_000_000), preview, "preview and execution differ");
        }
        PropAmmState memory state = app.getPropAmmState(quoterId);
        assertEq(state.currentBuyValueStable, 3_000_000);
        assertEq(state.currentBuyTradeCount, 3);
        assertEq(state.currentSellTradeCount, 0);

        // A sell nets against the buys: 2 USD of sells leave a net buy of 1 USD. Buy cadence stays.
        assertEq(_sell(sellId, address(m6), 2_000_000), 1_952_959);
        state = app.getPropAmmState(quoterId);
        assertEq(state.currentSellValueStable, 2_000_000);
        assertEq(state.currentBuyTradeCount, 3);
        assertEq(state.currentSellTradeCount, 1);
        assertEq(app.previewExecution(buyId, 1_000_000).amountOut, 717_171);
        // Buys paid out of the destination nothing: it still holds the 10 USD the curve prices against.
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 10_000_000);
    }

    /// @dev Solana `buy_relief_preserves_cadence_and_cannot_erase_this_sell`, and its mirror image:
    /// opposite volume relieves pressure but never the trade's own cadence count or its own value.
    function test_OppositeVolumeRelievesPressureButKeepsCadence() public {
        (bytes32 sellQuoterId, bytes32 sellId, bytes32 reliefBuyId) = _solanaFixture(2);
        (bytes32 buyQuoterId, bytes32 reliefSellId, bytes32 buyId) = _solanaFixture(3);
        _depositUsd(liquidityVaultId, 1_000);
        _seed(sellQuoterId, 100, 0, 20, 0, 100, 2, 0);
        _seed(buyQuoterId, 0, 100, 0, 20, 100, 0, 2);
        vm.warp(100);

        assertEq(app.previewExecution(sellId, 50).amountOut, 43);
        _buy(reliefBuyId, 1_000);
        assertEq(app.getPropAmmState(sellQuoterId).currentSellTradeCount, 2);
        assertEq(app.getPropAmmState(sellQuoterId).currentBuyTradeCount, 1);
        assertEq(app.previewExecution(sellId, 50).amountOut, 44);

        assertEq(app.previewExecution(buyId, 50).amountOut, 43);
        _sell(reliefSellId, address(m6), 1_000);
        _topUpUsd(liquidityVaultId, 1_000);
        assertEq(app.getPropAmmState(buyQuoterId).currentBuyTradeCount, 2);
        assertEq(app.getPropAmmState(buyQuoterId).currentSellTradeCount, 1);
        assertEq(app.previewExecution(buyId, 50).amountOut, 44);

        // However much was relieved, a trade larger than the vault still fails in both directions.
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 1_000, 1_001)
        );
        app.previewExecution(sellId, 1_001);
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 1_000, 1_001)
        );
        app.previewExecution(buyId, 1_001);
    }

    // ---------------------------------------------------------------------------------------------
    // Liquidity

    function test_BuyAboveTheDestinationBalanceReverts() public {
        // A wall near the balance, so a buy of nearly the whole balance still pays something.
        bytes32 quoterId = _propAmm(5, address(usd), address(m6), _config(86_400, 20_000, 20, 0, 1, 700));
        bytes32 buyId = _buyOffer(address(usd), address(m6), 5, quoterId, liquidityVaultId);

        // An empty destination prices nothing.
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 0, 1)
        );
        app.previewExecution(buyId, 1);

        _depositUsd(liquidityVaultId, 1_000_000);
        bytes memory aboveBalance = abi.encodeWithSelector(
            InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 1_000_000, 1_000_001
        );
        vm.expectRevert(aboveBalance);
        app.previewExecution(buyId, 1_000_001);
        _fundAndApproveUsd(user, 1_000_001);
        vm.prank(user);
        vm.expectRevert(aboveBalance);
        app.takeOffer(_takeOfferParams(buyId, 1_000_001));
        assertEq(app.getPropAmmState(quoterId).currentBuyTradeCount, 0);

        // The check applies to the net input: a 1% fee brings the same gross input within the balance.
        app.updateFeeConfig(feeConfigId, 100, 0, feeVaultId);
        assertGt(app.previewExecution(buyId, 1_000_001).amountOut, 0);
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        assertGt(app.previewExecution(buyId, 1_000_000).amountOut, 0);

        // A curve target of zero TVL leaves no wall: no m6 circulates yet.
        app.setLiquidityVaultSettings(liquidityVaultId, 0, 100);
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 0, 1_000_000)
        );
        app.previewExecution(buyId, 1_000_000);
    }

    /// @dev The curve target is converted from the managed token's TVL into the asset's decimals in
    /// both directions. 1,000 managed tokens at NAV 2 are a 2,000 USD TVL; a 1% hard-wall target is
    /// 20 asset tokens, well below the 1,000 the vault holds. A 10-token buy and a 5-token sell then
    /// both run at 50% utilization, a 7.5% curve haircut with peg 30% and exponent 2.
    function test_HardWallTargetUsesTheAssetDecimalsInBothDirections() public {
        uint8[3] memory assetDecimals = [uint8(8), 18, 12];
        uint8[3] memory managedDecimals = [uint8(12), 9, 18];
        for (uint256 i; i < assetDecimals.length; ++i) {
            uint8 a = assetDecimals[i];
            uint8 m = managedDecimals[i];
            MockAssetToken asset = new MockAssetToken(a);
            ManagedToken managed = _deployManagedTokenThroughDiamond(m);
            _createUsdPricer(address(managed), 2e9);
            managed.mint(address(this), 1_000 * 10 ** m);
            bytes32 vaultId =
                app.createConfigurableVault(ConfigurableVaultKind.Liquidity, uint64(10 + i), vaultDestination, 0);
            app.setLiquidityVaultSettings(vaultId, 0, 100);
            asset.mint(address(this), 1_000 * 10 ** a);
            asset.approve(address(app), 1_000 * 10 ** a);
            app.depositConfigurableVault(vaultId, address(asset), 1_000 * 10 ** a);

            bytes32 quoterId = _propAmm(
                uint64(10 + i), address(asset), address(managed), _config(86_400, 20_000, 1, 0, 20_000, 3_000)
            );
            bytes32 buyId = _buyOffer(address(asset), address(managed), 1, quoterId, vaultId);
            bytes32 sellId = _sellOffer(address(managed), address(asset), 1, quoterId, vaultId);

            // NAV outputs: 5 managed tokens for the buy, 10 asset tokens for the sell.
            assertEq(app.previewExecution(buyId, 10 * 10 ** a).amountOut, 4_625 * 10 ** (m - 3), "buy");
            assertEq(app.previewExecution(sellId, 5 * 10 ** m).amountOut, 9_250 * 10 ** (a - 3), "sell");

            // Without the target the wall is the dynamic one near the whole balance: almost NAV.
            app.setLiquidityVaultSettings(vaultId, 0, 0);
            assertGt(app.previewExecution(buyId, 10 * 10 ** a).amountOut, 4_990 * 10 ** (m - 3));
            assertGt(app.previewExecution(sellId, 5 * 10 ** m).amountOut, 9_980 * 10 ** (a - 3));
        }
    }

    /// @dev Solana `curve_buy_prices_before_refill_and_records_full_net_input`: the curve prices against
    /// the destination balance before the buy's refill, the refill still tops the vault up to its
    /// target, and pressure records the whole net input, refill included. 20 m6 at NAV 1 make a
    /// 20 USD TVL, so a 50% refill target is 10 USD; the vault holds 9 USD.
    function test_BuyPricesBeforeItsRefillAndRecordsTheFullNetInput() public {
        bytes32 quoterId = _propAmm(6, address(usd), address(m6), _config(86_400, 20_000, 20, 10_000, 20_000, 700));
        bytes32 refillVaultId = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 2, vaultDestination, 5_000);
        app.setLiquidityVaultSettings(refillVaultId, 10_000, 0);
        bytes32 buyId = _buyOffer(address(usd), address(m6), 6, quoterId, refillVaultId);
        m6.mint(address(this), 20_000_000);
        _depositUsd(refillVaultId, 9_000_000);
        app.updateFeeConfig(feeConfigId, 100, 0, feeVaultId);

        // 2 USD less the 1% fee: 1.98 USD priced against 9 USD, 1 USD of it refilling the vault.
        assertEq(app.previewExecution(buyId, 2_000_000).amountOut, 1_966_089);
        vm.recordLogs();
        assertEq(_buy(buyId, 2_000_000), 1_966_089);
        (uint256 refill, uint256 proceeds) = _executedRouting(vm.getRecordedLogs());
        assertEq(refill, 1_000_000);
        assertEq(proceeds, 980_000);
        assertEq(app.configurableVaultBalance(refillVaultId, address(usd)), 10_000_000);
        PropAmmState memory state = app.getPropAmmState(quoterId);
        assertEq(state.currentBuyValueStable, 1_980_000);
        assertEq(state.currentBuyTradeCount, 1);

        // The next buy prices against the refilled 10 USD; the mint raised TVL and so the target.
        assertEq(app.previewExecution(buyId, 2_000_000).amountOut, 1_953_111);
        vm.recordLogs();
        assertEq(_buy(buyId, 2_000_000), 1_953_111);
        (refill,) = _executedRouting(vm.getRecordedLogs());
        assertEq(refill, 983_044);
    }

    // ---------------------------------------------------------------------------------------------
    // Epochs

    /// @dev Buy and sell nets are carried and decayed separately; counters reset at each roll.
    function test_BuyAndSellNetsAndCountersRollSeparately() public {
        vm.warp(1_000);
        bytes32 quoterId = _propAmm(7, address(usd), address(m6), _config(100, 20_000, 4, 20_000, 20_000, 3_000));
        bytes32 buyId = _buyOffer(address(usd), address(m6), 7, quoterId, liquidityVaultId);
        bytes32 sellId = _sellOffer(address(m6), address(usd), 7, quoterId, sellVaultId);
        _depositUsd(liquidityVaultId, 100_000_000);
        _depositUsd(sellVaultId, 100_000_000);

        _buy(buyId, 3_000_000);
        _sell(sellId, address(m6), 1_000_000);
        _buy(buyId, 500_000);
        _assertState(quoterId, 1_000_000, 3_500_000, 0, 0, 1_000, 1, 2);

        // The scheduled end carries each direction's net: 2.5 USD of net buys, no net sells.
        vm.warp(1_100);
        _buy(buyId, 100_000);
        _assertState(quoterId, 0, 100_000, 0, 2_500_000, 1_100, 0, 1);
        vm.warp(1_150);
        _topUpUsd(sellVaultId, 100_000_000);
        assertEq(app.previewExecution(buyId, 1_000_000).amountOut, 986_993);
        assertEq(app.previewExecution(sellId, 1_000_000).amountOut, 999_968);

        // A late trade keeps the boundary: the epoch that started at 1,100 rolls to 1,200.
        vm.warp(1_250);
        _sell(sellId, address(m6), 4_000_000);
        _assertState(quoterId, 4_000_000, 0, 0, 100_000, 1_200, 1, 0);
        assertEq(app.previewExecution(buyId, 1_000_000).amountOut, 999_968);
        vm.warp(1_350);
        _topUpUsd(sellVaultId, 100_000_000);
        assertEq(app.previewExecution(sellId, 1_000_000).amountOut, 999_966);

        // Two or more epochs later all history has expired in both directions.
        vm.warp(1_500);
        _buy(buyId, 200_000);
        _assertState(quoterId, 0, 200_000, 0, 0, 1_500, 0, 1);
    }

    // ---------------------------------------------------------------------------------------------
    // Configuration

    function test_PropAmmBuyNeedsADestination() public {
        bytes32 quoterId = _propAmm(8, address(usd), address(m6), _basePropAmmTestConfig());
        bytes32 expectedId = OnReIds._offerConfigId(address(usd), address(m6), 8);
        MakeOfferConfigParams memory params = _params(address(usd), address(m6), 8, quoterId, bytes32(0), bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, expectedId));
        app.makeOfferConfig(params);
        // A source does not stand in for it: the curve prices against the asset the buy brings in.
        params.sourceVaultId = liquidityVaultId;
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, expectedId));
        app.makeOfferConfig(params);

        bytes32 buyId = _buyOffer(address(usd), address(m6), 8, quoterId, liquidityVaultId);
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, buyId));
        app.updateOfferConfigReferences(
            buyId, quoterId, feeConfigId, proceedsVaultId, bytes32(0), bytes32(0), bytes32(0)
        );
        // Another destination is accepted.
        app.updateOfferConfigReferences(
            buyId, quoterId, feeConfigId, proceedsVaultId, bytes32(0), sellVaultId, bytes32(0)
        );

        // A NAV buy needs none, but cannot move to the Prop AMM without one; a link needs none.
        bytes32 navBuyId = _buyOffer(address(usd), address(m6), 9, navQuoterId, bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, navBuyId));
        app.updateOfferConfigReferences(
            navBuyId, quoterId, feeConfigId, proceedsVaultId, bytes32(0), bytes32(0), bytes32(0)
        );
        app.setOfferPressureQuoter(navBuyId, quoterId);
        assertEq(app.getOfferConfig(navBuyId).pressureQuoterId, quoterId);
    }

    /// @dev A Prop AMM buy stored before buys were priced on the curve has no destination. It keeps
    /// its NAV quote and records exactly what a NAV buy linked to its quoter records, until the
    /// admin gives it a destination. It cannot be created that way any more, so the test clears the
    /// field in storage.
    function test_LegacyPropAmmBuyWithoutDestinationKeepsItsNavQuote() public {
        bytes32 quoterId = _propAmm(9, address(usd), address(m6), _basePropAmmTestConfig());
        bytes32 legacyBuyId = _buyOffer(address(usd), address(m6), 10, quoterId, liquidityVaultId);
        bytes32 sellId = _sellOffer(address(m6), address(usd), 10, quoterId, liquidityVaultId);
        _clearDestination(legacyBuyId);
        assertEq(app.getOfferConfig(legacyBuyId).destinationVaultId, bytes32(0));
        _depositUsd(liquidityVaultId, 10_000_000);
        _sell(sellId, address(m6), 1_000_000);
        uint256 pressuredSell = app.previewExecution(sellId, 1_000_000).amountOut;

        // A linked NAV buy is what the legacy buy must match.
        bytes32 navBuyId = _buyOffer(address(usd), address(m6), 11, navQuoterId, bytes32(0));
        app.setOfferPressureQuoter(navBuyId, quoterId);
        uint256 snapshot = vm.snapshotState();
        assertEq(_buy(navBuyId, 800_000), 800_000);
        PropAmmState memory linked = app.getPropAmmState(quoterId);
        uint256 linkedSell = app.previewExecution(sellId, 1_000_000).amountOut;
        vm.revertToState(snapshot);

        // NAV whatever the size: no destination balance or buy pressure applies.
        assertEq(app.previewExecution(legacyBuyId, 800_000).amountOut, 800_000);
        assertEq(app.previewExecution(legacyBuyId, 50_000_000).amountOut, 50_000_000);
        assertEq(_buy(legacyBuyId, 800_000), 800_000);
        PropAmmState memory legacy = app.getPropAmmState(quoterId);
        assertEq(keccak256(abi.encode(legacy)), keccak256(abi.encode(linked)));
        assertEq(legacy.currentBuyValueStable, 800_000);
        assertEq(legacy.currentBuyTradeCount, 1);
        assertEq(legacy.currentSellTradeCount, 1);
        // It still relieves sell pressure, as it did before.
        uint256 relievedSell = app.previewExecution(sellId, 1_000_000).amountOut;
        assertEq(relievedSell, linkedSell);
        assertGt(relievedSell, pressuredSell);

        // Any reference update must name a destination; once it has one, the buy is on the curve.
        bytes32 otherProceedsVaultId =
            app.createConfigurableVault(ConfigurableVaultKind.Proceeds, 1, vaultDestination, 0);
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, legacyBuyId));
        app.updateOfferConfigReferences(
            legacyBuyId, quoterId, feeConfigId, otherProceedsVaultId, bytes32(0), bytes32(0), bytes32(0)
        );
        app.updateOfferConfigReferences(
            legacyBuyId, quoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        assertLt(app.previewExecution(legacyBuyId, 800_000).amountOut, 800_000);
    }

    // ---------------------------------------------------------------------------------------------
    // Linked NAV offers

    /// @dev NAV offers linked to the tracker trade at NAV in both directions, and their volume moves
    /// the pressure the curve-priced offers see: each direction raises its own and relieves the other.
    function test_LinkedNavOffersFeedBothDirectionsWithoutTheCurve() public {
        bytes32 quoterId = _propAmm(12, address(usd), address(m6), _config(86_400, 20_000, 20, 10_000, 20_000, 700));
        bytes32 propBuyId = _buyOffer(address(usd), address(m6), 12, quoterId, liquidityVaultId);
        bytes32 propSellId = _sellOffer(address(m6), address(usd), 12, quoterId, liquidityVaultId);
        bytes32 navBuyId = _buyOffer(address(usd), address(m6), 13, navQuoterId, bytes32(0));
        bytes32 navSellId = _sellOffer(address(m6), address(usd), 13, navQuoterId, sellVaultId);
        app.setOfferPressureQuoter(navBuyId, quoterId);
        app.setOfferPressureQuoter(navSellId, quoterId);
        _depositUsd(liquidityVaultId, 10_000_000);
        _depositUsd(sellVaultId, 10_000_000);
        uint256 buyQuote = app.previewExecution(propBuyId, 1_000_000).amountOut;
        uint256 sellQuote = app.previewExecution(propSellId, 1_000_000).amountOut;

        // A linked NAV sell: priced at NAV, adds sell pressure, leaves buy pressure alone.
        assertEq(_sell(navSellId, address(m6), 3_000_000), 3_000_000);
        _assertCounts(quoterId, 3_000_000, 0, 1, 0);
        assertLt(app.previewExecution(propSellId, 1_000_000).amountOut, sellQuote);
        assertEq(app.previewExecution(propBuyId, 1_000_000).amountOut, buyQuote);
        sellQuote = app.previewExecution(propSellId, 1_000_000).amountOut;

        // A linked NAV buy: priced at NAV, relieves the sells and counts toward buy cadence, which
        // raises the buy haircut although the net is still on the sell side.
        assertEq(_buy(navBuyId, 2_000_000), 2_000_000);
        _assertCounts(quoterId, 3_000_000, 2_000_000, 1, 1);
        assertGt(app.previewExecution(propSellId, 1_000_000).amountOut, sellQuote);
        assertLt(app.previewExecution(propBuyId, 1_000_000).amountOut, buyQuote);
        buyQuote = app.previewExecution(propBuyId, 1_000_000).amountOut;

        // Net buys now: the buy pressure rises further, and a NAV sell relieves it.
        assertEq(_buy(navBuyId, 3_000_000), 3_000_000);
        assertLt(app.previewExecution(propBuyId, 1_000_000).amountOut, buyQuote);
        buyQuote = app.previewExecution(propBuyId, 1_000_000).amountOut;
        _sell(navSellId, address(m6), 1_000_000);
        // The sell also counts toward sell cadence, which does not touch the buy haircut.
        assertGt(app.previewExecution(propBuyId, 1_000_000).amountOut, buyQuote);
        // A linked NAV buy is never priced against the destination: it has none, and NAV is paid
        // whatever the pressure.
        assertEq(app.previewExecution(navBuyId, 50_000_000).amountOut, 50_000_000);
    }

    // ---------------------------------------------------------------------------------------------
    // Preview and execution

    function test_PreviewEqualsExecutionForInstantAndWorkerBuys() public {
        bytes32 quoterId = _propAmm(14, address(usd), address(m6), _basePropAmmTestConfig());
        bytes32 buyId = _buyOffer(address(usd), address(m6), 14, quoterId, liquidityVaultId);
        MakeOfferConfigParams memory params =
            _params(address(usd), address(m6), 15, quoterId, bytes32(0), liquidityVaultId);
        params.execution = OfferExecution.Worker;
        bytes32 workerBuyId = app.makeOfferConfig(params);
        _depositUsd(liquidityVaultId, 20_000_000);
        app.updateFeeConfig(feeConfigId, 30, 0, feeVaultId);

        uint256[4] memory amounts = [uint256(1), 250_000, 3_000_000, 9_000_000];
        for (uint256 i; i < amounts.length; ++i) {
            // A single base unit pays its whole input as fee; it cannot trade.
            if (amounts[i] == 1) {
                vm.expectRevert(InvalidAmountError.selector);
                app.previewExecution(buyId, amounts[i]);
                continue;
            }
            uint256 preview = app.previewExecution(buyId, amounts[i]).amountOut;
            assertLt(preview, amounts[i]);
            assertEq(_buy(buyId, amounts[i]), preview);
        }

        // Escrowed input is not destination liquidity; each fill prices at the time it executes.
        _fundAndApproveUsd(user, 6_000_000);
        vm.prank(user);
        bytes32 requestId = app.createFulfillmentRequest(workerBuyId, 1, 6_000_000);
        uint256 firstPreview = app.previewExecution(workerBuyId, 2_000_000).amountOut;
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestId, 2_000_000), firstPreview);
        uint256 secondPreview = app.previewExecution(workerBuyId, 4_000_000).amountOut;
        vm.prank(worker);
        assertEq(app.fulfillWorkerRequest(requestId, 4_000_000), secondPreview);
        assertEq(app.getPropAmmState(quoterId).currentBuyTradeCount, 5);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers

    /// @dev The Solana test fixture (`prop_amm.rs` `state()`): a quoter with its own sell and buy
    /// offers on m6, both against the shared Liquidity vault.
    function _solanaFixture(uint64 instanceId) private returns (bytes32 quoterId, bytes32 sellId, bytes32 buyId) {
        quoterId = _propAmm(instanceId, address(usd), address(m6), _config(100, 20_000, 2, 10_000, 20_000, 700));
        sellId = _sellOffer(address(m6), address(usd), instanceId, quoterId, liquidityVaultId);
        buyId = _buyOffer(address(usd), address(m6), instanceId, quoterId, liquidityVaultId);
    }

    function _config(
        uint64 epochDurationSeconds,
        uint32 curveExponentScaled,
        uint32 cadenceThreshold,
        uint32 cadenceWaveScaled,
        uint32 wallSensitivityScaled,
        uint16 curvePegHaircutBps
    ) private pure returns (PropAmmConfig memory) {
        return PropAmmConfig({
            epochDurationSeconds: epochDurationSeconds,
            curveExponentScaled: curveExponentScaled,
            cadenceThreshold: cadenceThreshold,
            cadenceWaveScaled: cadenceWaveScaled,
            wallSensitivityScaled: wallSensitivityScaled,
            curvePegHaircutBps: curvePegHaircutBps
        });
    }

    function _propAmm(uint64 instanceId, address asset, address managed, PropAmmConfig memory config)
        private
        returns (bytes32 quoterId)
    {
        quoterId = app.createQuoter(QuoterKind.PropAmm, instanceId);
        app.configurePropAmm(quoterId, asset, managed, config);
    }

    function _createUsdPricer(address managed, uint64 price) private returns (bytes32 id) {
        id = app.createPricer(managed, PricingDenomination.Usd);
        app.addPricingVector(
            id,
            PricingVector({
                startTime: uint64(block.timestamp),
                baseTime: uint64(block.timestamp),
                basePrice: price,
                apr: 0,
                priceFixDuration: 1 days
            })
        );
        _approvePermissionlessSettlementToken(managed);
    }

    function _params(
        address tokenIn,
        address tokenOut,
        uint64 instanceId,
        bytes32 quoterId,
        bytes32 sourceVaultId,
        bytes32 destinationVaultId
    ) private view returns (MakeOfferConfigParams memory) {
        return MakeOfferConfigParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            instanceId: instanceId,
            access: OfferAccess.Permissionless,
            execution: OfferExecution.Instant,
            quoterId: quoterId,
            feeConfigId: feeConfigId,
            proceedsVaultId: proceedsVaultId,
            sourceVaultId: sourceVaultId,
            destinationVaultId: destinationVaultId,
            haircutVaultId: bytes32(0),
            pricerId: bytes32(0)
        });
    }

    function _buyOffer(address asset, address managed, uint64 instanceId, bytes32 quoterId, bytes32 destinationVaultId)
        private
        returns (bytes32)
    {
        return app.makeOfferConfig(_params(asset, managed, instanceId, quoterId, bytes32(0), destinationVaultId));
    }

    function _sellOffer(address managed, address asset, uint64 instanceId, bytes32 quoterId, bytes32 sourceVaultId)
        private
        returns (bytes32)
    {
        MakeOfferConfigParams memory params = _params(managed, asset, instanceId, quoterId, sourceVaultId, bytes32(0));
        if (_isPropAmmQuoter(quoterId)) params.haircutVaultId = haircutVaultId;
        return app.makeOfferConfig(params);
    }

    function _depositUsd(bytes32 vaultId, uint256 amount) private {
        usd.mint(address(this), amount);
        usd.approve(address(app), amount);
        app.depositConfigurableVault(vaultId, address(usd), amount);
    }

    /// @dev Brings a vault's USD back to `target` after sells paid from it.
    function _topUpUsd(bytes32 vaultId, uint256 target) private {
        uint256 balance = app.configurableVaultBalance(vaultId, address(usd));
        if (balance < target) _depositUsd(vaultId, target - balance);
    }

    function _buy(bytes32 offerId, uint256 amount) private returns (uint256 amountOut) {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
    }

    function _sell(bytes32 offerId, address managed, uint256 amount) private returns (uint256 amountOut) {
        ManagedToken(managed).mint(user, amount);
        vm.startPrank(user);
        IERC20(managed).approve(address(app), amount);
        amountOut = app.takeOffer(_takeOfferParams(offerId, amount));
        vm.stopPrank();
    }

    /// @dev Writes the tracker the way Solana's tests build `PropAmmState`, keeping its pair and config.
    function _seed(
        bytes32 quoterId,
        uint256 sellValue,
        uint256 buyValue,
        uint256 previousNetSell,
        uint256 previousNetBuy,
        uint64 epochStart,
        uint32 sellCount,
        uint32 buyCount
    ) private {
        uint256 base = _stateSlot(quoterId);
        vm.store(address(app), bytes32(base), bytes32(sellValue));
        vm.store(address(app), bytes32(base + 1), bytes32(buyValue));
        vm.store(address(app), bytes32(base + 2), bytes32(previousNetSell));
        PropAmmState memory state = app.getPropAmmState(quoterId);
        vm.store(
            address(app),
            bytes32(base + 4),
            bytes32(uint256(uint160(state.managedToken)) | uint256(epochStart) << 160 | uint256(sellCount) << 224)
        );
        vm.store(
            address(app), bytes32(base + 5), bytes32(uint256(uint160(state.assetToken)) | uint256(buyCount) << 160)
        );
        vm.store(address(app), bytes32(base + 6), bytes32(previousNetBuy));
    }

    function _stateSlot(bytes32 quoterId) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(quoterId, uint256(APP_STORAGE_LOCATION) + PROP_AMM_STATES_MEMBER_INDEX)));
    }

    /// @dev Zeroes `destinationVaultId`, the ninth slot of the stored `OfferConfig`.
    function _clearDestination(bytes32 offerId) private {
        uint256 base =
            uint256(keccak256(abi.encode(offerId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX)));
        vm.store(address(app), bytes32(base + 8), bytes32(0));
    }

    function _assertState(
        bytes32 quoterId,
        uint256 sellValue,
        uint256 buyValue,
        uint256 previousNetSell,
        uint256 previousNetBuy,
        uint64 epochStart,
        uint32 sellCount,
        uint32 buyCount
    ) private view {
        PropAmmState memory state = app.getPropAmmState(quoterId);
        assertEq(state.currentSellValueStable, sellValue, "current sells");
        assertEq(state.currentBuyValueStable, buyValue, "current buys");
        assertEq(state.previousNetSellValueStable, previousNetSell, "previous net sells");
        assertEq(state.previousNetBuyValueStable, previousNetBuy, "previous net buys");
        assertEq(state.epochStart, epochStart, "epoch start");
        assertEq(state.currentSellTradeCount, sellCount, "sell count");
        assertEq(state.currentBuyTradeCount, buyCount, "buy count");
    }

    function _assertCounts(bytes32 quoterId, uint256 sellValue, uint256 buyValue, uint32 sellCount, uint32 buyCount)
        private
        view
    {
        PropAmmState memory state = app.getPropAmmState(quoterId);
        assertEq(state.currentSellValueStable, sellValue, "current sells");
        assertEq(state.currentBuyValueStable, buyValue, "current buys");
        assertEq(state.currentSellTradeCount, sellCount, "sell count");
        assertEq(state.currentBuyTradeCount, buyCount, "buy count");
    }

    /// @dev Refill and proceeds amounts from the single `OfferExecuted` among the logs.
    function _executedRouting(Vm.Log[] memory logs) private pure returns (uint256 refill, uint256 proceeds) {
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != OfferExecuted.selector) continue;
            assertFalse(found);
            found = true;
            (,,,,, refill, proceeds) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        }
        assertTrue(found);
    }
}

contract MockAssetToken is ERC20 {
    uint8 private immutable decimals_;

    constructor(uint8 tokenDecimals) ERC20("Asset", "ASSET") {
        decimals_ = tokenDecimals;
    }

    function decimals() public view override returns (uint8) {
        return decimals_;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }
}
