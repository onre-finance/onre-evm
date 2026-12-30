// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IManagedToken} from "../src/IManagedToken.sol";
import {ManagedToken} from "../src/ManagedToken.sol";
import {InvalidDecimalsError, InvalidManagedTokenImplementationError} from "../src/types/OnReAppErrors.sol";
import {ManagedTokenConfig} from "../src/types/OnReTypes.sol";
import {OnReAppTestBase} from "./helpers/OnReAppTestBase.sol";
import {LegacyManagedToken} from "./legacy/LegacyManagedToken.sol";
import {DeployManagedToken} from "../script/DeployManagedToken.s.sol";
import {EnvironmentScript} from "../script/base/EnvironmentScript.sol";

contract OnReManagedTokenFactoryFacetTest is OnReAppTestBase {
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address private tokenAdmin = makeAddr("tokenAdmin");
    address private ccipAdmin = makeAddr("ccipAdmin");
    address private additionalMinter = makeAddr("additionalMinter");
    address private additionalBurner = makeAddr("additionalBurner");

    function test_BossDeploysRegistersAndRecordsManagedToken() public {
        address tokenAddress = app.deployManagedToken(
            managedTokenImplementation,
            "Managed EUR",
            "MEUR",
            6,
            tokenAdmin,
            ccipAdmin,
            _singleAddress(additionalMinter),
            _singleAddress(additionalBurner)
        );

        ManagedToken token = ManagedToken(tokenAddress);
        assertEq(token.name(), "Managed EUR");
        assertEq(token.symbol(), "MEUR");
        assertEq(token.decimals(), 6);
        assertEq(token.getCCIPAdmin(), ccipAdmin);
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), tokenAdmin));
        assertTrue(token.hasRole(token.UPGRADER_ROLE(), tokenAdmin));
        assertEq(token.upgrader(), tokenAdmin);
        assertEq(token.pendingUpgrader(), address(0));
        // The Diamond and its boss hold neither token role.
        assertFalse(token.hasRole(token.UPGRADER_ROLE(), address(app)));
        assertFalse(token.hasRole(token.UPGRADER_ROLE(), address(this)));
        assertTrue(token.isMinter(address(app)));
        assertTrue(token.isBurner(address(app)));
        assertTrue(token.isMinter(additionalMinter));
        assertTrue(token.isBurner(additionalBurner));

        ManagedTokenConfig memory config = app.getManagedTokenConfig(tokenAddress);
        assertTrue(config.exists);
        assertTrue(config.enabled);
        assertEq(config.decimals, 6);

        assertEq(_implementationOf(tokenAddress), managedTokenImplementation);
        assertEq(app.deployedManagedTokenCount(), 2);
        assertEq(app.deployedManagedTokenAt(1), tokenAddress);
        assertTrue(app.isManagedTokenDeployed(tokenAddress));
        assertEq(app.getDeployedManagedTokens()[1], tokenAddress);
    }

    /// @dev The factory may be given an implementation from before the single upgrader; the
    /// unchanged `InitializeParams` still initializes it, with its role-based upgrader, and the
    /// token can later move to the single upgrader with `migrateUpgrader`.
    function test_FactoryStillDeploysALegacyImplementationThatCanMigrateLater() public {
        address legacyImplementation = address(new LegacyManagedToken());
        ManagedToken token = ManagedToken(
            app.deployManagedToken(
                legacyImplementation,
                "Managed EUR",
                "MEUR",
                6,
                tokenAdmin,
                ccipAdmin,
                new address[](0),
                new address[](0)
            )
        );
        bytes32 upgraderRole = token.UPGRADER_ROLE();
        assertTrue(token.hasRole(upgraderRole, tokenAdmin));
        (bool hasUpgraderGetter,) = address(token).staticcall(abi.encodeCall(ManagedToken.upgrader, ()));
        assertFalse(hasUpgraderGetter);

        ManagedToken newImplementation = new ManagedToken();
        vm.prank(tokenAdmin);
        token.upgradeToAndCall(
            address(newImplementation), abi.encodeCall(ManagedToken.migrateUpgrader, (new address[](0)))
        );
        assertEq(token.upgrader(), tokenAdmin);
        assertTrue(token.hasRole(upgraderRole, tokenAdmin));
        assertEq(token.decimals(), 6);
        assertTrue(token.isMinter(address(app)));
        vm.expectRevert(IManagedToken.UpgraderRoleManagedSeparatelyError.selector);
        vm.prank(tokenAdmin);
        token.grantRole(upgraderRole, user);
    }

    function test_OnlyBossCanDeployManagedToken() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(user);
        app.deployManagedToken(
            managedTokenImplementation,
            "Managed EUR",
            "MEUR",
            6,
            tokenAdmin,
            ccipAdmin,
            new address[](0),
            new address[](0)
        );
    }

    function test_FailedDeploymentDoesNotRegisterOrRecordToken() public {
        uint256 countBefore = app.deployedManagedTokenCount();

        vm.expectRevert(InvalidDecimalsError.selector);
        app.deployManagedToken(
            managedTokenImplementation,
            "Managed EUR",
            "MEUR",
            19,
            tokenAdmin,
            ccipAdmin,
            new address[](0),
            new address[](0)
        );
        assertEq(app.deployedManagedTokenCount(), countBefore);

        vm.expectRevert(IManagedToken.ZeroAddressError.selector);
        app.deployManagedToken(
            managedTokenImplementation,
            "Managed EUR",
            "MEUR",
            6,
            tokenAdmin,
            ccipAdmin,
            _singleAddress(address(0)),
            new address[](0)
        );
        assertEq(app.deployedManagedTokenCount(), countBefore);
    }

    function test_TokenAdminUpgradesOnlyTheSelectedDiamondToken() public {
        ManagedToken secondToken = ManagedToken(
            app.deployManagedToken(
                managedTokenImplementation,
                "Managed EUR",
                "MEUR",
                6,
                tokenAdmin,
                ccipAdmin,
                new address[](0),
                new address[](0)
            )
        );
        DiamondManagedTokenV2 newImplementation = new DiamondManagedTokenV2();

        assertEq(_implementationOf(address(managedToken)), managedTokenImplementation);
        assertEq(_implementationOf(address(secondToken)), managedTokenImplementation);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, secondToken.UPGRADER_ROLE()
            )
        );
        vm.prank(user);
        secondToken.upgradeToAndCall(address(newImplementation), "");
        // Neither the Diamond's boss nor the Diamond itself is the token's upgrader.
        address[2] memory outsiders = [address(this), address(app)];
        for (uint256 i; i < outsiders.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector, outsiders[i], secondToken.UPGRADER_ROLE()
                )
            );
            vm.prank(outsiders[i]);
            secondToken.upgradeToAndCall(address(newImplementation), "");
        }

        vm.prank(tokenAdmin);
        secondToken.upgradeToAndCall(address(newImplementation), "");

        assertEq(_implementationOf(address(managedToken)), managedTokenImplementation);
        assertEq(_implementationOf(address(secondToken)), address(newImplementation));
        (bool firstUpgraded,) = address(managedToken).staticcall(abi.encodeCall(DiamondManagedTokenV2.version, ()));
        assertFalse(firstUpgraded);
        assertEq(DiamondManagedTokenV2(address(secondToken)).version(), 2);
        assertEq(managedToken.decimals(), 9);
        assertEq(secondToken.decimals(), 6);
    }

    function test_BossChoosesAndValidatesImplementationForEachDeployment() public {
        DiamondManagedTokenV2 newImplementation = new DiamondManagedTokenV2();

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(user);
        app.deployManagedToken(
            address(newImplementation),
            "Managed EUR",
            "MEUR",
            6,
            tokenAdmin,
            ccipAdmin,
            new address[](0),
            new address[](0)
        );

        vm.expectRevert(abi.encodeWithSelector(InvalidManagedTokenImplementationError.selector, address(0)));
        app.deployManagedToken(
            address(0), "Managed EUR", "MEUR", 6, tokenAdmin, ccipAdmin, new address[](0), new address[](0)
        );

        vm.expectRevert(abi.encodeWithSelector(InvalidManagedTokenImplementationError.selector, user));
        app.deployManagedToken(
            user, "Managed EUR", "MEUR", 6, tokenAdmin, ccipAdmin, new address[](0), new address[](0)
        );

        IncompatibleManagedTokenImplementation incompatible = new IncompatibleManagedTokenImplementation();
        vm.expectRevert(abi.encodeWithSelector(InvalidManagedTokenImplementationError.selector, address(incompatible)));
        app.deployManagedToken(
            address(incompatible), "Managed EUR", "MEUR", 6, tokenAdmin, ccipAdmin, new address[](0), new address[](0)
        );

        NonUupsManagedTokenImplementation nonUups = new NonUupsManagedTokenImplementation();
        vm.expectRevert(abi.encodeWithSelector(InvalidManagedTokenImplementationError.selector, address(nonUups)));
        app.deployManagedToken(
            address(nonUups), "Managed EUR", "MEUR", 6, tokenAdmin, ccipAdmin, new address[](0), new address[](0)
        );

        ManagedToken futureToken = ManagedToken(
            app.deployManagedToken(
                address(newImplementation),
                "Managed EUR",
                "MEUR",
                6,
                tokenAdmin,
                ccipAdmin,
                new address[](0),
                new address[](0)
            )
        );

        assertEq(_implementationOf(address(managedToken)), managedTokenImplementation);
        assertEq(_implementationOf(address(futureToken)), address(newImplementation));
        assertEq(DiamondManagedTokenV2(address(futureToken)).version(), 2);
    }

    function test_ExternallyRegisteredTokenIsNotInDiamondDeploymentRegistry() public {
        ManagedToken externalToken = _deployToken(address(app), 6);
        uint256 countBefore = app.deployedManagedTokenCount();

        app.registerManagedToken(address(externalToken));

        assertTrue(app.getManagedTokenConfig(address(externalToken)).exists);
        assertFalse(app.isManagedTokenDeployed(address(externalToken)));
        assertEq(app.deployedManagedTokenCount(), countBefore);
    }

    function test_DeployScriptMakesTheSafeTheTokenUpgrader() public {
        DeployManagedTokenHarness script = new DeployManagedTokenHarness();
        // The boss of the test Diamond plays the Safe.
        script.configure(
            EnvironmentScript.Environment({
                chainId: block.chainid, diamond: address(app), safe: address(this), settlementAccount: address(0)
            })
        );
        uint256 countBefore = app.deployedManagedTokenCount();
        script.run("Managed EUR", "MEUR", 6, bytes32(uint256(7)));

        ManagedToken token = ManagedToken(app.deployedManagedTokenAt(countBefore));
        assertEq(token.upgrader(), address(this));
        assertTrue(token.hasRole(token.UPGRADER_ROLE(), address(this)));
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), address(this)));
    }

    function _singleAddress(address account) private pure returns (address[] memory accounts) {
        accounts = new address[](1);
        accounts[0] = account;
    }

    function _implementationOf(address proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(proxy, IMPLEMENTATION_SLOT))));
    }
}

contract DeployManagedTokenHarness is DeployManagedToken {
    Environment internal environment;

    function configure(Environment memory env) external {
        environment = env;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }
}

contract DiamondManagedTokenV2 is ManagedToken {
    function version() external pure returns (uint256) {
        return 2;
    }
}

contract IncompatibleManagedTokenImplementation {}

contract NonUupsManagedTokenImplementation {
    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IManagedToken).interfaceId;
    }
}
