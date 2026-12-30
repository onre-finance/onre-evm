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
    address private safe = makeAddr("safe");
    address private other = makeAddr("other");
    address private timelockAdmin = makeAddr("timelockAdmin");
    address private newSafe = makeAddr("newSafe");
    IDiamondProxy private app;
    TimelockController private timelock;
    bytes32 private upgraderRole;

    function setUp() public {
        app = _deployDiamondApp(
            InitializeParams({boss: boss, admin: boss, worker: boss, upgrader: safe, approvers: new address[](0)})
        );
        upgraderRole = app.UPGRADER_ROLE();

        address[] memory onlySafe = new address[](1);
        onlySafe[0] = safe;
        vm.prank(other); // any deployer; it receives no role
        timelock = new TimelockController(DELAY, onlySafe, onlySafe, timelockAdmin);

        vm.startPrank(boss);
        app.grantRole(upgraderRole, address(timelock));
        app.revokeRole(upgraderRole, safe);
        vm.stopPrank();
    }

    function test_HandOverLeavesTimelockAsOnlyUpgrader() public view {
        assertTrue(app.hasRole(upgraderRole, address(timelock)));
        assertFalse(app.hasRole(upgraderRole, safe));
        assertFalse(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), other));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), other));
        assertFalse(timelock.hasRole(timelock.EXECUTOR_ROLE(), address(0)));
        assertTrue(timelock.hasRole(timelock.DEFAULT_ADMIN_ROLE(), timelockAdmin));
        assertFalse(timelock.hasRole(timelock.PROPOSER_ROLE(), timelockAdmin));
    }

    /// The admin is the recovery path: it moves all three operator roles to a new multisig instantly.
    function test_AdminReplacesSafeWithoutDelay() public {
        bytes32[3] memory roles = [timelock.PROPOSER_ROLE(), timelock.EXECUTOR_ROLE(), timelock.CANCELLER_ROLE()];
        vm.startPrank(timelockAdmin);
        for (uint256 i; i < roles.length; ++i) {
            timelock.grantRole(roles[i], newSafe);
            timelock.revokeRole(roles[i], safe);
        }
        vm.stopPrank();

        (, bytes memory data) = _cut();
        vm.prank(safe);
        vm.expectRevert();
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.prank(newSafe);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);
        bytes32 id = timelock.hashOperation(address(app), 0, data, bytes32(0), bytes32(0));

        // The replaced multisig can no longer block upgrades.
        vm.prank(safe);
        vm.expectRevert();
        timelock.cancel(id);

        vm.warp(block.timestamp + DELAY);
        vm.prank(newSafe);
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));
        assertEq(TimelockTestFacet(address(app)).timelockVersion(), 7);
    }

    /// The admin cannot skip the current delay: it cannot change it directly, and schedule still enforces it.
    function test_AdminCannotBypassDelay() public {
        vm.prank(timelockAdmin);
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockUnauthorizedCaller.selector, timelockAdmin));
        timelock.updateDelay(0);

        vm.startPrank(timelockAdmin);
        timelock.grantRole(timelock.PROPOSER_ROLE(), timelockAdmin);
        (, bytes memory data) = _cut();
        vm.expectRevert(abi.encodeWithSelector(TimelockController.TimelockInsufficientDelay.selector, 0, DELAY));
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), 0);
        vm.stopPrank();
    }

    /// The delay itself can change, but only through the timelock: the change waits out the current delay.
    function test_AdminDelayChangeWaitsCurrentDelay() public {
        bytes memory data = abi.encodeCall(TimelockController.updateDelay, (0));
        vm.startPrank(timelockAdmin);
        timelock.grantRole(timelock.PROPOSER_ROLE(), timelockAdmin);
        timelock.grantRole(timelock.EXECUTOR_ROLE(), timelockAdmin);
        timelock.schedule(address(timelock), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.expectRevert();
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32(0));
        assertEq(timelock.getMinDelay(), DELAY);

        vm.warp(block.timestamp + DELAY);
        timelock.execute(address(timelock), 0, data, bytes32(0), bytes32(0));
        vm.stopPrank();
        assertEq(timelock.getMinDelay(), 0);
    }

    /// Emergency brake: the admin can grant itself CANCELLER_ROLE and cancel a pending upgrade.
    function test_AdminCanCancelPendingUpgrade() public {
        (, bytes memory data) = _cut();
        vm.prank(safe);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);
        bytes32 id = timelock.hashOperation(address(app), 0, data, bytes32(0), bytes32(0));

        vm.startPrank(timelockAdmin);
        timelock.grantRole(timelock.CANCELLER_ROLE(), timelockAdmin);
        timelock.cancel(id);
        vm.stopPrank();
        assertFalse(timelock.isOperation(id));
    }

    function test_SafeCannotCutDirectly() public {
        (IDiamondCut.FacetCut[] memory cut,) = _cut();
        vm.prank(safe);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, safe, upgraderRole)
        );
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
    }

    function test_OnlySafeCanScheduleAndExecute() public {
        (, bytes memory data) = _cut();

        vm.prank(other);
        vm.expectRevert();
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.prank(safe);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);
        vm.warp(block.timestamp + DELAY);

        vm.prank(other);
        vm.expectRevert();
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));
    }

    function test_UpgradeAppliesOnlyAfterDelay() public {
        (, bytes memory data) = _cut();
        vm.prank(safe);
        timelock.schedule(address(app), 0, data, bytes32(0), bytes32(0), DELAY);

        vm.warp(block.timestamp + DELAY - 1);
        vm.prank(safe);
        vm.expectRevert();
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));

        vm.warp(block.timestamp + 1);
        vm.prank(safe);
        timelock.execute(address(app), 0, data, bytes32(0), bytes32(0));
        assertEq(TimelockTestFacet(address(app)).timelockVersion(), 7);
    }

    function test_SafeCanCancelScheduledUpgrade() public {
        (, bytes memory data) = _cut();
        vm.startPrank(safe);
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
