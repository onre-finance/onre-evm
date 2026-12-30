// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ConfigurableVaultKind} from "../types/OnReTypes.sol";
import {LibOnReValidation} from "../libraries/LibOnReValidation.sol";
import {LibOnReVault} from "../libraries/LibOnReVault.sol";

contract OnReConfigurableVaultFacet {
    function createConfigurableVault(
        ConfigurableVaultKind kind,
        uint64 vaultInstanceId,
        address withdrawalDestination,
        uint16 refillTargetBps
    ) external returns (bytes32 vaultId) {
        vaultId = LibOnReVault._createConfigurableVault(kind, vaultInstanceId, withdrawalDestination, refillTargetBps);
    }

    function updateConfigurableVault(bytes32 vaultId, address withdrawalDestination, uint16 refillTargetBps) external {
        LibOnReVault._updateConfigurableVault(vaultId, withdrawalDestination, refillTargetBps);
    }

    function setLiquidityVaultSettings(bytes32 vaultId, uint16 refillShareBps, uint16 hardWallTargetBps) external {
        LibOnReVault._setLiquidityVaultSettings(vaultId, refillShareBps, hardWallTargetBps);
    }

    function depositConfigurableVault(bytes32 vaultId, address token, uint256 amount) external {
        LibOnReVault._depositConfigurableVault(vaultId, token, amount);
    }

    /// @notice Withdraw a nonzero amount to the vault's configured destination.
    function withdrawConfigurableVault(bytes32 vaultId, address token, uint256 amount)
        external
        returns (uint256 withdrawnAmount)
    {
        withdrawnAmount = LibOnReVault._withdrawConfigurableVault(vaultId, token, amount);
    }

    /// @notice Withdraw the token's full logical vault balance to the configured destination.
    function withdrawAllConfigurableVault(bytes32 vaultId, address token) external returns (uint256 withdrawnAmount) {
        withdrawnAmount = LibOnReVault._withdrawAllConfigurableVault(vaultId, token);
    }

    function configurableVaultBalance(bytes32 vaultId, address token) external view returns (uint256) {
        LibOnReValidation._requireConfigurableVault(vaultId);
        return LibOnReVault._balance(vaultId, token);
    }
}
