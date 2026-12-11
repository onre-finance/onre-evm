// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {DiamondCutFacet} from "./contracts/facets/DiamondCutFacet.sol";
import {IDiamondCut} from "./contracts/interfaces/IDiamondCut.sol";
import {LibDiamond} from "./contracts/libraries/LibDiamond.sol";
import {LibOnReAccessControl} from "../libraries/LibOnReAccessControl.sol";

/// @notice One-off initializer for the cut that installs the single upgrader on a Diamond
/// deployed while `UPGRADER_ROLE` was an ordinary, boss-granted role.
/// @dev Pass it as the init of the cut that also replaces `diamondCut` with the current
/// `DiamondCutFacet`, whose check reads the upgrader slot. It runs by delegatecall, after the
/// cut's facet changes, so it sees the post-cut routing, and it reverts unless the facet serving
/// `diamondCut` runs exactly the current `DiamondCutFacet` code: a migration that left the old
/// facet, which checks the role entries, in place would let an unlisted old holder keep cutting.
/// The expected code hash is an immutable, so it is part of this contract's code and holds under
/// delegatecall. `msg.sender` is the account that executed `diamondCut`, which must hold an old
/// role entry: that account becomes the single upgrader, and from then on no old entry authorizes
/// anything. `otherHolders` lists the other old holders, from the Diamond's `RoleGranted` /
/// `RoleRevoked` history, only to clear their entries and emit `RoleRevoked`; an address without
/// an entry is skipped. Reverts with `NoChangeError` once the Diamond has an upgrader, so it runs
/// at most once and never on a Diamond deployed with the single upgrader. Called directly rather
/// than through a cut, it reads its own empty storage, finds no `diamondCut` facet and reverts.
contract OnReUpgraderMigrationInit {
    error DiamondCutFacetNotCurrentError(address facet);

    bytes32 private immutable CUT_FACET_CODEHASH;

    constructor() {
        CUT_FACET_CODEHASH = keccak256(type(DiamondCutFacet).runtimeCode);
    }

    function migrateUpgrader(address[] calldata otherHolders) external {
        address cutFacet =
            LibDiamond._diamondStorage().selectorToFacetAndPosition[IDiamondCut.diamondCut.selector].facetAddress;
        if (cutFacet == address(0) || cutFacet.codehash != CUT_FACET_CODEHASH) {
            revert DiamondCutFacetNotCurrentError(cutFacet);
        }
        LibOnReAccessControl._migrateUpgrader(otherHolders);
    }
}
