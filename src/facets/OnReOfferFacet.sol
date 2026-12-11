// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ExecutionAccounting, MakeOfferConfigParams, TakeOfferParams} from "../types/OnReTypes.sol";
import {LibOnReFeeConfig} from "../libraries/LibOnReFeeConfig.sol";
import {LibOnReOffer} from "../libraries/LibOnReOffer.sol";
import {LibOnReOfferConfig} from "../libraries/LibOnReOfferConfig.sol";

contract OnReOfferFacet {
    function createFeeConfig(
        uint64 feeConfigInstanceId,
        uint16 basisPoints,
        uint256 minimumFeeAmount,
        bytes32 feeVaultId
    ) external returns (bytes32 feeConfigId) {
        feeConfigId = LibOnReFeeConfig._createFeeConfig(feeConfigInstanceId, basisPoints, minimumFeeAmount, feeVaultId);
    }

    function updateFeeConfig(bytes32 feeConfigId, uint16 basisPoints, uint256 minimumFeeAmount, bytes32 feeVaultId)
        external
    {
        LibOnReFeeConfig._updateFeeConfig(feeConfigId, basisPoints, minimumFeeAmount, feeVaultId);
    }

    function setFeeConfigEnabled(bytes32 feeConfigId, bool enabled) external {
        LibOnReFeeConfig._setFeeConfigEnabled(feeConfigId, enabled);
    }

    /// @notice Binds a fee config to its input-token decimals, once; see `LibOnReFeeConfig`.
    function setFeeConfigTokenDecimals(bytes32 feeConfigId, uint8 tokenDecimals) external {
        LibOnReFeeConfig._setFeeConfigTokenDecimals(feeConfigId, tokenDecimals);
    }

    function makeOfferConfig(MakeOfferConfigParams calldata params) external returns (bytes32 offerConfigId) {
        offerConfigId = LibOnReOfferConfig._makeOfferConfig(params);
    }

    function updateOfferConfigReferences(
        bytes32 offerConfigId,
        bytes32 quoterId,
        bytes32 feeConfigId,
        bytes32 proceedsVaultId,
        bytes32 sourceVaultId
    ) external {
        LibOnReOfferConfig._updateOfferConfigReferences(
            offerConfigId, quoterId, feeConfigId, proceedsVaultId, sourceVaultId
        );
    }

    /// @notice Sets the Liquidity vault that takes custody of the offer's input; zero clears it.
    function setOfferDestinationVault(bytes32 offerConfigId, bytes32 destinationVaultId) external {
        LibOnReOfferConfig._setOfferDestinationVault(offerConfigId, destinationVaultId);
    }

    /// @notice Links an offer to the Prop AMM quoter that records its volume; zero detaches.
    function setOfferPressureQuoter(bytes32 offerConfigId, bytes32 pressureQuoterId) external {
        LibOnReOfferConfig._setOfferPressureQuoter(offerConfigId, pressureQuoterId);
    }

    function setOfferPricer(bytes32 offerConfigId, bytes32 pricerId) external {
        LibOnReOfferConfig._setOfferPricer(offerConfigId, pricerId);
    }

    /// @notice Lets `account` take the Whitelisted offer; see `LibOnReOfferConfig`.
    function addToWhitelist(bytes32 offerConfigId, address account) external {
        LibOnReOfferConfig._addToWhitelist(offerConfigId, account);
    }

    function removeFromWhitelist(bytes32 offerConfigId, address account) external {
        LibOnReOfferConfig._removeFromWhitelist(offerConfigId, account);
    }

    function setOfferConfigEnabled(bytes32 offerConfigId, bool enabled) external {
        LibOnReOfferConfig._setOfferConfigEnabled(offerConfigId, enabled);
    }

    /// @notice One-off migration of offers created before instance IDs; see `LibOnReOfferConfig`.
    function migrateOfferConfigs(bytes32[] calldata offerConfigIds) external returns (uint256 migratedCount) {
        migratedCount = LibOnReOfferConfig._migrateOfferConfigs(offerConfigIds);
    }

    function takeOffer(TakeOfferParams calldata params) external returns (uint256 amountOut) {
        amountOut = LibOnReOffer._takeOffer(params);
    }

    function previewExecution(bytes32 offerConfigId, uint256 grossInputAmount)
        external
        view
        returns (ExecutionAccounting memory accounting)
    {
        accounting = LibOnReOffer._previewExecution(offerConfigId, grossInputAmount);
    }
}
