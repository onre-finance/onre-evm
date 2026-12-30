// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {console} from "forge-std/Script.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {OfferConfiguration} from "./OfferConfiguration.sol";
import {IDiamondProxy} from "../../src/generated/IDiamondProxy.sol";
import {OnReIds} from "../../src/libraries/OnReIds.sol";
import {
    ConfigurableVaultNotFoundError,
    FeeConfigNotFoundError,
    OfferConfigNotFoundError,
    PricerNotFoundError,
    QuoterNotFoundError
} from "../../src/types/OnReAppErrors.sol";
import {
    ConfigurableVault,
    FeeConfig,
    MakeOfferConfigParams,
    OfferDirection,
    OfferAccess,
    OfferConfig,
    OfferExecution,
    Pricer,
    PricingVector,
    PropAmmState,
    Quoter,
    QuoterKind
} from "../../src/types/OnReTypes.sol";

/// Resolves named configuration references, creates missing components, and verifies reused state.
abstract contract OfferSetup is OfferConfiguration {
    struct NamedIds {
        string[] names;
        bytes32[] ids;
    }

    struct References {
        NamedIds pricers;
        NamedIds quoters;
        NamedIds vaults;
        NamedIds fees;
    }

    /// Compatibility scripts select offers by their explicit access, execution, direction, and quoter kind.
    function _setupMatchingOffers(
        OfferAccess access,
        OfferExecution execution,
        OfferDirection direction,
        QuoterKind kind
    ) internal {
        Configuration memory config = _loadOfferConfiguration();
        OfferDefinition[] memory allOffers = config.offers;
        uint256 count;
        for (uint256 i; i < config.offers.length; ++i) {
            if (_matchesSelection(config, config.offers[i], access, execution, direction, kind)) ++count;
        }
        require(count != 0, "No matching offers configured; use SetupOffers for all definitions");
        OfferDefinition[] memory selected = new OfferDefinition[](count);
        count = 0;
        for (uint256 i; i < config.offers.length; ++i) {
            if (_matchesSelection(config, config.offers[i], access, execution, direction, kind)) {
                selected[count++] = config.offers[i];
            }
        }
        config.offers = selected;
        // Every fee config is still ensured, so its binding is checked against all configured offers.
        _setupOffers(_loadEnvironment(), config, allOffers);
        _printTxs();
    }

    function _matchesSelection(
        Configuration memory config,
        OfferDefinition memory offer,
        OfferAccess access,
        OfferExecution execution,
        OfferDirection direction,
        QuoterKind kind
    ) private pure returns (bool) {
        if (offer.access != access || offer.execution != execution || offer.direction != direction) {
            return false;
        }
        for (uint256 i; i < config.quoters.length; ++i) {
            if (_is(config.quoters[i].name, offer.quoter)) return config.quoters[i].kind == kind;
        }
        revert(string.concat("Unknown component reference: ", offer.quoter));
    }

    function _setupOffers(Environment memory env, Configuration memory config) internal {
        _setupOffers(env, config, config.offers);
    }

    /// @dev `allConfiguredOffers` is every offer in the config, also those a compatibility script
    /// does not set up; fee config bindings are checked against all of them.
    function _setupOffers(
        Environment memory env,
        Configuration memory config,
        OfferDefinition[] memory allConfiguredOffers
    ) internal {
        _init(env.diamond, env.safe);
        References memory refs = _resolve(config);
        // The contract validates fee limits, vault kinds, quoter and pair compatibility,
        // and Prop AMM pairs during simulation. Only the named pricer binding is off-chain.
        for (uint256 i; i < config.offers.length; ++i) {
            OfferDefinition memory offer = config.offers[i];
            require(
                _ref(refs.pricers, offer.pricer) == OnReIds._usdPricerId(offer.managedToken),
                "Offer pricer must be managed token USD pricer"
            );
        }
        // Setup ensures every fee config, and binding one does not look at the offers already using
        // it, so each configured consumer of a bound entry is checked before any call is prepared.
        for (uint256 i; i < allConfiguredOffers.length; ++i) {
            OfferDefinition memory offer = allConfiguredOffers[i];
            uint8 feeTokenDecimals = config.feeConfigs[_index(refs.fees, offer.feeConfig)].tokenDecimals;
            if (feeTokenDecimals != 0) {
                require(
                    _offerTokenInDecimals(offer) == feeTokenDecimals,
                    "Offer input token decimals differ from its fee config tokenDecimals"
                );
            }
        }
        bool permissionless;
        for (uint256 i; i < config.offers.length; ++i) {
            if (_usesSettlementAccount(config.offers[i])) permissionless = true;
        }
        if (permissionless) {
            require(env.settlementAccount != address(0), "SETTLEMENT_ACCOUNT not set");
            if (IDiamondProxy(diamond).permissionlessSettlementAccount() != env.settlementAccount) {
                _setPermissionlessSettlementAccount(env.settlementAccount);
            }
        }
        for (uint256 i; i < config.pricers.length; ++i) {
            _ensurePricer(config.pricers[i], refs.pricers.ids[i]);
        }
        for (uint256 i; i < config.vaults.length; ++i) {
            // Merely listing BUFFER vaults must not make unrelated offers depend on BUFFER initialization.
            if (config.vaults[i].bufferManagedToken != address(0) && !_usesVault(config, config.vaults[i].name)) {
                continue;
            }
            _ensureVault(config.vaults[i], refs.vaults.ids[i]);
        }
        for (uint256 i; i < config.quoters.length; ++i) {
            _ensureQuoter(config.quoters[i], refs.quoters.ids[i]);
        }
        for (uint256 i; i < config.feeConfigs.length; ++i) {
            FeeDefinition memory fee = config.feeConfigs[i];
            _ensureFee(fee, refs.fees.ids[i], _ref(refs.vaults, fee.feeVault));
        }
        for (uint256 i; i < config.offers.length; ++i) {
            OfferDefinition memory definition = config.offers[i];
            bytes32 offerId = _ensureOffer(_offerParams(refs, definition), definition.enabled);
            _ensureWhitelist(offerId, definition.whitelist);
            console.log("Offer:", definition.name);
            console.log("Enabled:", definition.enabled);
            _log("Offer ID", offerId);
            _log("USD pricer ID", _ref(refs.pricers, definition.pricer));
        }
    }

    function _offerParams(References memory refs, OfferDefinition memory definition)
        private
        pure
        returns (MakeOfferConfigParams memory)
    {
        (address tokenIn, address tokenOut) = _tokens(definition);
        return MakeOfferConfigParams({
            tokenIn: tokenIn,
            tokenOut: tokenOut,
            instanceId: definition.instanceId,
            access: definition.access,
            execution: definition.execution,
            quoterId: _ref(refs.quoters, definition.quoter),
            feeConfigId: _ref(refs.fees, definition.feeConfig),
            proceedsVaultId: _ref(refs.vaults, definition.proceedsVault),
            sourceVaultId: _optionalRef(refs.vaults, definition.sourceVault),
            destinationVaultId: _optionalRef(refs.vaults, definition.destinationVault),
            haircutVaultId: _optionalRef(refs.vaults, definition.haircutVault),
            pricerId: bytes32(0)
        });
    }

    function _resolve(Configuration memory c) internal pure returns (References memory r) {
        r.pricers = _allocate(c.pricers.length);
        r.quoters = _allocate(c.quoters.length);
        r.vaults = _allocate(c.vaults.length);
        r.fees = _allocate(c.feeConfigs.length);
        for (uint256 i; i < c.pricers.length; ++i) {
            require(c.pricers[i].managedToken != address(0), "Pricer managed token not set");
            _define(
                r.pricers,
                i,
                c.pricers[i].name,
                // Setup configs describe the canonical Pricer only; offers are created on it.
                OnReIds._pricerId(
                    c.pricers[i].managedToken, c.pricers[i].denomination, OnReIds.CANONICAL_PRICER_INSTANCE_ID
                )
            );
        }
        for (uint256 i; i < c.quoters.length; ++i) {
            _define(r.quoters, i, c.quoters[i].name, OnReIds._quoterId(c.quoters[i].kind, c.quoters[i].instanceId));
        }
        for (uint256 i; i < c.vaults.length; ++i) {
            _define(r.vaults, i, c.vaults[i].name, _vaultId(c.vaults[i]));
        }
        for (uint256 i; i < c.feeConfigs.length; ++i) {
            _define(r.fees, i, c.feeConfigs[i].name, OnReIds._feeConfigId(c.feeConfigs[i].instanceId));
        }
        NamedIds memory offers = _allocate(c.offers.length);
        require(c.offers.length > 0, "No offers configured");
        for (uint256 i; i < c.offers.length; ++i) {
            OfferDefinition memory offer = c.offers[i];
            require(
                offer.managedToken != address(0) && offer.assetToken != address(0)
                    && offer.managedToken != offer.assetToken,
                "Invalid offer tokens"
            );
            _define(offers, i, offer.name, _offerId(offer));
        }
    }

    function _ensurePricer(PricerDefinition memory definition, bytes32 pricerId) private {
        if (!_exists(abi.encodeCall(IDiamondProxy.getPricer, (pricerId)), PricerNotFoundError.selector)) {
            _createPricer(definition.managedToken, definition.denomination);
        }
        Pricer memory pricer = IDiamondProxy(diamond).getPricer(pricerId);
        require(
            pricer.enabled && pricer.managedToken == definition.managedToken
                && pricer.denomination == definition.denomination,
            "Existing pricer differs or is disabled"
        );
        PricingVector memory desired = definition.vector;
        if (pricer.vectorCount > 0) {
            PricingVector memory latest = pricer.vectors[pricer.vectorCount - 1];
            require(
                latest.baseTime == desired.baseTime && latest.basePrice == desired.basePrice
                    && latest.apr == desired.apr && latest.priceFixDuration == desired.priceFixDuration
                    && (desired.startTime == 0 || latest.startTime == desired.startTime),
                "Existing pricing vector differs; update pricing explicitly"
            );
            _log("Vector activation", latest.startTime);
            return;
        }
        if (desired.startTime == 0) {
            require(definition.activationDelaySeconds > 0, "Set a future vector activation or activation delay");
            uint256 activation = block.timestamp + definition.activationDelaySeconds;
            require(activation <= type(uint64).max, "Vector activation exceeds uint64");
            desired.startTime = uint64(activation);
        }
        _addPricingVector(pricerId, desired);
        _log("Vector activation (execute Safe batch before this time)", desired.startTime);
    }

    function _ensureVault(VaultDefinition memory definition, bytes32 vaultId) private {
        if (!_exists(
                abi.encodeCall(IDiamondProxy.getConfigurableVault, (vaultId)), ConfigurableVaultNotFoundError.selector
            )) {
            require(definition.bufferManagedToken == address(0), "Initialize BUFFER before using its vaults");
            _createConfigurableVault(
                definition.kind, definition.instanceId, definition.withdrawalDestination, definition.refillTargetBps
            );
            if (definition.refillShareBps != 0 || definition.hardWallTargetBps != 0) {
                _setLiquidityVaultSettings(vaultId, definition.refillShareBps, definition.hardWallTargetBps);
            }
        }
        ConfigurableVault memory vault = IDiamondProxy(diamond).getConfigurableVault(vaultId);
        require(
            vault.kind == definition.kind && vault.withdrawalDestination == definition.withdrawalDestination
                && vault.refillTargetBps == definition.refillTargetBps
                && vault.refillShareBps == definition.refillShareBps
                && vault.hardWallTargetBps == definition.hardWallTargetBps,
            "Existing vault differs from config"
        );
    }

    function _usesVault(Configuration memory config, string memory name) private pure returns (bool) {
        for (uint256 i; i < config.feeConfigs.length; ++i) {
            if (_is(config.feeConfigs[i].feeVault, name)) return true;
        }
        for (uint256 i; i < config.offers.length; ++i) {
            OfferDefinition memory offer = config.offers[i];
            if (
                _is(offer.proceedsVault, name) || _is(offer.sourceVault, name) || _is(offer.destinationVault, name)
                    || _is(offer.haircutVault, name)
            ) {
                return true;
            }
        }
        return false;
    }

    function _ensureQuoter(QuoterDefinition memory definition, bytes32 quoterId) private {
        if (!_exists(abi.encodeCall(IDiamondProxy.getQuoter, (quoterId)), QuoterNotFoundError.selector)) {
            _createQuoter(definition.kind, definition.instanceId);
        }
        Quoter memory quoter = IDiamondProxy(diamond).getQuoter(quoterId);
        require(
            quoter.enabled && quoter.kind == definition.kind && quoter.instanceId == definition.instanceId,
            "Existing quoter differs or is disabled"
        );
        if (definition.kind == QuoterKind.PropAmm) {
            PropAmmState memory state = IDiamondProxy(diamond).getPropAmmState(quoterId);
            if (state.managedToken == address(0)) {
                _configurePropAmm(quoterId, definition.assetToken, definition.managedToken, definition.propAmm);
                if (definition.cadenceU0MaxScaled != 0) {
                    _setPropAmmCadenceU0Max(quoterId, definition.cadenceU0MaxScaled);
                }
                console.log("Prop AMM:", definition.name);
                console.log("Cadence start shift (cadenceU0MaxScaled):", definition.cadenceU0MaxScaled);
            } else {
                require(
                    state.managedToken == definition.managedToken && state.assetToken == definition.assetToken
                        && keccak256(abi.encode(state.config)) == keccak256(abi.encode(definition.propAmm))
                        && state.cadenceU0MaxScaled == definition.cadenceU0MaxScaled,
                    "Existing Prop AMM config differs"
                );
            }
        }
    }

    function _ensureFee(FeeDefinition memory definition, bytes32 feeId, bytes32 feeVaultId) private {
        if (!_exists(abi.encodeCall(IDiamondProxy.getFeeConfig, (feeId)), FeeConfigNotFoundError.selector)) {
            _createFeeConfig(definition.instanceId, definition.basisPoints, definition.minimumFeeAmount, feeVaultId);
        }
        FeeConfig memory fee = IDiamondProxy(diamond).getFeeConfig(feeId);
        require(
            fee.enabled && fee.basisPoints == definition.basisPoints
                && fee.minimumFeeAmount == definition.minimumFeeAmount && fee.feeVaultId == feeVaultId,
            "Existing fee config differs; choose another instanceId"
        );
        // The binding is set once: bind an unbound config (new or existing) when the config asks
        // for it, and stop on any other difference, including a bound config the config leaves at 0.
        if (fee.tokenDecimals != definition.tokenDecimals) {
            require(fee.tokenDecimals == 0, "Existing fee config tokenDecimals differ from config");
            _setFeeConfigTokenDecimals(feeId, definition.tokenDecimals);
            require(
                IDiamondProxy(diamond).getFeeConfig(feeId).tokenDecimals == definition.tokenDecimals,
                "Fee config binding failed"
            );
        }
    }

    function _ensureOffer(MakeOfferConfigParams memory params, bool enabled) private returns (bytes32 offerId) {
        offerId = OnReIds._offerConfigId(params.tokenIn, params.tokenOut, params.instanceId);
        IDiamondProxy app = IDiamondProxy(diamond);
        if (!_exists(abi.encodeCall(IDiamondProxy.getOfferConfig, (offerId)), OfferConfigNotFoundError.selector)) {
            _makeOfferConfig(params);
        }
        OfferConfig memory stored = app.getOfferConfig(offerId);
        // A legacy offer read before `migrateOfferConfigs` has instance 0 stored under another
        // instance's ID, and its access byte may hold a legacy flow: a Worker offer reads as
        // Whitelisted + Instant. Its stored modes cannot be compared until it is migrated.
        require(stored.instanceId == params.instanceId, "Existing offer is not migrated; run migrateOfferConfigs first");
        // An instance ID already taken by an offer with other modes is a config mistake, not an update.
        require(
            stored.access == params.access && stored.execution == params.execution,
            "Existing offer mode differs; choose another instanceId"
        );
        // Setup configs describe the canonical Pricer only, so do not enable or report an offer
        // that was pointed at another instance by hand.
        require(
            stored.pricerId == bytes32(0)
                || stored.pricerId
                    == OnReIds._usdPricerId(
                        stored.direction == OfferDirection.AssetToManaged ? stored.tokenOut : stored.tokenIn
                    ),
            "Existing offer selects another Pricer; reset it with setOfferPricer"
        );
        // Creation defaults to enabled. Execute creation + disabling in one atomic Safe batch.
        // Disable existing offers before changing references; enable only after references match.
        if (!enabled && stored.enabled) _setOfferConfigEnabled(offerId, false);
        if (!_matches(stored, params)) {
            _diamondCall(
                "updateOfferConfigReferences",
                abi.encodeCall(
                    IDiamondProxy.updateOfferConfigReferences,
                    (
                        offerId,
                        params.quoterId,
                        params.feeConfigId,
                        params.proceedsVaultId,
                        params.sourceVaultId,
                        params.destinationVaultId,
                        params.haircutVaultId
                    )
                )
            );
        }
        if (enabled && !stored.enabled) _setOfferConfigEnabled(offerId, true);
        OfferConfig memory offer = app.getOfferConfig(offerId);
        require(offer.enabled == enabled && _matches(offer, params), "Offer verification failed");
    }

    /// @dev Adds the configured accounts missing from the offer's whitelist. Entries on-chain that
    /// the config does not list are kept: removal is a separate, deliberate boss call.
    function _ensureWhitelist(bytes32 offerId, address[] memory accounts) private {
        for (uint256 i; i < accounts.length; ++i) {
            if (!IDiamondProxy(diamond).isWhitelisted(offerId, accounts[i])) _addToWhitelist(offerId, accounts[i]);
            require(IDiamondProxy(diamond).isWhitelisted(offerId, accounts[i]), "Whitelist verification failed");
        }
    }

    /// @dev Execution compares a fee config with the decimals the offer stored at creation, so an
    /// existing offer is checked against those, and they must still match the token. An offer
    /// setup will create stores the token's current decimals.
    function _offerTokenInDecimals(OfferDefinition memory definition) private view returns (uint8) {
        (address tokenIn,) = _tokens(definition);
        uint8 liveDecimals = IERC20Metadata(tokenIn).decimals();
        bytes32 offerId = _offerId(definition);
        if (!_exists(abi.encodeCall(IDiamondProxy.getOfferConfig, (offerId)), OfferConfigNotFoundError.selector)) {
            return liveDecimals;
        }
        uint8 storedDecimals = IDiamondProxy(diamond).getOfferConfig(offerId).tokenInDecimals;
        require(storedDecimals == liveDecimals, "Existing offer stored input decimals differ from the token's decimals");
        return storedDecimals;
    }

    /// @dev The references `updateOfferConfigReferences` sets.
    function _matches(OfferConfig memory offer, MakeOfferConfigParams memory params) private pure returns (bool) {
        return offer.quoterId == params.quoterId && offer.feeConfigId == params.feeConfigId
            && offer.proceedsVaultId == params.proceedsVaultId && offer.sourceVaultId == params.sourceVaultId
            && offer.destinationVaultId == params.destinationVaultId && offer.haircutVaultId == params.haircutVaultId;
    }

    function _allocate(uint256 count) private pure returns (NamedIds memory) {
        return NamedIds(new string[](count), new bytes32[](count));
    }

    function _define(NamedIds memory collection, uint256 position, string memory name, bytes32 componentId)
        private
        pure
    {
        require(bytes(name).length > 0 && !_is(name, "none"), "Invalid component name");
        for (uint256 j; j < position; ++j) {
            require(!_is(collection.names[j], name), "Duplicate component name");
            require(collection.ids[j] != componentId, "Duplicate component identity");
        }
        collection.names[position] = name;
        collection.ids[position] = componentId;
    }

    function _index(NamedIds memory collection, string memory name) private pure returns (uint256) {
        for (uint256 i; i < collection.names.length; ++i) {
            if (_is(collection.names[i], name)) return i;
        }
        revert(string.concat("Unknown component reference: ", name));
    }

    function _ref(NamedIds memory collection, string memory name) private pure returns (bytes32) {
        return collection.ids[_index(collection, name)];
    }

    function _optionalRef(NamedIds memory collection, string memory name) private pure returns (bytes32) {
        return _is(name, "none") ? bytes32(0) : _ref(collection, name);
    }

    function _exists(bytes memory query, bytes4 missingError) private view returns (bool) {
        (bool ok, bytes memory result) = diamond.staticcall(query);
        if (ok) return true;
        if (result.length >= 4 && bytes4(result) == missingError) return false;
        assembly ("memory-safe") { revert(add(result, 0x20), mload(result)) }
    }
}
