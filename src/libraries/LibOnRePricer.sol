// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    DuplicateVectorStartTimeError,
    InvalidAmountError,
    InvalidPricerAprError,
    InvalidVectorOrderError,
    NoActiveVectorError,
    NoChangeError,
    PricerAlreadyExistsError,
    TooManyVectorsError,
    VectorBaseTimeAfterStartTimeError,
    VectorNotFoundError,
    VectorStartTimeInPastError
} from "../types/OnReAppErrors.sol";
import {
    AllPricingVectorsDeleted,
    PricerCreated,
    PricerInstanceCreated,
    PricerEnabledSet,
    PricingVectorAdded,
    PricingVectorDeleted,
    PricingVectorEvicted
} from "../types/OnReAppEvents.sol";
import {Pricer, PricingDenomination, PricingVector} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {OnReIds} from "./OnReIds.sol";
import {OnReMath} from "./OnReMath.sol";

/// @notice Reusable USD price production for managed tokens.
library LibOnRePricer {
    uint8 internal constant MAX_VECTORS = 10;
    // Step pricing projects to the interval end; cap that lookahead at one day.
    uint64 internal constant MAX_PRICE_FIX_DURATION = 1 days;
    // 100% in APR_SCALE units; matches the Solana program's MAX_PRICER_APR.
    uint64 internal constant MAX_PRICER_APR = 1_000_000;

    /// @dev Any number of instances may price one managed token; instance 0 is the canonical one.
    function _createPricer(address managedToken, PricingDenomination denomination, uint64 instanceId)
        internal
        returns (bytes32 pricerId)
    {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        LibOnReValidation._requireEnabledManagedToken(managedToken);

        pricerId = OnReIds._pricerId(managedToken, denomination, instanceId);
        Pricer storage pricer = LibOnReStorage._appStorage().pricers[pricerId];
        if (pricer.exists) revert PricerAlreadyExistsError(pricerId);

        pricer.managedToken = managedToken;
        pricer.denomination = denomination;
        pricer.enabled = true;
        pricer.exists = true;
        emit PricerCreated(pricerId, managedToken, denomination);
        emit PricerInstanceCreated(pricerId, instanceId);
    }

    function _addPricingVector(bytes32 pricerId, PricingVector calldata vector) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Pricer storage pricer = LibOnReValidation._requirePricer(pricerId);
        if (
            vector.startTime == 0 || vector.baseTime == 0 || vector.basePrice == 0 || vector.priceFixDuration == 0
                || vector.priceFixDuration > MAX_PRICE_FIX_DURATION
        ) {
            revert InvalidAmountError();
        }
        if (vector.apr > MAX_PRICER_APR) revert InvalidPricerAprError(vector.apr);
        if (vector.baseTime > vector.startTime) {
            revert VectorBaseTimeAfterStartTimeError(vector.baseTime, vector.startTime);
        }

        uint64 currentTime = uint64(block.timestamp);
        if (vector.startTime < currentTime) {
            revert VectorStartTimeInPastError(vector.startTime, currentTime);
        }

        uint8 vectorCount = pricer.vectorCount;
        if (vectorCount > 0) {
            uint64 latestStartTime = pricer.vectors[vectorCount - 1].startTime;
            if (vector.startTime == latestStartTime) {
                revert DuplicateVectorStartTimeError(vector.startTime);
            }
            if (vector.startTime < latestStartTime) revert InvalidVectorOrderError();
        }

        _cleanOldPricingVectors(pricerId, pricer, vector.startTime, currentTime);
        vectorCount = pricer.vectorCount;
        if (vectorCount >= MAX_VECTORS) revert TooManyVectorsError();

        pricer.vectors[vectorCount] = vector;
        pricer.vectorCount = vectorCount + 1;
        emit PricingVectorAdded(
            pricerId, vector.startTime, vector.baseTime, vector.basePrice, vector.apr, vector.priceFixDuration
        );
    }

    function _deletePricingVector(bytes32 pricerId, uint64 startTime) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        // forge-lint: disable-next-line(block-timestamp)
        if (startTime <= block.timestamp) {
            revert VectorStartTimeInPastError(startTime, uint64(block.timestamp));
        }

        Pricer storage pricer = LibOnReValidation._requirePricer(pricerId);
        uint8 vectorCount = pricer.vectorCount;
        uint8 vectorIndex = type(uint8).max;
        for (uint8 i; i < vectorCount; ++i) {
            if (pricer.vectors[i].startTime == startTime) {
                vectorIndex = i;
                break;
            }
        }
        if (vectorIndex == type(uint8).max) revert VectorNotFoundError(startTime);

        _removePricingVectorAt(pricer, vectorIndex);
        emit PricingVectorDeleted(pricerId, startTime);
    }

    function _deleteAllPricingVectors(bytes32 pricerId) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Pricer storage pricer = LibOnReValidation._requirePricer(pricerId);
        uint8 deletedCount = pricer.vectorCount;
        for (uint8 i; i < deletedCount; ++i) {
            delete pricer.vectors[i];
        }
        pricer.vectorCount = 0;
        emit AllPricingVectorsDeleted(pricerId, deletedCount);
    }

    function _setPricerEnabled(bytes32 pricerId, bool enabled) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Pricer storage pricer = LibOnReValidation._requirePricer(pricerId);
        if (pricer.enabled == enabled) revert NoChangeError();
        pricer.enabled = enabled;
        emit PricerEnabledSet(pricerId, enabled);
    }

    function _currentPrice(bytes32 pricerId) internal view returns (uint256) {
        Pricer storage pricer = LibOnReValidation._requireExecutablePricer(pricerId);
        return _calculatePricingVectorPriceAt(_activePricingVector(pricerId, pricer), block.timestamp);
    }

    function _activePricingVector(bytes32 pricerId, Pricer storage pricer)
        internal
        view
        returns (PricingVector storage)
    {
        return pricer.vectors[_activePricingVectorIndex(pricerId, pricer)];
    }

    function _activePricingVectorIndex(bytes32 pricerId, Pricer storage pricer) internal view returns (uint8) {
        for (uint8 i = pricer.vectorCount; i > 0;) {
            unchecked {
                --i;
            }
            // forge-lint: disable-next-line(block-timestamp)
            if (pricer.vectors[i].startTime <= block.timestamp) return i;
        }
        revert NoActiveVectorError(pricerId);
    }

    function _calculatePricingVectorPriceAt(PricingVector storage vector, uint256 timestamp)
        internal
        view
        returns (uint256)
    {
        return OnReMath._calculateStepPrice(
            vector.apr, vector.basePrice, vector.baseTime, vector.priceFixDuration, timestamp
        );
    }

    function _cleanOldPricingVectors(bytes32 pricerId, Pricer storage pricer, uint64 newStartTime, uint64 currentTime)
        private
    {
        uint8 vectorCount = pricer.vectorCount;
        if (vectorCount < 2) return;

        uint64 activeStartTime = newStartTime == currentTime ? newStartTime : 0;
        if (activeStartTime == 0) {
            for (uint8 i = vectorCount; i > 0;) {
                unchecked {
                    --i;
                }
                uint64 candidateStartTime = pricer.vectors[i].startTime;
                if (candidateStartTime <= currentTime) {
                    activeStartTime = candidateStartTime;
                    break;
                }
            }
        }
        if (activeStartTime == 0) return;

        uint64 previousStartTime = 0;
        for (uint8 i; i < vectorCount; ++i) {
            uint64 candidateStartTime = pricer.vectors[i].startTime;
            if (candidateStartTime < activeStartTime && candidateStartTime > previousStartTime) {
                previousStartTime = candidateStartTime;
            }
        }
        if (previousStartTime == 0) return;

        uint8 writeIndex = 0;
        for (uint8 readIndex; readIndex < vectorCount; ++readIndex) {
            uint64 startTime = pricer.vectors[readIndex].startTime;
            bool evict = startTime < activeStartTime && startTime != previousStartTime;
            if (evict) {
                emit PricingVectorEvicted(pricerId, startTime);
            } else {
                if (writeIndex != readIndex) pricer.vectors[writeIndex] = pricer.vectors[readIndex];
                unchecked {
                    ++writeIndex;
                }
            }
        }

        for (uint8 i = writeIndex; i < vectorCount; ++i) {
            delete pricer.vectors[i];
        }
        pricer.vectorCount = writeIndex;
    }

    function _removePricingVectorAt(Pricer storage pricer, uint8 vectorIndex) private {
        uint8 lastIndex = pricer.vectorCount - 1;
        for (uint8 i = vectorIndex; i < lastIndex; ++i) {
            pricer.vectors[i] = pricer.vectors[i + 1];
        }
        delete pricer.vectors[lastIndex];
        pricer.vectorCount = lastIndex;
    }
}
