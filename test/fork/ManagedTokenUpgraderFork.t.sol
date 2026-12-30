// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ManagedToken} from "../../src/ManagedToken.sol";
import {IManagedToken} from "../../src/IManagedToken.sol";
import {EnvironmentScript} from "../../script/base/EnvironmentScript.sol";
import {MigrateManagedTokenUpgraderHarness} from "../ManagedTokenUpgraderMigration.t.sol";
import {ForkRoleHolders} from "./ForkRoleHolders.sol";

/// @notice Rehearses moving the live Ethereum mainnet ONyc token to the single upgrader.
/// @dev Runs only when ETH_MAINNET_RPC_URL is set:
/// `ETH_MAINNET_RPC_URL=<rpc> forge test --match-contract ManagedTokenUpgraderForkTest -vv`.
/// `script/MigrateManagedTokenUpgrader.s.sol` builds and simulates
/// `upgradeToAndCall(newImplementation, migrateUpgrader(otherHolders))`, executed by the token's
/// live `UPGRADER_ROLE` holder, with every other holder taken from the token's `RoleGranted`
/// history (see `ForkRoleHolders` for the RPC it needs). That holder then hands the upgrader to the
/// upgrade timelock in two steps.
contract ManagedTokenUpgraderForkTest is ForkRoleHolders {
    address private constant ONYC = 0xaD6cbfC79DA040713BFFB939f16927c15BAdc837;
    address private constant DIAMOND = 0xf199FC4f70a020745c41aa452A0dc43DB9a2ca2D;
    address private constant SAFE = 0xbD590530dC8AD7427a526Bd071e4f3B6047B605E;
    bytes32 private constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");
    bytes32 private constant DEFAULT_ADMIN_ROLE = bytes32(0);
    uint256 private constant ONYC_DEPLOYMENT_BLOCK = 26_234_364;
    // The contract's own sequential variables end at `maxMintAmount` (slot 8); the single upgrader
    // appends `_upgrader` and `_pendingUpgrader` as slots 9 and 10.
    uint256 private constant LAST_EXISTING_SLOT = 8;

    ManagedToken private token = ManagedToken(ONYC);
    address private upgradeTimelock = makeAddr("upgradeTimelock");
    bool private forked;

    function setUp() public {
        string memory rpcUrl = vm.envOr("ETH_MAINNET_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) return;
        vm.createSelectFork(rpcUrl);
        forked = true;
    }

    function test_LiveTokenMigratesToASingleUpgraderAndHandsItToTheTimelock() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        // The live implementation predates the single upgrader, and the appended slots are empty.
        (bool hasGetter,) = ONYC.staticcall(abi.encodeCall(ManagedToken.upgrader, ()));
        assertFalse(hasGetter, "live token already has upgrader()");
        assertEq(vm.load(ONYC, bytes32(LAST_EXISTING_SLOT + 1)), bytes32(0), "slot 9 not empty");
        assertEq(vm.load(ONYC, bytes32(LAST_EXISTING_SLOT + 2)), bytes32(0), "slot 10 not empty");

        address[] memory holders = _currentRoleHolders(ONYC, UPGRADER_ROLE, ONYC_DEPLOYMENT_BLOCK);
        address[] memory otherHolders = new address[](holders.length);
        uint256 count;
        bool safeHolds;
        for (uint256 i; i < holders.length; ++i) {
            if (holders[i] == SAFE) safeHolds = true;
            else otherHolders[count++] = holders[i];
        }
        assertTrue(safeHolds, "the Safe no longer holds the token's UPGRADER_ROLE");
        assembly ("memory-safe") {
            mstore(otherHolders, count)
        }
        address[] memory admins = _currentRoleHolders(ONYC, DEFAULT_ADMIN_ROLE, ONYC_DEPLOYMENT_BLOCK);
        assertGt(admins.length, 0, "no live token admin");

        bytes32[] memory slotsBefore = _ownSlots();
        string memory name = token.name();
        uint256 supply = token.totalSupply();
        uint256 diamondBalance = token.balanceOf(DIAMOND);
        address[] memory minters = token.getMinters();
        address[] memory burners = token.getBurners();

        MigrateManagedTokenUpgraderHarness script = new MigrateManagedTokenUpgraderHarness();
        script.configure(
            EnvironmentScript.Environment({
                chainId: block.chainid, diamond: DIAMOND, safe: SAFE, settlementAccount: address(0)
            })
        );
        script.run(ONYC, SAFE, otherHolders, keccak256("onre.ManagedToken.single-upgrader"));
        assertEq(script.transactionCount(), 1, "Safe transactions other than the implementation deployment");

        assertEq(token.upgrader(), SAFE);
        assertEq(token.pendingUpgrader(), address(0));
        assertTrue(token.hasRole(UPGRADER_ROLE, SAFE));
        assertFalse(token.hasRole(UPGRADER_ROLE, upgradeTimelock));
        for (uint256 i; i < otherHolders.length; ++i) {
            assertFalse(token.hasRole(UPGRADER_ROLE, otherHolders[i]), "live holder kept UPGRADER_ROLE");
        }

        // Nothing the token stored before moved or changed.
        bytes32[] memory slotsAfter = _ownSlots();
        for (uint256 i; i < slotsBefore.length; ++i) {
            assertEq(slotsAfter[i], slotsBefore[i], "existing storage changed");
        }
        assertEq(token.name(), name);
        assertEq(token.totalSupply(), supply);
        assertEq(token.balanceOf(DIAMOND), diamondBalance);
        assertEq(abi.encode(token.getMinters()), abi.encode(minters));
        assertEq(abi.encode(token.getBurners()), abi.encode(burners));
        for (uint256 i; i < admins.length; ++i) {
            assertTrue(token.hasRole(DEFAULT_ADMIN_ROLE, admins[i]), "token admin lost DEFAULT_ADMIN_ROLE");
        }
        // The Diamond still mints and burns.
        address holder = makeAddr("holder");
        vm.prank(DIAMOND);
        token.mint(holder, 1e9);
        assertEq(token.balanceOf(holder), 1e9);

        // The admin role has no say over the upgrader any more.
        vm.expectRevert(IManagedToken.UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(admins[0]);
        token.grantRole(UPGRADER_ROLE, upgradeTimelock);

        // The Safe hands the upgrader to the timelock in two steps; then only the timelock upgrades.
        vm.prank(SAFE);
        token.beginUpgraderTransfer(upgradeTimelock);
        assertFalse(token.hasRole(UPGRADER_ROLE, upgradeTimelock));
        vm.prank(upgradeTimelock);
        token.acceptUpgraderTransfer();
        assertEq(token.upgrader(), upgradeTimelock);
        assertFalse(token.hasRole(UPGRADER_ROLE, SAFE));
        address next = address(new ManagedToken());
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, SAFE, UPGRADER_ROLE)
        );
        vm.prank(SAFE);
        token.upgradeToAndCall(next, "");
        for (uint256 i; i < otherHolders.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, otherHolders[i], UPGRADER_ROLE
                )
            );
            vm.prank(otherHolders[i]);
            token.upgradeToAndCall(next, "");
        }
        vm.prank(upgradeTimelock);
        token.upgradeToAndCall(next, "");
        assertEq(token.upgrader(), upgradeTimelock);
    }

    function _ownSlots() private view returns (bytes32[] memory slots) {
        slots = new bytes32[](LAST_EXISTING_SLOT + 1);
        for (uint256 i; i <= LAST_EXISTING_SLOT; ++i) {
            slots[i] = vm.load(ONYC, bytes32(i));
        }
    }
}
