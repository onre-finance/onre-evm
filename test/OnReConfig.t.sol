// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReTypes.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

contract OnReConfigTest is OnReAppTestBase {
    function test_PermissionlessSettlementAccountConfigurationLifecycle() public {
        assertEq(app.permissionlessSettlementAccount(), permissionlessSettlementAccount);

        address replacement = makeAddr("replacementPermissionlessSettlementAccount");
        app.setPermissionlessSettlementAccount(replacement);
        assertEq(app.permissionlessSettlementAccount(), replacement);

        vm.expectRevert(NoChangeError.selector);
        app.setPermissionlessSettlementAccount(replacement);

        vm.expectRevert(ZeroAddressError.selector);
        app.setPermissionlessSettlementAccount(address(0));

        vm.expectRevert(abi.encodeWithSelector(InvalidPermissionlessSettlementAccountError.selector, address(app)));
        app.setPermissionlessSettlementAccount(address(app));

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(user);
        app.setPermissionlessSettlementAccount(user);
    }

    function test_InitializesRolesAndCanonicalDomainRecords() public view {
        assertTrue(app.hasRole(app.DEFAULT_ADMIN_ROLE(), address(this)));
        assertTrue(app.hasRole(app.ADMIN_ROLE(), admin));
        assertTrue(app.hasRole(app.WORKER_ROLE(), worker));
        assertFalse(app.hasRole(app.ADMIN_ROLE(), address(this)));
        assertFalse(app.hasRole(app.WORKER_ROLE(), address(this)));

        ManagedTokenConfig memory tokenConfig = app.getManagedTokenConfig(address(managedToken));
        assertTrue(tokenConfig.enabled);
        assertTrue(tokenConfig.exists);
        assertEq(tokenConfig.decimals, 9);
        assertEq(managedToken.totalSupply(), 0);
        assertTrue(app.isManagedTokenDeployed(address(managedToken)));

        Pricer memory pricer = app.getPricer(pricerId);
        assertEq(pricerId, OnReIds._pricerId(address(managedToken), PricingDenomination.Usd));
        assertEq(pricer.managedToken, address(managedToken));
        assertEq(uint8(pricer.denomination), uint8(PricingDenomination.Usd));
        assertEq(pricer.vectorCount, 1);
        assertTrue(pricer.exists);
        assertTrue(pricer.enabled);

        Quoter memory nav = app.getQuoter(navQuoterId);
        assertEq(uint8(nav.kind), uint8(QuoterKind.Nav));
        assertEq(nav.instanceId, 0);
        assertTrue(nav.enabled);
        assertTrue(app.getQuoter(navPermissionlessQuoterId).enabled);

        assertTrue(app.getOfferConfig(permissionedOfferId).enabled);
        assertTrue(app.getOfferConfig(permissionlessOfferId).enabled);
        assertTrue(app.getOfferConfig(workerOfferId).enabled);

        FeeConfig memory fee = app.getFeeConfig(feeConfigId);
        assertEq(fee.basisPoints, 100);
        assertEq(fee.feeVaultId, feeVaultId);
        assertTrue(fee.enabled);

        ConfigurableVault memory liquidity = app.getConfigurableVault(liquidityVaultId);
        assertEq(uint8(liquidity.kind), uint8(ConfigurableVaultKind.Liquidity));
    }

    function test_PricerOwnsVectorsAndDrivesMarketStats() public {
        assertEq(app.currentPrice(pricerId), 1e9);
        PricingVector memory vector = app.getPricingVector(pricerId, 0);
        assertEq(vector.basePrice, 1e9);

        managedToken.mint(user, 250e9);
        MarketStats memory stats = app.marketStats(address(managedToken));
        assertEq(stats.nav, 1e9);
        assertEq(stats.circulatingSupply, 250e9);
        assertEq(stats.tvl, 250e9);

        app.addPricingVector(
            pricerId, PricingVector({startTime: 2, baseTime: 2, basePrice: 2e9, apr: 0, priceFixDuration: 1 days})
        );
        vm.warp(2);
        assertEq(app.currentPrice(pricerId), 2e9);
        assertEq(app.marketStats(address(managedToken)).nav, 2e9);
    }

    function test_PricingVectorLifecycleAndValidationBranches() public {
        vm.expectRevert(abi.encodeWithSelector(PricerAlreadyExistsError.selector, pricerId));
        app.createPricer(address(managedToken), PricingDenomination.Usd);

        vm.expectRevert(InvalidAmountError.selector);
        app.addPricingVector(
            pricerId, PricingVector({startTime: 2, baseTime: 1, basePrice: 0, apr: 0, priceFixDuration: 1 days})
        );

        vm.expectRevert(abi.encodeWithSelector(VectorBaseTimeAfterStartTimeError.selector, uint64(3), uint64(2)));
        app.addPricingVector(
            pricerId, PricingVector({startTime: 2, baseTime: 3, basePrice: 1e9, apr: 0, priceFixDuration: 1 days})
        );

        PricingVector memory futureVector =
            PricingVector({startTime: 5, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days});
        app.addPricingVector(pricerId, futureVector);

        vm.expectRevert(abi.encodeWithSelector(DuplicateVectorStartTimeError.selector, uint64(5)));
        app.addPricingVector(pricerId, futureVector);

        vm.expectRevert(InvalidVectorOrderError.selector);
        app.addPricingVector(
            pricerId, PricingVector({startTime: 4, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days})
        );

        vm.expectRevert(abi.encodeWithSelector(VectorNotFoundError.selector, uint64(6)));
        app.deletePricingVector(pricerId, 6);
        app.deletePricingVector(pricerId, 5);

        vm.expectRevert(abi.encodeWithSelector(VectorStartTimeInPastError.selector, uint64(1), uint64(1)));
        app.deletePricingVector(pricerId, 1);

        for (uint64 startTime = 2; startTime <= 10; ++startTime) {
            app.addPricingVector(
                pricerId,
                PricingVector({startTime: startTime, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days})
            );
        }
        vm.expectRevert(TooManyVectorsError.selector);
        app.addPricingVector(
            pricerId, PricingVector({startTime: 11, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days})
        );

        app.deleteAllPricingVectors(pricerId);
        assertEq(app.getPricer(pricerId).vectorCount, 0);
        vm.expectRevert(abi.encodeWithSelector(NoActiveVectorError.selector, pricerId));
        app.currentPrice(pricerId);
    }

    function test_TokenApproverAndEmergencyConfigurationLifecycle() public {
        address excluded = makeAddr("excluded");
        app.addExcludedSupplyAddress(address(managedToken), excluded);
        assertEq(app.getExcludedSupplyAccounts(address(managedToken)).length, 1);
        vm.expectRevert(
            abi.encodeWithSelector(ExcludedSupplyAddressAlreadyExistsError.selector, address(managedToken), excluded)
        );
        app.addExcludedSupplyAddress(address(managedToken), excluded);
        app.removeExcludedSupplyAddress(address(managedToken), excluded);

        address secondApprover = makeAddr("secondApprover");
        app.addApprover(secondApprover);
        app.removeApprover(secondApprover);
        vm.expectRevert(abi.encodeWithSelector(NotApproverError.selector, secondApprover));
        app.removeApprover(secondApprover);

        app.setManagedTokenEnabled(address(managedToken), false);
        vm.expectRevert(NoChangeError.selector);
        app.setManagedTokenEnabled(address(managedToken), false);

        app.setKillSwitch(true);
        vm.expectRevert(NoChangeError.selector);
        app.setKillSwitch(true);
    }

    function test_TokenRegistrationRejectsInvalidInputsAndSupportsReenable() public {
        vm.expectRevert(ZeroAddressError.selector);
        app.registerManagedToken(address(0));

        ManagedToken secondToken = _deployToken(address(app));
        app.registerManagedToken(address(secondToken));
        assertTrue(app.getManagedTokenConfig(address(secondToken)).enabled);

        ManagedToken zeroDecimalToken = _deployToken(address(app), 0);
        app.registerManagedToken(address(zeroDecimalToken));
        ManagedTokenConfig memory zeroDecimalConfig = app.getManagedTokenConfig(address(zeroDecimalToken));
        assertTrue(zeroDecimalConfig.enabled);
        assertTrue(zeroDecimalConfig.exists);
        assertEq(zeroDecimalConfig.decimals, 0);

        ManagedToken sixDecimalToken = _deployToken(address(app), 6);
        app.registerManagedToken(address(sixDecimalToken));
        assertEq(app.getManagedTokenConfig(address(sixDecimalToken)).decimals, 6);

        ManagedToken excessiveDecimalToken = _deployToken(address(app), 19);
        vm.expectRevert(InvalidDecimalsError.selector);
        app.registerManagedToken(address(excessiveDecimalToken));

        vm.expectRevert(InvalidTokenError.selector);
        app.registerManagedToken(address(usd));

        app.setManagedTokenEnabled(address(managedToken), false);
        vm.expectRevert(abi.encodeWithSelector(TokenAlreadyRegisteredError.selector, address(managedToken)));
        app.registerManagedToken(address(managedToken));

        vm.expectRevert(InvalidTokenError.selector);
        app.createPricer(address(managedToken), PricingDenomination.Usd);
        app.setManagedTokenEnabled(address(managedToken), true);

        vm.expectRevert(abi.encodeWithSelector(TokenNotRegisteredError.selector, address(usd)));
        app.setManagedTokenEnabled(address(usd), true);
        vm.expectRevert(abi.encodeWithSelector(TokenNotRegisteredError.selector, address(usd)));
        app.createPricer(address(usd), PricingDenomination.Usd);
    }

    function test_ExcludedSupplyAddressCapacityRemovalAndCirculatingSupply() public {
        vm.expectRevert(ZeroAddressError.selector);
        app.addExcludedSupplyAddress(address(managedToken), address(0));
        vm.expectRevert(ZeroAddressError.selector);
        app.removeExcludedSupplyAddress(address(managedToken), address(0));

        address missing = makeAddr("missingExcluded");
        vm.expectRevert(
            abi.encodeWithSelector(ExcludedSupplyAddressNotFoundError.selector, address(managedToken), missing)
        );
        app.removeExcludedSupplyAddress(address(managedToken), missing);

        address excludedSupplyAccount = makeAddr("excludedSupplyAccount");
        managedToken.mint(excludedSupplyAccount, 10e9);
        app.addExcludedSupplyAddress(address(managedToken), excludedSupplyAccount);
        for (uint160 i = 1; i < 20; ++i) {
            app.addExcludedSupplyAddress(address(managedToken), address(10_000 + i));
        }
        vm.expectRevert(abi.encodeWithSelector(TooManyExcludedSupplyAddressesError.selector, address(managedToken)));
        app.addExcludedSupplyAddress(address(managedToken), address(20_000));

        assertEq(app.marketStats(address(managedToken)).circulatingSupply, 0);
        app.removeExcludedSupplyAddress(address(managedToken), excludedSupplyAccount);
        app.removeExcludedSupplyAddress(address(managedToken), address(10_018));
        assertEq(app.getExcludedSupplyAccounts(address(managedToken)).length, 18);
        assertEq(app.marketStats(address(managedToken)).circulatingSupply, 10e9);
    }

    function test_ApproverSlotValidationAndReuse() public {
        vm.expectRevert(ZeroAddressError.selector);
        app.addApprover(address(0));
        vm.expectRevert(ZeroAddressError.selector);
        app.removeApprover(address(0));

        vm.expectRevert(abi.encodeWithSelector(ApproverAlreadyExistsError.selector, approver));
        app.addApprover(approver);

        address secondApprover = makeAddr("secondApprover");
        app.addApprover(secondApprover);
        vm.expectRevert(abi.encodeWithSelector(ApproverAlreadyExistsError.selector, secondApprover));
        app.addApprover(secondApprover);

        vm.expectRevert(BothApproversFilledError.selector);
        app.addApprover(makeAddr("thirdApprover"));

        app.removeApprover(approver);
        address replacement = makeAddr("replacementApprover");
        app.addApprover(replacement);
        (, address approver1, address approver2) = app.appConfig();
        assertEq(approver1, replacement);
        assertEq(approver2, secondApprover);

        app.removeApprover(secondApprover);
    }

    function test_MissingComponentsZeroAmountsAndViewBoundsRevert() public {
        bytes32 missing = keccak256("missing");

        vm.expectRevert(abi.encodeWithSelector(PricerNotFoundError.selector, missing));
        app.currentPrice(missing);
        vm.expectRevert(abi.encodeWithSelector(QuoterNotFoundError.selector, missing));
        app.setQuoterEnabled(missing, false);
        vm.expectRevert(abi.encodeWithSelector(FeeConfigNotFoundError.selector, missing));
        app.updateFeeConfig(missing, 0, 0, feeVaultId);
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missing));
        app.updateConfigurableVault(missing, vaultDestination, 0);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missing));
        app.setOfferConfigEnabled(missing, false);
        vm.expectRevert(abi.encodeWithSelector(TokenNotRegisteredError.selector, address(usd)));
        app.marketStats(address(usd));

        vm.expectRevert(abi.encodeWithSelector(VectorIndexOutOfBoundsError.selector, uint8(1), uint8(1)));
        app.getPricingVector(pricerId, 1);
        vm.expectRevert(InvalidAmountError.selector);
        app.previewExecution(permissionlessOfferId, 0);

        vm.expectRevert(ZeroAddressError.selector);
        app.depositConfigurableVault(liquidityVaultId, address(0), 1);
        vm.expectRevert(ZeroAddressError.selector);
        app.withdrawConfigurableVault(liquidityVaultId, address(0), 1);

        app.setKillSwitch(true);
        vm.expectRevert(KilledError.selector);
        app.withdrawConfigurableVault(liquidityVaultId, address(usd), 1);
    }

    function test_PricingVectorAprCappedAtOneHundredPercent() public {
        PricingVector memory vector =
            PricingVector({startTime: 2, baseTime: 1, basePrice: 1e9, apr: 1_000_001, priceFixDuration: 1 days});

        vm.expectRevert(abi.encodeWithSelector(InvalidPricerAprError.selector, uint64(1_000_001)));
        app.addPricingVector(pricerId, vector);

        vector.apr = type(uint64).max;
        vm.expectRevert(abi.encodeWithSelector(InvalidPricerAprError.selector, type(uint64).max));
        app.addPricingVector(pricerId, vector);

        vector.apr = 1_000_000;
        app.addPricingVector(pricerId, vector);
        assertEq(app.getPricingVector(pricerId, 1).apr, 1_000_000);

        // Smoke check only: at the cap, a quote 50 years out still computes without overflow.
        vm.warp(2 + 50 * 365 days);
        assertGt(app.currentPrice(pricerId), 1e9);
    }

    function test_PricingVectorZeroFieldsPastStartAndCompaction() public {
        PricingVector memory vector =
            PricingVector({startTime: 2, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days});

        vector.startTime = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.addPricingVector(pricerId, vector);
        vector.startTime = 2;
        vector.baseTime = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.addPricingVector(pricerId, vector);
        vector.baseTime = 1;
        vector.priceFixDuration = 0;
        vm.expectRevert(InvalidAmountError.selector);
        app.addPricingVector(pricerId, vector);

        vector.priceFixDuration = 1 days;
        for (uint64 startTime = 2; startTime <= 4; ++startTime) {
            vector.startTime = startTime;
            app.addPricingVector(pricerId, vector);
        }
        vm.warp(3);
        vector.startTime = 6;
        app.addPricingVector(pricerId, vector);
        assertEq(app.getPricer(pricerId).vectorCount, 4);
        assertEq(app.getPricingVector(pricerId, 0).startTime, 2);

        vm.warp(7);
        vector.startTime = 7;
        app.addPricingVector(pricerId, vector);
        assertEq(app.getPricer(pricerId).vectorCount, 2);
        assertEq(app.getPricingVector(pricerId, 0).startTime, 6);
        assertEq(app.getPricingVector(pricerId, 1).startTime, 7);

        vector.startTime = 6;
        vm.expectRevert(abi.encodeWithSelector(VectorStartTimeInPastError.selector, uint64(6), uint64(7)));
        app.addPricingVector(pricerId, vector);
    }

    function test_MarketStatsReportsNegativeNavAdjustment() public {
        app.addPricingVector(
            pricerId,
            PricingVector({startTime: 2, baseTime: 2, basePrice: 500_000_000, apr: 0, priceFixDuration: 1 days})
        );
        vm.warp(2);
        assertEq(app.marketStats(address(managedToken)).navAdjustment, -500_000_000);
    }

    function test_DisabledComponentsAndKillSwitchStopExecution() public {
        uint256 initialAmountOut = app.previewExecution(permissionedOfferId, 1e6).amountOut;
        assertGt(initialAmountOut, 0);

        app.setPricerEnabled(pricerId, false);
        assertFalse(app.getPricer(pricerId).enabled);
        vm.expectRevert(NoChangeError.selector);
        app.setPricerEnabled(pricerId, false);
        vm.expectRevert(abi.encodeWithSelector(PricerDisabledError.selector, pricerId));
        app.previewExecution(permissionedOfferId, 1e6);
        app.setPricerEnabled(pricerId, true);
        assertTrue(app.getPricer(pricerId).enabled);
        assertEq(app.previewExecution(permissionedOfferId, 1e6).amountOut, initialAmountOut);

        app.setQuoterEnabled(navQuoterId, false);
        assertFalse(app.getQuoter(navQuoterId).enabled);
        vm.expectRevert(NoChangeError.selector);
        app.setQuoterEnabled(navQuoterId, false);
        vm.expectRevert(abi.encodeWithSelector(QuoterDisabledError.selector, navQuoterId));
        app.previewExecution(permissionedOfferId, 1e6);
        app.setQuoterEnabled(navQuoterId, true);
        assertTrue(app.getQuoter(navQuoterId).enabled);
        assertEq(app.previewExecution(permissionedOfferId, 1e6).amountOut, initialAmountOut);

        app.setOfferConfigEnabled(permissionedOfferId, false);
        assertFalse(app.getOfferConfig(permissionedOfferId).enabled);
        vm.expectRevert(NoChangeError.selector);
        app.setOfferConfigEnabled(permissionedOfferId, false);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigDisabledError.selector, permissionedOfferId));
        app.previewExecution(permissionedOfferId, 1e6);
        app.setOfferConfigEnabled(permissionedOfferId, true);
        assertTrue(app.getOfferConfig(permissionedOfferId).enabled);
        assertEq(app.previewExecution(permissionedOfferId, 1e6).amountOut, initialAmountOut);

        app.setKillSwitch(true);
        vm.expectRevert(KilledError.selector);
        app.previewExecution(permissionedOfferId, 1e6);
    }

    function test_AdminCanOnlyEnableKillSwitch() public {
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.ADMIN_ROLE())
        );
        vm.prank(user);
        app.setKillSwitch(true);

        vm.prank(admin);
        app.setKillSwitch(true);
        (bool isKilled,,) = app.appConfig();
        assertTrue(isKilled);

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(admin);
        app.setKillSwitch(false);

        app.setKillSwitch(false);
        (isKilled,,) = app.appConfig();
        assertFalse(isKilled);
    }

    function test_ConfigOperationsAreRoleProtected() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(user);
        app.createQuoter(QuoterKind.Nav, 99);

        bytes32 propAmmId = app.createQuoter(QuoterKind.PropAmm, 99);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, user, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(user);
        app.configurePropAmm(propAmmId, address(usd), address(managedToken), _basePropAmmTestConfig());

        vm.expectRevert(
            abi.encodeWithSelector(
                IAccessControl.AccessControlUnauthorizedAccount.selector, admin, app.DEFAULT_ADMIN_ROLE()
            )
        );
        vm.prank(admin);
        app.createConfigurableVault(ConfigurableVaultKind.Fee, 99, admin, 0);
    }
}
