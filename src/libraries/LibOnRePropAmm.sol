// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    InsufficientLiquidityError,
    InvalidAmountError,
    InvalidBasisPointsError,
    InvalidPropAmmPairError,
    PropAmmConfigurationRequiredError
} from "../types/OnReAppErrors.sol";
import {ConfigurableVault, OfferConfig, OfferDirection, PropAmmConfig, PropAmmState} from "../types/OnReTypes.sol";
import {LibOnReMarketStats} from "./LibOnReMarketStats.sol";
import {LibOnRePropAmmMath} from "./LibOnRePropAmmMath.sol";
import {OnReMath} from "./OnReMath.sol";
import {MAX_BASIS_POINTS} from "./OnReConstants.sol";

/// @notice Stateful pricing for the Proprietary Automated Market Maker (Prop AMM).
/// @dev Curve math mirrors Solana; volume epochs advance on fixed boundaries.
library LibOnRePropAmm {
    uint256 internal constant CURVE_EXPONENT_STEP = 1_000;
    uint256 internal constant MAX_CURVE_EXPONENT_SCALED = 100_000;
    uint256 internal constant CADENCE_WAVE_STEP = 1_000;
    uint256 internal constant MAX_CADENCE_WAVE_SCALED = 50_000;
    uint256 internal constant WALL_SENSITIVITY_SCALE = 10_000;

    function _validateConfig(PropAmmConfig memory config) internal pure {
        if (config.curvePegHaircutBps > MAX_BASIS_POINTS) {
            revert InvalidBasisPointsError();
        }
        if (
            config.curveExponentScaled < CURVE_EXPONENT_STEP || config.curveExponentScaled > MAX_CURVE_EXPONENT_SCALED
                || config.curveExponentScaled % CURVE_EXPONENT_STEP != 0
        ) {
            revert InvalidAmountError();
        }
        if (config.cadenceThreshold == 0) revert InvalidAmountError();
        if (config.cadenceWaveScaled > MAX_CADENCE_WAVE_SCALED || config.cadenceWaveScaled % CADENCE_WAVE_STEP != 0) {
            revert InvalidAmountError();
        }
        if (config.epochDurationSeconds == 0 || config.wallSensitivityScaled == 0) {
            revert InvalidAmountError();
        }
    }

    function _validatePair(bytes32 quoterId, PropAmmState storage state, OfferConfig storage offer) internal view {
        if (state.assetToken == address(0) || state.managedToken == address(0)) {
            revert PropAmmConfigurationRequiredError();
        }
        // Match by the offer's stored direction, so the asset and managed roles cannot be swapped.
        bool isBuy = offer.direction == OfferDirection.AssetToManaged;
        (address assetToken, address managedToken) =
            isBuy ? (offer.tokenIn, offer.tokenOut) : (offer.tokenOut, offer.tokenIn);
        if (assetToken != state.assetToken || managedToken != state.managedToken) {
            revert InvalidPropAmmPairError(quoterId, offer.tokenIn, offer.tokenOut);
        }
    }

    function _quoteSell(PropAmmState storage state, OfferConfig storage offer, uint256 rawAmountOut)
        internal
        view
        returns (uint256)
    {
        bytes32 sourceVaultId = offer.sourceVaultId;
        uint256 actualLiquidity = LibOnReStorage._appStorage().configurableVaultBalances[sourceVaultId][offer.tokenOut];
        if (rawAmountOut > actualLiquidity) {
            revert InsufficientLiquidityError(sourceVaultId, offer.tokenOut, actualLiquidity, rawAmountOut);
        }
        if (actualLiquidity == 0) {
            revert InsufficientLiquidityError(sourceVaultId, offer.tokenOut, 0, rawAmountOut);
        }

        uint256 hardWallReserve = _hardWallReserve(state, offer, actualLiquidity);
        if (hardWallReserve == 0) {
            revert InsufficientLiquidityError(sourceVaultId, offer.tokenOut, 0, rawAmountOut);
        }

        uint256 effectiveLiquidity =
            _dynamicWallLiquidity(state, rawAmountOut, actualLiquidity, hardWallReserve, block.timestamp);
        uint256 utilizationScaled = Math.mulDiv(rawAmountOut, LibOnRePropAmmMath.HARD_WALL_SCALE, effectiveLiquidity);
        uint256 baseHaircut = LibOnRePropAmmMath._redemptionHaircutScaled(
            utilizationScaled, state.config.curvePegHaircutBps, state.config.curveExponentScaled
        );
        uint256 cadenceTarget = LibOnRePropAmmMath._cadenceWaveTargetHaircutScaled(
            utilizationScaled, _cadenceWaveYForQuote(state, block.timestamp)
        );
        uint256 haircut = baseHaircut > cadenceTarget ? baseHaircut : cadenceTarget;
        uint256 liquidityFactor =
            haircut >= LibOnRePropAmmMath.HARD_WALL_SCALE ? 0 : LibOnRePropAmmMath.HARD_WALL_SCALE - haircut;

        return Math.mulDiv(rawAmountOut, liquidityFactor, LibOnRePropAmmMath.HARD_WALL_SCALE);
    }

    function _recordBuy(PropAmmState storage state, uint256 buyValueStable) internal {
        _rollVolumeTracker(state, block.timestamp);
        state.currentBuyValueStable += buyValueStable;
    }

    function _recordSell(PropAmmState storage state, uint256 sellValueStable) internal {
        _rollVolumeTracker(state, block.timestamp);
        state.currentSellValueStable += sellValueStable;
        ++state.currentSellTradeCount;
    }

    function _hardWallReserve(PropAmmState storage state, OfferConfig storage offer, uint256 actualLiquidity)
        private
        view
        returns (uint256)
    {
        ConfigurableVault storage vault = LibOnReStorage._appStorage().configurableVaults[offer.sourceVaultId];
        uint16 targetBps = OnReMath._curveTargetBps(vault.refillTargetBps, vault.hardWallTargetBps);
        if (targetBps == 0) return actualLiquidity;

        uint256 tvl = LibOnReMarketStats._currentTvl(state.managedToken);
        uint8 managedDecimals = LibOnReStorage._appStorage().managedTokenConfigs[state.managedToken].decimals;
        uint256 targetReserve = Math.mulDiv(
            tvl, uint256(targetBps) * 10 ** offer.tokenOutDecimals, uint256(MAX_BASIS_POINTS) * 10 ** managedDecimals
        );
        return actualLiquidity < targetReserve ? actualLiquidity : targetReserve;
    }

    function _dynamicWallLiquidity(
        PropAmmState storage state,
        uint256 currentSellValueStable,
        uint256 actualLiquidity,
        uint256 hardWallReserve,
        uint256 currentTime
    ) private view returns (uint256) {
        uint256 effectiveSellVolume = _previewEffectiveSellVolume(state, currentSellValueStable, currentTime);
        if (effectiveSellVolume == 0) {
            return actualLiquidity < hardWallReserve ? actualLiquidity : hardWallReserve;
        }

        uint256 sensitivityComponent =
            Math.mulDiv(state.config.wallSensitivityScaled, effectiveSellVolume, actualLiquidity);
        if (sensitivityComponent > type(uint256).max - WALL_SENSITIVITY_SCALE) return 1;
        uint256 wallPosition =
            Math.mulDiv(actualLiquidity, WALL_SENSITIVITY_SCALE, WALL_SENSITIVITY_SCALE + sensitivityComponent);
        if (wallPosition == 0) wallPosition = 1;
        return wallPosition < hardWallReserve ? wallPosition : hardWallReserve;
    }

    function _previewEffectiveSellVolume(
        PropAmmState storage state,
        uint256 currentSellValueStable,
        uint256 currentTime
    ) private view returns (uint256) {
        uint256 currentNet = state.currentSellValueStable > state.currentBuyValueStable
            ? state.currentSellValueStable - state.currentBuyValueStable
            : 0;
        uint256 previousNet = 0;
        uint256 effectiveCurrentNet = 0;
        uint256 elapsed = 0;
        uint256 epochDuration = state.config.epochDurationSeconds;

        if (state.epochStart == 0 || currentTime < state.epochStart) {
            previousNet = 0;
            effectiveCurrentNet = 0;
        } else {
            elapsed = currentTime - state.epochStart;
            if (elapsed >= epochDuration * 2) {
                elapsed = 0;
            } else if (elapsed >= epochDuration) {
                previousNet = currentNet;
                // Decay starts at the scheduled boundary, even if no trade rolled storage yet.
                elapsed -= epochDuration;
            } else {
                previousNet = state.previousNetSellValueStable;
                effectiveCurrentNet = currentNet;
            }
        }

        uint256 decayedPrevious = Math.mulDiv(previousNet, epochDuration - elapsed, epochDuration);
        return decayedPrevious + effectiveCurrentNet + currentSellValueStable;
    }

    function _rollVolumeTracker(PropAmmState storage state, uint256 currentTime) private {
        uint256 epochDuration = state.config.epochDurationSeconds;
        if (state.epochStart == 0 || currentTime < state.epochStart) {
            _resetCurrentEpoch(state, currentTime);
            state.previousNetSellValueStable = 0;
            return;
        }

        uint256 elapsed = currentTime - state.epochStart;
        if (elapsed >= epochDuration * 2) {
            state.previousNetSellValueStable = 0;
            _resetCurrentEpoch(state, currentTime - elapsed % epochDuration);
        } else if (elapsed >= epochDuration) {
            state.previousNetSellValueStable = state.currentSellValueStable > state.currentBuyValueStable
                ? state.currentSellValueStable - state.currentBuyValueStable
                : 0;
            _resetCurrentEpoch(state, currentTime - elapsed % epochDuration);
        }
    }

    function _resetCurrentEpoch(PropAmmState storage state, uint256 epochStart) private {
        state.currentSellValueStable = 0;
        state.currentBuyValueStable = 0;
        state.currentSellTradeCount = 0;
        // block.timestamp remains far below uint64 max for the lifetime of the EVM.
        // forge-lint: disable-next-line(unsafe-typecast)
        state.epochStart = uint64(epochStart);
    }

    function _cadenceWaveYForQuote(PropAmmState storage state, uint256 currentTime) private view returns (uint256) {
        uint256 maxWaveY = state.config.cadenceWaveScaled;
        if (maxWaveY == 0 || state.epochStart == 0 || currentTime < state.epochStart) return 0;
        if (currentTime - state.epochStart >= state.config.epochDurationSeconds) return 0;

        uint256 tradeCount = state.currentSellTradeCount;
        if (tradeCount == 0) return 0;
        uint256 ramp = tradeCount >= state.config.cadenceThreshold
            ? LibOnRePropAmmMath.CADENCE_WAVE_SCALE
            : Math.mulDiv(tradeCount, LibOnRePropAmmMath.CADENCE_WAVE_SCALE, state.config.cadenceThreshold);
        return Math.mulDiv(maxWaveY, ramp, LibOnRePropAmmMath.CADENCE_WAVE_SCALE);
    }
}
