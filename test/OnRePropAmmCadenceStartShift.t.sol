// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnRePropAmm} from "../src/libraries/LibOnRePropAmm.sol";
import {LibOnRePropAmmMath} from "../src/libraries/LibOnRePropAmmMath.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice The Prop AMM cadence start shift (`cadenceU0MaxScaled`, Solana ONR-65): it charges every
/// part of a split trade a starting cadence haircut, in both directions, and changes nothing at zero.
/// @dev Trades a 6-decimal managed token at a NAV of 1 against 6-decimal USD without fees, so a
/// trade's NAV output equals its input and the Solana vectors apply unchanged in both directions.
contract OnRePropAmmCadenceStartShiftTest is OnReAppTestBase {
    /// @dev `propAmmStates` is the thirteenth member of `LibOnReStorage.AppStorage`.
    uint256 private constant PROP_AMM_STATES_MEMBER_INDEX = 12;
    uint256 private constant EPOCH_START = 1_000;

    ManagedToken private m6;
    bytes32 private quoterId;
    bytes32 private sellId;
    bytes32 private buyId;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        m6 = _deployManagedTokenThroughDiamond(6);
        bytes32 m6PricerId = app.createPricer(address(m6), PricingDenomination.Usd);
        app.addPricingVector(
            m6PricerId,
            PricingVector({
                startTime: uint64(block.timestamp),
                baseTime: uint64(block.timestamp),
                basePrice: 1e9,
                apr: 0,
                priceFixDuration: 1 days
            })
        );
        _approvePermissionlessSettlementToken(address(m6));
        vm.warp(EPOCH_START);
        quoterId = app.createQuoter(QuoterKind.PropAmm, 1);
        _configure(_liveConfig());
        sellId =
            _makeOffer(address(m6), address(usd), OfferFlow.Permissionless, quoterId, feeConfigId, liquidityVaultId);
        buyId = _makeOffer(address(usd), address(m6), OfferFlow.Permissionless, quoterId, feeConfigId, liquidityVaultId);
    }

    // ---------------------------------------------------------------------------------------------
    // Off by default

    /// @dev Expected values were read from `091bd7c`, the commit before the start shift existed: sells
    /// and buys of 1,000 and 50,000 USD against 1,000,000 USD, with volume in both directions.
    function test_ZeroStartShiftQuotesExactlyAsBeforeTheFeature() public {
        _depositLiquidity(1_000_000e6);
        assertEq(app.getPropAmmState(quoterId).cadenceU0MaxScaled, 0);
        _assertQuotes(_liveConfig(), 0, [uint256(999_998_983), 999_999_255, 49_900_132_006, 49_924_938_102]);
        _assertQuotes(_liveConfig(), 7, [uint256(999_779_334), 999_812_422, 49_585_256_631, 49_626_935_542]);
        _assertQuotes(_liveConfig(), 20, [uint256(999_369_527), 999_464_063, 48_815_018_945, 48_934_101_548]);
        _assertQuotes(_liveConfig(), 50, [uint256(999_369_527), 999_464_063, 48_815_018_945, 48_934_101_548]);

        PropAmmConfig memory config = _basePropAmmTestConfig();
        _configure(config);
        _assertQuotes(config, 0, [uint256(999_999_996), 999_999_997, 49_996_301_996, 49_997_460_194]);
        _assertQuotes(config, 7, [uint256(998_896_672), 999_062_110, 47_926_283_155, 48_134_677_709]);
        _assertQuotes(config, 20, [uint256(996_847_636), 997_320_316, 44_075_094_729, 44_670_507_742]);
        _assertQuotes(config, 50, [uint256(996_847_636), 997_320_316, 44_075_094_729, 44_670_507_742]);
    }

    // ---------------------------------------------------------------------------------------------
    // Solana vectors

    /// @dev Expected values come from the `onre-pricing` crate that `onre-sol` pins (`afab159`), driven
    /// by Solana's `quote`, for the same trades and volume as the test above.
    function test_ShiftedQuotesMatchTheSolanaReference() public {
        _depositLiquidity(1_000_000e6);
        PropAmmConfig memory config = _liveConfig();
        app.setPropAmmCadenceU0Max(quoterId, 1);
        _assertQuotes(config, 0, [uint256(999_998_983), 999_999_255, 49_900_132_006, 49_924_938_102]);
        _assertQuotes(config, 7, [uint256(999_772_918), 999_805_988, 49_585_111_605, 49_626_775_533]);
        _assertQuotes(config, 20, [uint256(999_317_171), 999_411_567, 48_813_835_407, 48_932_795_761]);
        app.setPropAmmCadenceU0Max(quoterId, 1_000);
        _assertQuotes(config, 0, [uint256(999_998_983), 999_999_255, 49_900_132_006, 49_924_938_102]);
        _assertQuotes(config, 7, [uint256(994_614_706), 994_635_377, 49_459_988_090, 49_489_761_472]);
        _assertQuotes(config, 20, [uint256(968_430_342), 968_459_995, 47_999_066_315, 48_049_097_813]);
        _assertQuotes(config, 50, [uint256(968_430_342), 968_459_995, 47_999_066_315, 48_049_097_813]);
        app.setPropAmmCadenceU0Max(quoterId, 10_000);
        _assertQuotes(config, 7, [uint256(981_050_669), 981_052_499, 49_022_841_967, 49_026_781_273]);
        _assertQuotes(config, 20, [uint256(933_333_333), 933_333_333, 46_666_666_666, 46_666_666_666]);

        config = _basePropAmmTestConfig();
        _configure(config);
        _assertQuotes(config, 7, [uint256(905_253_349), 905_262_497, 45_114_209_836, 45_133_906_365]);
        _assertQuotes(config, 20, [uint256(666_666_666), 666_666_666, 33_333_333_333, 33_333_333_333]);
        app.setPropAmmCadenceU0Max(quoterId, 1_000);
        _assertQuotes(config, 7, [uint256(973_073_533), 973_176_886, 47_299_940_451, 47_448_807_361]);
        _assertQuotes(config, 20, [uint256(842_151_712), 842_299_979, 39_995_331_576, 40_245_489_067]);
        _assertQuotes(config, 50, [uint256(842_151_712), 842_299_979, 39_995_331_576, 40_245_489_067]);
    }

    /// @dev Pins the rounding of the shifted utilization, which is floored. Expected values come from the
    /// `onre-pricing` crate (`afab159`), at amounts large enough for its last 1e-12 to show in the
    /// output: rounding it up would quote 11,936,834,991,012,927 and 10,285,221,590,926,831 instead.
    function test_ShiftedUtilizationRoundsDownLikeSolana() public {
        _depositLiquidity(1e18);
        _configure(_basePropAmmTestConfig());
        app.setPropAmmCadenceU0Max(quoterId, 1_000);
        uint256 amount = 12_345_678_901_234_567;
        _seed(0, 0, 0, 0, 7, 7);
        assertEq(app.previewExecution(sellId, amount).amountOut, 11_936_834_991_025_273, "sell after 7");
        assertEq(app.previewExecution(buyId, amount).amountOut, 11_936_834_991_025_273, "buy after 7");
        _seed(0, 0, 0, 0, 20, 20);
        assertEq(app.previewExecution(sellId, amount).amountOut, 10_285_221_590_939_176, "sell after 20");
        assertEq(app.previewExecution(buyId, amount).amountOut, 10_285_221_590_939_176, "buy after 20");
    }

    /// @dev Solana `start_shift_ramps_with_the_trade_count`, `invalid_start_shift_config_is_rejected`
    /// (full shift) and `starting_haircut_matches_the_model_table`, at threshold 500 and wave 0.1.
    function test_StartShiftMathMatchesSolanaVectors() public {
        PropAmmCadenceHarness harness = new PropAmmCadenceHarness();
        assertEq(harness.startShift(1_000, 0), 0);
        assertEq(harness.startShift(1_000, 2_000), 20_000_000_000); // 100 of 500 trades
        assertEq(harness.startShift(1_000, 5_000), 50_000_000_000);
        assertEq(harness.startShift(1_000, 10_000), 100_000_000_000);
        assertEq(harness.startShift(10_000, 3_333), 333_300_000_000); // 1 of 3 trades, floored ramp
        assertEq(harness.startShift(0, 10_000), 0);
        assertEq(harness.startShift(10_000, 10_000), 1e12);
        assertEq(harness.shiftedTarget(0, 1_000, 1e12), harness.shiftedTarget(1e12, 1_000, 0));

        uint32[5] memory u0Max = [uint32(1_000), 2_000, 3_000, 5_000, 10_000];
        uint256[3][5] memory expected = [
            [uint256(935_672_514), 4_938_271_604, 15_686_274_509],
            [uint256(1_666_666_666), 7_843_137_254, 22_222_222_222],
            [uint256(2_253_521_126), 9_756_097_560, 25_806_451_612],
            [uint256(3_137_254_901), 12_121_212_121, 29_629_629_629],
            [uint256(4_444_444_444), 14_814_814_814, 33_333_333_333]
        ];
        uint256[3] memory ramps = [uint256(2_000), 5_000, 10_000]; // 100, 250 and 500 of 500 trades
        for (uint256 i; i < u0Max.length; ++i) {
            for (uint256 j; j < ramps.length; ++j) {
                uint256 shift = harness.startShift(u0Max[i], ramps[j]);
                assertEq(harness.shiftedTarget(0, 1_000 * ramps[j] / 10_000, shift), expected[i][j]);
            }
        }
    }

    /// @dev Solana `starting_haircut_matches_the_model_and_ramps_to_the_threshold`,
    /// `each_direction_is_shifted_by_its_own_trade_count` and
    /// `no_start_shift_outside_the_current_epoch`: a trade whose utilization floors to zero pays only
    /// the starting haircut, read here as the missing part of 1e12.
    function test_StartingHaircutRampsPerDirectionInsideTheEpoch() public {
        _depositLiquidity(1e30);
        _configure(_config(100, 20_000, 500, 1_000, 20_000, 700));
        app.setPropAmmCadenceU0Max(quoterId, 1_000);
        // Counts 1 and 499 have no Solana literal (0 here); they only have to lie on a rising ramp.
        uint32[6] memory counts = [uint32(0), 1, 250, 499, 500, 1_000];
        uint256[6] memory expected = [uint256(0), 0, 4_938_271_604, 0, 15_686_274_509, 15_686_274_509];
        uint256 previous;
        for (uint256 i; i < counts.length; ++i) {
            // Only the priced direction's count matters; the other one is idle or busy.
            _seed(0, 0, 0, 0, counts[i], 0);
            uint256 haircut = _startingHaircut(sellId);
            assertEq(_startingHaircut(buyId), 0);
            _seed(0, 0, 0, 0, 500, counts[i]);
            assertEq(_startingHaircut(buyId), haircut);
            assertEq(_startingHaircut(sellId), 15_686_274_509);
            if (expected[i] != 0 || counts[i] == 0) assertEq(haircut, expected[i]);
            if (counts[i] != 0 && counts[i] <= 500) assertGt(haircut, previous);
            previous = haircut;
        }

        _seed(0, 0, 0, 0, 500, 500);
        vm.warp(EPOCH_START + 99);
        assertEq(_startingHaircut(sellId), 15_686_274_509);
        assertEq(_startingHaircut(buyId), 15_686_274_509);
        uint256[3] memory expired = [uint256(100), 150, 350];
        for (uint256 i; i < expired.length; ++i) {
            vm.warp(EPOCH_START + expired[i]);
            assertEq(_startingHaircut(sellId), 0);
            assertEq(_startingHaircut(buyId), 0);
        }

        vm.warp(EPOCH_START);
        app.setPropAmmCadenceU0Max(quoterId, 10_000);
        assertEq(_startingHaircut(sellId), uint256(1e12) / 30); // E(1) * 0.1 / 3
        app.setPropAmmCadenceU0Max(quoterId, 0);
        assertEq(_startingHaircut(sellId), 0);
        assertEq(_startingHaircut(buyId), 0);
    }

    /// @dev Solana LiteSVM golden values of `cadence_u0_max_lowers_a_sell_in_a_busy_epoch_by_the_shifted_quote`
    /// and `cadence_u0_max_lowers_a_buy_in_a_busy_buy_epoch`: 0.198 USD net against 20 USD after 500 trades.
    function test_ExecutedTradesMatchTheSolanaGoldenValues() public {
        _depositLiquidity(20e6);
        _configure(_config(86_400, 25_000, 500, 1_000, 20_000, 700));
        _seed(0, 0, 0, 0, 500, 500);
        uint256 snapshot = vm.snapshotState();
        assertEq(_sell(198_000), 197_502);
        assertTrue(vm.revertToState(snapshot));
        assertEq(_buy(198_000), 197_502);
        assertTrue(vm.revertToState(snapshot));
        app.setPropAmmCadenceU0Max(quoterId, 1_000);
        snapshot = vm.snapshotState();
        assertEq(_sell(198_000), 194_734);
        assertEq(app.getPropAmmState(quoterId).currentSellTradeCount, 501);
        assertTrue(vm.revertToState(snapshot));
        assertEq(_buy(198_000), 194_734);
        assertEq(app.getPropAmmState(quoterId).currentBuyTradeCount, 501);
        assertEq(app.getPropAmmState(quoterId).currentSellTradeCount, 500);
    }

    // ---------------------------------------------------------------------------------------------
    // Split trades

    /// @dev One 50,000 USD trade against ten of 5,000 after a full cadence count, on the live curve with
    /// a 1,000,000 USD vault. Expected values come from the same Solana reference as above. Splitting
    /// gains 923.31 USD on a buy today; the gain shrinks to 336.45 at 0.10 and disappears at 1.0.
    function test_StartShiftClosesTheSplitTradeGap() public {
        _depositLiquidity(1_000_000e6);
        _seed(0, 0, 0, 0, 20, 20);
        _assertSplit(0, 48_941_034_897, 49_864_345_936, 49_861_054_784);
        _assertSplit(1_000, 48_051_958_628, 48_388_406_842, 48_387_379_044);
        _assertSplit(2_000, 47_597_242_737, 47_758_478_451, 47_758_019_673);
        _assertSplit(5_000, 47_002_308_648, 47_033_577_984, 47_033_496_255);
        _assertSplit(10_000, 46_666_666_666, 46_666_666_660, 46_666_666_660);
    }

    // ---------------------------------------------------------------------------------------------
    // Configuration

    /// @dev Solana `boss_sets_prop_amm_cadence_u0_max_within_bounds`.
    function test_AdminSetsTheStartShiftWithinBounds() public {
        _seed(5e6, 3e6, 2e6, 1e6, 4, 6);
        PropAmmState memory expected = app.getPropAmmState(quoterId);
        assertEq(expected.cadenceU0MaxScaled, 0);

        vm.expectRevert(NoChangeError.selector);
        app.setPropAmmCadenceU0Max(quoterId, 0);
        vm.expectRevert(InvalidAmountError.selector);
        app.setPropAmmCadenceU0Max(quoterId, 10_001);
        vm.expectRevert(InvalidAmountError.selector);
        app.setPropAmmCadenceU0Max(quoterId, type(uint32).max);

        uint32[3] memory values = [uint32(1_000), 10_000, 0];
        for (uint256 i; i < values.length; ++i) {
            vm.expectEmit(address(app));
            emit PropAmmCadenceU0MaxSet(quoterId, expected.cadenceU0MaxScaled, values[i]);
            app.setPropAmmCadenceU0Max(quoterId, values[i]);
            // Config, pair and pressure stay.
            expected.cadenceU0MaxScaled = values[i];
            assertEq(keccak256(abi.encode(app.getPropAmmState(quoterId))), keccak256(abi.encode(expected)));
            vm.expectRevert(NoChangeError.selector);
            app.setPropAmmCadenceU0Max(quoterId, values[i]);
        }
    }

    function test_OnlyAdminSetsTheStartShiftOnAConfiguredPropAmm() public {
        address[3] memory others = [user, worker, admin];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, others[i], LibOnReRoles.DEFAULT_ADMIN_ROLE
                )
            );
            vm.prank(others[i]);
            app.setPropAmmCadenceU0Max(quoterId, 1_000);
        }

        bytes32 missingId = keccak256("missing quoter");
        vm.expectRevert(abi.encodeWithSelector(QuoterNotFoundError.selector, missingId));
        app.setPropAmmCadenceU0Max(missingId, 1_000);
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidQuoterKindError.selector, navQuoterId, uint8(QuoterKind.PropAmm), uint8(QuoterKind.Nav)
            )
        );
        app.setPropAmmCadenceU0Max(navQuoterId, 1_000);
        bytes32 unconfiguredId = app.createQuoter(QuoterKind.PropAmm, 2);
        vm.expectRevert(PropAmmConfigurationRequiredError.selector);
        app.setPropAmmCadenceU0Max(unconfiguredId, 1_000);
    }

    /// @dev Solana `start_shift_guard_enforces_wave_and_utilization_limits`.
    function test_StartShiftLimitsForEveryWave() public {
        PropAmmCadenceHarness harness = new PropAmmCadenceHarness();
        uint32[8] memory u0Max = [uint32(0), 1, 100, 5_000, 9_998, 9_999, 10_000, 10_001];
        for (uint256 wave; wave <= 50_000; wave += 1_000) {
            uint256 maximum = wave < 30_000 ? 10_000 : wave == 30_000 ? 9_999 : 0;
            for (uint256 i; i < u0Max.length; ++i) {
                if (u0Max[i] > maximum) vm.expectRevert(InvalidAmountError.selector);
                harness.validate(wave, u0Max[i]);
            }
        }
    }

    /// @dev Solana `cadence_start_shift_limits_apply_in_both_admin_call_orders`.
    function test_StartShiftLimitsApplyInBothCallOrders() public {
        PropAmmConfig memory config = _liveConfig();
        uint32[2] memory highWaves = [uint32(31_000), 50_000];
        uint32[3] memory shifts = [uint32(1), 9_999, 10_000];
        // With the shift off, waves above 3.0 stay valid.
        for (uint256 i; i < highWaves.length; ++i) {
            config.cadenceWaveScaled = highWaves[i];
            _configure(config);
            for (uint256 j; j < shifts.length; ++j) {
                vm.expectRevert(InvalidAmountError.selector);
                app.setPropAmmCadenceU0Max(quoterId, shifts[j]);
            }
        }

        // At wave 3.0 a full shift is a 100% haircut.
        config.cadenceWaveScaled = 30_000;
        _configure(config);
        vm.expectRevert(InvalidAmountError.selector);
        app.setPropAmmCadenceU0Max(quoterId, 10_000);
        app.setPropAmmCadenceU0Max(quoterId, 9_999);
        // Even the smallest stored shift blocks a wave above 3.0.
        app.setPropAmmCadenceU0Max(quoterId, 1);
        for (uint256 i; i < highWaves.length; ++i) {
            config.cadenceWaveScaled = highWaves[i];
            vm.expectRevert(InvalidAmountError.selector);
            _configure(config);
        }

        config.cadenceWaveScaled = 29_000;
        _configure(config);
        app.setPropAmmCadenceU0Max(quoterId, 10_000);
        config.cadenceWaveScaled = 30_000;
        vm.expectRevert(InvalidAmountError.selector);
        _configure(config);
        app.setPropAmmCadenceU0Max(quoterId, 0);
        config.cadenceWaveScaled = 50_000;
        _configure(config);
        PropAmmState memory state = app.getPropAmmState(quoterId);
        assertEq(state.config.cadenceWaveScaled, 50_000);
        assertEq(state.cadenceU0MaxScaled, 0);
    }

    // ---------------------------------------------------------------------------------------------
    // Helpers

    /// @dev The curve of `script/config/ethereum-mainnet-live.json`.
    function _liveConfig() private pure returns (PropAmmConfig memory) {
        return _config(300, 19_000, 20, 2_000, 20_000, 3_650);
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

    /// @dev Quotes at half the epoch after `count` trades in each direction, with net sells of 80,000 USD
    /// and previous nets of 30,000 (sells) and 10,000 (buys). `expected` holds a sell and a buy of
    /// 1,000 USD, then a sell and a buy of 50,000 USD.
    function _assertQuotes(PropAmmConfig memory config, uint32 count, uint256[4] memory expected) private {
        _seed(120_000e6, 40_000e6, 30_000e6, 10_000e6, count, count);
        vm.warp(EPOCH_START + config.epochDurationSeconds / 2);
        assertEq(app.previewExecution(sellId, 1_000e6).amountOut, expected[0], "small sell");
        assertEq(app.previewExecution(buyId, 1_000e6).amountOut, expected[1], "small buy");
        assertEq(app.previewExecution(sellId, 50_000e6).amountOut, expected[2], "large sell");
        assertEq(app.previewExecution(buyId, 50_000e6).amountOut, expected[3], "large buy");
    }

    /// @dev Executes the whole trade, which costs the same in both directions, then its ten parts.
    function _assertSplit(uint32 u0Max, uint256 whole, uint256 splitBuy, uint256 splitSell) private {
        uint256 clean = vm.snapshotState();
        if (u0Max != 0) app.setPropAmmCadenceU0Max(quoterId, u0Max);
        uint256 snapshot = vm.snapshotState();
        assertEq(_buy(50_000e6), whole, "whole buy");
        assertTrue(vm.revertToState(snapshot));
        assertEq(_sell(50_000e6), whole, "whole sell");
        assertTrue(vm.revertToState(snapshot));
        uint256 bought;
        for (uint256 i; i < 10; ++i) {
            bought += _buy(5_000e6);
        }
        assertEq(bought, splitBuy, "split buy");
        assertTrue(vm.revertToState(snapshot));
        uint256 sold;
        for (uint256 i; i < 10; ++i) {
            sold += _sell(5_000e6);
        }
        assertEq(sold, splitSell, "split sell");
        assertTrue(vm.revertToState(clean));
    }

    function _startingHaircut(bytes32 offerId) private view returns (uint256) {
        return 1e12 - app.previewExecution(offerId, 1e12).amountOut;
    }

    function _configure(PropAmmConfig memory config) private {
        app.configurePropAmm(quoterId, address(usd), address(m6), config);
    }

    function _buy(uint256 amount) private returns (uint256 amountOut) {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        amountOut = app.takeOffer(_takeOfferParams(buyId, amount));
    }

    function _sell(uint256 amount) private returns (uint256 amountOut) {
        m6.mint(user, amount);
        vm.startPrank(user);
        IERC20(address(m6)).approve(address(app), amount);
        amountOut = app.takeOffer(_takeOfferParams(sellId, amount));
        vm.stopPrank();
    }

    /// @dev Writes the tracker the way Solana's tests build `PropAmmState`, for an epoch that starts
    /// at `EPOCH_START`, keeping its pair, config and start shift.
    function _seed(
        uint256 sellValue,
        uint256 buyValue,
        uint256 previousNetSell,
        uint256 previousNetBuy,
        uint32 sellCount,
        uint32 buyCount
    ) private {
        uint256 base = _stateSlot();
        vm.store(address(app), bytes32(base), bytes32(sellValue));
        vm.store(address(app), bytes32(base + 1), bytes32(buyValue));
        vm.store(address(app), bytes32(base + 2), bytes32(previousNetSell));
        vm.store(
            address(app),
            bytes32(base + 4),
            bytes32(uint256(uint160(address(m6))) | EPOCH_START << 160 | uint256(sellCount) << 224)
        );
        vm.store(address(app), bytes32(base + 5), bytes32(uint256(uint160(address(usd))) | uint256(buyCount) << 160));
        vm.store(address(app), bytes32(base + 6), bytes32(previousNetBuy));
    }

    function _stateSlot() private view returns (uint256) {
        return uint256(keccak256(abi.encode(quoterId, uint256(APP_STORAGE_LOCATION) + PROP_AMM_STATES_MEMBER_INDEX)));
    }
}

contract PropAmmCadenceHarness {
    function startShift(uint256 u0MaxScaled, uint256 rampScaled) external pure returns (uint256) {
        return LibOnRePropAmmMath._cadenceStartShiftScaled(u0MaxScaled, rampScaled);
    }

    function shiftedTarget(uint256 utilization, uint256 waveYScaled, uint256 shift) external pure returns (uint256) {
        return LibOnRePropAmmMath._cadenceWaveTargetHaircutShiftedScaled(utilization, waveYScaled, shift);
    }

    function validate(uint256 cadenceWaveScaled, uint256 cadenceU0MaxScaled) external pure {
        LibOnRePropAmm._validateCadenceStartShift(cadenceWaveScaled, cadenceU0MaxScaled);
    }
}
