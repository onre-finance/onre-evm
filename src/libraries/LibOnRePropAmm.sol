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
    /// @dev Utilization 1.0.
    uint256 internal constant MAX_CADENCE_U0_MAX_SCALED = 10_000;
    /// @dev The top of the cadence wave is a third of the wave, which reaches 100% at wave 3.0.
    uint256 internal constant MAX_CADENCE_WAVE_WITH_START_SHIFT_SCALED = 30_000;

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

    /// @dev Limits of the cadence start shift, shared by its setter and `configurePropAmm`, as on
    /// Solana. A nonzero shift needs a wave of at most 3.0 and a starting haircut strictly below 100%
    /// at full cadence, `8 * u0 * y / (3 * (7 * u0 + 1)) < 1`, checked before pricing rounds it down.
    function _validateCadenceStartShift(uint256 cadenceWaveScaled, uint256 cadenceU0MaxScaled) internal pure {
        if (cadenceU0MaxScaled == 0) return;
        if (
            cadenceU0MaxScaled > MAX_CADENCE_U0_MAX_SCALED
                || cadenceWaveScaled > MAX_CADENCE_WAVE_WITH_START_SHIFT_SCALED
                || 8 * cadenceU0MaxScaled * cadenceWaveScaled
                    >= MAX_CADENCE_WAVE_WITH_START_SHIFT_SCALED * (7 * cadenceU0MaxScaled + MAX_CADENCE_U0_MAX_SCALED)
        ) {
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

    /// @dev Applies the curve to either direction's NAV output `rawAmountOut`, as Solana does. The
    /// curve is asset-denominated: `assetValue` is the net asset input of a buy and the NAV asset
    /// output of a sell. It prices against the asset balance of the vault that holds the asset for
    /// the trade, read before settlement: a buy's destination, before its refill, or a sell's source.
    /// Pressure and cadence are the trade direction's own: its net of the opposite direction, the
    /// decayed previous net, and its trade count. The count ramps both the cadence wave and the
    /// utilization the wave starts from; the base curve is never shifted.
    function _quote(PropAmmState storage state, OfferConfig storage offer, uint256 assetValue, uint256 rawAmountOut)
        internal
        view
        returns (uint256)
    {
        bool isBuy = offer.direction == OfferDirection.AssetToManaged;
        (bytes32 vaultId, address assetToken, uint8 assetDecimals) = isBuy
            ? (offer.destinationVaultId, offer.tokenIn, offer.tokenInDecimals)
            : (offer.sourceVaultId, offer.tokenOut, offer.tokenOutDecimals);
        uint256 actualLiquidity = LibOnReStorage._appStorage().configurableVaultBalances[vaultId][assetToken];
        if (assetValue > actualLiquidity) {
            revert InsufficientLiquidityError(vaultId, assetToken, actualLiquidity, assetValue);
        }
        if (actualLiquidity == 0) {
            revert InsufficientLiquidityError(vaultId, assetToken, 0, assetValue);
        }

        uint256 hardWallReserve = _hardWallReserve(state, vaultId, assetDecimals, actualLiquidity);
        if (hardWallReserve == 0) {
            revert InsufficientLiquidityError(vaultId, assetToken, 0, assetValue);
        }

        uint256 effectiveLiquidity =
            _dynamicWallLiquidity(state, isBuy, assetValue, actualLiquidity, hardWallReserve, block.timestamp);
        uint256 utilizationScaled = Math.mulDiv(assetValue, LibOnRePropAmmMath.HARD_WALL_SCALE, effectiveLiquidity);
        uint256 baseHaircut = LibOnRePropAmmMath._redemptionHaircutScaled(
            utilizationScaled, state.config.curvePegHaircutBps, state.config.curveExponentScaled
        );
        (uint256 waveY, uint256 startShift) = _cadenceForQuote(state, isBuy, block.timestamp);
        uint256 cadenceTarget =
            LibOnRePropAmmMath._cadenceWaveTargetHaircutShiftedScaled(utilizationScaled, waveY, startShift);
        uint256 haircut = baseHaircut > cadenceTarget ? baseHaircut : cadenceTarget;
        uint256 liquidityFactor =
            haircut >= LibOnRePropAmmMath.HARD_WALL_SCALE ? 0 : LibOnRePropAmmMath.HARD_WALL_SCALE - haircut;

        return Math.mulDiv(rawAmountOut, liquidityFactor, LibOnRePropAmmMath.HARD_WALL_SCALE);
    }

    /// @dev Records a buy's net asset input and counts it toward buy cadence. Buys and sells net
    /// against each other, so a buy also relieves sell pressure.
    function _recordBuy(PropAmmState storage state, uint256 buyValueStable) internal {
        _rollVolumeTracker(state, block.timestamp);
        state.currentBuyValueStable += buyValueStable;
        ++state.currentBuyTradeCount;
    }

    /// @dev Records a sell's NAV asset output and counts it toward sell cadence.
    function _recordSell(PropAmmState storage state, uint256 sellValueStable) internal {
        _rollVolumeTracker(state, block.timestamp);
        state.currentSellValueStable += sellValueStable;
        ++state.currentSellTradeCount;
    }

    /// @dev The vault's curve target of TVL, in the asset's decimals, capped by its balance; the
    /// whole balance when the vault sets no target.
    function _hardWallReserve(PropAmmState storage state, bytes32 vaultId, uint8 assetDecimals, uint256 actualLiquidity)
        private
        view
        returns (uint256)
    {
        ConfigurableVault storage vault = LibOnReStorage._appStorage().configurableVaults[vaultId];
        uint16 targetBps = OnReMath._curveTargetBps(vault.refillTargetBps, vault.hardWallTargetBps);
        if (targetBps == 0) return actualLiquidity;

        uint256 tvl = LibOnReMarketStats._currentTvl(state.managedToken);
        uint8 managedDecimals = LibOnReStorage._appStorage().managedTokenConfigs[state.managedToken].decimals;
        uint256 targetReserve = Math.mulDiv(
            tvl, uint256(targetBps) * 10 ** assetDecimals, uint256(MAX_BASIS_POINTS) * 10 ** managedDecimals
        );
        return actualLiquidity < targetReserve ? actualLiquidity : targetReserve;
    }

    function _dynamicWallLiquidity(
        PropAmmState storage state,
        bool isBuy,
        uint256 incomingValueStable,
        uint256 actualLiquidity,
        uint256 hardWallReserve,
        uint256 currentTime
    ) private view returns (uint256) {
        uint256 effectiveVolume = _previewEffectiveVolume(state, isBuy, incomingValueStable, currentTime);
        if (effectiveVolume == 0) {
            return actualLiquidity < hardWallReserve ? actualLiquidity : hardWallReserve;
        }

        uint256 sensitivityComponent = Math.mulDiv(state.config.wallSensitivityScaled, effectiveVolume, actualLiquidity);
        if (sensitivityComponent > type(uint256).max - WALL_SENSITIVITY_SCALE) return 1;
        uint256 wallPosition =
            Math.mulDiv(actualLiquidity, WALL_SENSITIVITY_SCALE, WALL_SENSITIVITY_SCALE + sensitivityComponent);
        if (wallPosition == 0) wallPosition = 1;
        return wallPosition < hardWallReserve ? wallPosition : hardWallReserve;
    }

    /// @dev The direction's pressure: the decayed previous-epoch net, plus the current net while the
    /// stored epoch runs, plus the incoming trade at full weight.
    function _previewEffectiveVolume(
        PropAmmState storage state,
        bool isBuy,
        uint256 incomingValueStable,
        uint256 currentTime
    ) private view returns (uint256) {
        uint256 currentNet = _currentNet(state, isBuy);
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
                previousNet = isBuy ? state.previousNetBuyValueStable : state.previousNetSellValueStable;
                effectiveCurrentNet = currentNet;
            }
        }

        uint256 decayedPrevious = Math.mulDiv(previousNet, epochDuration - elapsed, epochDuration);
        return decayedPrevious + effectiveCurrentNet + incomingValueStable;
    }

    /// @dev The stored epoch's volume in one direction net of the other, floored at zero.
    function _currentNet(PropAmmState storage state, bool isBuy) private view returns (uint256) {
        (uint256 sameValue, uint256 oppositeValue) = isBuy
            ? (state.currentBuyValueStable, state.currentSellValueStable)
            : (state.currentSellValueStable, state.currentBuyValueStable);
        return sameValue > oppositeValue ? sameValue - oppositeValue : 0;
    }

    function _rollVolumeTracker(PropAmmState storage state, uint256 currentTime) private {
        uint256 epochDuration = state.config.epochDurationSeconds;
        if (state.epochStart == 0 || currentTime < state.epochStart) {
            _resetCurrentEpoch(state, currentTime);
            state.previousNetSellValueStable = 0;
            state.previousNetBuyValueStable = 0;
            return;
        }

        uint256 elapsed = currentTime - state.epochStart;
        if (elapsed >= epochDuration * 2) {
            state.previousNetSellValueStable = 0;
            state.previousNetBuyValueStable = 0;
            _resetCurrentEpoch(state, currentTime - elapsed % epochDuration);
        } else if (elapsed >= epochDuration) {
            state.previousNetSellValueStable = _currentNet(state, false);
            state.previousNetBuyValueStable = _currentNet(state, true);
            _resetCurrentEpoch(state, currentTime - elapsed % epochDuration);
        }
    }

    function _resetCurrentEpoch(PropAmmState storage state, uint256 epochStart) private {
        state.currentSellValueStable = 0;
        state.currentBuyValueStable = 0;
        state.currentSellTradeCount = 0;
        state.currentBuyTradeCount = 0;
        // block.timestamp remains far below uint64 max for the lifetime of the EVM.
        // forge-lint: disable-next-line(unsafe-typecast)
        state.epochStart = uint64(epochStart);
    }

    /// @dev The cadence wave and its start shift, both ramped by the direction's prior trades in the
    /// stored epoch and zero outside it.
    function _cadenceForQuote(PropAmmState storage state, bool isBuy, uint256 currentTime)
        private
        view
        returns (uint256 waveY, uint256 startShift)
    {
        uint256 maxWaveY = state.config.cadenceWaveScaled;
        // Without a wave the shift has nothing to move.
        if (maxWaveY == 0 || state.epochStart == 0 || currentTime < state.epochStart) return (0, 0);
        if (currentTime - state.epochStart >= state.config.epochDurationSeconds) return (0, 0);

        uint256 tradeCount = isBuy ? state.currentBuyTradeCount : state.currentSellTradeCount;
        if (tradeCount == 0) return (0, 0);
        uint256 ramp = tradeCount >= state.config.cadenceThreshold
            ? LibOnRePropAmmMath.CADENCE_WAVE_SCALE
            : Math.mulDiv(tradeCount, LibOnRePropAmmMath.CADENCE_WAVE_SCALE, state.config.cadenceThreshold);
        waveY = Math.mulDiv(maxWaveY, ramp, LibOnRePropAmmMath.CADENCE_WAVE_SCALE);
        startShift = LibOnRePropAmmMath._cadenceStartShiftScaled(state.cadenceU0MaxScaled, ramp);
    }
}
