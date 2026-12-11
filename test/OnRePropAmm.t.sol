// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReTypes.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

contract OnRePropAmmTest is OnReAppTestBase {
    function test_QuoterIdentitySupportsIndependentInstancesOfTheSameKind() public {
        bytes32 secondNavQuoterId = app.createQuoter(QuoterKind.Nav, 1);

        assertEq(secondNavQuoterId, OnReIds._quoterId(QuoterKind.Nav, 1));
        assertNotEq(secondNavQuoterId, navQuoterId);
        assertEq(app.getQuoter(secondNavQuoterId).instanceId, 1);

        app.setQuoterEnabled(secondNavQuoterId, false);
        assertFalse(app.getQuoter(secondNavQuoterId).enabled);
        assertTrue(app.getQuoter(navQuoterId).enabled);
    }

    function test_PropAmmSupportsIndependentConfiguredInstances() public {
        PropAmmConfig memory firstConfig = _basePropAmmTestConfig();
        PropAmmConfig memory secondConfig = _basePropAmmTestConfig();
        secondConfig.curvePegHaircutBps = 1_200;
        secondConfig.cadenceThreshold = 7;

        bytes32 firstId = app.createQuoter(QuoterKind.PropAmm, 0);
        bytes32 secondId = app.createQuoter(QuoterKind.PropAmm, 1);
        app.configurePropAmm(firstId, address(usd), address(managedToken), firstConfig);
        app.configurePropAmm(secondId, address(usd), address(managedToken), secondConfig);

        assertEq(firstId, OnReIds._quoterId(QuoterKind.PropAmm, 0));
        assertEq(secondId, OnReIds._quoterId(QuoterKind.PropAmm, 1));
        assertNotEq(firstId, secondId);

        PropAmmState memory first = app.getPropAmmState(firstId);
        PropAmmState memory second = app.getPropAmmState(secondId);
        assertEq(first.assetToken, address(usd));
        assertEq(first.managedToken, address(managedToken));
        assertEq(first.config.curvePegHaircutBps, 700);
        assertEq(second.config.curvePegHaircutBps, 1_200);
        assertEq(second.config.cadenceThreshold, 7);

        firstConfig.curveExponentScaled = 30_000;
        app.configurePropAmm(firstId, address(usd), address(managedToken), firstConfig);
        assertEq(app.getPropAmmState(firstId).config.curveExponentScaled, 30_000);
        assertEq(app.getPropAmmState(secondId).config.curveExponentScaled, 25_000);

        vm.expectRevert(NoChangeError.selector);
        app.configurePropAmm(firstId, address(usd), address(managedToken), firstConfig);
        MockUsd alternativeUsd = new MockUsd();
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidPropAmmPairError.selector, firstId, address(alternativeUsd), address(managedToken)
            )
        );
        app.configurePropAmm(firstId, address(alternativeUsd), address(managedToken), firstConfig);
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidQuoterKindError.selector, navQuoterId, uint8(QuoterKind.PropAmm), uint8(QuoterKind.Nav)
            )
        );
        app.configurePropAmm(navQuoterId, address(usd), address(managedToken), firstConfig);
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidQuoterKindError.selector, navQuoterId, uint8(QuoterKind.PropAmm), uint8(QuoterKind.Nav)
            )
        );
        app.getPropAmmState(navQuoterId);
    }

    function test_PropAmmRequiresDedicatedConfigurationAndValidPairTokens() public {
        bytes32 propAmmId = app.createQuoter(QuoterKind.PropAmm, 0);
        assertEq(propAmmId, OnReIds._quoterId(QuoterKind.PropAmm, 0));
        assertTrue(app.getQuoter(propAmmId).exists);
        assertEq(app.getPropAmmState(propAmmId).assetToken, address(0));

        vm.expectRevert(PropAmmConfigurationRequiredError.selector);
        app.updateOfferConfigReferences(
            permissionlessOfferId, propAmmId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );

        PropAmmConfig memory config = _basePropAmmTestConfig();
        vm.expectRevert(ZeroAddressError.selector);
        app.configurePropAmm(propAmmId, address(0), address(managedToken), config);
        vm.expectRevert(ZeroAddressError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(0), config);
        vm.expectRevert(InvalidTokenError.selector);
        app.configurePropAmm(propAmmId, address(managedToken), address(managedToken), config);

        MockUsd unregisteredManagedToken = new MockUsd();
        vm.expectRevert(abi.encodeWithSelector(TokenNotRegisteredError.selector, address(unregisteredManagedToken)));
        app.configurePropAmm(propAmmId, address(usd), address(unregisteredManagedToken), config);

        app.setManagedTokenEnabled(address(managedToken), false);
        vm.expectRevert(InvalidTokenError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);
    }

    function test_PropAmmValidatesEveryConfigBound() public {
        bytes32 propAmmId = app.createQuoter(QuoterKind.PropAmm, 0);
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.curveExponentScaled = 25_001;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.curveExponentScaled = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.curveExponentScaled = 101_000;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.cadenceThreshold = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.cadenceWaveScaled = 10_001;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.cadenceWaveScaled = 51_000;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.epochDurationSeconds = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.wallSensitivityScaled = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);

        config = _basePropAmmTestConfig();
        config.curvePegHaircutBps = 10_001;
        vm.expectRevert(InvalidBasisPointsError.selector);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), config);
    }

    function test_PropAmmMathMatchesSolanaCurveAndCadenceVectors() public {
        PropAmmMathHarness harness = new PropAmmMathHarness();
        assertEq(harness.baseCurveOutput(100_000, 10_000_000, 700, 25_000), 99_999);
        assertEq(harness.baseCurveOutput(5_000_000, 10_000_000, 700, 25_000), 4_938_128);
        assertEq(harness.baseCurveOutput(5_000_000, 10_000_000, 700, 10_000), 4_825_000);
        assertEq(harness.baseCurveOutput(5_000_000, 10_000_000, 700, 20_000), 4_912_500);
        assertEq(harness.utilizationPower(0, 25_000), 0);
        assertEq(harness.utilizationPower(1_000_000_000_000, 25_000), 1_000_000_000_000);

        uint256[8] memory utilizations = [
            uint256(0),
            10_000_000_000,
            100_000_000_000,
            250_000_000_000,
            500_000_000_000,
            750_000_000_000,
            1_000_000_000_000,
            2_000_000_000_000
        ];
        uint256[8] memory expected = [
            uint256(0),
            24_922_118_380,
            156_862_745_098,
            242_424_242_424,
            296_296_296_296,
            320_000_000_000,
            333_333_333_333,
            333_333_333_333
        ];
        for (uint256 i; i < utilizations.length; ++i) {
            assertEq(harness.cadenceTarget(utilizations[i], 10_000), expected[i]);
        }
        assertEq(harness.cadenceTarget(250_000_000_000, 50_000), 1_000_000_000_000);
    }

    function testFuzz_PropAmmIntegerUtilizationPowerMatchesRepeatedFixedPointMultiplication(
        uint96 utilizationSeed,
        uint8 exponentSeed
    ) public {
        PropAmmMathHarness harness = new PropAmmMathHarness();
        uint256 scale = 1_000_000_000_000;
        uint256 utilization = bound(uint256(utilizationSeed), 1, 2 * scale);
        uint32 exponentSteps = uint32(bound(uint256(exponentSeed), 1, 10));

        uint256 expected = scale;
        for (uint32 i; i < exponentSteps; ++i) {
            expected = expected * utilization / scale;
        }

        assertEq(harness.utilizationPower(utilization, exponentSteps * 10_000), expected);
    }

    function test_PropAmmSuitsAnyAccessAndIsBoundToItsPair() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());

        app.updateOfferConfigReferences(
            permissionedOfferId, propAmmId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        assertEq(app.getOfferConfig(permissionedOfferId).quoterId, propAmmId);

        MockUsd alternativeUsd = new MockUsd();
        bytes32 expectedOfferId = OnReIds._offerConfigId(
            address(alternativeUsd), address(managedToken), uint64(uint8(OfferFlow.Permissionless))
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidPropAmmPairError.selector, propAmmId, address(alternativeUsd), address(managedToken)
            )
        );
        app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(alternativeUsd),
                tokenOut: address(managedToken),
                instanceId: uint64(uint8(OfferFlow.Permissionless)),
                access: OfferAccess.Permissionless,
                execution: OfferExecution.Instant,
                quoterId: propAmmId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: bytes32(0),
                destinationVaultId: liquidityVaultId,
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, expectedOfferId));
        app.getOfferConfig(expectedOfferId);
    }

    function test_PropAmmSellUsesFeeConfigMinimumHardWallAndRecordsPressure() public {
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.cadenceThreshold = 1;
        bytes32 propAmmId = _createConfiguredPropAmm(0, config);
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 100_000_000, feeVaultId);

        _depositLiquidity(10_000_000);
        ExecutionAccounting memory firstPreview = app.previewExecution(sellOfferId, 1_000_000_000);
        assertEq(firstPreview.feeAmount, 100_000_000);
        assertEq(firstPreview.netInputAmount, 900_000_000);
        assertLt(firstPreview.amountOut, 900_000);
        assertGt(firstPreview.amountOut, 0);

        managedToken.mint(user, 2_000_000_000);
        vm.startPrank(user);
        managedToken.approve(address(app), 2_000_000_000);
        app.takeOffer(_takeOfferParams(sellOfferId, 1_000_000_000));
        vm.stopPrank();

        PropAmmState memory afterFirstSell = app.getPropAmmState(propAmmId);
        assertEq(afterFirstSell.currentSellValueStable, 900_000);
        assertEq(afterFirstSell.currentSellTradeCount, 1);
        assertLt(app.previewExecution(sellOfferId, 1_000_000_000).amountOut, firstPreview.amountOut);
    }

    function test_PropAmmSellHardWallUsesLiquidityVaultTvlTarget() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        _depositLiquidity(20_000_000);
        managedToken.mint(user, 1_000_000_000);

        uint256 uncappedAmountOut = app.previewExecution(sellOfferId, 1_000_000_000).amountOut;
        app.updateConfigurableVault(liquidityVaultId, vaultDestination, 5_000);
        uint256 cappedAmountOut = app.previewExecution(sellOfferId, 1_000_000_000).amountOut;
        assertLt(cappedAmountOut, uncappedAmountOut);
    }

    function test_PropAmmBuyIsPricedOnTheCurveAndRelievesSharedInstancePressure() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        app.updateOfferConfigReferences(
            permissionlessOfferId, propAmmId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);

        // The buy prices against its destination's USD, which is empty.
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 0, 1_000_000)
        );
        app.previewExecution(permissionlessOfferId, 1_000_000);
        _depositLiquidity(10_000_000);
        uint256 buyAmountOut = app.previewExecution(permissionlessOfferId, 1_000_000).amountOut;
        assertLt(buyAmountOut, 1_000_000_000);
        assertGt(buyAmountOut, 0);
        managedToken.mint(user, 1_000_000_000);
        vm.startPrank(user);
        managedToken.approve(address(app), 1_000_000_000);
        app.takeOffer(_takeOfferParams(sellOfferId, 1_000_000_000));
        vm.stopPrank();
        uint256 pressuredAmountOut = app.previewExecution(sellOfferId, 1_000_000_000).amountOut;

        _fundAndApproveUsd(user, 1_000_000);
        uint256 buyPreview = app.previewExecution(permissionlessOfferId, 1_000_000).amountOut;
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(permissionlessOfferId, 1_000_000)), buyPreview);

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentBuyValueStable, 1_000_000);
        assertEq(state.currentSellValueStable, 1_000_000);
        assertEq(state.currentSellTradeCount, 1);
        assertEq(state.currentBuyTradeCount, 1);
        assertGt(app.previewExecution(sellOfferId, 1_000_000_000).amountOut, pressuredAmountOut);
    }

    function test_PropAmmSellRejectsEveryLiquidityBoundary() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);

        vm.expectPartialRevert(InsufficientLiquidityError.selector);
        app.previewExecution(sellOfferId, 1_000_000_000);

        _depositLiquidity(500_000);
        vm.expectPartialRevert(InsufficientLiquidityError.selector);
        app.previewExecution(sellOfferId, 1_000_000_000);

        _depositLiquidity(1_500_000);
        managedToken.mint(user, 1);
        app.updateConfigurableVault(liquidityVaultId, vaultDestination, 1);
        vm.expectPartialRevert(InsufficientLiquidityError.selector);
        app.previewExecution(sellOfferId, 1_000_000_000);
    }

    function test_PropAmmSellRejectsDustThatRoundsToZeroOutput() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);

        vm.expectPartialRevert(InsufficientLiquidityError.selector);
        app.previewExecution(sellOfferId, 1);

        _depositLiquidity(1_000_000);
        vm.expectRevert(InvalidAmountError.selector);
        app.previewExecution(sellOfferId, 1);
    }

    function test_PropAmmVolumeTrackerRollsAndExpiresEpochPressure() public {
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.epochDurationSeconds = 100;
        bytes32 propAmmId = _createConfiguredPropAmm(0, config);
        app.updateOfferConfigReferences(
            permissionlessOfferId, propAmmId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        _depositLiquidity(10_000_000);

        managedToken.mint(user, 1_000_000_000);
        vm.prank(user);
        managedToken.approve(address(app), 1_000_000_000);
        _fundAndApproveUsd(user, 350_000);

        vm.prank(user);
        app.takeOffer(_takeOfferParams(sellOfferId, 1_000_000_000));

        vm.warp(101);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 250_000));

        PropAmmState memory rolled = app.getPropAmmState(propAmmId);
        assertEq(rolled.epochStart, 101);
        assertEq(rolled.previousNetSellValueStable, 1_000_000);
        assertEq(rolled.currentSellValueStable, 0);
        assertEq(rolled.currentBuyValueStable, 250_000);
        assertEq(rolled.currentSellTradeCount, 0);
        // The sells outweighed the buys, so no net buys carry over.
        assertEq(rolled.previousNetBuyValueStable, 0);
        assertEq(rolled.currentBuyTradeCount, 1);

        vm.warp(301);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 100_000));

        PropAmmState memory expired = app.getPropAmmState(propAmmId);
        assertEq(expired.epochStart, 301);
        assertEq(expired.previousNetSellValueStable, 0);
        assertEq(expired.currentSellValueStable, 0);
        assertEq(expired.currentBuyValueStable, 100_000);
        assertEq(expired.currentSellTradeCount, 0);
        assertEq(expired.previousNetBuyValueStable, 0);
        assertEq(expired.currentBuyTradeCount, 1);
    }

    function test_PropAmmPressureUpdateRollsBackWhenTokenCollectionFails() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        _depositLiquidity(10_000_000);
        managedToken.mint(user, 1_000_000_000);

        vm.prank(user);
        vm.expectRevert();
        app.takeOffer(_takeOfferParams(sellOfferId, 1_000_000_000));

        PropAmmState memory state = app.getPropAmmState(propAmmId);
        assertEq(state.currentSellValueStable, 0);
        assertEq(state.currentSellTradeCount, 0);
    }
}
