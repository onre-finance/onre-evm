// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {console} from "forge-std/Script.sol";
import {IDiamondLoupe} from "../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {OfferConfigNotFoundError} from "../src/types/OnReAppErrors.sol";
import {OfferConfiguration} from "./base/OfferConfiguration.sol";

/// Run with ONRE_ENV and --rpc-url, once, together with the upgrade that introduces instance IDs.
/// Migrates every configured offer that exists on chain: stores its instance ID and rewrites
/// legacy Worker offers. Offers that are already current are skipped on-chain, so the batch is
/// safe to repeat. An offer on chain that the config does not list is not migrated.
/// Before the cut the Diamond has no `migrateOfferConfigs`, so the call is printed without
/// simulation, to be appended to the cut's Safe batch; after the cut it is simulated and checked.
contract MigrateOfferConfigs is OfferConfiguration {
    function run() external {
        Environment memory env = _loadEnvironment();
        Configuration memory config = _loadOfferConfiguration();
        _init(env.diamond, env.safe);
        bytes32[] memory offerIds = new bytes32[](config.offers.length);
        uint64[] memory instanceIds = new uint64[](config.offers.length);
        uint256 count;
        for (uint256 i; i < config.offers.length; ++i) {
            bytes32 offerId = _offerId(config.offers[i]);
            // `getOfferConfig` (same selector) and its not-found error predate the cut, so this
            // check works before it too.
            if (!_offerExists(offerId)) {
                console.log("Skipped, not yet created:", config.offers[i].name);
                continue;
            }
            _log(config.offers[i].name, offerId);
            offerIds[count] = offerId;
            instanceIds[count++] = config.offers[i].instanceId;
        }
        require(count != 0, "No configured offer exists on chain; nothing to migrate");
        assembly ("memory-safe") {
            mstore(offerIds, count)
            mstore(instanceIds, count)
        }
        bytes memory data = abi.encodeCall(IDiamondProxy.migrateOfferConfigs, (offerIds));
        if (IDiamondLoupe(diamond).facetAddress(IDiamondProxy.migrateOfferConfigs.selector) == address(0)) {
            _diamondCallUnsimulated("migrateOfferConfigs", data);
        } else {
            _diamondCall("migrateOfferConfigs", data);
            // The Diamond is cut here, so `getOfferConfig` returns the stored `OfferConfig`.
            for (uint256 i; i < count; ++i) {
                require(
                    IDiamondProxy(diamond).getOfferConfig(offerIds[i]).instanceId == instanceIds[i],
                    "Offer instance ID verification failed"
                );
            }
        }
        _printTxs();
    }

    /// @dev Must not decode the result: before the cut `getOfferConfig` returns the legacy
    /// twelve-word view under the same selector, shorter than the seventeen-word `OfferConfig`
    /// that `IDiamondProxy` declares, so a typed call would revert. The existence check stays
    /// a raw call and uses only success or the not-found error.
    function _offerExists(bytes32 offerId) private view returns (bool) {
        (bool ok, bytes memory result) = diamond.staticcall(abi.encodeCall(IDiamondProxy.getOfferConfig, (offerId)));
        if (ok) return true;
        if (result.length >= 4 && bytes4(result) == OfferConfigNotFoundError.selector) return false;
        assembly ("memory-safe") { revert(add(result, 0x20), mload(result)) }
    }
}
