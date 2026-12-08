// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {TimelockController} from "@openzeppelin/contracts/governance/TimelockController.sol";
import {Test} from "forge-std/Test.sol";
import {IDiamondCut} from "../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {InitializeParams} from "../src/types/OnReTypes.sol";
import {OnReDiamondTestHelper} from "./helpers/OnReDiamondTestHelper.sol";

contract TimelockTestFacet {
    function timelockVersion() external pure returns (uint256) {
        return 7;
    }
}

/// End-to-end check of the upgrade-timelock flow the scripts in script/ prepare.
contract UpgradeTimelockTest is Test, OnReDiamondTestHelper {
    uint256 private constant DELAY = 1 hours;

    address private boss = makeAddr("boss");
    address private squads = makeAddr("squads");
    address private other = makeAddr("other");
    IDiamondProxy private app;
    TimelockController private timelock;
    bytes32 private upgraderRole;

    function setUp() public {
        app = _deployDiamondApp(
            InitializeParams({boss: boss, admin: boss, worker: boss, upgrader: squads, approvers: new address[](0)})
        );
        upgraderRole = app.UPGRADER_ROLE();

        address[] memory onlySquads = new address[](1);
        onlySquads[0] = squads;
        vm.prank(other); // any deployer; it receives no role
        timelock = new TimelockController(DELAY, onlySquads, onlySquads, address(0));

        vm.startPrank(boss);
        app.grantRole(upgraderRole, address(timelock));
        app.revokeRole(upgraderRole, squads);
        vm.stopPrank();
    }

    function test_HandOverLeavesTimelockAsOnlyUpgrader() public view {
        assertTrue(app.hasRole(upgraderRole, address(timelock)));
        assertFalse(app.hasRole(upgraderRole, squads));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), other));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), other));
        assertFalse(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
    }

    function test_SquadsCannotCutDirectly() public {
        (IDiamondCut.FacetCut[] memory cut,) = _cut();
        vm.prank(squads);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, squads, upgraderRole)
        );
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
    }

    function test_OnlySquadsCanScheduleAndExecute() public {
        (, bytes memory data) = _cut();

        vm.prank(other);
        vm.expectRevert();
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.prank(squads);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(other);
        vm.expectRevert();
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));
    }

    function test_UpgradeAppliesOnlyAfterDelay() public {
        (, bytes memory data) = _cut();
        vm.prank(squads);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(squads);
        vm.expectRevert();
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));

        vm.warp(block.timestamp + 1);
        vm.prank(squads);
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));
        assertEq(TimelockTestFacet(address(app)).timelockVersion(), 7);
    }

    function test_SquadsCanCancelScheduledUpgrade() public {
        (, bytes memory data) = _cut();
        vm.startPrank(squads);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);
        bytes32 id = timelock.hashOperation(address(app), 0, data, bytes32(0), bytes32(0));
        timelock.cancel(id);
        vm.stopPrank();
        assertFalse(timelock.isOperation(id));
    }

    function _cut() private returns (IDiamondCut.FacetCut[] memory cut, bytes memory data) {
        bytes4[] memory selectors = new bytes4[](1);
        selectors[0] = TimelockTestFacet.timelockVersion.selector;
        cut = new IDiamondCut.FacetCut[](1);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(new TimelockTestFacet()),
            action: IDiamondCut.FacetCutAction.Add,
            functionSelectors: selectors
        });
        data = abi.encodeCall(IDiamondCut.diamondCut, (cut, address(0), ""));
    }
}
