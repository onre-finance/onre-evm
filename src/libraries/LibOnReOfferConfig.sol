// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {LibOnReStorage} from "../diamond/LibOnReStorage.sol";
import {
    HaircutVaultRequiredError,
    InvalidDecimalsError,
    InvalidOfferDirectionError,
    InvalidOfferPressureQuoterError,
    InvalidOfferPricerError,
    InvalidQuoterKindError,
    InvalidTokenError,
    LiquidityVaultRequiredError,
    NoChangeError,
    OfferConfigAlreadyExistsError,
    OfferConfigMigrationRequiredError,
    OfferConfigNotFoundError,
    OfferConfigNotMigratableError,
    OfferNotWhitelistedError,
    PricerDisabledError,
    UnexpectedHaircutVaultError,
    UnsupportedOfferExecutionError,
    WhitelistEntryAlreadyExistsError,
    WhitelistEntryNotFoundError,
    ZeroAddressError
} from "../types/OnReAppErrors.sol";
import {
    OfferConfigCreated,
    OfferConfigEnabledSet,
    OfferConfigModeSet,
    OfferConfigReferencesUpdated,
    OfferPressureQuoterSet,
    OfferPricerSet,
    OfferWhitelistEntryAdded,
    OfferWhitelistEntryRemoved
} from "../types/OnReAppEvents.sol";
import {
    ConfigurableVaultKind,
    FeeConfig,
    MakeOfferConfigParams,
    OfferAccess,
    OfferConfig,
    OfferDirection,
    OfferExecution,
    OfferFlow,
    Pricer,
    PricingDenomination,
    Quoter,
    QuoterKind
} from "../types/OnReTypes.sol";
import {LibOnReAccessControl} from "./LibOnReAccessControl.sol";
import {LibOnRePropAmm} from "./LibOnRePropAmm.sol";
import {LibOnReRoles} from "./LibOnReRoles.sol";
import {LibOnReValidation} from "./LibOnReValidation.sol";
import {OnReIds} from "./OnReIds.sol";
import {MAX_TOKEN_DECIMALS} from "./OnReConstants.sol";

/// @notice Pair-and-instance offer configuration and reference validation.
library LibOnReOfferConfig {
    function _makeOfferConfig(MakeOfferConfigParams calldata params) internal returns (bytes32 offerConfigId) {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        if (params.tokenIn == address(0) || params.tokenOut == address(0)) {
            revert ZeroAddressError();
        }
        if (params.tokenIn == params.tokenOut) revert InvalidTokenError();

        OfferDirection direction = _deriveDirection(params.tokenIn, params.tokenOut);
        uint8 tokenInDecimals = IERC20Metadata(params.tokenIn).decimals();
        uint8 tokenOutDecimals = IERC20Metadata(params.tokenOut).decimals();
        if (tokenInDecimals > MAX_TOKEN_DECIMALS || tokenOutDecimals > MAX_TOKEN_DECIMALS) {
            revert InvalidDecimalsError();
        }

        offerConfigId = OnReIds._offerConfigId(params.tokenIn, params.tokenOut, params.instanceId);
        // Worker requests carry no whitelist check, so a whitelisted Worker offer could never be used.
        // Access and execution are immutable after creation.
        if (params.access == OfferAccess.Whitelisted && params.execution == OfferExecution.Worker) {
            revert UnsupportedOfferExecutionError(offerConfigId);
        }
        OfferConfig storage offer = LibOnReStorage._appStorage().offerConfigs[offerConfigId];
        if (offer.exists) revert OfferConfigAlreadyExistsError(offerConfigId);

        offer.tokenIn = params.tokenIn;
        offer.tokenOut = params.tokenOut;
        offer.instanceId = params.instanceId;
        offer.access = params.access;
        offer.execution = params.execution;
        offer.direction = direction;
        offer.tokenInDecimals = tokenInDecimals;
        offer.tokenOutDecimals = tokenOutDecimals;
        offer.enabled = true;
        offer.exists = true;
        offer.pricerId = params.pricerId;
        _setOfferReferences(
            offerConfigId,
            offer,
            params.quoterId,
            params.feeConfigId,
            params.proceedsVaultId,
            params.sourceVaultId,
            params.destinationVaultId,
            params.haircutVaultId
        );

        emit OfferConfigCreated(
            offerConfigId,
            params.tokenIn,
            params.tokenOut,
            params.access,
            direction,
            params.quoterId,
            params.feeConfigId,
            params.proceedsVaultId,
            params.sourceVaultId,
            params.destinationVaultId,
            params.haircutVaultId
        );
        emit OfferConfigModeSet(offerConfigId, params.instanceId, params.access, params.execution);
        if (params.pricerId != bytes32(0)) emit OfferPricerSet(offerConfigId, bytes32(0), params.pricerId);
    }

    /// @notice Replaces the offer's components, its custody and Haircut vaults included, with the
    /// creation rules.
    /// @dev Reverts with `NoChangeError` only when none of the six references changes. Vault balances
    /// stay with their vault when the offer moves to another one.
    function _updateOfferConfigReferences(
        bytes32 offerConfigId,
        bytes32 quoterId,
        bytes32 feeConfigId,
        bytes32 proceedsVaultId,
        bytes32 sourceVaultId,
        bytes32 destinationVaultId,
        bytes32 haircutVaultId
    ) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        OfferConfig storage offer = LibOnReValidation._requireOfferConfig(offerConfigId);
        if (
            offer.quoterId == quoterId && offer.feeConfigId == feeConfigId && offer.proceedsVaultId == proceedsVaultId
                && offer.sourceVaultId == sourceVaultId && offer.destinationVaultId == destinationVaultId
                && offer.haircutVaultId == haircutVaultId
        ) {
            revert NoChangeError();
        }
        _setOfferReferences(
            offerConfigId,
            offer,
            quoterId,
            feeConfigId,
            proceedsVaultId,
            sourceVaultId,
            destinationVaultId,
            haircutVaultId
        );
        emit OfferConfigReferencesUpdated(
            offerConfigId, quoterId, feeConfigId, proceedsVaultId, sourceVaultId, destinationVaultId, haircutVaultId
        );
    }

    /// @notice Chooses the Prop AMM quoter whose pair tracker records this offer's executed volume.
    /// @dev Lets a NAV-quoted offer feed the pair's pressure without being priced by the curve.
    /// Zero detaches. Accumulated pressure is not reset in either direction.
    function _setOfferPressureQuoter(bytes32 offerConfigId, bytes32 pressureQuoterId) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        OfferConfig storage offer = LibOnReValidation._requireOfferConfig(offerConfigId);
        bytes32 previousPressureQuoterId = offer.pressureQuoterId;
        if (previousPressureQuoterId == pressureQuoterId) revert NoChangeError();
        _validatePressureQuoter(offerConfigId, offer, offer.quoterId, pressureQuoterId);
        offer.pressureQuoterId = pressureQuoterId;
        emit OfferPressureQuoterSet(offerConfigId, previousPressureQuoterId, pressureQuoterId);
    }

    /// @notice Chooses the Pricer that prices this offer's trades.
    /// @dev Zero returns the offer to the managed token's canonical USD Pricer. BUFFER accrual,
    /// market stats and liquidity targets stay on the canonical Pricer whatever an offer selects.
    function _setOfferPricer(bytes32 offerConfigId, bytes32 pricerId) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        OfferConfig storage offer = LibOnReValidation._requireOfferConfig(offerConfigId);
        bytes32 previousPricerId = offer.pricerId;
        if (previousPricerId == pricerId) revert NoChangeError();
        _validatePricer(offerConfigId, offer, pricerId);
        offer.pricerId = pricerId;
        emit OfferPricerSet(offerConfigId, previousPricerId, pricerId);
    }

    /// @notice Lets `account` take a Whitelisted offer: `takeOffer` checks the caller against the
    /// offer's whitelist. Entries belong to one offer and are never shared with another.
    /// @dev Mirrors Solana's `add_to_whitelist`, which fails for an entry that already exists. An
    /// offer still in its pre-instance-ID form is refused: a legacy Worker offer's access byte
    /// reads as Whitelisted until `migrateOfferConfigs` rewrites it.
    function _addToWhitelist(bytes32 offerConfigId, address account) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        if (account == address(0)) revert ZeroAddressError();
        OfferConfig storage offer = _requireWhitelistedOffer(offerConfigId);
        if (OnReIds._offerConfigId(offer.tokenIn, offer.tokenOut, offer.instanceId) != offerConfigId) {
            revert OfferConfigMigrationRequiredError(offerConfigId);
        }
        mapping(address => bool) storage whitelist = LibOnReStorage._appStorage().offerWhitelists[offerConfigId];
        if (whitelist[account]) revert WhitelistEntryAlreadyExistsError(offerConfigId, account);
        whitelist[account] = true;
        emit OfferWhitelistEntryAdded(offerConfigId, account);
    }

    /// @notice Stops `account` from taking a Whitelisted offer.
    /// @dev Mirrors Solana's `remove_from_whitelist`, which fails for an entry that does not exist.
    function _removeFromWhitelist(bytes32 offerConfigId, address account) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        _requireWhitelistedOffer(offerConfigId);
        mapping(address => bool) storage whitelist = LibOnReStorage._appStorage().offerWhitelists[offerConfigId];
        if (!whitelist[account]) revert WhitelistEntryNotFoundError(offerConfigId, account);
        delete whitelist[account];
        emit OfferWhitelistEntryRemoved(offerConfigId, account);
    }

    function _setOfferConfigEnabled(bytes32 offerConfigId, bool enabled) internal {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        OfferConfig storage offer = LibOnReValidation._requireOfferConfig(offerConfigId);
        if (offer.enabled == enabled) revert NoChangeError();
        offer.enabled = enabled;
        emit OfferConfigEnabledSet(offerConfigId, enabled);
    }

    /// @notice Brings offers created before instance IDs and the access/execution split to the current layout.
    /// @dev Those offers hashed their flow where the instance ID is hashed now, so each keeps its ID
    /// as the instance equal to its flow ordinal. Permissioned and Permissionless offers only gain
    /// that stored instance ID. A Worker offer's access byte holds 2, which now reads as
    /// Whitelisted with Instant execution and an empty whitelist: it cannot trade, and its worker
    /// requests cannot be created or filled, until it becomes Permissionless + Worker here, so
    /// migrate it with the upgrade. Offers that already match their ID, including every offer
    /// created as Whitelisted, are skipped, which makes the call safe to repeat.
    function _migrateOfferConfigs(bytes32[] calldata offerConfigIds) internal returns (uint256 migratedCount) {
        LibOnReAccessControl._checkRole(LibOnReRoles.DEFAULT_ADMIN_ROLE);
        uint256 length = offerConfigIds.length;
        for (uint256 i; i < length; ++i) {
            if (_migrateOfferConfig(offerConfigIds[i])) ++migratedCount;
        }
    }

    function _migrateOfferConfig(bytes32 offerConfigId) private returns (bool migrated) {
        OfferConfig storage offer = LibOnReStorage._appStorage().offerConfigs[offerConfigId];
        if (!offer.exists) revert OfferConfigNotFoundError(offerConfigId);
        // Read the first slot raw, as the legacy layout wrote it: the access byte holds the flow.
        uint256 firstSlot;
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            firstSlot := sload(offer.slot)
        }
        // forge-lint: disable-start(unsafe-typecast)
        address tokenIn = address(uint160(firstSlot));
        uint8 legacyFlow = uint8(firstSlot >> 160);
        uint64 storedInstanceId = uint64(firstSlot >> 176);
        // forge-lint: disable-end(unsafe-typecast)
        address tokenOut = offer.tokenOut;
        if (OnReIds._offerConfigId(tokenIn, tokenOut, storedInstanceId) == offerConfigId) return false;
        if (
            legacyFlow > uint8(OfferFlow.Worker)
                || OnReIds._offerConfigId(tokenIn, tokenOut, legacyFlow) != offerConfigId
        ) {
            revert OfferConfigNotMigratableError(offerConfigId);
        }
        OfferAccess access =
            legacyFlow == uint8(OfferFlow.Permissioned) ? OfferAccess.Permissioned : OfferAccess.Permissionless;
        OfferExecution execution =
            legacyFlow == uint8(OfferFlow.Worker) ? OfferExecution.Worker : OfferExecution.Instant;
        offer.access = access;
        offer.execution = execution;
        offer.instanceId = legacyFlow;
        emit OfferConfigModeSet(offerConfigId, legacyFlow, access, execution);
        return true;
    }

    function _requireWhitelistedOffer(bytes32 offerConfigId) private view returns (OfferConfig storage offer) {
        offer = LibOnReValidation._requireOfferConfig(offerConfigId);
        if (offer.access != OfferAccess.Whitelisted) revert OfferNotWhitelistedError(offerConfigId);
    }

    function _setOfferReferences(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        bytes32 quoterId,
        bytes32 feeConfigId,
        bytes32 proceedsVaultId,
        bytes32 sourceVaultId,
        bytes32 destinationVaultId,
        bytes32 haircutVaultId
    ) private {
        _validatePricer(offerConfigId, offer, offer.pricerId);
        Quoter storage quoter = LibOnReValidation._requireQuoter(quoterId);
        _validateQuoter(offer, quoterId, quoter);
        _validatePressureQuoter(offerConfigId, offer, quoterId, offer.pressureQuoterId);
        FeeConfig storage feeConfig = LibOnReValidation._requireFeeConfig(feeConfigId);
        LibOnReValidation._requireFeeConfigTokenDecimals(feeConfigId, feeConfig, offer);
        LibOnReValidation._requireVaultKind(feeConfig.feeVaultId, ConfigurableVaultKind.Fee);
        LibOnReValidation._requireVaultKind(proceedsVaultId, ConfigurableVaultKind.Proceeds);
        _validateCustodyVault(sourceVaultId);
        _validateCustodyVault(destinationVaultId);
        if (offer.direction == OfferDirection.ManagedToAsset && sourceVaultId == bytes32(0)) {
            revert LiquidityVaultRequiredError(offerConfigId);
        }
        // A Prop AMM buy prices its curve against its destination's asset balance.
        if (
            offer.direction == OfferDirection.AssetToManaged && quoter.kind == QuoterKind.PropAmm
                && destinationVaultId == bytes32(0)
        ) {
            revert LiquidityVaultRequiredError(offerConfigId);
        }
        _validateHaircutVault(offerConfigId, offer, quoter, destinationVaultId, haircutVaultId);

        offer.quoterId = quoterId;
        offer.feeConfigId = feeConfigId;
        offer.proceedsVaultId = proceedsVaultId;
        offer.sourceVaultId = sourceVaultId;
        offer.destinationVaultId = destinationVaultId;
        offer.haircutVaultId = haircutVaultId;
    }

    /// @dev Exactly the Prop AMM sells without a destination burn only the paid share of their net
    /// input and keep the rest, so exactly they name a vault, of the Haircut kind, to keep it in.
    function _validateHaircutVault(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        Quoter storage quoter,
        bytes32 destinationVaultId,
        bytes32 haircutVaultId
    ) private view {
        bool retainsHaircut = offer.direction == OfferDirection.ManagedToAsset && quoter.kind == QuoterKind.PropAmm
            && destinationVaultId == bytes32(0);
        if (!retainsHaircut) {
            if (haircutVaultId != bytes32(0)) revert UnexpectedHaircutVaultError(offerConfigId);
            return;
        }
        if (haircutVaultId == bytes32(0)) revert HaircutVaultRequiredError(offerConfigId);
        LibOnReValidation._requireVaultKind(haircutVaultId, ConfigurableVaultKind.Haircut);
    }

    /// @dev A source or destination is optional, but when set it must be a Liquidity vault. One
    /// vault may serve as both: its balances are kept per token.
    function _validateCustodyVault(bytes32 vaultId) private view {
        if (vaultId != bytes32(0)) LibOnReValidation._requireVaultKind(vaultId, ConfigurableVaultKind.Liquidity);
    }

    /// @dev Access and execution do not restrict the quoter. A Prop AMM quoter is bound to one pair;
    /// `NavPermissionless` is a deprecated alias of `Nav` kept for existing quoters and their IDs.
    function _validateQuoter(OfferConfig storage offer, bytes32 quoterId, Quoter storage quoter) private view {
        if (quoter.kind == QuoterKind.PropAmm) {
            LibOnRePropAmm._validatePair(quoterId, LibOnReStorage._appStorage().propAmmStates[quoterId], offer);
        }
    }

    /// @dev The offer's Pricer, selected or canonical, must be enabled and price the offer's
    /// managed token in USD.
    function _validatePricer(bytes32 offerConfigId, OfferConfig storage offer, bytes32 pricerId) private view {
        address managedToken = LibOnReValidation._offerManagedToken(offer);
        bytes32 effectivePricerId = pricerId == bytes32(0) ? OnReIds._usdPricerId(managedToken) : pricerId;
        Pricer storage pricer = LibOnReValidation._requirePricer(effectivePricerId);
        if (!pricer.enabled) revert PricerDisabledError(effectivePricerId);
        if (pricer.managedToken != managedToken || pricer.denomination != PricingDenomination.Usd) {
            revert InvalidOfferPricerError(offerConfigId, pricerId);
        }
    }

    /// @dev The link must be a Prop AMM quoter bound to the offer's pair. An offer that is itself
    /// quoted by a Prop AMM records into that quoter, so it may only name that same quoter.
    function _validatePressureQuoter(
        bytes32 offerConfigId,
        OfferConfig storage offer,
        bytes32 quoterId,
        bytes32 pressureQuoterId
    ) private view {
        if (pressureQuoterId == bytes32(0)) return;
        LibOnReStorage.AppStorage storage s = LibOnReStorage._appStorage();
        if (s.quoters[quoterId].kind == QuoterKind.PropAmm && pressureQuoterId != quoterId) {
            revert InvalidOfferPressureQuoterError(offerConfigId, quoterId, pressureQuoterId);
        }
        Quoter storage pressureQuoter = LibOnReValidation._requireQuoter(pressureQuoterId);
        if (pressureQuoter.kind != QuoterKind.PropAmm) {
            revert InvalidQuoterKindError(pressureQuoterId, uint8(QuoterKind.PropAmm), uint8(pressureQuoter.kind));
        }
        LibOnRePropAmm._validatePair(pressureQuoterId, s.propAmmStates[pressureQuoterId], offer);
    }

    function _deriveDirection(address tokenIn, address tokenOut) private view returns (OfferDirection) {
        bool inputIsManaged = LibOnReValidation._isManagedToken(tokenIn);
        bool outputIsManaged = LibOnReValidation._isManagedToken(tokenOut);
        if (inputIsManaged == outputIsManaged) revert InvalidOfferDirectionError();
        address managedToken = inputIsManaged ? tokenIn : tokenOut;
        LibOnReValidation._requireEnabledManagedToken(managedToken);
        return inputIsManaged ? OfferDirection.ManagedToAsset : OfferDirection.AssetToManaged;
    }
}
