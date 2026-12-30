// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IDiamondCut} from "../interfaces/IDiamondCut.sol";
import {LibDiamond} from "../libraries/LibDiamond.sol";
import {LibOnReAccessControl} from "../../../libraries/LibOnReAccessControl.sol";
import {LibOnReRoles} from "../../../libraries/LibOnReRoles.sol";

contract DiamondCutFacet is IDiamondCut {
    /// @dev Only the single upgrader, read from its slot (see `LibOnReAccessControl._hasRole`).
    function diamondCut(FacetCut[] calldata cut, address init, bytes calldata initCalldata) external override {
        LibOnReAccessControl._checkRole(LibOnReRoles.UPGRADER_ROLE);
        LibDiamond._diamondCut(cut, init, initCalldata);
    }
}
