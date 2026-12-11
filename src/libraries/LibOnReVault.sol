// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    ConfigurableVaultAlreadyExistsError,
    ExactAssetDebitRequiredError,
    ExactAssetTransferRequiredError,
    InsufficientBalanceError,
    InsufficientLiquidityError,
    InvalidConfigurableVaultKindError,
    InvalidAmountError,
    InvalidBasisPointsError,
    KilledError,
    MissingConfigurableVaultDestinationError,
    NoChangeError,
    UnsupportedConfigurableVaultKindError,
    ZeroAddressError,
    ZeroBalanceError
} from "../types/OnReAppErrors.sol";
import {
    ConfigurableVaultAccrued,
    ConfigurableVaultCreated,
    ConfigurableVaultUpdated,
    ConfigurableVaultWithdrawn,
    LiquidityVaultSettingsSet
} from "../types/OnReAppEvents.sol";
import {ConfigurableVault, ConfigurableVaultKind} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {OnReIds} from "./OnReIds.sol";
import {MAX_BASIS_POINTS} from "./OnReConstants.sol";

/// @notice Configuration, accounting, and token movement for reusable vault instances.
library LibOnReVault {
    using SafeERC20 for IERC20;

    function _createConfigurableVault(
        ConfigurableVaultKind kind,
        uint64 vaultInstanceId,
        address withdrawalDestination,
        uint16 refillTargetBps
    ) internal returns (bytes32 vaultId) {
        vaultId = OnReIds._configurableVaultId(kind, vaultInstanceId);
        _createConfigurableVault(vaultId, kind, vaultInstanceId, withdrawalDestination, refillTargetBps);
    }

    function _createDerivedConfigurableVault(bytes32 vaultId, ConfigurableVaultKind kind, uint64 vaultInstanceId)
        internal
    {
        _createConfigurableVault(vaultId, kind, vaultInstanceId, address(0), 0);
    }

    function _createConfigurableVault(
        bytes32 vaultId,
        ConfigurableVaultKind kind,
        uint64 vaultInstanceId,
        address withdrawalDestination,
        uint16 refillTargetBps
    ) private {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        _validateRefillTarget(kind, refillTargetBps);

        ConfigurableVault storage vault = LibOnReStorage._appStorage().configurableVaults[vaultId];
        if (vault.exists) revert ConfigurableVaultAlreadyExistsError(vaultId);

        vault.kind = kind;
        vault.vaultId = vaultInstanceId;
        vault.withdrawalDestination = withdrawalDestination;
        vault.refillTargetBps = refillTargetBps;
        vault.exists = true;
        emit ConfigurableVaultCreated(vaultId, kind, vaultInstanceId, withdrawalDestination, refillTargetBps);
    }

    function _updateConfigurableVault(bytes32 vaultId, address withdrawalDestination, uint16 refillTargetBps) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        ConfigurableVault storage vault = LibOnReValidation._requireConfigurableVault(vaultId);
        _validateRefillTarget(vault.kind, refillTargetBps);
        if (vault.withdrawalDestination == withdrawalDestination && vault.refillTargetBps == refillTargetBps) {
            revert NoChangeError();
        }

        vault.withdrawalDestination = withdrawalDestination;
        vault.refillTargetBps = refillTargetBps;
        emit ConfigurableVaultUpdated(vaultId, withdrawalDestination, refillTargetBps);
    }

    /// @notice Sets how much of each buy refills a Liquidity vault and the Prop AMM hard-wall target.
    /// @dev Only Liquidity vaults have these settings, each at most 10,000 bps.
    function _setLiquidityVaultSettings(bytes32 vaultId, uint16 refillShareBps, uint16 hardWallTargetBps) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        ConfigurableVault storage vault = LibOnReValidation._requireConfigurableVault(vaultId);
        if (vault.kind != ConfigurableVaultKind.Liquidity) {
            revert InvalidConfigurableVaultKindError(vaultId, uint8(ConfigurableVaultKind.Liquidity), uint8(vault.kind));
        }
        if (refillShareBps > MAX_BASIS_POINTS || hardWallTargetBps > MAX_BASIS_POINTS) {
            revert InvalidBasisPointsError();
        }
        if (vault.refillShareBps == refillShareBps && vault.hardWallTargetBps == hardWallTargetBps) {
            revert NoChangeError();
        }
        vault.refillShareBps = refillShareBps;
        vault.hardWallTargetBps = hardWallTargetBps;
        emit LiquidityVaultSettingsSet(vaultId, refillShareBps, hardWallTargetBps);
    }

    function _depositConfigurableVault(bytes32 vaultId, address token, uint256 amount) internal {
        LibOnReValidation._requireConfigurableVault(vaultId);
        if (token == address(0)) revert ZeroAddressError();
        if (amount == 0) revert InvalidAmountError();

        _transferExactTokenAmountFrom(token, msg.sender, address(this), amount);
        _accrue(vaultId, token, amount);
    }

    function _withdrawConfigurableVault(bytes32 vaultId, address token, uint256 amount)
        internal
        returns (uint256 withdrawnAmount)
    {
        if (amount == 0) revert InvalidAmountError();
        address destination = _requireWithdrawalDestination(vaultId, token);
        _withdrawToDestination(vaultId, token, destination, amount);
        return amount;
    }

    function _withdrawAllConfigurableVault(bytes32 vaultId, address token) internal returns (uint256 withdrawnAmount) {
        address destination = _requireWithdrawalDestination(vaultId, token);
        withdrawnAmount = _balance(vaultId, token);
        if (withdrawnAmount == 0) revert ZeroBalanceError();
        _withdrawToDestination(vaultId, token, destination, withdrawnAmount);
    }

    function _requireWithdrawalDestination(bytes32 vaultId, address token) private view returns (address destination) {
        if (LibOnReStorage._appStorage().isKilled) revert KilledError();
        if (token == address(0)) revert ZeroAddressError();
        ConfigurableVault storage vault = LibOnReValidation._requireConfigurableVault(vaultId);
        ConfigurableVaultKind kind = vault.kind;
        if (
            kind == ConfigurableVaultKind.Liquidity || kind == ConfigurableVaultKind.BufferReserve
                || kind == ConfigurableVaultKind.Haircut
        ) {
            LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        } else if (kind != ConfigurableVaultKind.Fee && kind != ConfigurableVaultKind.Proceeds) {
            revert UnsupportedConfigurableVaultKindError(uint8(kind));
        }
        destination = vault.withdrawalDestination;
        if (destination == address(0)) {
            revert MissingConfigurableVaultDestinationError(vaultId);
        }
    }

    function _withdrawToDestination(bytes32 vaultId, address token, address destination, uint256 amount) private {
        uint256 availableAmount = _balance(vaultId, token);
        if (amount > availableAmount) {
            revert InsufficientBalanceError(availableAmount, amount);
        }

        LibOnReStorage._appStorage().configurableVaultBalances[vaultId][token] = availableAmount - amount;
        _transferExactTokenAmount(token, destination, amount);
        emit ConfigurableVaultWithdrawn(vaultId, token, destination, amount);
    }

    function _transferExactTokenAmountFrom(address token, address from, address recipient, uint256 amount) internal {
        IERC20 tokenContract = IERC20(token);
        uint256 senderBalanceBefore = tokenContract.balanceOf(from);
        uint256 recipientBalanceBefore = tokenContract.balanceOf(recipient);
        tokenContract.safeTransferFrom(from, recipient, amount);
        _requireExactBalanceDeltas(
            tokenContract, token, from, recipient, amount, senderBalanceBefore, recipientBalanceBefore
        );
    }

    function _transferExactTokenAmount(address token, address recipient, uint256 amount) internal {
        IERC20 tokenContract = IERC20(token);
        uint256 senderBalanceBefore = tokenContract.balanceOf(address(this));
        uint256 recipientBalanceBefore = tokenContract.balanceOf(recipient);
        tokenContract.safeTransfer(recipient, amount);
        _requireExactBalanceDeltas(
            tokenContract, token, address(this), recipient, amount, senderBalanceBefore, recipientBalanceBefore
        );
    }

    function _accrue(bytes32 vaultId, address token, uint256 amount) internal {
        if (amount == 0) return;
        LibOnReValidation._requireConfigurableVault(vaultId);
        uint256 newBalance = _balance(vaultId, token) + amount;
        LibOnReStorage._appStorage().configurableVaultBalances[vaultId][token] = newBalance;
        emit ConfigurableVaultAccrued(vaultId, token, amount, newBalance);
    }

    function _consumeLiquidity(bytes32 vaultId, address token, address recipient, uint256 amount) internal {
        LibOnReValidation._requireVaultKind(vaultId, ConfigurableVaultKind.Liquidity);
        uint256 availableAmount = _balance(vaultId, token);
        if (availableAmount < amount) {
            revert InsufficientLiquidityError(vaultId, token, availableAmount, amount);
        }
        LibOnReStorage._appStorage().configurableVaultBalances[vaultId][token] = availableAmount - amount;
        _transferExactTokenAmount(token, recipient, amount);
    }

    function _balance(bytes32 vaultId, address token) internal view returns (uint256) {
        return LibOnReStorage._appStorage().configurableVaultBalances[vaultId][token];
    }

    function _validateRefillTarget(ConfigurableVaultKind kind, uint16 refillTargetBps) private pure {
        if (refillTargetBps > MAX_BASIS_POINTS) revert InvalidBasisPointsError();
        if (kind == ConfigurableVaultKind.Liquidity) return;
        if (
            kind == ConfigurableVaultKind.Fee || kind == ConfigurableVaultKind.Proceeds
                || kind == ConfigurableVaultKind.BufferReserve || kind == ConfigurableVaultKind.Haircut
        ) {
            if (refillTargetBps != 0) revert InvalidBasisPointsError();
            return;
        }
        revert UnsupportedConfigurableVaultKindError(uint8(kind));
    }

    function _requireExactBalanceDeltas(
        IERC20 tokenContract,
        address token,
        address sender,
        address recipient,
        uint256 amount,
        uint256 senderBalanceBefore,
        uint256 recipientBalanceBefore
    ) private view {
        uint256 senderBalanceAfter = tokenContract.balanceOf(sender);
        uint256 debitedAmount = senderBalanceAfter <= senderBalanceBefore ? senderBalanceBefore - senderBalanceAfter : 0;
        if (debitedAmount != amount) {
            revert ExactAssetDebitRequiredError(token, amount, debitedAmount);
        }

        uint256 recipientBalanceAfter = tokenContract.balanceOf(recipient);
        uint256 receivedAmount =
            recipientBalanceAfter >= recipientBalanceBefore ? recipientBalanceAfter - recipientBalanceBefore : 0;
        if (receivedAmount != amount) {
            revert ExactAssetTransferRequiredError(token, amount, receivedAmount);
        }
    }
}
