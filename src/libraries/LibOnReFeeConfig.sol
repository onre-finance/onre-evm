// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    FeeConfigAlreadyExistsError,
    FeeConfigTokenDecimalsAlreadySetError,
    InvalidAmountError,
    InvalidDecimalsError,
    InvalidFeeError,
    NoChangeError
} from "../types/OnReAppErrors.sol";
import {
    FeeConfigCreated,
    FeeConfigEnabledSet,
    FeeConfigTokenDecimalsSet,
    FeeConfigUpdated
} from "../types/OnReAppEvents.sol";
import {ConfigurableVaultKind, FeeConfig} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {OnReIds} from "./OnReIds.sol";
import {OnReMath} from "./OnReMath.sol";
import {MAX_BASIS_POINTS, MAX_TOKEN_DECIMALS} from "./OnReConstants.sol";

/// @notice Reusable fee-policy configuration and fee calculation.
library LibOnReFeeConfig {
    uint16 internal constant MAX_ALLOWED_FEE_BPS = 1_000;

    function _createFeeConfig(
        uint64 feeConfigInstanceId,
        uint16 basisPoints,
        uint256 minimumFeeAmount,
        bytes32 feeVaultId
    ) internal returns (bytes32 feeConfigId) {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        _validateFeePolicy(basisPoints, feeVaultId);

        feeConfigId = OnReIds._feeConfigId(feeConfigInstanceId);
        FeeConfig storage feeConfig = LibOnReStorage._appStorage().feeConfigs[feeConfigId];
        if (feeConfig.exists) revert FeeConfigAlreadyExistsError(feeConfigId);

        feeConfig.feeConfigId = feeConfigInstanceId;
        feeConfig.basisPoints = basisPoints;
        feeConfig.minimumFeeAmount = minimumFeeAmount;
        feeConfig.feeVaultId = feeVaultId;
        feeConfig.enabled = true;
        feeConfig.exists = true;
        emit FeeConfigCreated(feeConfigId, feeConfigInstanceId, basisPoints, minimumFeeAmount, feeVaultId);
    }

    function _updateFeeConfig(bytes32 feeConfigId, uint16 basisPoints, uint256 minimumFeeAmount, bytes32 feeVaultId)
        internal
    {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        _validateFeePolicy(basisPoints, feeVaultId);
        FeeConfig storage feeConfig = LibOnReValidation._requireFeeConfig(feeConfigId);
        if (
            feeConfig.basisPoints == basisPoints && feeConfig.minimumFeeAmount == minimumFeeAmount
                && feeConfig.feeVaultId == feeVaultId
        ) {
            revert NoChangeError();
        }

        feeConfig.basisPoints = basisPoints;
        feeConfig.minimumFeeAmount = minimumFeeAmount;
        feeConfig.feeVaultId = feeVaultId;
        emit FeeConfigUpdated(feeConfigId, basisPoints, minimumFeeAmount, feeVaultId);
    }

    function _setFeeConfigEnabled(bytes32 feeConfigId, bool enabled) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        FeeConfig storage feeConfig = LibOnReValidation._requireFeeConfig(feeConfigId);
        if (feeConfig.enabled == enabled) revert NoChangeError();
        feeConfig.enabled = enabled;
        emit FeeConfigEnabledSet(feeConfigId, enabled);
    }

    /// @notice Binds a fee config to the input-token decimals its minimum fee is denominated in.
    /// @dev Set once: a bound config can never be rebound, not even to the same value. Zero is
    /// the unbound state, so a 0-decimals input token cannot be bound. Offers are not indexed by
    /// fee config, so this does not check offers that already use the config: one whose input
    /// decimals differ reverts at execution until its references point to another fee config.
    function _setFeeConfigTokenDecimals(bytes32 feeConfigId, uint8 tokenDecimals) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        FeeConfig storage feeConfig = LibOnReValidation._requireFeeConfig(feeConfigId);
        if (tokenDecimals == 0 || tokenDecimals > MAX_TOKEN_DECIMALS) revert InvalidDecimalsError();
        uint8 currentTokenDecimals = feeConfig.tokenDecimals;
        if (currentTokenDecimals != 0) revert FeeConfigTokenDecimalsAlreadySetError(feeConfigId, currentTokenDecimals);
        feeConfig.tokenDecimals = tokenDecimals;
        emit FeeConfigTokenDecimalsSet(feeConfigId, tokenDecimals);
    }

    function _calculateFee(uint256 grossInputAmount, FeeConfig storage feeConfig)
        internal
        view
        returns (uint256 feeAmount)
    {
        feeAmount = OnReMath._calculateFee(grossInputAmount, feeConfig.basisPoints, MAX_BASIS_POINTS);
        if (feeConfig.minimumFeeAmount > feeAmount) feeAmount = feeConfig.minimumFeeAmount;
        if (feeAmount >= grossInputAmount) revert InvalidAmountError();
    }

    function _validateFeePolicy(uint16 basisPoints, bytes32 feeVaultId) private view {
        if (basisPoints > MAX_ALLOWED_FEE_BPS) revert InvalidFeeError();
        LibOnReValidation._requireVaultKind(feeVaultId, ConfigurableVaultKind.Fee);
    }
}
