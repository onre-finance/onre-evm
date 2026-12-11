// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReTypes.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {IManagedToken} from "../src/IManagedToken.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

contract OnReOfferTest is OnReAppTestBase {
    function test_OfferIdentityIncludesDirectedPairAndFlow() public view {
        assertEq(
            permissionedOfferId,
            OnReIds._offerConfigId(address(usd), address(managedToken), uint64(uint8(OfferFlow.Permissioned)))
        );
        assertEq(
            permissionlessOfferId,
            OnReIds._offerConfigId(address(usd), address(managedToken), uint64(uint8(OfferFlow.Permissionless)))
        );
        assertEq(
            workerOfferId, OnReIds._offerConfigId(address(managedToken), address(usd), uint64(uint8(OfferFlow.Worker)))
        );
        assertTrue(permissionedOfferId != permissionlessOfferId);

        OfferConfig memory permissioned = app.getOfferConfig(permissionedOfferId);
        OfferConfig memory workerConfig = app.getOfferConfig(workerOfferId);
        assertEq(uint8(permissioned.direction), uint8(OfferDirection.AssetToManaged));
        assertEq(uint8(workerConfig.direction), uint8(OfferDirection.ManagedToAsset));
        assertEq(permissioned.tokenInDecimals, 6);
        assertEq(permissioned.tokenOutDecimals, 9);
        assertEq(workerConfig.tokenInDecimals, 9);
        assertEq(workerConfig.tokenOutDecimals, 6);
    }

    function test_OfferReferencesAcceptEitherNavQuoterForAnyAccess() public {
        app.updateOfferConfigReferences(
            permissionedOfferId,
            navPermissionlessQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0),
            liquidityVaultId,
            bytes32(0)
        );
        assertEq(app.getOfferConfig(permissionedOfferId).quoterId, navPermissionlessQuoterId);

        app.updateOfferConfigReferences(
            permissionlessOfferId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        assertEq(app.getOfferConfig(permissionlessOfferId).quoterId, navQuoterId);
    }

    function test_TakeOfferPermissionedRequiresApprovalAndRoutesInputFee() public {
        uint256 inputAmount = 100e6;
        _fundAndApproveUsd(user, inputAmount);

        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: 1 days});
        bytes memory signature = _signApproval(approval);

        vm.prank(user);
        uint256 amountOut =
            app.takeOffer(_permissionedTakeOfferParams(permissionedOfferId, inputAmount, approval, signature));

        assertEq(amountOut, 99e9);
        assertEq(managedToken.balanceOf(user), 99e9);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 1e6);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 99e6);
        assertEq(usd.balanceOf(address(app)), inputAmount);
        assertEq(managedToken.totalSupply(), amountOut);

        _fundAndApproveUsd(user, inputAmount);
        TakeOfferParams memory missingSignature =
            _permissionedTakeOfferParams(permissionedOfferId, inputAmount, approval, "");
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(missingSignature);
    }

    function test_TakeOfferPermissionlessUsesConfiguredQuoterWithoutApproval() public {
        uint256 inputAmount = 50e6;
        _fundAndApproveUsd(user, inputAmount);
        vm.prank(user);
        uint256 amountOut = app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));

        assertEq(amountOut, 49_500_000_000);
        assertEq(managedToken.balanceOf(user), amountOut);
        assertEq(usd.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(managedToken.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(usd.allowance(permissionlessSettlementAccount, address(app)), type(uint256).max);
        assertEq(managedToken.allowance(permissionlessSettlementAccount, address(app)), type(uint256).max);

        ExecutionAccounting memory preview = app.previewExecution(permissionlessOfferId, inputAmount);
        assertEq(preview.price, 1e9);
        assertEq(preview.amountOut, amountOut);

        TakeOfferParams memory unexpectedApproval = _takeOfferParams(permissionlessOfferId, 1);
        unexpectedApproval.approval = ApprovalMessage({user: user, expiry: 1 days});
        unexpectedApproval.signature = hex"01";
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(unexpectedApproval);
    }

    function test_TakeOfferPermissionlessRequiresSettlementInputAllowance() public {
        uint256 inputAmount = 50e6;
        vm.prank(permissionlessSettlementAccount);
        usd.approve(address(app), 0);
        _fundAndApproveUsd(user, inputAmount);

        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(app), 0, inputAmount)
        );
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));

        assertEq(usd.balanceOf(user), inputAmount);
        assertEq(usd.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(usd.balanceOf(address(app)), 0);
        assertEq(managedToken.totalSupply(), 0);
    }

    function test_TakeOfferPermissionlessRequiresConfiguredSettlementAccount() public {
        bytes32 permissionlessSettlementAccountSlot = bytes32(uint256(APP_STORAGE_LOCATION) + 13);
        vm.store(address(app), permissionlessSettlementAccountSlot, bytes32(0));
        assertEq(app.permissionlessSettlementAccount(), address(0));

        uint256 inputAmount = 50e6;
        _fundAndApproveUsd(user, inputAmount);

        vm.expectRevert(PermissionlessSettlementAccountNotSetError.selector);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));

        assertEq(usd.balanceOf(user), inputAmount);
        assertEq(usd.balanceOf(address(app)), 0);
        assertEq(managedToken.totalSupply(), 0);
    }

    function test_TakeOfferPermissionlessRequiresSettlementOutputAllowance() public {
        uint256 inputAmount = 50e6;
        vm.prank(permissionlessSettlementAccount);
        managedToken.approve(address(app), 0);
        _fundAndApproveUsd(user, inputAmount);

        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(app), 0, 49_500_000_000)
        );
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));

        assertEq(usd.balanceOf(user), inputAmount);
        assertEq(usd.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(usd.balanceOf(address(app)), 0);
        assertEq(managedToken.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(managedToken.totalSupply(), 0);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 0);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 0);
    }

    function test_TakeOfferPermissionlessRejectsSettlementAccountAsUser() public {
        uint256 inputAmount = 50e6;
        usd.mint(permissionlessSettlementAccount, inputAmount);

        vm.expectRevert(
            abi.encodeWithSelector(
                InvalidPermissionlessSettlementAccountError.selector, permissionlessSettlementAccount
            )
        );
        vm.prank(permissionlessSettlementAccount);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));
    }

    function test_TakeOfferAssetToManagedRequiresDiamondMintAuthority() public {
        managedToken.revokeMintRole(address(app));
        uint256 inputAmount = 50e6;
        _fundAndApproveUsd(user, inputAmount);

        vm.expectRevert(abi.encodeWithSelector(IManagedToken.SenderNotMinterError.selector, address(app)));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, inputAmount));

        assertEq(managedToken.totalSupply(), 0);
        assertEq(usd.balanceOf(user), inputAmount);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 0);
        assertEq(app.configurableVaultBalance(proceedsVaultId, address(usd)), 0);
    }

    function test_TakeOfferPermissionedReverseBurnsInputAndPaysFromLiquidity() public {
        bytes32 reversePermissioned = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissioned, navQuoterId, feeConfigId, liquidityVaultId
        );
        _depositLiquidity(200e6);
        managedToken.mint(user, 100e9);
        vm.prank(user);
        managedToken.approve(address(app), 100e9);

        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: 1 days});
        vm.prank(user);
        uint256 amountOut =
            app.takeOffer(_permissionedTakeOfferParams(reversePermissioned, 100e9, approval, _signApproval(approval)));

        assertEq(amountOut, 99e6);
        assertEq(usd.balanceOf(user), 99e6);
        assertEq(managedToken.totalSupply(), 1e9);
        assertEq(app.configurableVaultBalance(feeVaultId, address(managedToken)), 1e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 101e6);
    }

    function test_TakeOfferPermissionlessReverseRoutesBothLegsThroughSettlementAccount() public {
        bytes32 reversePermissionless = _makeOffer(
            address(managedToken),
            address(usd),
            OfferFlow.Permissionless,
            navPermissionlessQuoterId,
            feeConfigId,
            liquidityVaultId
        );
        _depositLiquidity(200e6);
        managedToken.mint(user, 100e9);
        vm.prank(user);
        managedToken.approve(address(app), 100e9);

        vm.prank(user);
        uint256 amountOut = app.takeOffer(_takeOfferParams(reversePermissionless, 100e9));

        assertEq(amountOut, 99e6);
        assertEq(usd.balanceOf(user), amountOut);
        assertEq(managedToken.totalSupply(), 1e9);
        assertEq(managedToken.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(usd.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(app.configurableVaultBalance(feeVaultId, address(managedToken)), 1e9);
        assertEq(app.configurableVaultBalance(liquidityVaultId, address(usd)), 101e6);
    }

    function test_OfferAndComponentNoChangeDuplicateAndLiquidityGuards() public {
        vm.expectRevert(abi.encodeWithSelector(OfferConfigAlreadyExistsError.selector, permissionedOfferId));
        _makeOffer(
            address(usd), address(managedToken), OfferFlow.Permissioned, navQuoterId, feeConfigId, liquidityVaultId
        );

        vm.expectRevert(NoChangeError.selector);
        app.updateOfferConfigReferences(
            permissionedOfferId, navQuoterId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );

        vm.expectRevert(NoChangeError.selector);
        app.setOfferConfigEnabled(permissionedOfferId, true);
        vm.expectRevert(NoChangeError.selector);
        app.setPricerEnabled(pricerId, true);
        vm.expectRevert(NoChangeError.selector);
        app.setQuoterEnabled(navQuoterId, true);
        vm.expectRevert(NoChangeError.selector);
        app.setFeeConfigEnabled(feeConfigId, true);

        vm.expectRevert(
            abi.encodeWithSelector(
                LiquidityVaultRequiredError.selector,
                OnReIds._offerConfigId(address(managedToken), address(usd), uint64(uint8(OfferFlow.Permissionless)))
            )
        );
        _makeOffer(
            address(managedToken),
            address(usd),
            OfferFlow.Permissionless,
            navPermissionlessQuoterId,
            feeConfigId,
            bytes32(0)
        );
    }

    function test_OfferCreationAndReferenceValidationBranches() public {
        MockUsd alternativeUsd = new MockUsd();

        vm.expectRevert(ZeroAddressError.selector);
        _makeOffer(
            address(0), address(managedToken), OfferFlow.Permissioned, navQuoterId, feeConfigId, liquidityVaultId
        );
        vm.expectRevert(ZeroAddressError.selector);
        _makeOffer(
            address(alternativeUsd), address(0), OfferFlow.Permissioned, navQuoterId, feeConfigId, liquidityVaultId
        );
        vm.expectRevert(InvalidTokenError.selector);
        _makeOffer(
            address(alternativeUsd),
            address(alternativeUsd),
            OfferFlow.Permissioned,
            navQuoterId,
            feeConfigId,
            liquidityVaultId
        );

        MockHighDecimals highDecimals = new MockHighDecimals();
        vm.expectRevert(InvalidDecimalsError.selector);
        _makeOffer(
            address(highDecimals),
            address(managedToken),
            OfferFlow.Permissioned,
            navQuoterId,
            feeConfigId,
            liquidityVaultId
        );
        vm.expectRevert(InvalidDecimalsError.selector);
        _makeOffer(
            address(managedToken),
            address(highDecimals),
            OfferFlow.Permissioned,
            navQuoterId,
            feeConfigId,
            liquidityVaultId
        );

        bytes32 missing = keccak256("missingReference");
        vm.expectRevert(abi.encodeWithSelector(QuoterNotFoundError.selector, missing));
        _makeOffer(
            address(alternativeUsd),
            address(managedToken),
            OfferFlow.Permissioned,
            missing,
            feeConfigId,
            liquidityVaultId
        );
        vm.expectRevert(abi.encodeWithSelector(FeeConfigNotFoundError.selector, missing));
        _makeOffer(
            address(alternativeUsd),
            address(managedToken),
            OfferFlow.Permissioned,
            navQuoterId,
            missing,
            liquidityVaultId
        );
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, missing));
        _makeOffer(
            address(alternativeUsd), address(managedToken), OfferFlow.Permissioned, navQuoterId, feeConfigId, missing
        );

        vm.expectRevert(abi.encodeWithSelector(QuoterAlreadyExistsError.selector, navQuoterId));
        app.createQuoter(QuoterKind.Nav, 0);
        vm.expectRevert(abi.encodeWithSelector(FeeConfigAlreadyExistsError.selector, feeConfigId));
        app.createFeeConfig(0, 100, 0, feeVaultId);
    }

    function test_ApprovalBranchesAndInsufficientLiquidity() public {
        uint256 inputAmount = 1e6;
        _fundAndApproveUsd(user, inputAmount);

        ApprovalMessage memory wrongUser = ApprovalMessage({user: makeAddr("approvalOther"), expiry: 1 days});
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(
            _permissionedTakeOfferParams(permissionedOfferId, inputAmount, wrongUser, _signApproval(wrongUser))
        );

        ApprovalMessage memory expired = ApprovalMessage({user: user, expiry: 0});
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(_permissionedTakeOfferParams(permissionedOfferId, inputAmount, expired, _signApproval(expired)));

        uint256 secondApproverKey = 0xB0B;
        address secondApprover = vm.addr(secondApproverKey);
        app.addApprover(secondApprover);
        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: 1 days});
        vm.prank(user);
        app.takeOffer(
            _permissionedTakeOfferParams(
                permissionedOfferId, inputAmount, approval, _signApprovalWithKey(approval, secondApproverKey)
            )
        );

        TakeOfferParams memory expiryOnly = _takeOfferParams(permissionlessOfferId, 1);
        expiryOnly.approval.expiry = 1;
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(expiryOnly);

        TakeOfferParams memory signatureOnly = _takeOfferParams(permissionlessOfferId, 1);
        signatureOnly.signature = hex"01";
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(signatureOnly);

        bytes32 reversePermissionless = _makeOffer(
            address(managedToken),
            address(usd),
            OfferFlow.Permissionless,
            navPermissionlessQuoterId,
            feeConfigId,
            liquidityVaultId
        );
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        managedToken.mint(user, 1e9);
        vm.prank(user);
        managedToken.approve(address(app), 1e9);
        vm.expectRevert(
            abi.encodeWithSelector(InsufficientLiquidityError.selector, liquidityVaultId, address(usd), 0, 1e6)
        );
        vm.prank(user);
        app.takeOffer(_takeOfferParams(reversePermissionless, 1e9));
    }

    function testFuzz_NavPreviewMatchesDecimalScaling(uint96 rawInput) public view {
        uint256 inputAmount = bound(uint256(rawInput), 2, 1_000_000e6);
        ExecutionAccounting memory preview = app.previewExecution(permissionlessOfferId, inputAmount);
        assertEq(preview.grossInputAmount, inputAmount);
        assertEq(preview.amountOut, preview.netInputAmount * 1_000);
    }
}
