// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {StdStyle, console} from "forge-std/Script.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ManagedToken} from "../src/ManagedToken.sol";
import {SafeScript} from "./base/SafeScript.sol";

/// Run with ONRE_ENV, --rpc-url, and
/// --sig "run(address,address,address[],bytes32)" <token> <executor> "[<holder>,...]" <salt>.
/// Builds the upgrade that moves one managed token deployed before the single upgrader to the
/// current `ManagedToken` implementation and makes `executor` (e.g. the upgrade timelock) its
/// single upgrader: `upgradeToAndCall(implementation, migrateUpgrader(otherHolders))`.
/// `otherHolders` lists the other current UPGRADER_ROLE holders of the token, from its
/// RoleGranted / RoleRevoked history, so the upgrade clears their entries; it is not what makes the
/// upgrade safe, since afterwards only the upgrader slot authorizes. The implementation is deployed
/// through the CREATE2 factory with `salt`, or reused if that address already has code, so several
/// tokens can share it. Records as Safe transactions: the implementation deployment if needed and,
/// if the executor does not hold the role yet, the old-style grant that the token admin (the Safe)
/// can still make. Then simulates the upgrade as the executor, verifies it, and prints it for the
/// executor to submit (through the timelock's schedule and execute when the executor is a
/// timelock).
/// A token already upgraded to the single-upgrader implementation without the migration has no
/// upgrader and cannot be upgraded; only an old role holder can finish the migration, by calling
/// `migrateUpgrader(otherHolders)` directly. The script detects that state and prints that call
/// instead (`salt` is then unused); the executor must already hold an old role entry, since the
/// token admin can no longer grant one.
contract MigrateManagedTokenUpgrader is SafeScript {
    using StdStyle for *;

    bytes32 private constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    function run(address token, address executor, address[] calldata otherHolders, bytes32 salt)
        external
        returns (bytes memory migrationCalldata)
    {
        Environment memory env = _loadEnvironment();
        _init(env.diamond, env.safe);
        require(token.code.length != 0 && executor != address(0), "Token/executor not set");
        (bool singleUpgraderCode, address currentUpgrader) = _upgrader(token);
        require(currentUpgrader == address(0), "Token already has a single upgrader");

        IAccessControl roles = IAccessControl(token);
        for (uint256 i; i < otherHolders.length; ++i) {
            require(otherHolders[i] != executor, "Executor listed as another holder");
            _log(roles.hasRole(UPGRADER_ROLE, otherHolders[i]) ? "Revokes" : "Holds no entry, skipped", otherHolders[i]);
        }

        if (singleUpgraderCode) {
            require(roles.hasRole(UPGRADER_ROLE, executor), "Executor holds no old UPGRADER_ROLE entry");
            console.log("Token runs the single-upgrader code without an upgrader: direct migrateUpgrader".yellow());
            migrationCalldata = abi.encodeCall(ManagedToken.migrateUpgrader, (otherHolders));
        } else {
            if (!roles.hasRole(UPGRADER_ROLE, executor)) {
                _call(
                    token,
                    "grantRole UPGRADER_ROLE to the executor",
                    abi.encodeCall(IAccessControl.grantRole, (UPGRADER_ROLE, executor))
                );
            }
            address implementation = _implementation(salt);
            _log("Implementation", implementation);
            migrationCalldata = abi.encodeCall(
                UUPSUpgradeable.upgradeToAndCall,
                (implementation, abi.encodeCall(ManagedToken.migrateUpgrader, (otherHolders)))
            );
        }

        _simulate(token, executor, migrationCalldata);
        ManagedToken migrated = ManagedToken(token);
        require(migrated.upgrader() == executor && migrated.pendingUpgrader() == address(0), "Upgrader not migrated");
        require(migrated.hasRole(UPGRADER_ROLE, executor), "Executor does not hold UPGRADER_ROLE");
        for (uint256 i; i < otherHolders.length; ++i) {
            require(!migrated.hasRole(UPGRADER_ROLE, otherHolders[i]), "Listed holder still has UPGRADER_ROLE");
        }

        _log("Token", token);
        _printTxs();
        console.log("");
        console.log("Token migration, to be executed by the executor".yellow().bold());
        console.log("  from: ".dim(), executor.cyan());
        console.log("  to:   ".dim(), token.cyan());
        console.log("  value:".dim(), uint256(0).cyan());
        console.log("  data: ".dim(), migrationCalldata.greenBytes());
    }

    function _simulate(address token, address executor, bytes memory migrationCalldata) private {
        vm.prank(executor);
        (bool ok, bytes memory ret) = token.call(migrationCalldata);
        if (!ok) {
            console.log("Token migration simulation failed".bold().red());
            assembly ("memory-safe") {
                revert(add(ret, 0x20), mload(ret))
            }
        }
    }

    /// @dev Reads `upgrader()` raw: the implementation before the single upgrader has none.
    function _upgrader(address token) private view returns (bool exists, address currentUpgrader) {
        (bool ok, bytes memory data) = token.staticcall(abi.encodeCall(ManagedToken.upgrader, ()));
        exists = ok && data.length == 32;
        if (exists) currentUpgrader = abi.decode(data, (address));
    }

    function _implementation(bytes32 salt) private returns (address implementation) {
        bytes memory creationCode = type(ManagedToken).creationCode;
        implementation = vm.computeCreate2Address(salt, keccak256(creationCode), CREATE2_FACTORY);
        if (implementation.code.length != 0) return implementation;
        _call(CREATE2_FACTORY, "deploy ManagedToken implementation (CREATE2)", abi.encodePacked(salt, creationCode));
        require(implementation.code.length != 0, "Implementation deployment simulation failed");
    }
}
