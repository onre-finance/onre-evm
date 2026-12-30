// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OnReIds} from "../../src/libraries/OnReIds.sol";
import {MAX_TOKEN_DECIMALS} from "../../src/libraries/OnReConstants.sol";
import {OnReOps} from "./OnReOps.sol";
import {
    ConfigurableVaultKind,
    OfferDirection,
    OfferAccess,
    OfferExecution,
    OfferFlow,
    PricingDenomination,
    PricingVector,
    PropAmmConfig,
    QuoterKind
} from "../../src/types/OnReTypes.sol";

/// Named components and explicit offers from script/config/<ONRE_ENV>.json.
abstract contract OfferConfiguration is OnReOps {
    struct PricerDefinition {
        string name;
        address managedToken;
        PricingDenomination denomination;
        PricingVector vector;
        uint64 activationDelaySeconds;
    }

    struct QuoterDefinition {
        string name;
        QuoterKind kind;
        uint64 instanceId;
        address managedToken;
        address assetToken;
        PropAmmConfig propAmm;
        // Prop AMM quoters only; optional in the config, zero (no cadence start shift) when absent.
        uint32 cadenceU0MaxScaled;
    }

    struct VaultDefinition {
        string name;
        ConfigurableVaultKind kind;
        uint64 instanceId;
        address withdrawalDestination;
        uint16 refillTargetBps;
        // Liquidity vaults only; optional in the config, zero when absent.
        uint16 refillShareBps;
        uint16 hardWallTargetBps;
        // Nonzero for vaults created by initializeBuffer; instance IDs are BUFFER's fixed 0/1/2 roles.
        address bufferManagedToken;
    }

    struct FeeDefinition {
        string name;
        uint64 instanceId;
        uint16 basisPoints;
        uint256 minimumFeeAmount;
        string feeVault;
        // Input-token decimals to bind the config to; optional in the config, zero (unbound) when absent.
        uint8 tokenDecimals;
    }

    struct OfferDefinition {
        string name;
        address managedToken;
        address assetToken;
        OfferDirection direction;
        uint64 instanceId;
        OfferAccess access;
        OfferExecution execution;
        string pricer;
        string quoter;
        string feeConfig;
        string proceedsVault;
        // Liquidity vault names, "none" when absent; see `_offerCustody`.
        string sourceVault;
        string destinationVault;
        // Haircut vault name, "none" when absent; optional in the config. Prop AMM sells without a
        // destination require one and every other offer must omit it.
        string haircutVault;
        bool enabled;
        // Whitelisted offers only; optional in the config, empty when absent. Setup adds the
        // accounts missing from the offer's whitelist and never removes one.
        address[] whitelist;
    }

    struct Configuration {
        PricerDefinition[] pricers;
        QuoterDefinition[] quoters;
        VaultDefinition[] vaults;
        FeeDefinition[] feeConfigs;
        OfferDefinition[] offers;
    }

    function _loadOfferConfiguration() internal view virtual returns (Configuration memory config) {
        string memory json =
            vm.readFile(string.concat(vm.projectRoot(), "/script/config/", vm.envString("ONRE_ENV"), ".json"));
        return _parseOfferConfiguration(json);
    }

    function _parseOfferConfiguration(string memory json) internal view returns (Configuration memory config) {
        string[] memory names = vm.parseJsonKeys(json, ".pricers");
        config.pricers = new PricerDefinition[](names.length);
        for (uint256 i; i < names.length; ++i) {
            string memory p = _path("pricers", names[i]);
            require(
                _is(vm.parseJsonString(json, string.concat(p, ".denomination")), "usd"),
                "Only USD pricers are supported"
            );
            config.pricers[i] = PricerDefinition({
                name: names[i],
                managedToken: vm.parseJsonAddress(json, string.concat(p, ".managedToken")),
                denomination: PricingDenomination.Usd,
                vector: PricingVector({
                    startTime: _u64(json, string.concat(p, ".vector.startTime")),
                    baseTime: _u64(json, string.concat(p, ".vector.baseTime")),
                    basePrice: _u64(json, string.concat(p, ".vector.basePrice")),
                    apr: _u64(json, string.concat(p, ".vector.apr")),
                    priceFixDuration: _u64(json, string.concat(p, ".vector.priceFixDuration"))
                }),
                activationDelaySeconds: _u64(json, string.concat(p, ".activationDelaySeconds"))
            });
        }
        names = vm.parseJsonKeys(json, ".quoters");
        config.quoters = new QuoterDefinition[](names.length);
        for (uint256 i; i < names.length; ++i) {
            string memory p = _path("quoters", names[i]);
            QuoterDefinition memory q;
            q.name = names[i];
            q.kind = _quoterKind(vm.parseJsonString(json, string.concat(p, ".kind")));
            q.instanceId = _u64(json, string.concat(p, ".instanceId"));
            if (q.kind == QuoterKind.PropAmm) {
                q.managedToken = vm.parseJsonAddress(json, string.concat(p, ".managedToken"));
                q.assetToken = vm.parseJsonAddress(json, string.concat(p, ".assetToken"));
                q.propAmm = PropAmmConfig({
                    epochDurationSeconds: _u64(json, string.concat(p, ".config.epochDurationSeconds")),
                    curveExponentScaled: _u32(json, string.concat(p, ".config.curveExponentScaled")),
                    cadenceThreshold: _u32(json, string.concat(p, ".config.cadenceThreshold")),
                    cadenceWaveScaled: _u32(json, string.concat(p, ".config.cadenceWaveScaled")),
                    wallSensitivityScaled: _u32(json, string.concat(p, ".config.wallSensitivityScaled")),
                    curvePegHaircutBps: _u16(json, string.concat(p, ".config.curvePegHaircutBps"))
                });
                require(
                    !vm.keyExistsJson(json, string.concat(p, ".config.cadenceU0MaxScaled")),
                    "Set cadenceU0MaxScaled next to the Prop AMM config, not inside it"
                );
                string memory u0MaxKey = string.concat(p, ".cadenceU0MaxScaled");
                if (vm.keyExistsJson(json, u0MaxKey)) q.cadenceU0MaxScaled = _u32(json, u0MaxKey);
            }
            config.quoters[i] = q;
        }
        names = vm.parseJsonKeys(json, ".vaults");
        config.vaults = new VaultDefinition[](names.length);
        for (uint256 i; i < names.length; ++i) {
            config.vaults[i] = _parseVaultDefinition(json, names[i]);
        }
        names = vm.parseJsonKeys(json, ".feeConfigs");
        config.feeConfigs = new FeeDefinition[](names.length);
        for (uint256 i; i < names.length; ++i) {
            config.feeConfigs[i] = _parseFeeDefinition(json, names[i]);
        }
        names = vm.parseJsonKeys(json, ".offers");
        config.offers = new OfferDefinition[](names.length);
        for (uint256 i; i < names.length; ++i) {
            string memory p = _path("offers", names[i]);
            OfferDefinition memory offer;
            offer.name = names[i];
            offer.managedToken = vm.parseJsonAddress(json, string.concat(p, ".managedToken"));
            offer.assetToken = vm.parseJsonAddress(json, string.concat(p, ".assetToken"));
            offer.direction = _direction(vm.parseJsonString(json, string.concat(p, ".direction")));
            (offer.instanceId, offer.access, offer.execution) = _offerIdentity(json, p);
            offer.pricer = vm.parseJsonString(json, string.concat(p, ".pricer"));
            offer.quoter = vm.parseJsonString(json, string.concat(p, ".quoter"));
            offer.feeConfig = vm.parseJsonString(json, string.concat(p, ".feeConfig"));
            offer.proceedsVault = vm.parseJsonString(json, string.concat(p, ".proceedsVault"));
            (offer.sourceVault, offer.destinationVault) = _offerCustody(json, p, offer.direction);
            offer.haircutVault = _haircutVault(json, p);
            offer.enabled = vm.parseJsonBool(json, string.concat(p, ".enabled"));
            if (vm.keyExistsJson(json, string.concat(p, ".whitelist"))) {
                require(offer.access == OfferAccess.Whitelisted, "Only whitelisted offers have a whitelist");
                offer.whitelist = vm.parseJsonAddressArray(json, string.concat(p, ".whitelist"));
            }
            require(
                offer.access != OfferAccess.Whitelisted || offer.execution == OfferExecution.Instant,
                "Whitelisted offers require instant execution"
            );
            config.offers[i] = offer;
        }
    }

    function _offer(Configuration memory config, string memory name) internal pure returns (OfferDefinition memory) {
        for (uint256 i; i < config.offers.length; ++i) {
            if (_is(config.offers[i].name, name)) return config.offers[i];
        }
        revert(string.concat("Unknown offer: ", name));
    }

    function _parseVaultDefinition(string memory json, string memory name)
        internal
        pure
        returns (VaultDefinition memory vault)
    {
        string memory p = _path("vaults", name);
        vault.name = name;
        vault.kind = _vaultKind(vm.parseJsonString(json, string.concat(p, ".kind")));
        vault.instanceId = _u64(json, string.concat(p, ".instanceId"));
        vault.withdrawalDestination = vm.parseJsonAddress(json, string.concat(p, ".withdrawalDestination"));
        vault.refillTargetBps = _u16(json, string.concat(p, ".refillTargetBps"));
        string[] memory keys = vm.parseJsonKeys(json, p);
        for (uint256 i; i < keys.length; ++i) {
            if (_is(keys[i], "refillShareBps")) {
                vault.refillShareBps = _u16(json, string.concat(p, ".refillShareBps"));
            } else if (_is(keys[i], "hardWallTargetBps")) {
                vault.hardWallTargetBps = _u16(json, string.concat(p, ".hardWallTargetBps"));
            } else if (_is(keys[i], "bufferManagedToken")) {
                vault.bufferManagedToken = vm.parseJsonAddress(json, string.concat(p, ".bufferManagedToken"));
                require(vault.bufferManagedToken != address(0), "BUFFER managed token not set");
            }
        }
        require(
            vault.kind == ConfigurableVaultKind.Liquidity
                || (vault.refillShareBps == 0 && vault.hardWallTargetBps == 0),
            "Only Liquidity vaults have refillShareBps or hardWallTargetBps"
        );
    }

    function _parseFeeDefinition(string memory json, string memory name)
        internal
        pure
        returns (FeeDefinition memory fee)
    {
        string memory p = _path("feeConfigs", name);
        fee.name = name;
        fee.instanceId = _u64(json, string.concat(p, ".instanceId"));
        fee.basisPoints = _u16(json, string.concat(p, ".basisPoints"));
        fee.minimumFeeAmount = vm.parseJsonUint(json, string.concat(p, ".minimumFeeAmount"));
        fee.feeVault = vm.parseJsonString(json, string.concat(p, ".feeVault"));
        string[] memory keys = vm.parseJsonKeys(json, p);
        for (uint256 i; i < keys.length; ++i) {
            if (_is(keys[i], "tokenDecimals")) {
                uint16 tokenDecimals = _u16(json, string.concat(p, ".tokenDecimals"));
                require(tokenDecimals <= MAX_TOKEN_DECIMALS, "Fee config tokenDecimals exceeds maximum");
                // forge-lint: disable-next-line(unsafe-typecast)
                fee.tokenDecimals = uint8(tokenDecimals);
            }
        }
    }

    /// BUFFER vaults use token-derived IDs, distinct from normal kind/instance IDs.
    function _vaultId(VaultDefinition memory vault) internal pure returns (bytes32) {
        if (vault.bufferManagedToken == address(0)) {
            return OnReIds._configurableVaultId(vault.kind, vault.instanceId);
        }
        if (
            vault.kind == ConfigurableVaultKind.BufferReserve
                && vault.instanceId == OnReIds.BUFFER_RESERVE_VAULT_INSTANCE_ID
        ) {
            return OnReIds._bufferReserveVaultId(vault.bufferManagedToken);
        }
        if (vault.kind == ConfigurableVaultKind.Fee) {
            if (vault.instanceId == OnReIds.BUFFER_MANAGEMENT_FEE_VAULT_INSTANCE_ID) {
                return OnReIds._bufferManagementFeeVaultId(vault.bufferManagedToken);
            }
            if (vault.instanceId == OnReIds.BUFFER_PERFORMANCE_FEE_VAULT_INSTANCE_ID) {
                return OnReIds._bufferPerformanceFeeVaultId(vault.bufferManagedToken);
            }
        }
        revert("Invalid BUFFER vault kind/instanceId");
    }

    /// @dev The vault that holds the offer's asset token: a sell's source, or a buy's destination.
    function _assetVault(OfferDefinition memory offer) internal pure returns (string memory) {
        return offer.direction == OfferDirection.ManagedToAsset ? offer.sourceVault : offer.destinationVault;
    }

    function _liquidityVaultId(Configuration memory config, string memory name) internal pure returns (bytes32) {
        require(!_is(name, "none"), "Offer has no liquidity vault");
        for (uint256 i; i < config.vaults.length; ++i) {
            VaultDefinition memory vault = config.vaults[i];
            if (!_is(vault.name, name)) continue;
            require(vault.kind == ConfigurableVaultKind.Liquidity, "Offer vault must be liquidity kind");
            return _vaultId(vault);
        }
        revert(string.concat("Unknown liquidity vault: ", name));
    }

    function _path(string memory collection, string memory name) private pure returns (string memory) {
        bytes memory chars = bytes(name);
        require(chars.length > 0 && !_is(name, "none"), "Invalid component name");
        for (uint256 i; i < chars.length; ++i) {
            bytes1 c = chars[i];
            require(
                (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || (c >= "0" && c <= "9") || c == "-" || c == "_",
                "Invalid component name"
            );
        }
        return string.concat(".", collection, '["', name, '"]');
    }

    function _u64(string memory json, string memory key) private pure returns (uint64) {
        uint256 v = vm.parseJsonUint(json, key);
        require(v <= type(uint64).max, string.concat("Config value exceeds uint64: ", key));
        return uint64(v);
    }

    function _u32(string memory json, string memory key) private pure returns (uint32) {
        uint64 v = _u64(json, key);
        require(v <= type(uint32).max, string.concat("Config value exceeds uint32: ", key));
        return uint32(v);
    }

    function _u16(string memory json, string memory key) private pure returns (uint16) {
        uint64 v = _u64(json, key);
        require(v <= type(uint16).max, string.concat("Config value exceeds uint16: ", key));
        return uint16(v);
    }

    function _is(string memory a, string memory b) internal pure returns (bool) {
        return keccak256(bytes(a)) == keccak256(bytes(b));
    }

    /// Offers are identified by `instanceId` and state `access` and `execution` explicitly.
    /// The legacy `flow` key is still accepted on its own: such an offer was created before
    /// instance IDs and is the instance equal to its flow ordinal.
    function _offerIdentity(string memory json, string memory p)
        private
        view
        returns (uint64 instanceId, OfferAccess access, OfferExecution execution)
    {
        bool hasAccess = vm.keyExistsJson(json, string.concat(p, ".access"));
        bool hasExecution = vm.keyExistsJson(json, string.concat(p, ".execution"));
        if (vm.keyExistsJson(json, string.concat(p, ".flow"))) {
            require(!hasAccess && !hasExecution, "Use either flow or access and execution");
            OfferFlow flow = _flow(vm.parseJsonString(json, string.concat(p, ".flow")));
            instanceId = vm.keyExistsJson(json, string.concat(p, ".instanceId"))
                ? _u64(json, string.concat(p, ".instanceId"))
                : uint64(uint8(flow));
            access = flow == OfferFlow.Permissioned ? OfferAccess.Permissioned : OfferAccess.Permissionless;
            execution = flow == OfferFlow.Worker ? OfferExecution.Worker : OfferExecution.Instant;
            return (instanceId, access, execution);
        }
        require(hasAccess && hasExecution, "Offer access and execution not set");
        instanceId = _u64(json, string.concat(p, ".instanceId"));
        access = _access(vm.parseJsonString(json, string.concat(p, ".access")));
        execution = _execution(vm.parseJsonString(json, string.concat(p, ".execution")));
    }

    /// Offers name their custody with `sourceVault` and `destinationVault`, "none" when absent. One
    /// of them may be omitted and then reads "none". The legacy `liquidityVault` key is still
    /// accepted on its own, with its old meaning: a sell's source, or a buy's destination.
    function _offerCustody(string memory json, string memory p, OfferDirection direction)
        private
        view
        returns (string memory sourceVault, string memory destinationVault)
    {
        bool hasSource = vm.keyExistsJson(json, string.concat(p, ".sourceVault"));
        bool hasDestination = vm.keyExistsJson(json, string.concat(p, ".destinationVault"));
        if (vm.keyExistsJson(json, string.concat(p, ".liquidityVault"))) {
            require(!hasSource && !hasDestination, "Use either liquidityVault or sourceVault and destinationVault");
            string memory liquidityVault = vm.parseJsonString(json, string.concat(p, ".liquidityVault"));
            return direction == OfferDirection.ManagedToAsset ? (liquidityVault, "none") : ("none", liquidityVault);
        }
        require(hasSource || hasDestination, "Offer custody vaults not set");
        sourceVault = hasSource ? vm.parseJsonString(json, string.concat(p, ".sourceVault")) : "none";
        destinationVault = hasDestination ? vm.parseJsonString(json, string.concat(p, ".destinationVault")) : "none";
    }

    /// Offers name their Haircut vault with `haircutVault`; omitted, it reads "none".
    function _haircutVault(string memory json, string memory p) private view returns (string memory) {
        string memory key = string.concat(p, ".haircutVault");
        return vm.keyExistsJson(json, key) ? vm.parseJsonString(json, key) : "none";
    }

    /// Only instant permissionless trades route through the settlement account.
    function _usesSettlementAccount(OfferDefinition memory offer) internal pure returns (bool) {
        return offer.access == OfferAccess.Permissionless && offer.execution == OfferExecution.Instant;
    }

    function _offerId(OfferDefinition memory offer) internal pure returns (bytes32) {
        (address tokenIn, address tokenOut) = _tokens(offer);
        return OnReIds._offerConfigId(tokenIn, tokenOut, offer.instanceId);
    }

    function _access(string memory name) private pure returns (OfferAccess) {
        if (_is(name, "permissionless")) return OfferAccess.Permissionless;
        if (_is(name, "permissioned")) return OfferAccess.Permissioned;
        if (_is(name, "whitelisted")) return OfferAccess.Whitelisted;
        revert("Unknown offer access");
    }

    function _execution(string memory name) private pure returns (OfferExecution) {
        if (_is(name, "instant")) return OfferExecution.Instant;
        if (_is(name, "worker")) return OfferExecution.Worker;
        revert("Unknown offer execution");
    }

    function _flow(string memory name) private pure returns (OfferFlow) {
        if (_is(name, "permissionless")) return OfferFlow.Permissionless;
        if (_is(name, "permissioned")) return OfferFlow.Permissioned;
        if (_is(name, "worker")) return OfferFlow.Worker;
        revert("Unknown offer flow");
    }

    function _direction(string memory name) private pure returns (OfferDirection) {
        if (_is(name, "assetToManaged")) return OfferDirection.AssetToManaged;
        if (_is(name, "managedToAsset")) return OfferDirection.ManagedToAsset;
        revert("Unknown offer direction");
    }

    function _quoterKind(string memory name) private pure returns (QuoterKind) {
        if (_is(name, "nav")) return QuoterKind.Nav;
        if (_is(name, "navPermissionless")) return QuoterKind.NavPermissionless;
        if (_is(name, "propAmm")) return QuoterKind.PropAmm;
        revert("Unknown quoter kind");
    }

    function _vaultKind(string memory name) private pure returns (ConfigurableVaultKind) {
        if (_is(name, "fee")) return ConfigurableVaultKind.Fee;
        if (_is(name, "proceeds")) return ConfigurableVaultKind.Proceeds;
        if (_is(name, "liquidity")) return ConfigurableVaultKind.Liquidity;
        if (_is(name, "bufferReserve")) return ConfigurableVaultKind.BufferReserve;
        if (_is(name, "haircut")) return ConfigurableVaultKind.Haircut;
        revert("Unknown vault kind");
    }

    function _tokens(OfferDefinition memory offer) internal pure returns (address tokenIn, address tokenOut) {
        return offer.direction == OfferDirection.AssetToManaged
            ? (offer.assetToken, offer.managedToken)
            : (offer.managedToken, offer.assetToken);
    }
}
