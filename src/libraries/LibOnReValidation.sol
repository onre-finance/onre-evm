// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    ConfigurableVaultNotFoundError,
    FeeConfigDisabledError,
    FeeConfigNotFoundError,
    FeeConfigTokenDecimalsMismatchError,
    FulfillmentRequestNotFoundError,
    InvalidConfigurableVaultKindError,
    InvalidOfferDirectionError,
    InvalidTokenError,
    KilledError,
    OfferConfigDisabledError,
    OfferConfigNotFoundError,
    PricerDisabledError,
    PricerNotFoundError,
    QuoterDisabledError,
    QuoterNotFoundError,
    TokenNotRegisteredError
} from "../types/OnReAppErrors.sol";
import {
    ConfigurableVault,
    ConfigurableVaultKind,
    FeeConfig,
    FulfillmentRequest,
    OfferAccess,
    OfferConfig,
    OfferDirection,
    OfferExecution,
    OfferFlow,
    ManagedTokenConfig,
    Pricer,
    Quoter
} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {OnReIds} from "./OnReIds.sol";

/// @notice Shared authorization and storage validation used by domain libraries.
library LibOnReValidation {
    function _enforceRole(bytes32 role) internal view {
        LibOnReAccessControl._checkRole(role);
    }

    function _requireRegisteredManagedToken(address managedToken) internal view {
        if (!_isManagedToken(managedToken)) {
            revert TokenNotRegisteredError(managedToken);
        }
    }

    function _requireEnabledManagedToken(address managedToken) internal view {
        ManagedTokenConfig storage config = LibOnReStorage._appStorage().managedTokenConfigs[managedToken];
        if (!config.exists) revert TokenNotRegisteredError(managedToken);
        if (!config.enabled) revert InvalidTokenError();
    }

    function _isManagedToken(address token) internal view returns (bool) {
        return LibOnReStorage._appStorage().managedTokenConfigs[token].exists;
    }

    function _requirePricer(bytes32 pricerId) internal view returns (Pricer storage pricer) {
        pricer = LibOnReStorage._appStorage().pricers[pricerId];
        if (!pricer.exists) revert PricerNotFoundError(pricerId);
    }

    function _requireExecutablePricer(bytes32 pricerId) internal view returns (Pricer storage pricer) {
        pricer = _requirePricer(pricerId);
        if (!pricer.enabled) revert PricerDisabledError(pricerId);
        _requireEnabledManagedToken(pricer.managedToken);
    }

    function _requireQuoter(bytes32 quoterId) internal view returns (Quoter storage quoter) {
        quoter = LibOnReStorage._appStorage().quoters[quoterId];
        if (!quoter.exists) revert QuoterNotFoundError(quoterId);
    }

    function _requireExecutableQuoter(bytes32 quoterId) internal view returns (Quoter storage quoter) {
        quoter = _requireQuoter(quoterId);
        if (!quoter.enabled) revert QuoterDisabledError(quoterId);
    }

    function _requireFeeConfig(bytes32 feeConfigId) internal view returns (FeeConfig storage feeConfig) {
        feeConfig = LibOnReStorage._appStorage().feeConfigs[feeConfigId];
        if (!feeConfig.exists) revert FeeConfigNotFoundError(feeConfigId);
    }

    function _requireExecutableFeeConfig(bytes32 feeConfigId) internal view returns (FeeConfig storage feeConfig) {
        feeConfig = _requireFeeConfig(feeConfigId);
        if (!feeConfig.enabled) revert FeeConfigDisabledError(feeConfigId);
    }

    /// @dev The fee config an offer executes against: enabled, and bound to the offer's input-token
    /// decimals or unbound. Every execution path (take, preview, worker request and fill) reads the
    /// fee config through here.
    function _requireExecutableOfferFeeConfig(OfferConfig storage offer)
        internal
        view
        returns (FeeConfig storage feeConfig)
    {
        bytes32 feeConfigId = offer.feeConfigId;
        feeConfig = _requireExecutableFeeConfig(feeConfigId);
        _requireFeeConfigTokenDecimals(feeConfigId, feeConfig, offer);
    }

    /// @dev A fee config bound to input-token decimals (nonzero) may only serve offers whose input
    /// token has those decimals. An unbound config (zero) serves any offer.
    function _requireFeeConfigTokenDecimals(bytes32 feeConfigId, FeeConfig storage feeConfig, OfferConfig storage offer)
        internal
        view
    {
        uint8 feeConfigTokenDecimals = feeConfig.tokenDecimals;
        if (feeConfigTokenDecimals == 0) return;
        uint8 offerTokenInDecimals = offer.tokenInDecimals;
        if (feeConfigTokenDecimals != offerTokenInDecimals) {
            revert FeeConfigTokenDecimalsMismatchError(feeConfigId, feeConfigTokenDecimals, offerTokenInDecimals);
        }
    }

    function _requireConfigurableVault(bytes32 vaultId) internal view returns (ConfigurableVault storage vault) {
        vault = LibOnReStorage._appStorage().configurableVaults[vaultId];
        if (!vault.exists) revert ConfigurableVaultNotFoundError(vaultId);
    }

    function _requireVaultKind(bytes32 vaultId, ConfigurableVaultKind expectedKind)
        internal
        view
        returns (ConfigurableVault storage vault)
    {
        vault = _requireConfigurableVault(vaultId);
        if (vault.kind != expectedKind) {
            revert InvalidConfigurableVaultKindError(vaultId, uint8(expectedKind), uint8(vault.kind));
        }
    }

    function _requireOfferConfig(bytes32 offerConfigId) internal view returns (OfferConfig storage offerConfig) {
        offerConfig = LibOnReStorage._appStorage().offerConfigs[offerConfigId];
        if (!offerConfig.exists) revert OfferConfigNotFoundError(offerConfigId);
    }

    function _requireExecutableOfferConfig(bytes32 offerConfigId)
        internal
        view
        returns (OfferConfig storage offerConfig)
    {
        if (LibOnReStorage._appStorage().isKilled) {
            revert KilledError();
        }
        offerConfig = _requireOfferConfig(offerConfigId);
        if (!offerConfig.enabled) revert OfferConfigDisabledError(offerConfigId);
        bytes32 pricerId = _offerPricerId(offerConfig);
        _requireExecutablePricer(pricerId);
        // BUFFER accrues at the canonical Pricer on every supply change, so a trade priced by
        // another instance needs the canonical one as well.
        address managedToken = _offerManagedToken(offerConfig);
        bytes32 canonicalPricerId = OnReIds._usdPricerId(managedToken);
        if (pricerId != canonicalPricerId && LibOnReStorage._appStorage().bufferStates[managedToken].exists) {
            _requireExecutablePricer(canonicalPricerId);
        }
        _requireExecutableQuoter(offerConfig.quoterId);
        _requireExecutableOfferFeeConfig(offerConfig);
    }

    /// @dev The Pricer that prices the offer's trades: its selected instance, or the managed
    /// token's canonical USD Pricer when none is selected. Assignment checked that a selected
    /// Pricer prices this managed token in USD, and neither can change afterwards.
    function _offerPricerId(OfferConfig storage offerConfig) internal view returns (bytes32 pricerId) {
        pricerId = offerConfig.pricerId;
        if (pricerId == bytes32(0)) pricerId = OnReIds._usdPricerId(_offerManagedToken(offerConfig));
    }

    function _offerManagedToken(OfferConfig storage offerConfig) internal view returns (address) {
        if (offerConfig.direction == OfferDirection.AssetToManaged) return offerConfig.tokenOut;
        if (offerConfig.direction == OfferDirection.ManagedToAsset) return offerConfig.tokenIn;
        revert InvalidOfferDirectionError();
    }

    /// @dev Legacy three-way flow still reported by `getOfferConfig` and the offer events.
    /// A permissioned worker offer has no legacy equivalent and reports `Worker`.
    function _legacyFlow(OfferConfig storage offerConfig) internal view returns (OfferFlow) {
        if (offerConfig.execution == OfferExecution.Worker) return OfferFlow.Worker;
        return offerConfig.access == OfferAccess.Permissioned ? OfferFlow.Permissioned : OfferFlow.Permissionless;
    }

    function _requireFulfillmentRequest(bytes32 fulfillmentRequestId)
        internal
        view
        returns (FulfillmentRequest storage request)
    {
        request = LibOnReStorage._appStorage().fulfillmentRequests[fulfillmentRequestId];
        if (!request.exists) {
            revert FulfillmentRequestNotFoundError(fulfillmentRequestId);
        }
    }
}
