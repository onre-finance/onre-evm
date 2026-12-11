// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {NoChangeError} from "../src/types/OnReAppErrors.sol";
import {OnReOps} from "./base/OnReOps.sol";

/// Run with ONRE_ENV, --rpc-url, and --sig "run(bytes32)" <offerId>.
/// Prepares `setOfferConfigEnabled(offerId, false)` and proves it by simulating it as the Safe.
/// It never reads the offer, so it works on a Diamond before or after the offer-identity cut:
/// that call has the same selector and checks on both. An offer that is already disabled ends
/// the script with a log and no transaction; a missing offer, a missing role, or any other
/// failure stops it with the Diamond's own error.
contract DisableOffer is OnReOps {
    function run(bytes32 offerId) external {
        Environment memory env = _loadEnvironment();
        _init(env.diamond, env.safe);
        require(offerId != bytes32(0), "Offer ID not set");

        // The simulated call runs in an external self-call, so a revert also drops the recorded
        // transaction; only `NoChangeError` (already disabled) is tolerated.
        try this.recordDisable(offerId) {}
        catch (bytes memory reason) {
            if (reason.length == 4 && bytes4(reason) == NoChangeError.selector) {
                _log("Offer already disabled, nothing to do", offerId);
                return;
            }
            assembly ("memory-safe") {
                revert(add(reason, 0x20), mload(reason))
            }
        }

        _log("Disabled offer ID", offerId);
        _printTxs();
    }

    /// @dev Only for `run`: records and simulates the disabling call.
    function recordDisable(bytes32 offerId) external {
        require(msg.sender == address(this), "Internal only");
        _setOfferConfigEnabled(offerId, false);
    }
}
