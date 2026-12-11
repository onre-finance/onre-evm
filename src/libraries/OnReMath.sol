// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {APR_SCALE, PRICE_DECIMALS, PRICE_SCALE, DAYS_PER_YEAR, SECONDS_IN_DAY} from "./OnReConstants.sol";

library OnReMath {
    uint256 internal constant INT_SCALE = 1e18;

    function _calculateFee(uint256 amount, uint16 feeBasisPoints, uint16 maxBasisPoints)
        internal
        pure
        returns (uint256)
    {
        return Math.mulDiv(amount, feeBasisPoints, maxBasisPoints, Math.Rounding.Ceil);
    }

    function _calculateFees(uint256 amount, uint16 feeBasisPoints, uint16 maxBasisPoints)
        internal
        pure
        returns (uint256 feeAmount, uint256 netAmount)
    {
        feeAmount = _calculateFee(amount, feeBasisPoints, maxBasisPoints);
        netAmount = amount - feeAmount;
    }

    function _calculateTokenOutAmount(
        uint256 tokenInAmount,
        uint256 price,
        uint8 tokenInDecimals,
        uint8 tokenOutDecimals
    ) internal pure returns (uint256) {
        if (tokenOutDecimals >= tokenInDecimals) {
            uint256 decimalMultiplier = 10 ** (uint256(tokenOutDecimals) - uint256(tokenInDecimals) + PRICE_DECIMALS);
            return Math.mulDiv(tokenInAmount, decimalMultiplier, price);
        }

        uint256 decimalDivisor = 10 ** (uint256(tokenInDecimals) - uint256(tokenOutDecimals));
        return Math.mulDiv(tokenInAmount, PRICE_SCALE, price * decimalDivisor);
    }

    function _calculateRedemptionAssetOutAmount(
        uint256 managedTokenNetAmount,
        uint256 price,
        uint8 managedTokenDecimals,
        uint8 assetDecimals
    ) internal pure returns (uint256) {
        if (assetDecimals >= managedTokenDecimals) {
            uint256 decimalMultiplier =
                10 ** (uint256(assetDecimals) - uint256(managedTokenDecimals));
            return Math.mulDiv(managedTokenNetAmount, price * decimalMultiplier, PRICE_SCALE);
        }

        uint256 decimalDivisor = 10 ** (uint256(managedTokenDecimals) - uint256(assetDecimals) + PRICE_DECIMALS);
        return Math.mulDiv(managedTokenNetAmount, price, decimalDivisor);
    }

    function _calculateVectorPrice(uint256 apr, uint256 basePrice, uint256 elapsedTime)
        internal
        pure
        returns (uint256)
    {
        if (apr == 0 || elapsedTime == 0) {
            return basePrice;
        }

        uint256 dailyRate = _mulDivHalfUp(apr, INT_SCALE, DAYS_PER_YEAR * APR_SCALE);
        uint256 dailyFactor = INT_SCALE + dailyRate;
        uint256 elapsedDays = elapsedTime / SECONDS_IN_DAY;
        uint256 remainingSeconds = elapsedTime % SECONDS_IN_DAY;

        uint256 compoundFactor = _powFixed(dailyFactor, elapsedDays, INT_SCALE);
        uint256 compoundedPrice = _mulDivHalfUp(basePrice, compoundFactor, INT_SCALE);

        if (remainingSeconds == 0) {
            return compoundedPrice;
        }

        uint256 nextDayPrice = _mulDivHalfUp(compoundedPrice, dailyFactor, INT_SCALE);
        uint256 dailyDelta = nextDayPrice - compoundedPrice;
        uint256 partialDayDelta = _mulDivHalfUp(dailyDelta, remainingSeconds, SECONDS_IN_DAY);

        return compoundedPrice + partialDayDelta;
    }

    function _calculateStepPrice(
        uint256 apr,
        uint256 basePrice,
        uint64 baseTime,
        uint64 priceFixDuration,
        uint256 currentTime
    ) internal pure returns (uint256) {
        uint256 elapsedSinceStart = currentTime - baseTime;
        uint256 currentStep = elapsedSinceStart / priceFixDuration;
        uint256 stepEndTime = (currentStep + 1) * priceFixDuration;

        return _calculateVectorPrice(apr, basePrice, stepEndTime);
    }

    function _calculateApyFromApr(uint256 apr) internal pure returns (uint256) {
        if (apr == 0) {
            return 0;
        }

        uint256 dailyRate = _mulDivHalfUp(apr, INT_SCALE, DAYS_PER_YEAR * APR_SCALE);
        uint256 compoundFactor = _powFixed(INT_SCALE + dailyRate, DAYS_PER_YEAR, INT_SCALE);
        return _mulDivHalfUp(compoundFactor - INT_SCALE, APR_SCALE, INT_SCALE);
    }

    function _calculateTvl(uint256 circulatingSupply, uint256 nav, uint256 priceScale) internal pure returns (uint256) {
        return Math.mulDiv(circulatingSupply, nav, priceScale);
    }

    function _calculateRedemptionVaultRefillAmount(
        uint256 tvl,
        uint16 vaultTargetBps,
        uint16 maxBasisPoints,
        uint8 assetDecimals,
        uint8 managedTokenDecimals,
        uint256 currentRedemptionVaultBalance,
        uint256 assetNetAmount
    ) internal pure returns (uint256) {
        if (vaultTargetBps == 0 || assetNetAmount == 0) {
            return 0;
        }

        uint256 targetInAssetDecimals = Math.mulDiv(
            tvl, uint256(vaultTargetBps) * 10 ** assetDecimals, uint256(maxBasisPoints) * 10 ** managedTokenDecimals
        );

        if (targetInAssetDecimals <= currentRedemptionVaultBalance) {
            return 0;
        }

        uint256 deficit = targetInAssetDecimals - currentRedemptionVaultBalance;
        return deficit < assetNetAmount ? deficit : assetNetAmount;
    }

    /// @notice TVL fraction the Prop AMM curve treats as its hard wall: the lower of the refill
    /// target and the hard-wall target, ignoring one that is zero (not set). Zero when neither is
    /// set; the curve then prices against the vault's whole balance.
    function _curveTargetBps(uint16 refillTargetBps, uint16 hardWallTargetBps) internal pure returns (uint16) {
        if (refillTargetBps == 0) return hardWallTargetBps;
        if (hardWallTargetBps == 0) return refillTargetBps;
        return refillTargetBps < hardWallTargetBps ? refillTargetBps : hardWallTargetBps;
    }

    function _powFixed(uint256 base, uint256 exp, uint256 scale) private pure returns (uint256) {
        uint256 acc = scale;
        while (exp > 0) {
            if ((exp & 1) == 1) {
                acc = _mulDivHalfUp(acc, base, scale);
            }
            exp >>= 1;
            if (exp > 0) {
                base = _mulDivHalfUp(base, base, scale);
            }
        }

        return acc;
    }

    function _mulDivHalfUp(uint256 a, uint256 b, uint256 denominator) private pure returns (uint256) {
        uint256 result = Math.mulDiv(a, b, denominator);
        uint256 remainder = mulmod(a, b, denominator);
        uint256 halfDenominator = denominator / 2 + denominator % 2;
        if (remainder >= halfDenominator) {
            return result + 1;
        }
        return result;
    }
}
