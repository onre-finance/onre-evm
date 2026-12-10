// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    InvalidAmountError,
    InvalidApprovalError,
    InvalidOfferDirectionError,
    InvalidPermissionlessSettlementAccountError,
    MinimumAmountOutNotMetError,
    PermissionlessSettlementAccountNotSetError,
    TakeOfferDeadlineExpiredError,
    WorkerOfferRequiresFulfillmentRequestError
} from "../types/OnReAppErrors.sol";
import {OfferExecuted} from "../types/OnReAppEvents.sol";
import {IManagedToken} from "../IManagedToken.sol";
import {
    ConfigurableVault,
    ExecutionAccounting,
    FeeConfig,
    OfferAccess,
    OfferConfig,
    OfferDirection,
    OfferExecution,
    QuoteResult,
    TakeOfferParams
} from "../types/OnReTypes.sol";
import {LibOnReApproval} from "./LibOnReApproval.sol";
import {LibOnReFeeConfig} from "./LibOnReFeeConfig.sol";
import {LibOnReMarketStats} from "./LibOnReMarketStats.sol";
import {LibOnReQuoter} from "./LibOnReQuoter.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {LibOnReVault} from "./LibOnReVault.sol";
import {OnReMath} from "./OnReMath.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MAX_BASIS_POINTS} from "./OnReConstants.sol";

/// @notice Direct and worker offer execution against prevalidated configuration.
library LibOnReOffer {
    function _takeOffer(TakeOfferParams calldata params) internal returns (uint256 amountOut) {
        OfferConfig storage offer = LibOnReValidation._requireExecutableOfferConfig(params.offerConfigId);
        if (block.timestamp > params.deadline) {
            revert TakeOfferDeadlineExpiredError(params.deadline);
        }

        _validateTakeOfferMode(params, offer);

        amountOut =
            _executeCollectedFromUser(params.offerConfigId, offer, params.grossInputAmount, params.minimumAmountOut);
    }

    /// @dev A Whitelisted offer previews only for callers on its whitelist, the accounts that can
    /// take it. Other access modes preview for anyone.
    function _previewExecution(bytes32 offerConfigId, uint256 grossInputAmount)
        internal
        view
        returns (ExecutionAccounting memory accounting)
    {
        OfferConfig storage offer = LibOnReValidation._requireExecutableOfferConfig(offerConfigId);
        if (offer.access == OfferAccess.Whitelisted) LibOnReValidation._requireWhitelisted(offerConfigId, msg.sender);
        accounting = _previewExecution(offer, grossInputAmount);
    }

    function _previewExecution(OfferConfig storage offer, uint256 grossInputAmount)
        internal
        view
        returns (ExecutionAccounting memory accounting)
    {
        if (grossInputAmount == 0) revert InvalidAmountError();
        FeeConfig storage feeConfig = LibOnReValidation._requireExecutableOfferFeeConfig(offer);
        uint256 feeAmount = LibOnReFeeConfig._calculateFee(grossInputAmount, feeConfig);
        uint256 netInputAmount = grossInputAmount - feeAmount;
        if (netInputAmount == 0) revert InvalidAmountError();
        QuoteResult memory quoteResult = LibOnReQuoter._quote(offer, netInputAmount);

        accounting = ExecutionAccounting({
            price: quoteResult.price,
            grossInputAmount: grossInputAmount,
            feeAmount: feeAmount,
            netInputAmount: netInputAmount,
            amountOut: quoteResult.amountOut,
            liquidityRefillAmount: 0,
            proceedsAmount: 0
        });
    }

    function _settleEscrowedWorkerInput(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        address recipient,
        uint256 grossInputAmount
    ) internal returns (ExecutionAccounting memory accounting) {
        accounting = _previewExecution(offer, grossInputAmount);
        LibOnReQuoter._recordExecution(offer, accounting.netInputAmount, accounting.price);
        _settleCollectedInput(offer, recipient, accounting);
        _emitOfferExecuted(offerConfigId, offer, recipient, accounting);
    }

    function _executeCollectedFromUser(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        uint256 grossInputAmount,
        uint256 minimumAmountOut
    ) private returns (uint256 amountOut) {
        ExecutionAccounting memory accounting = _previewExecution(offer, grossInputAmount);
        if (accounting.amountOut < minimumAmountOut) {
            revert MinimumAmountOutNotMetError(minimumAmountOut, accounting.amountOut);
        }
        LibOnReQuoter._recordExecution(offer, accounting.netInputAmount, accounting.price);

        // Permissioned and Whitelisted trades settle directly with the caller.
        if (offer.access == OfferAccess.Permissionless) {
            address permissionlessAccount = _requirePermissionlessSettlementAccount(msg.sender);
            LibOnReVault._transferExactTokenAmountFrom(
                offer.tokenIn, msg.sender, permissionlessAccount, grossInputAmount
            );
            LibOnReVault._transferExactTokenAmountFrom(
                offer.tokenIn, permissionlessAccount, address(this), grossInputAmount
            );

            _settleCollectedInput(offer, permissionlessAccount, accounting);
            LibOnReVault._transferExactTokenAmountFrom(
                offer.tokenOut, permissionlessAccount, msg.sender, accounting.amountOut
            );
        } else {
            LibOnReVault._transferExactTokenAmountFrom(offer.tokenIn, msg.sender, address(this), grossInputAmount);
            _settleCollectedInput(offer, msg.sender, accounting);
        }

        _emitOfferExecuted(offerConfigId, offer, msg.sender, accounting);
        amountOut = accounting.amountOut;
    }

    function _settleCollectedInput(
        OfferConfig storage offer,
        address outputRecipient,
        ExecutionAccounting memory accounting
    ) private {
        FeeConfig storage feeConfig = LibOnReValidation._requireExecutableOfferFeeConfig(offer);
        LibOnReVault._accrue(feeConfig.feeVaultId, offer.tokenIn, accounting.feeAmount);

        if (offer.direction == OfferDirection.AssetToManaged) {
            _settleAssetToManaged(offer, outputRecipient, accounting);
        } else if (offer.direction == OfferDirection.ManagedToAsset) {
            _settleManagedToAsset(offer, outputRecipient, accounting);
        } else {
            revert InvalidOfferDirectionError();
        }
    }

    function _emitOfferExecuted(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        address recipient,
        ExecutionAccounting memory accounting
    ) private {
        emit OfferExecuted(
            offerConfigId,
            recipient,
            offer.access,
            accounting.grossInputAmount,
            accounting.feeAmount,
            accounting.netInputAmount,
            accounting.amountOut,
            accounting.price,
            accounting.liquidityRefillAmount,
            accounting.proceedsAmount
        );
    }

    function _settleAssetToManaged(OfferConfig storage offer, address recipient, ExecutionAccounting memory accounting)
        private
    {
        accounting.liquidityRefillAmount = _calculateLiquidityRefill(offer, accounting.netInputAmount);
        accounting.proceedsAmount = accounting.netInputAmount - accounting.liquidityRefillAmount;
        LibOnReVault._accrue(offer.liquidityVaultId, offer.tokenIn, accounting.liquidityRefillAmount);
        LibOnReVault._accrue(offer.proceedsVaultId, offer.tokenIn, accounting.proceedsAmount);
        IManagedToken(offer.tokenOut).mint(recipient, accounting.amountOut);
    }

    function _settleManagedToAsset(OfferConfig storage offer, address recipient, ExecutionAccounting memory accounting)
        private
    {
        IManagedToken(offer.tokenIn).burn(accounting.netInputAmount);
        LibOnReVault._consumeLiquidity(offer.liquidityVaultId, offer.tokenOut, recipient, accounting.amountOut);
    }

    function _calculateLiquidityRefill(OfferConfig storage offer, uint256 netInputAmount)
        private
        view
        returns (uint256)
    {
        if (offer.liquidityVaultId == bytes32(0) || netInputAmount == 0) return 0;
        ConfigurableVault storage liquidityVault =
            LibOnReStorage._appStorage().configurableVaults[offer.liquidityVaultId];
        uint16 refillShareBps = liquidityVault.refillShareBps;
        if (liquidityVault.refillTargetBps == 0 || refillShareBps == 0) return 0;

        address managedToken = LibOnReValidation._offerManagedToken(offer);
        uint256 tvl = LibOnReMarketStats._currentTvl(managedToken);
        return OnReMath._calculateRedemptionVaultRefillAmount(
            tvl,
            liquidityVault.refillTargetBps,
            MAX_BASIS_POINTS,
            offer.tokenInDecimals,
            LibOnReStorage._appStorage().managedTokenConfigs[managedToken].decimals,
            LibOnReVault._balance(offer.liquidityVaultId, offer.tokenIn),
            Math.mulDiv(netInputAmount, refillShareBps, MAX_BASIS_POINTS)
        );
    }

    function _requirePermissionlessSettlementAccount(address user) private view returns (address account) {
        account = LibOnReStorage._appStorage().permissionlessSettlementAccount;
        if (account == address(0)) revert PermissionlessSettlementAccountNotSetError();
        if (account == address(this) || account == user) {
            revert InvalidPermissionlessSettlementAccountError(account);
        }
    }

    /// @dev The trader is `msg.sender`, who pays the input and receives the output: the approval
    /// must be issued to it, and a Whitelisted offer must list it. A router contract that trades
    /// for its users is therefore whitelisted itself, as on Solana. An approval is not bound to an
    /// offer, so it never opens a Whitelisted one, and supplying one there reverts.
    function _validateTakeOfferMode(TakeOfferParams calldata params, OfferConfig storage offer) private view {
        if (offer.execution == OfferExecution.Worker) {
            revert WorkerOfferRequiresFulfillmentRequestError(params.offerConfigId);
        }
        OfferAccess access = offer.access;
        if (access == OfferAccess.Permissioned) {
            if (!LibOnReApproval._isValidForUser(msg.sender, params.approval, params.signature)) {
                revert InvalidApprovalError();
            }
            return;
        }
        if (access == OfferAccess.Whitelisted) LibOnReValidation._requireWhitelisted(params.offerConfigId, msg.sender);
        if (params.approval.user != address(0) || params.approval.expiry != 0 || params.signature.length != 0) {
            revert InvalidApprovalError();
        }
    }
}
