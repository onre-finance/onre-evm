// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Vm} from "forge-std/Vm.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import {OnReMath} from "../src/libraries/OnReMath.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice A Liquidity vault's refill share limits how much of each buy refills it, and its
/// hard-wall target caps the Prop AMM curve separately from the refill target.
contract OnReLiquidityVaultSettingsTest is OnReAppTestBase {
    bytes32 private refillVault;

    function setUp() public override {
        super.setUp();
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        // 1,000 tokens at $1 make a $1,000 TVL; a 10% refill target is 100 USD.
        managedToken.mint(address(this), 1_000e9);
        refillVault = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 1, vaultDestination, 1_000);
        app.updateOfferConfigReferences(
            permissionlessOfferId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0),
            refillVault,
            bytes32(0)
        );
    }

    function test_SettingsAreStoredEmittedAndReturned() public {
        ConfigurableVault memory vault = app.getConfigurableVault(refillVault);
        assertEq(vault.refillShareBps, 0);
        assertEq(vault.hardWallTargetBps, 0);

        vm.expectEmit(address(app));
        emit LiquidityVaultSettingsSet(refillVault, 3_000, 500);
        app.setLiquidityVaultSettings(refillVault, 3_000, 500);
        vault = app.getConfigurableVault(refillVault);
        assertEq(vault.refillShareBps, 3_000);
        assertEq(vault.hardWallTargetBps, 500);
        assertEq(vault.refillTargetBps, 1_000);

        vm.expectRevert(NoChangeError.selector);
        app.setLiquidityVaultSettings(refillVault, 3_000, 500);
        app.setLiquidityVaultSettings(refillVault, 10_000, 10_000);
        app.setLiquidityVaultSettings(refillVault, 0, 0);
    }

    function test_OnlyAdminSetsSettingsOnAnExistingLiquidityVault() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, LibOnReRoles.DEFAULT_ADMIN_ROLE
            )
        );
        vm.prank(user);
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);

        bytes32 missingVaultId = keccak256("missing vault");
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missingVaultId));
        app.setLiquidityVaultSettings(missingVaultId, 3_000, 0);

        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidConfigurableVaultKindError.selector,
                proceedsVaultId,
                uint8(ConfigurableVaultKind.Liquidity),
                uint8(ConfigurableVaultKind.Proceeds)
            )
        );
        app.setLiquidityVaultSettings(proceedsVaultId, 3_000, 0);
    }

    function test_SettingsAreAtMostTenThousandBasisPoints() public {
        vm.expectRevert(InvalidBasisPointsError.selector);
        app.setLiquidityVaultSettings(refillVault, 10_001, 0);
        vm.expectRevert(InvalidBasisPointsError.selector);
        app.setLiquidityVaultSettings(refillVault, 0, 10_001);
    }

    function test_ZeroShareDisablesBuyRefills() public {
        _buy(150e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 0);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 150e6);
    }

    function test_ShareLimitsEachBuyRefill() public {
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);
        // 30% of 150 USD is 45 USD, below the 100 USD deficit.
        _buy(150e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 45e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 105e6);
    }

    function test_ShareAppliesToTheInputAfterFees() public {
        app.updateFeeConfig(feeConfigId, 100, 0, feeVaultId);
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);
        // 150 USD less the 1% fee leaves 148.5 USD; 30% of that is 44.55 USD.
        vm.recordLogs();
        _buy(150e6);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 1_500_000);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 44_550_000);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 103_950_000);
        (uint256 refill, uint256 proceeds) = _executedRouting(vm.getRecordedLogs());
        assertEq(refill, 44_550_000);
        assertEq(proceeds, 103_950_000);
    }

    function test_WorkerBuyRefillsBySharePerFill() public {
        app.updateFeeConfig(feeConfigId, 100, 0, feeVaultId);
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);
        bytes32 workerBuyId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(usd),
                tokenOut: address(managedToken),
                instanceId: 20,
                access: OfferAccess.Permissionless,
                execution: OfferExecution.Worker,
                quoterId: navQuoterId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: bytes32(0),
                destinationVaultId: refillVault,
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );
        _fundAndApproveUsd(user, 150e6);
        vm.prank(user);
        bytes32 requestKey = app.createFulfillmentRequest(workerBuyId, 1, 150e6);

        // First fill: 100 USD less 1 USD fee is 99 USD; 30% is 29.7 USD.
        vm.prank(worker);
        app.fulfillWorkerRequest(requestKey, 100e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 29_700_000);
        // Second fill: 50 USD less 0.5 USD fee is 49.5 USD; 30% is 14.85 USD.
        vm.recordLogs();
        vm.prank(worker);
        app.fulfillWorkerRequest(requestKey, 50e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 44_550_000);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 103_950_000);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 1_500_000);
        (uint256 refill, uint256 proceeds) = _executedRouting(vm.getRecordedLogs());
        assertEq(refill, 14_850_000);
        assertEq(proceeds, 34_650_000);
    }

    function test_DeficitCapsTheShare() public {
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);
        usd.mint(address(this), 90e6);
        usd.approve(address(app), 90e6);
        app.depositConfigurableVault(refillVault, address(usd), 90e6);
        // The share would be 45 USD, but the vault lacks only 10 USD of its 100 USD target.
        _buy(150e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 100e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 140e6);
    }

    function test_ShareRoundsDown() public {
        app.setLiquidityVaultSettings(refillVault, 3_000, 0);
        // 30% of 3 base units is 0.9, rounded down to zero; 30% of 4 is 1.2, rounded down to one.
        _buy(3);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 0);
        _buy(4);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 1);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 6);
    }

    function test_ShareNeedsARefillTarget() public {
        app.updateConfigurableVault(refillVault, vaultDestination, 0);
        app.setLiquidityVaultSettings(refillVault, 10_000, 0);
        _buy(150e6);
        assertEq(app.configurableVaultBalance(refillVault, address(usd)), 0);
    }

    function test_CurveTargetIsTheLowerNonzeroTarget() public pure {
        assertEq(OnReMath._curveTargetBps(0, 0), 0);
        assertEq(OnReMath._curveTargetBps(1_000, 0), 1_000);
        assertEq(OnReMath._curveTargetBps(0, 500), 500);
        assertEq(OnReMath._curveTargetBps(1_000, 100), 100);
        assertEq(OnReMath._curveTargetBps(2_000, 3_000), 2_000);
    }

    function test_PropAmmSellPricesAgainstTheCurveTarget() public {
        bytes32 propAmmId = _createConfiguredPropAmm(0, _basePropAmmTestConfig());
        bytes32 sellOfferId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(managedToken),
                tokenOut: address(usd),
                instanceId: 7,
                access: OfferAccess.Permissionless,
                execution: OfferExecution.Instant,
                quoterId: propAmmId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: refillVault,
                destinationVaultId: bytes32(0),
                haircutVaultId: haircutVaultId,
                pricerId: bytes32(0)
            })
        );
        usd.mint(address(this), 2_000e6);
        usd.approve(address(app), 2_000e6);
        app.depositConfigurableVault(refillVault, address(usd), 2_000e6);
        uint256 sellAmount = 50e9;

        // Refill target 10% only: the wall is 100 USD of the 2,000 USD balance. The dynamic wall
        // (about 1,900 USD) is far above it, so the 50 USD sell is priced on the curve at half
        // utilization, and at full utilization once the wall is 50 USD.
        PropAmmMathHarness math = new PropAmmMathHarness();
        uint256 refillOnly = app.previewExecution(sellOfferId, sellAmount).amountOut;
        assertEq(refillOnly, math.baseCurveOutput(50e6, 100e6, 700, 25_000));
        // A hard-wall target above the refill target changes nothing.
        app.setLiquidityVaultSettings(refillVault, 0, 3_000);
        assertEq(app.previewExecution(sellOfferId, sellAmount).amountOut, refillOnly);
        // A hard-wall target alone sets the wall.
        app.updateConfigurableVault(refillVault, vaultDestination, 0);
        app.setLiquidityVaultSettings(refillVault, 0, 1_000);
        assertEq(app.previewExecution(sellOfferId, sellAmount).amountOut, refillOnly);
        // A hard-wall target below the refill target lowers the wall, so the same sell gets less.
        app.updateConfigurableVault(refillVault, vaultDestination, 3_000);
        app.setLiquidityVaultSettings(refillVault, 0, 500);
        uint256 lowerWall = app.previewExecution(sellOfferId, sellAmount).amountOut;
        assertEq(lowerWall, math.baseCurveOutput(50e6, 50e6, 700, 25_000));
        assertLt(lowerWall, refillOnly);
        // Neither target set: the curve prices against the whole balance.
        app.updateConfigurableVault(refillVault, vaultDestination, 0);
        app.setLiquidityVaultSettings(refillVault, 0, 0);
        assertGt(app.previewExecution(sellOfferId, sellAmount).amountOut, refillOnly);
    }

    function test_SettingsUseANewSlotAfterTheExistingVaultSlot() public {
        app.setLiquidityVaultSettings(refillVault, 3_000, 500);
        // `configurableVaults` is the fifth member of `AppStorage`.
        bytes32 base = keccak256(abi.encode(refillVault, uint256(APP_STORAGE_LOCATION) + 4));
        // Slot 0 keeps kind, vaultId, withdrawalDestination, refillTargetBps and exists.
        assertEq(
            vm.load(address(app), base),
            bytes32(
                uint256(uint8(ConfigurableVaultKind.Liquidity)) | uint256(1) << 8 | uint256(uint160(vaultDestination))
                    << 72 | uint256(1_000) << 232 | uint256(1) << 248
            )
        );
        assertEq(vm.load(address(app), bytes32(uint256(base) + 1)), bytes32(uint256(3_000) | uint256(500) << 16));
    }

    /// @dev Refill and proceeds amounts from the single `OfferExecuted` among the logs.
    function _executedRouting(Vm.Log[] memory logs) private pure returns (uint256 refill, uint256 proceeds) {
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != OfferExecuted.selector) continue;
            assertFalse(found);
            found = true;
            (,,,,, refill, proceeds) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
        }
        assertTrue(found);
    }

    function _buy(uint256 amount) private {
        _fundAndApproveUsd(user, amount);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, amount));
    }
}
