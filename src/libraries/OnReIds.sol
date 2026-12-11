// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ConfigurableVaultKind, PricingDenomination, QuoterKind} from "../types/OnReTypes.sol";

library OnReIds {
    uint64 internal constant CANONICAL_PRICER_INSTANCE_ID = 0;
    uint64 internal constant BUFFER_RESERVE_VAULT_INSTANCE_ID = 0;
    uint64 internal constant BUFFER_MANAGEMENT_FEE_VAULT_INSTANCE_ID = 1;
    uint64 internal constant BUFFER_PERFORMANCE_FEE_VAULT_INSTANCE_ID = 2;

    bytes32 internal constant BUFFER_RESERVE_VAULT_SEED = keccak256("onre.buffer_reserve_vault");
    bytes32 internal constant BUFFER_MANAGEMENT_FEE_VAULT_SEED = keccak256("onre.buffer_management_fee_vault");
    bytes32 internal constant BUFFER_PERFORMANCE_FEE_VAULT_SEED = keccak256("onre.buffer_performance_fee_vault");
    bytes32 internal constant PRICER_SEED = keccak256("onre.pricer");
    bytes32 internal constant QUOTER_SEED = keccak256("onre.quoter");
    bytes32 internal constant FEE_CONFIG_SEED = keccak256("onre.fee_config");
    bytes32 internal constant CONFIGURABLE_VAULT_SEED = keccak256("onre.configurable_vault");
    bytes32 internal constant OFFER_CONFIG_SEED = keccak256("onre.offer_config");
    bytes32 internal constant FULFILLMENT_REQUEST_SEED = keccak256("onre.fulfillment_request");

    /// @dev Instance 0 is the canonical Pricer and keeps the three-word hash Pricers had before
    /// instance IDs, so existing Pricers keep their ID. Other instances hash four words, which
    /// cannot collide with it.
    function _pricerId(address managedToken, PricingDenomination denomination, uint64 instanceId)
        internal
        pure
        returns (bytes32)
    {
        if (instanceId == CANONICAL_PRICER_INSTANCE_ID) {
            return keccak256(abi.encode(PRICER_SEED, managedToken, denomination));
        }
        return keccak256(abi.encode(PRICER_SEED, managedToken, denomination, instanceId));
    }

    /// @dev The canonical USD Pricer: the token-wide price for BUFFER, market stats and liquidity
    /// targets, and the Pricer of every offer that does not select another instance.
    function _usdPricerId(address managedToken) internal pure returns (bytes32) {
        return _pricerId(managedToken, PricingDenomination.Usd, CANONICAL_PRICER_INSTANCE_ID);
    }

    function _quoterId(QuoterKind kind, uint64 quoterId_) internal pure returns (bytes32) {
        return keccak256(abi.encode(QUOTER_SEED, kind, quoterId_));
    }

    function _feeConfigId(uint64 feeConfigId_) internal pure returns (bytes32) {
        return keccak256(abi.encode(FEE_CONFIG_SEED, feeConfigId_));
    }

    function _configurableVaultId(ConfigurableVaultKind kind, uint64 vaultId_) internal pure returns (bytes32) {
        return keccak256(abi.encode(CONFIGURABLE_VAULT_SEED, kind, vaultId_));
    }

    function _bufferReserveVaultId(address managedToken) internal pure returns (bytes32) {
        return keccak256(abi.encode(BUFFER_RESERVE_VAULT_SEED, managedToken));
    }

    function _bufferManagementFeeVaultId(address managedToken) internal pure returns (bytes32) {
        return keccak256(abi.encode(BUFFER_MANAGEMENT_FEE_VAULT_SEED, managedToken));
    }

    function _bufferPerformanceFeeVaultId(address managedToken) internal pure returns (bytes32) {
        return keccak256(abi.encode(BUFFER_PERFORMANCE_FEE_VAULT_SEED, managedToken));
    }

    /// @dev Offers created before instance IDs hashed their flow in this position. Both encode
    /// as one word, so those offers keep their ID as the instance equal to their flow ordinal.
    function _offerConfigId(address tokenIn, address tokenOut, uint64 instanceId) internal pure returns (bytes32) {
        return keccak256(abi.encode(OFFER_CONFIG_SEED, tokenIn, tokenOut, instanceId));
    }

    function _fulfillmentRequestId(bytes32 offerConfigId_, address user, uint64 requestId)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(FULFILLMENT_REQUEST_SEED, offerConfigId_, user, requestId));
    }
}
