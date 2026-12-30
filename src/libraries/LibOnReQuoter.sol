// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    InvalidAmountError,
    InvalidOfferDirectionError,
    InvalidPropAmmPairError,
    InvalidQuoterKindError,
    InvalidTokenError,
    NoChangeError,
    PropAmmConfigurationRequiredError,
    QuoterAlreadyExistsError,
    UnsupportedQuoterKindError,
    ZeroAddressError
} from "../types/OnReAppErrors.sol";
import {PropAmmCadenceU0MaxSet, PropAmmConfigured, QuoterCreated, QuoterEnabledSet} from "../types/OnReAppEvents.sol";
import {
    OfferConfig,
    OfferDirection,
    PropAmmConfig,
    PropAmmState,
    QuoteResult,
    Quoter,
    QuoterKind
} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {LibOnRePricer} from "./LibOnRePricer.sol";
import {LibOnRePropAmm} from "./LibOnRePropAmm.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {OnReIds} from "./OnReIds.sol";
import {OnReMath} from "./OnReMath.sol";

/// @notice Reusable NAV and proprietary automated market maker amount-out dispatch.
library LibOnReQuoter {
    function _createQuoter(QuoterKind kind, uint64 quoterInstanceId) internal returns (bytes32 quoterId) {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        quoterId = OnReIds._quoterId(kind, quoterInstanceId);
        Quoter storage quoter = LibOnReStorage._appStorage().quoters[quoterId];
        if (quoter.exists) revert QuoterAlreadyExistsError(quoterId);

        quoter.kind = kind;
        quoter.instanceId = quoterInstanceId;
        quoter.enabled = true;
        quoter.exists = true;
        emit QuoterCreated(quoterId, kind, quoterInstanceId);
    }

    function _configurePropAmm(
        bytes32 quoterId,
        address assetToken,
        address managedToken,
        PropAmmConfig calldata config
    ) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Quoter storage quoter = LibOnReValidation._requireQuoter(quoterId);
        if (quoter.kind != QuoterKind.PropAmm) {
            revert InvalidQuoterKindError(quoterId, uint8(QuoterKind.PropAmm), uint8(quoter.kind));
        }

        LibOnRePropAmm._validateConfig(config);
        PropAmmState storage state = LibOnReStorage._appStorage().propAmmStates[quoterId];
        LibOnRePropAmm._validateCadenceStartShift(config.cadenceWaveScaled, state.cadenceU0MaxScaled);
        if (state.assetToken == address(0) && state.managedToken == address(0)) {
            if (assetToken == address(0) || managedToken == address(0)) revert ZeroAddressError();
            if (assetToken == managedToken) revert InvalidTokenError();
            LibOnReValidation._requireEnabledManagedToken(managedToken);
            state.assetToken = assetToken;
            state.managedToken = managedToken;
            // forge-lint: disable-next-line(unsafe-typecast)
            state.epochStart = uint64(block.timestamp);
        } else {
            if (assetToken != state.assetToken || managedToken != state.managedToken) {
                revert InvalidPropAmmPairError(quoterId, assetToken, managedToken);
            }
            if (keccak256(abi.encode(state.config)) == keccak256(abi.encode(config))) revert NoChangeError();
        }

        state.config = config;
        _emitPropAmmConfigured(quoterId, state);
    }

    /// @dev Sets the cadence start shift of both directions; the config, bound pair and accumulated
    /// pressure are kept.
    function _setPropAmmCadenceU0Max(bytes32 quoterId, uint32 cadenceU0MaxScaled) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Quoter storage quoter = LibOnReValidation._requireQuoter(quoterId);
        if (quoter.kind != QuoterKind.PropAmm) {
            revert InvalidQuoterKindError(quoterId, uint8(QuoterKind.PropAmm), uint8(quoter.kind));
        }

        PropAmmState storage state = LibOnReStorage._appStorage().propAmmStates[quoterId];
        if (state.assetToken == address(0)) revert PropAmmConfigurationRequiredError();
        LibOnRePropAmm._validateCadenceStartShift(state.config.cadenceWaveScaled, cadenceU0MaxScaled);
        uint32 previous = state.cadenceU0MaxScaled;
        if (previous == cadenceU0MaxScaled) revert NoChangeError();
        state.cadenceU0MaxScaled = cadenceU0MaxScaled;
        emit PropAmmCadenceU0MaxSet(quoterId, previous, cadenceU0MaxScaled);
    }

    function _setQuoterEnabled(bytes32 quoterId, bool enabled) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        Quoter storage quoter = LibOnReValidation._requireQuoter(quoterId);
        if (quoter.enabled == enabled) revert NoChangeError();
        quoter.enabled = enabled;
        emit QuoterEnabledSet(quoterId, enabled);
    }

    function _quote(OfferConfig storage offer, uint256 netInputAmount) internal view returns (QuoteResult memory) {
        Quoter storage quoter = LibOnReValidation._requireExecutableQuoter(offer.quoterId);
        QuoterKind kind = quoter.kind;
        uint256 price = LibOnRePricer._currentPrice(LibOnReValidation._offerPricerId(offer));

        if (kind == QuoterKind.Nav) {
            return _quoteNav(offer, netInputAmount, price);
        }
        if (kind == QuoterKind.NavPermissionless) {
            return _quoteNavPermissionless(offer, netInputAmount, price);
        }
        if (kind == QuoterKind.PropAmm) {
            return _quotePropAmm(offer, netInputAmount, price);
        }

        revert UnsupportedQuoterKindError(offer.quoterId, uint8(kind));
    }

    function _recordExecution(OfferConfig storage offer, uint256 netInputAmount, uint256 price) internal {
        Quoter storage quoter = LibOnReStorage._appStorage().quoters[offer.quoterId];
        QuoterKind kind = quoter.kind;
        bytes32 pressureQuoterId;
        if (kind == QuoterKind.PropAmm) {
            pressureQuoterId = offer.quoterId;
        } else if (kind == QuoterKind.Nav || kind == QuoterKind.NavPermissionless) {
            // A NAV offer is priced at NAV but still feeds the pair tracker it is linked to.
            pressureQuoterId = offer.pressureQuoterId;
            if (pressureQuoterId == bytes32(0)) return;
        } else {
            revert UnsupportedQuoterKindError(offer.quoterId, uint8(kind));
        }

        PropAmmState storage state = LibOnReStorage._appStorage().propAmmStates[pressureQuoterId];
        if (offer.direction == OfferDirection.AssetToManaged) {
            LibOnRePropAmm._recordBuy(state, netInputAmount);
            return;
        }
        if (offer.direction == OfferDirection.ManagedToAsset) {
            LibOnRePropAmm._recordSell(state, _quoteByDirection(offer, netInputAmount, price));
            return;
        }
        revert InvalidOfferDirectionError();
    }

    function _emitPropAmmConfigured(bytes32 quoterId, PropAmmState storage state) private {
        PropAmmConfig storage config = state.config;
        emit PropAmmConfigured(
            quoterId,
            state.assetToken,
            state.managedToken,
            config.curvePegHaircutBps,
            config.curveExponentScaled,
            config.cadenceThreshold,
            config.cadenceWaveScaled,
            config.epochDurationSeconds,
            config.wallSensitivityScaled
        );
    }

    function _quoteNav(OfferConfig storage offer, uint256 netInputAmount, uint256 price)
        private
        view
        returns (QuoteResult memory)
    {
        uint256 amountOut = _quoteByDirection(offer, netInputAmount, price);
        return _quoteResult(price, amountOut);
    }

    function _quoteNavPermissionless(OfferConfig storage offer, uint256 netInputAmount, uint256 price)
        private
        view
        returns (QuoteResult memory)
    {
        // Kept as a distinct dispatch branch so permissionless policy can evolve independently.
        uint256 amountOut = _quoteByDirection(offer, netInputAmount, price);
        return _quoteResult(price, amountOut);
    }

    function _quotePropAmm(OfferConfig storage offer, uint256 netInputAmount, uint256 price)
        private
        view
        returns (QuoteResult memory)
    {
        uint256 rawAmountOut = _quoteByDirection(offer, netInputAmount, price);
        PropAmmState storage state = LibOnReStorage._appStorage().propAmmStates[offer.quoterId];
        if (offer.direction == OfferDirection.AssetToManaged) {
            // A buy stored before buys were priced on the curve may have no destination to price
            // against: it keeps its NAV quote until the admin gives it one. No other buy lacks one.
            if (offer.destinationVaultId == bytes32(0)) return _quoteResult(price, rawAmountOut);
            return _quoteResult(price, LibOnRePropAmm._quote(state, offer, netInputAmount, rawAmountOut));
        }
        if (offer.direction == OfferDirection.ManagedToAsset) {
            return _quoteResult(price, LibOnRePropAmm._quote(state, offer, rawAmountOut, rawAmountOut));
        }
        revert InvalidOfferDirectionError();
    }

    function _quoteResult(uint256 price, uint256 amountOut) private pure returns (QuoteResult memory) {
        if (amountOut == 0) revert InvalidAmountError();
        return QuoteResult({price: price, amountOut: amountOut});
    }

    /// @dev The NAV output for `netInputAmount` at `price`: a NAV quote, and the raw output a Prop AMM
    /// curve reduces.
    function _quoteByDirection(OfferConfig storage offer, uint256 netInputAmount, uint256 price)
        internal
        view
        returns (uint256)
    {
        if (offer.direction == OfferDirection.AssetToManaged) {
            return
                OnReMath._calculateTokenOutAmount(netInputAmount, price, offer.tokenInDecimals, offer.tokenOutDecimals);
        }
        if (offer.direction == OfferDirection.ManagedToAsset) {
            return OnReMath._calculateRedemptionAssetOutAmount(
                netInputAmount, price, offer.tokenInDecimals, offer.tokenOutDecimals
            );
        }
        revert InvalidOfferDirectionError();
    }
}
