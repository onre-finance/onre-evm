// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnRePricer} from "../libraries/LibOnRePricer.sol";
import {OnReIds} from "../libraries/OnReIds.sol";
import {PricingDenomination, PricingVector} from "../types/OnReTypes.sol";

contract OnRePricerFacet {
    /// @notice Creates the managed token's canonical Pricer (instance 0).
    function createPricer(address managedToken, PricingDenomination denomination) external returns (bytes32 pricerId) {
        pricerId = LibOnRePricer._createPricer(managedToken, denomination, OnReIds.CANONICAL_PRICER_INSTANCE_ID);
    }

    /// @notice Creates a further Pricer of the managed token that an offer can select.
    function createPricerInstance(address managedToken, PricingDenomination denomination, uint64 instanceId)
        external
        returns (bytes32 pricerId)
    {
        pricerId = LibOnRePricer._createPricer(managedToken, denomination, instanceId);
    }

    function addPricingVector(bytes32 pricerId, PricingVector calldata vector) external {
        LibOnRePricer._addPricingVector(pricerId, vector);
    }

    function deletePricingVector(bytes32 pricerId, uint64 startTime) external {
        LibOnRePricer._deletePricingVector(pricerId, startTime);
    }

    function deleteAllPricingVectors(bytes32 pricerId) external {
        LibOnRePricer._deleteAllPricingVectors(pricerId);
    }

    function setPricerEnabled(bytes32 pricerId, bool enabled) external {
        LibOnRePricer._setPricerEnabled(pricerId, enabled);
    }

    function currentPrice(bytes32 pricerId) external view returns (uint256) {
        return LibOnRePricer._currentPrice(pricerId);
    }
}
