// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAppConfig} from "../IAppConfig.sol";
import {
    ConfigurableVault,
    FeeConfig,
    FulfillmentRequest,
    OfferConfig,
    ManagedTokenConfig,
    Pricer,
    PricingVector,
    PropAmmState,
    Quoter
} from "../types/OnReTypes.sol";
import {LibOnReView} from "../libraries/LibOnReView.sol";

contract OnReViewFacet is IAppConfig {
    function getManagedTokenConfig(address managedToken) external view returns (ManagedTokenConfig memory) {
        return LibOnReView._getManagedTokenConfig(managedToken);
    }

    function getPricer(bytes32 pricerId) external view returns (Pricer memory) {
        return LibOnReView._getPricer(pricerId);
    }

    function getPricingVector(bytes32 pricerId, uint8 vectorIndex) external view returns (PricingVector memory) {
        return LibOnReView._getPricingVector(pricerId, vectorIndex);
    }

    function getQuoter(bytes32 quoterId) external view returns (Quoter memory) {
        return LibOnReView._getQuoter(quoterId);
    }

    function getPropAmmState(bytes32 quoterId) external view returns (PropAmmState memory) {
        return LibOnReView._getPropAmmState(quoterId);
    }

    function getFeeConfig(bytes32 feeConfigId) external view returns (FeeConfig memory) {
        return LibOnReView._getFeeConfig(feeConfigId);
    }

    /// @notice The stored offer, every field included.
    function getOfferConfig(bytes32 offerConfigId) external view returns (OfferConfig memory) {
        return LibOnReView._getOfferConfig(offerConfigId);
    }

    /// @notice Whether `account` may take the Whitelisted offer `offerConfigId`.
    function isWhitelisted(bytes32 offerConfigId, address account) external view returns (bool) {
        return LibOnReView._isWhitelisted(offerConfigId, account);
    }

    function getFulfillmentRequest(bytes32 fulfillmentRequestId) external view returns (FulfillmentRequest memory) {
        return LibOnReView._getFulfillmentRequest(fulfillmentRequestId);
    }

    function getConfigurableVault(bytes32 vaultId) external view returns (ConfigurableVault memory) {
        return LibOnReView._getConfigurableVault(vaultId);
    }

    function getExcludedSupplyAccounts(address managedToken) external view returns (address[] memory) {
        return LibOnReView._getExcludedSupplyAccounts(managedToken);
    }

    function appConfig() external view override returns (bool isKilled, address approver1, address approver2) {
        (isKilled, approver1, approver2) = LibOnReView._appConfig();
    }

    function permissionlessSettlementAccount() external view returns (address) {
        return LibOnReView._permissionlessSettlementAccount();
    }
}
