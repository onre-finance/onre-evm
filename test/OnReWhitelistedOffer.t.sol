// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Vm} from "forge-std/Vm.sol";
import "../src/types/OnReAppErrors.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {LibOnReRoles} from "../src/libraries/LibOnReRoles.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice Whitelisted offers trade only for the accounts the boss has listed on that offer,
/// as on Solana. The listed account is the `takeOffer` caller.
contract OnReWhitelistedOfferTest is OnReAppTestBase {
    /// @dev `offerConfigs` is the seventh member of `LibOnReStorage.AppStorage`.
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;
    /// @dev `managedTokenDeployedByDiamond`, the last member before the whitelist.
    uint256 private constant MANAGED_TOKEN_DEPLOYED_MEMBER_INDEX = 16;
    /// @dev `offerWhitelists`, appended after every existing member.
    uint256 private constant OFFER_WHITELISTS_MEMBER_INDEX = 17;

    bytes32 private constant OFFER_EXECUTED_TOPIC = 0xe97aa63f080aafac8f3fec798a034ae24510afd7ee9d260de1ba87a74b488a63;

    uint64 private constant BUY_INSTANCE = 9;
    uint64 private constant SELL_INSTANCE = 10;

    address private stranger = makeAddr("stranger");

    bytes32 private buyOfferId;
    bytes32 private sellOfferId;

    function setUp() public override {
        super.setUp();
        buyOfferId = _makeWhitelisted(address(usd), address(managedToken), BUY_INSTANCE);
        sellOfferId = _makeWhitelisted(address(managedToken), address(usd), SELL_INSTANCE);
    }

    // --- Creation ---

    function test_CreationStoresWhitelistedInstantAndReportsAccessInTheCreatedEvent() public {
        bytes32 offerId = OnReIds._offerConfigId(address(usd), address(managedToken), 11);

        vm.expectEmit(address(app));
        emit OfferConfigCreated(
            offerId,
            address(usd),
            address(managedToken),
            OfferAccess.Whitelisted,
            OfferDirection.AssetToManaged,
            navQuoterId,
            feeConfigId,
            proceedsVaultId,
            bytes32(0)
        );
        vm.expectEmit(address(app));
        emit OfferConfigModeSet(offerId, 11, OfferAccess.Whitelisted, OfferExecution.Instant);
        vm.expectEmit(address(app));
        emit OfferDestinationVaultSet(offerId, bytes32(0), liquidityVaultId);
        assertEq(_makeWhitelisted(address(usd), address(managedToken), 11), offerId);

        OfferConfig memory offer = app.getOfferConfig(offerId);
        assertEq(uint8(offer.access), uint8(OfferAccess.Whitelisted));
        assertEq(uint8(offer.execution), uint8(OfferExecution.Instant));
        assertEq(offer.instanceId, 11);
        assertEq(uint8(OfferAccess.Whitelisted), 2);
    }

    function test_RevertWhen_WhitelistedOfferUsesWorkerExecution() public {
        bytes32 offerId = OnReIds._offerConfigId(address(managedToken), address(usd), 11);
        vm.expectRevert(abi.encodeWithSelector(UnsupportedOfferExecutionError.selector, offerId));
        _make(address(managedToken), address(usd), 11, OfferAccess.Whitelisted, OfferExecution.Worker);

        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, offerId));
        app.getOfferConfig(offerId);
        // The same instance is free for the supported mode.
        assertEq(
            _make(address(managedToken), address(usd), 11, OfferAccess.Whitelisted, OfferExecution.Instant), offerId
        );
    }

    // --- Managing the whitelist ---

    function test_BossAddsAndRemovesEntriesWithEvents() public {
        assertFalse(app.isWhitelisted(buyOfferId, user));

        vm.expectEmit(address(app));
        emit OfferWhitelistEntryAdded(buyOfferId, user);
        app.addToWhitelist(buyOfferId, user);
        assertTrue(app.isWhitelisted(buyOfferId, user));

        vm.expectEmit(address(app));
        emit OfferWhitelistEntryRemoved(buyOfferId, user);
        app.removeFromWhitelist(buyOfferId, user);
        assertFalse(app.isWhitelisted(buyOfferId, user));

        // An entry can be added again after removal.
        app.addToWhitelist(buyOfferId, user);
        assertTrue(app.isWhitelisted(buyOfferId, user));
    }

    function test_RevertWhen_EntryAlreadyExistsOrIsMissing() public {
        app.addToWhitelist(buyOfferId, user);
        vm.expectRevert(abi.encodeWithSelector(WhitelistEntryAlreadyExistsError.selector, buyOfferId, user));
        app.addToWhitelist(buyOfferId, user);

        vm.expectRevert(abi.encodeWithSelector(WhitelistEntryNotFoundError.selector, buyOfferId, stranger));
        app.removeFromWhitelist(buyOfferId, stranger);
    }

    function test_RevertWhen_WhitelistingTheZeroAddress() public {
        vm.expectRevert(ZeroAddressError.selector);
        app.addToWhitelist(buyOfferId, address(0));
        vm.expectRevert(abi.encodeWithSelector(WhitelistEntryNotFoundError.selector, buyOfferId, address(0)));
        app.removeFromWhitelist(buyOfferId, address(0));
    }

    function test_RevertWhen_OfferIsNotWhitelisted() public {
        bytes32[3] memory others = [permissionedOfferId, permissionlessOfferId, workerOfferId];
        for (uint256 i; i < others.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(OfferNotWhitelistedError.selector, others[i]));
            app.addToWhitelist(others[i], user);
            vm.expectRevert(abi.encodeWithSelector(OfferNotWhitelistedError.selector, others[i]));
            app.removeFromWhitelist(others[i], user);
            assertFalse(app.isWhitelisted(others[i], user));
        }
    }

    function test_RevertWhen_OfferDoesNotExist() public {
        bytes32 missing = keccak256("missing offer");
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missing));
        app.addToWhitelist(missing, user);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missing));
        app.removeFromWhitelist(missing, user);
        assertFalse(app.isWhitelisted(missing, user));
    }

    function test_RevertWhen_CallerIsNotBoss() public {
        app.addToWhitelist(buyOfferId, user);
        address[3] memory callers = [user, admin, worker];
        for (uint256 i; i < callers.length; ++i) {
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector,
                    callers[i],
                    LibOnReRoles.DEFAULT_ADMIN_ROLE
                )
            );
            vm.prank(callers[i]);
            app.addToWhitelist(buyOfferId, stranger);
            vm.expectRevert(
                abi.encodeWithSelector(
                    IAccessControl.AccessControlUnauthorizedAccount.selector,
                    callers[i],
                    LibOnReRoles.DEFAULT_ADMIN_ROLE
                )
            );
            vm.prank(callers[i]);
            app.removeFromWhitelist(buyOfferId, user);
        }
        assertTrue(app.isWhitelisted(buyOfferId, user));
        assertFalse(app.isWhitelisted(buyOfferId, stranger));
    }

    // --- Trading ---

    function test_ListedCallerBuysWithoutApprovalAndSettlesDirectly() public {
        app.addToWhitelist(buyOfferId, user);
        // Without its allowances the settlement account could not carry the trade: it settles directly.
        _revokeSettlementAllowances();
        _fundAndApproveUsd(user, 100e6);

        vm.recordLogs();
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(buyOfferId, 100e6)), 99e9);

        assertEq(usd.balanceOf(user), 0);
        assertEq(managedToken.balanceOf(user), 99e9);
        assertEq(managedToken.balanceOf(permissionlessSettlementAccount), 0);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 1e6);
        _assertExecutedFlow(buyOfferId, user, OfferAccess.Whitelisted);
    }

    function test_ListedCallerSellsWithoutApproval() public {
        app.addToWhitelist(sellOfferId, user);
        _revokeSettlementAllowances();
        _depositLiquidity(1_000e6);
        managedToken.mint(user, 100e9);

        vm.startPrank(user);
        managedToken.approve(address(app), 100e9);
        assertEq(app.takeOffer(_takeOfferParams(sellOfferId, 100e9)), 99e6);
        vm.stopPrank();
        assertEq(usd.balanceOf(user), 99e6);
        assertEq(managedToken.balanceOf(user), 0);
    }

    function test_RevertWhen_CallerIsNotListed() public {
        app.addToWhitelist(buyOfferId, user);
        _fundAndApproveUsd(stranger, 100e6);

        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, stranger));
        vm.prank(stranger);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
        assertEq(usd.balanceOf(stranger), 100e6);
    }

    function test_RevertWhen_ApprovalIsSuppliedOnAWhitelistedOffer() public {
        _fundAndApproveUsd(user, 100e6);
        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: uint64(block.timestamp + 1 hours)});
        bytes memory signature = _signApproval(approval);
        TakeOfferParams memory approved = _permissionedTakeOfferParams(buyOfferId, 100e6, approval, signature);

        // A valid approval does not open a whitelisted offer.
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, user));
        vm.prank(user);
        app.takeOffer(approved);

        // A listed caller must not send one either, nor any part of one.
        app.addToWhitelist(buyOfferId, user);
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(approved);
        TakeOfferParams memory signatureOnly = _takeOfferParams(buyOfferId, 100e6);
        signatureOnly.signature = signature;
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(signatureOnly);
        TakeOfferParams memory messageOnly = _takeOfferParams(buyOfferId, 100e6);
        messageOnly.approval = approval;
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(messageOnly);

        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(buyOfferId, 100e6)), 99e9);
    }

    function test_RemovedCallerCanNoLongerTrade() public {
        app.addToWhitelist(buyOfferId, user);
        _fundAndApproveUsd(user, 200e6);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));

        app.removeFromWhitelist(buyOfferId, user);
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, user));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, user));
        vm.prank(user);
        app.previewExecution(buyOfferId, 100e6);
    }

    function test_EntriesDoNotCarryBetweenOffers() public {
        bytes32 twinOfferId = _makeWhitelisted(address(usd), address(managedToken), 11);
        app.addToWhitelist(buyOfferId, user);
        app.addToWhitelist(twinOfferId, stranger);

        assertTrue(app.isWhitelisted(buyOfferId, user));
        assertFalse(app.isWhitelisted(twinOfferId, user));
        assertFalse(app.isWhitelisted(sellOfferId, user));
        assertFalse(app.isWhitelisted(buyOfferId, stranger));

        // The user's entry for one offer does not open its twin on the same pair, nor the reverse route.
        _fundAndApproveUsd(user, 100e6);
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, twinOfferId, user));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(twinOfferId, 100e6));
        managedToken.mint(user, 100e9);
        vm.startPrank(user);
        managedToken.approve(address(app), 100e9);
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, sellOfferId, user));
        app.takeOffer(_takeOfferParams(sellOfferId, 100e9));
        vm.stopPrank();

        // Another account's entry on this offer does not open it either.
        _fundAndApproveUsd(stranger, 100e6);
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, stranger));
        vm.prank(stranger);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
    }

    function test_ListedRouterContractTradesForItsUsers() public {
        WhitelistRouter router = new WhitelistRouter(app);
        _fundAndApproveUsd(user, 200e6);
        vm.prank(user);
        usd.approve(address(router), 200e6);

        // Listing the end user does not open the offer to a router acting for it.
        app.addToWhitelist(buyOfferId, user);
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, address(router)));
        vm.prank(user);
        router.buy(buyOfferId, IERC20(address(usd)), IERC20(address(managedToken)), 100e6);
        app.removeFromWhitelist(buyOfferId, user);

        app.addToWhitelist(buyOfferId, address(router));
        vm.recordLogs();
        vm.prank(user);
        assertEq(router.buy(buyOfferId, IERC20(address(usd)), IERC20(address(managedToken)), 100e6), 99e9);
        assertEq(managedToken.balanceOf(user), 99e9);
        assertEq(managedToken.balanceOf(address(router)), 0);
        _assertExecutedFlow(buyOfferId, address(router), OfferAccess.Whitelisted);

        // The router's entry does not open the offer to its users calling directly.
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, user));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
    }

    /// @dev Solana's whitelisted trade "charges only the base fee": the offer's own fee config, the
    /// same fee and output as an approval-gated twin. Fees never depend on access here either.
    function test_ChargesTheSameFeeAndOutputAsAPermissionedTwin() public {
        app.addToWhitelist(buyOfferId, user);
        _fundAndApproveUsd(user, 200e6);
        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: uint64(block.timestamp + 1 hours)});

        ExecutionAccounting memory permissionedPreview = app.previewExecution(permissionedOfferId, 100e6);
        vm.prank(user);
        ExecutionAccounting memory whitelistedPreview = app.previewExecution(buyOfferId, 100e6);
        assertEq(keccak256(abi.encode(whitelistedPreview)), keccak256(abi.encode(permissionedPreview)));
        assertEq(whitelistedPreview.feeAmount, 1e6);

        vm.startPrank(user);
        uint256 permissionedOut =
            app.takeOffer(_permissionedTakeOfferParams(permissionedOfferId, 100e6, approval, _signApproval(approval)));
        uint256 whitelistedOut = app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
        vm.stopPrank();
        assertEq(whitelistedOut, permissionedOut);
        assertEq(app.configurableVaultBalance(feeVaultId, address(usd)), 2e6);
    }

    function test_PreviewIsLimitedToListedCallers() public {
        vm.expectRevert(abi.encodeWithSelector(NotWhitelistedError.selector, buyOfferId, stranger));
        vm.prank(stranger);
        app.previewExecution(buyOfferId, 100e6);

        app.addToWhitelist(buyOfferId, stranger);
        vm.prank(stranger);
        assertEq(app.previewExecution(buyOfferId, 100e6).amountOut, 99e9);
        // Other access modes still preview for anyone.
        vm.prank(user);
        assertEq(app.previewExecution(permissionedOfferId, 100e6).amountOut, 99e9);
    }

    function test_WorkerPathsRejectWhitelistedOffers() public {
        app.addToWhitelist(sellOfferId, user);
        managedToken.mint(user, 100e9);
        ApprovalMessage memory approval = ApprovalMessage({user: user, expiry: uint64(block.timestamp + 1 hours)});
        bytes memory signature = _signApproval(approval);

        vm.startPrank(user);
        managedToken.approve(address(app), 100e9);
        vm.expectRevert(InvalidFlowQuoterError.selector);
        app.createFulfillmentRequest(sellOfferId, 1, 100e9);
        vm.expectRevert(InvalidFlowQuoterError.selector);
        app.createFulfillmentRequestWithApproval(sellOfferId, 1, 100e9, approval, signature);
        vm.stopPrank();
        assertEq(managedToken.balanceOf(user), 100e9);
    }

    function test_DisabledOrKilledWhitelistedOfferStaysClosedToListedCallers() public {
        app.addToWhitelist(buyOfferId, user);
        _fundAndApproveUsd(user, 100e6);

        app.setOfferConfigEnabled(buyOfferId, false);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigDisabledError.selector, buyOfferId));
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
        app.setOfferConfigEnabled(buyOfferId, true);

        app.setKillSwitch(true);
        vm.expectRevert(KilledError.selector);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(buyOfferId, 100e6));
    }

    function test_ExistingAccessModesAreUnchanged() public {
        // Whitelisting on one offer grants nothing on the others, which keep their own rules.
        app.addToWhitelist(buyOfferId, user);
        _fundAndApproveUsd(user, 200e6);
        vm.expectRevert(InvalidApprovalError.selector);
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionedOfferId, 100e6));

        vm.recordLogs();
        vm.prank(user);
        assertEq(app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6)), 99e9);
        _assertExecutedFlow(permissionlessOfferId, user, OfferAccess.Permissionless);
    }

    // --- Storage ---

    function test_WhitelistIsAppendedAfterEveryExistingMember() public {
        uint256 base = uint256(APP_STORAGE_LOCATION);
        // The member before it is where it was: the Diamond-deployed managed token is recorded there.
        assertEq(
            vm.load(
                address(app), keccak256(abi.encode(address(managedToken), base + MANAGED_TOKEN_DEPLOYED_MEMBER_INDEX))
            ),
            bytes32(uint256(1))
        );
        bytes32 entrySlot =
            keccak256(abi.encode(user, keccak256(abi.encode(buyOfferId, base + OFFER_WHITELISTS_MEMBER_INDEX))));
        assertEq(vm.load(address(app), entrySlot), bytes32(0));
        app.addToWhitelist(buyOfferId, user);
        assertEq(vm.load(address(app), entrySlot), bytes32(uint256(1)));
        app.removeFromWhitelist(buyOfferId, user);
        assertEq(vm.load(address(app), entrySlot), bytes32(0));
    }

    function test_WhitelistedOfferUsesTheExistingOfferSlotLayout() public view {
        bytes32 slot0 = vm.load(
            address(app), keccak256(abi.encode(buyOfferId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX))
        );
        // tokenIn, access (2), direction, instanceId, execution (Instant).
        assertEq(
            slot0,
            bytes32(
                uint256(uint160(address(usd))) | uint256(uint8(OfferAccess.Whitelisted)) << 160
                    | uint256(uint8(OfferDirection.AssetToManaged)) << 168 | uint256(BUY_INSTANCE) << 176
                    | uint256(uint8(OfferExecution.Instant)) << 240
            )
        );
    }

    // --- Helpers ---

    function _makeWhitelisted(address tokenIn, address tokenOut, uint64 instanceId) private returns (bytes32) {
        return _make(tokenIn, tokenOut, instanceId, OfferAccess.Whitelisted, OfferExecution.Instant);
    }

    function _make(address tokenIn, address tokenOut, uint64 instanceId, OfferAccess access, OfferExecution execution)
        private
        returns (bytes32)
    {
        return app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                instanceId: instanceId,
                access: access,
                execution: execution,
                quoterId: navQuoterId,
                feeConfigId: feeConfigId,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: _isRegisteredManagedToken(tokenIn) ? liquidityVaultId : bytes32(0),
                destinationVaultId: _isRegisteredManagedToken(tokenIn) ? bytes32(0) : liquidityVaultId,
                pricerId: bytes32(0)
            })
        );
    }

    function _revokeSettlementAllowances() private {
        vm.startPrank(permissionlessSettlementAccount);
        usd.approve(address(app), 0);
        managedToken.approve(address(app), 0);
        vm.stopPrank();
    }

    function _assertExecutedFlow(bytes32 offerId, address trader, OfferAccess access) private view {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != OFFER_EXECUTED_TOPIC) continue;
            found = true;
            assertEq(logs[i].topics[1], offerId);
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(trader))));
            assertEq(logs[i].topics[3], bytes32(uint256(uint8(access))));
        }
        assertTrue(found);
    }
}

/// @dev Stand-in for an aggregator router: it is the `takeOffer` caller and trades for its users.
contract WhitelistRouter {
    IDiamondProxy private immutable app;

    constructor(IDiamondProxy app_) {
        app = app_;
    }

    function buy(bytes32 offerId, IERC20 tokenIn, IERC20 tokenOut, uint256 amount) external returns (uint256 out) {
        require(tokenIn.transferFrom(msg.sender, address(this), amount), "transfer in");
        require(tokenIn.approve(address(app), amount), "approve");
        TakeOfferParams memory params;
        params.offerConfigId = offerId;
        params.grossInputAmount = amount;
        params.deadline = uint64(block.timestamp);
        out = app.takeOffer(params);
        require(tokenOut.transfer(msg.sender, out), "transfer out");
    }
}
