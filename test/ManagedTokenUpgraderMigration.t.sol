// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {IAppConfig} from "../src/IAppConfig.sol";
import {IManagedToken} from "../src/IManagedToken.sol";
import {ManagedToken} from "../src/ManagedToken.sol";
import {LegacyManagedToken} from "./legacy/LegacyManagedToken.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {MigrateManagedTokenUpgrader} from "../script/MigrateManagedTokenUpgrader.s.sol";
import {EnvironmentScript} from "../script/base/EnvironmentScript.sol";

contract MigrateManagedTokenUpgraderHarness is MigrateManagedTokenUpgrader {
    Environment internal environment;

    function configure(Environment memory env) external {
        environment = env;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }

    function transactionData(uint256 index) external view returns (bytes memory) {
        return _txs[index].data;
    }
}

/// @notice `migrateUpgrader` on a proxy deployed from the implementation before the single
/// upgrader, where the token admin granted `UPGRADER_ROLE` to several accounts. As planned for
/// live tokens, the admin Safe grants the old-style role to the upgrade timelock, and the timelock
/// executes `upgradeToAndCall(newImplementation, migrateUpgrader(otherHolders))`.
contract ManagedTokenUpgraderMigrationTest is Test {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
    bytes32 private constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    address private safe = makeAddr("safe");
    address private hotKey = makeAddr("hotKey");
    address private timelock = makeAddr("timelock");
    address private minter = makeAddr("minter");
    address private user = makeAddr("user");

    ManagedToken private token;
    address private newImplementation;

    function setUp() public {
        MigrationKillSwitch killSwitch = new MigrationKillSwitch();
        IManagedToken.InitializeParams memory params = IManagedToken.InitializeParams({
            name: "OnRe Yield Coin",
            symbol: "ONyc",
            decimals: 9,
            admin: safe,
            ccipAdmin: safe,
            killSwitchController: address(killSwitch),
            initialMinters: _addresses(minter),
            initialBurners: _addresses(minter)
        });
        address legacyImplementation = address(new LegacyManagedToken());
        token = ManagedToken(
            address(new ERC1967Proxy(legacyImplementation, abi.encodeCall(LegacyManagedToken.initialize, (params))))
        );
        vm.prank(minter);
        token.mint(user, 100e9);

        // Today's state: the admin hands the role to anyone, instantly.
        vm.startPrank(safe);
        token.setMintLimits(1_000e9, 50e9);
        token.grantRole(UPGRADER_ROLE, hotKey);
        token.grantRole(UPGRADER_ROLE, timelock);
        vm.stopPrank();
        assertTrue(token.hasRole(UPGRADER_ROLE, safe));
        assertTrue(token.hasRole(UPGRADER_ROLE, hotKey));
        assertTrue(token.hasRole(UPGRADER_ROLE, timelock));

        newImplementation = address(new ManagedToken());
    }

    function test_UpgradeToAndCallMakesTheExecutorTheSingleUpgrader() public {
        vm.expectEmit(true, true, true, true, address(token));
        emit IAccessControl.RoleRevoked(UPGRADER_ROLE, safe, timelock);
        vm.expectEmit(true, true, true, true, address(token));
        emit IAccessControl.RoleRevoked(UPGRADER_ROLE, hotKey, timelock);
        vm.expectEmit(true, true, false, false, address(token));
        emit IManagedToken.UpgraderTransferred(address(0), timelock);
        // The executor in the list is skipped.
        _migrate(timelock, _addresses(safe, hotKey, timelock));

        assertEq(_implementationOf(address(token)), newImplementation);
        assertEq(token.upgrader(), timelock);
        assertEq(token.pendingUpgrader(), address(0));
        assertTrue(token.hasRole(UPGRADER_ROLE, timelock));
        assertFalse(token.hasRole(UPGRADER_ROLE, safe));
        assertFalse(token.hasRole(UPGRADER_ROLE, hotKey));

        // Token state is untouched.
        assertEq(token.name(), "OnRe Yield Coin");
        assertEq(token.decimals(), 9);
        assertEq(token.balanceOf(user), 100e9);
        assertEq(token.totalSupply(), 100e9);
        assertEq(token.maxSupply(), 1_000e9);
        assertEq(token.maxMintAmount(), 50e9);
        assertTrue(token.isMinter(minter));
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), safe));
        vm.prank(minter);
        token.mint(user, 1);

        // The admin can no longer grant, revoke or override the upgrader.
        vm.startPrank(safe);
        vm.expectRevert(IManagedToken.UpgraderRoleManagedSeparatelyError.selector);
        token.grantRole(UPGRADER_ROLE, safe);
        vm.expectRevert(IManagedToken.UpgraderRoleManagedSeparatelyError.selector);
        token.revokeRole(UPGRADER_ROLE, timelock);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, safe, UPGRADER_ROLE)
        );
        token.beginUpgraderTransfer(safe);
        vm.stopPrank();

        // Only the executor upgrades now.
        address next = address(new ManagedToken());
        _expectUpgradeUnauthorized(safe, next);
        _expectUpgradeUnauthorized(hotKey, next);
        vm.prank(timelock);
        token.upgradeToAndCall(next, "");
        assertEq(_implementationOf(address(token)), next);
    }

    function test_MigrateUpgraderCannotRunTwiceOrBeCalledDirectlyAfterwards() public {
        _migrate(timelock, _addresses(safe, hotKey));

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(timelock);
        token.migrateUpgrader(new address[](0));

        // Nor inside a later upgrade, even by the upgrader.
        address next = address(new ManagedToken());
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(timelock);
        token.upgradeToAndCall(next, abi.encodeCall(ManagedToken.migrateUpgrader, (new address[](0))));
        assertEq(token.upgrader(), timelock);
    }

    function test_MigrationSkipsListedAddressesWithoutAnEntry() public {
        // The list only clears old entries, so a duplicate, an address that never held the role,
        // or one that renounced while the upgrade was queued does not block the upgrade.
        vm.prank(hotKey);
        token.renounceRole(UPGRADER_ROLE, hotKey);
        vm.recordLogs();
        _migrate(timelock, _addresses(safe, hotKey, user, safe));

        assertEq(token.upgrader(), timelock);
        assertFalse(token.hasRole(UPGRADER_ROLE, safe));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 revoked;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IAccessControl.RoleRevoked.selector) {
                assertEq(logs[i].topics[2], bytes32(uint256(uint160(safe))));
                ++revoked;
            }
        }
        assertEq(revoked, 1);
    }

    /// @dev The holder list is not what makes the upgrade safe: a holder left out keeps a stale
    /// entry that `hasRole` ignores and that authorizes nothing, since upgrades and transfers check
    /// the upgrader slot.
    function test_AnOmittedHolderGainsNothing() public {
        _migrate(timelock, _addresses(safe));

        assertFalse(token.hasRole(UPGRADER_ROLE, hotKey));
        _expectUpgradeUnauthorized(hotKey, newImplementation);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, hotKey, UPGRADER_ROLE)
        );
        vm.prank(hotKey);
        token.beginUpgraderTransfer(hotKey);
        // Its stale entry gives it no way back into `migrateUpgrader` either.
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(hotKey);
        token.migrateUpgrader(new address[](0));
    }

    /// @dev An upgrade without the migration leaves no upgrader and locks further upgrades. With the
    /// slot zero the old role entries still decide `hasRole`, so any account still holding one, and
    /// only such an account, can call `migrateUpgrader` directly and become the upgrader: the
    /// recovery path. Once the slot is set, nobody can call it again.
    function test_BareUpgradeLeavesTheMigrationToAnOldHolder() public {
        vm.prank(timelock);
        token.upgradeToAndCall(newImplementation, "");
        assertEq(token.upgrader(), address(0));
        assertTrue(token.hasRole(UPGRADER_ROLE, hotKey));
        assertFalse(token.hasRole(UPGRADER_ROLE, user));
        _expectUpgradeUnauthorized(timelock, newImplementation);
        // The admin can no longer hand anyone an entry.
        vm.expectRevert(IManagedToken.UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(safe);
        token.grantRole(UPGRADER_ROLE, user);

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, user, UPGRADER_ROLE)
        );
        vm.prank(user);
        token.migrateUpgrader(new address[](0));

        vm.prank(hotKey);
        token.migrateUpgrader(_addresses(safe, timelock));
        assertEq(token.upgrader(), hotKey);
        assertTrue(token.hasRole(UPGRADER_ROLE, hotKey));
        assertFalse(token.hasRole(UPGRADER_ROLE, safe));
        assertFalse(token.hasRole(UPGRADER_ROLE, timelock));

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        vm.prank(hotKey);
        token.migrateUpgrader(new address[](0));
        address next = address(new ManagedToken());
        vm.prank(hotKey);
        token.upgradeToAndCall(next, "");
    }

    function test_MigrationRequiresTheExecutorToHoldTheRoleBeforeTheUpgrade() public {
        // Without the old-style grant the legacy implementation refuses the upgrade itself.
        address stranger = makeAddr("stranger");
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, UPGRADER_ROLE)
        );
        vm.prank(stranger);
        token.upgradeToAndCall(newImplementation, abi.encodeCall(ManagedToken.migrateUpgrader, (new address[](0))));
    }

    /// @dev The script deploys the implementation, adds the Safe's old-style grant for a timelock
    /// that does not hold the role yet, and simulates the migrating upgrade as that timelock.
    function test_ScriptPreparesAndSimulatesTheMigratingUpgrade() public {
        address newTimelock = makeAddr("newTimelock");
        MigrateManagedTokenUpgraderHarness script = new MigrateManagedTokenUpgraderHarness();
        script.configure(
            EnvironmentScript.Environment({
                chainId: block.chainid, diamond: makeAddr("diamond"), safe: safe, settlementAccount: address(0)
            })
        );
        address[] memory holders = _addresses(safe, hotKey, timelock);
        bytes memory upgrade = script.run(address(token), newTimelock, holders, bytes32(uint256(1)));

        assertEq(script.transactionCount(), 2);
        assertEq(script.transactionData(0), abi.encodeCall(IAccessControl.grantRole, (UPGRADER_ROLE, newTimelock)));
        assertEq(token.upgrader(), newTimelock);
        for (uint256 i; i < holders.length; ++i) {
            assertFalse(token.hasRole(UPGRADER_ROLE, holders[i]));
        }
        address implementation = _implementationOf(address(token));
        assertEq(
            upgrade,
            abi.encodeCall(
                UUPSUpgradeable.upgradeToAndCall,
                (implementation, abi.encodeCall(ManagedToken.migrateUpgrader, (holders)))
            )
        );
        assertEq(
            implementation,
            vm.computeCreate2Address(bytes32(uint256(1)), keccak256(type(ManagedToken).creationCode), CREATE2_FACTORY)
        );

        vm.expectRevert("Token already has a single upgrader");
        script.run(address(token), newTimelock, new address[](0), bytes32(uint256(1)));
    }

    function test_ScriptRejectsTheExecutorInTheHolderList() public {
        MigrateManagedTokenUpgraderHarness script = _script();
        vm.expectRevert("Executor listed as another holder");
        script.run(address(token), timelock, _addresses(timelock), bytes32(0));
    }

    /// @dev For a token already upgraded without the migration, the script prints the direct
    /// `migrateUpgrader` call for an old holder instead of failing.
    function test_ScriptPrintsTheDirectMigrationAfterABareUpgrade() public {
        vm.prank(timelock);
        token.upgradeToAndCall(newImplementation, "");
        MigrateManagedTokenUpgraderHarness script = _script();

        vm.expectRevert("Executor holds no old UPGRADER_ROLE entry");
        script.run(address(token), user, _addresses(safe), bytes32(0));

        address[] memory holders = _addresses(safe, hotKey, user);
        bytes memory migration = script.run(address(token), timelock, holders, bytes32(0));
        assertEq(migration, abi.encodeCall(ManagedToken.migrateUpgrader, (holders)));
        assertEq(script.transactionCount(), 0);
        assertEq(_implementationOf(address(token)), newImplementation);
        assertEq(token.upgrader(), timelock);
        assertFalse(token.hasRole(UPGRADER_ROLE, safe));
        assertFalse(token.hasRole(UPGRADER_ROLE, hotKey));
    }

    function _script() private returns (MigrateManagedTokenUpgraderHarness script) {
        script = new MigrateManagedTokenUpgraderHarness();
        script.configure(
            EnvironmentScript.Environment({
                chainId: block.chainid, diamond: makeAddr("diamond"), safe: safe, settlementAccount: address(0)
            })
        );
    }

    function _migrate(address executor, address[] memory otherHolders) private {
        vm.prank(executor);
        token.upgradeToAndCall(newImplementation, abi.encodeCall(ManagedToken.migrateUpgrader, (otherHolders)));
    }

    function _expectUpgradeUnauthorized(address account, address implementation) private {
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, UPGRADER_ROLE)
        );
        vm.prank(account);
        token.upgradeToAndCall(implementation, "");
    }

    function _implementationOf(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }

    function _addresses(address a) private pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = a;
    }

    function _addresses(address a, address b) private pure returns (address[] memory list) {
        list = new address[](2);
        list[0] = a;
        list[1] = b;
    }

    function _addresses(address a, address b, address c) private pure returns (address[] memory list) {
        list = new address[](3);
        list[0] = a;
        list[1] = b;
        list[2] = c;
    }

    function _addresses(address a, address b, address c, address d) private pure returns (address[] memory list) {
        list = new address[](4);
        list[0] = a;
        list[1] = b;
        list[2] = c;
        list[3] = d;
    }
}

contract MigrationKillSwitch is IAppConfig {
    function appConfig() external pure returns (bool, address, address) {
        return (false, address(0), address(0));
    }
}
