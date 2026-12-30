// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Vm} from "forge-std/Vm.sol";
import {DiamondCutFacet} from "../../src/diamond/contracts/facets/DiamondCutFacet.sol";
import {IDiamondCut} from "../../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {IDiamondLoupe} from "../../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import {IDiamondProxy} from "../../src/generated/IDiamondProxy.sol";
import {LibDiamondHelper} from "../../src/generated/LibDiamondHelper.sol";
import {IManagedToken} from "../../src/IManagedToken.sol";
import {
    ConfigurableVaultKind,
    ExecutionAccounting,
    MakeOfferConfigParams,
    OfferAccess,
    OfferConfig,
    OfferDirection,
    OfferExecution,
    QuoterKind,
    TakeOfferParams
} from "../../src/types/OnReTypes.sol";
import {OnReIds} from "../../src/libraries/OnReIds.sol";
import {OnReMath} from "../../src/libraries/OnReMath.sol";
import {UpgraderRoleManagedSeparatelyError} from "../../src/types/OnReAppErrors.sol";
import {EnvironmentScript} from "../../script/base/EnvironmentScript.sol";
import {PrepareUpgraderMigrationCutHarness} from "../OnReUpgraderMigration.t.sol";
import {ForkRoleHolders} from "./ForkRoleHolders.sol";

/// @notice Rehearses the offer identity upgrade against the live Ethereum mainnet Diamond.
/// @dev Runs only when ETH_MAINNET_RPC_URL is set:
/// `ETH_MAINNET_RPC_URL=<rpc> forge test --match-contract OnReOfferUpgradeForkTest -vv`.
/// The cut is built the way Gemforge builds it: every application facet is redeployed, existing
/// selectors are replaced, new ones added, and selectors that no longer exist removed.
/// `script/PrepareUpgraderMigrationCut.s.sol` then turns it into the migration cut and simulates
/// it, executed by the Diamond's live `UPGRADER_ROLE` holder (the upgrade Safe), with every other
/// live holder taken from the Diamond's `RoleGranted` history (see `ForkRoleHolders` for the RPC
/// it needs).
contract OnReOfferUpgradeForkTest is ForkRoleHolders {
    address private constant DIAMOND = 0xf199FC4f70a020745c41aa452A0dc43DB9a2ca2D;
    address private constant SAFE = 0xbD590530dC8AD7427a526Bd071e4f3B6047B605E;
    // The live Diamond's only `UPGRADER_ROLE` holder.
    address private constant UPGRADE_SAFE = 0x7EF04d8026b553D7AB16C6D4f91878F5345E142b;
    // Gemforge deployment wallet of the live Diamond, its bootstrap upgrader.
    address private constant DEPLOYER = 0x325a2677B86eDD54Cfe7F412f2024a87b988bc4d;
    uint256 private constant DIAMOND_DEPLOYMENT_BLOCK = 26_233_811;
    bytes32 private constant UPGRADER_ROLE = keccak256("ONRE_UPGRADER_ROLE");

    bytes32 private constant USDC_TO_ONYC = 0xc157e1b42a0d156ed9cdf581d84aa25bcc7f4791874ea5bedcbeddd05fda1cbd;
    bytes32 private constant USDG_TO_ONYC = 0x97e2af726c8996c5cf593102de2f73798fe2edb30b4cb1c120e29446fc1b35cc;
    bytes32 private constant ONYC_TO_USDG = 0x86092dbbf68dd31d80637436a5709cacee0b8dfc80749269d769089ca48b1535;
    // Permissioned buys: legacy flow 0, so their ID already matches instance 0 and they need no migration.
    bytes32 private constant USDC_TO_ONYC_PERMISSIONED =
        0x65af268f71a576f67a419f72eb3df9823de3c9872add6721f664d75cf7c75336;
    bytes32 private constant USDG_TO_ONYC_PERMISSIONED =
        0x184caed4d6251f59618154e7487b9b7ef8963db565f09bff5fbbf022628640ef;
    address private constant ONYC = 0xaD6cbfC79DA040713BFFB939f16927c15BAdc837;

    uint256 private constant OFFER_CONFIGS_SLOT =
        uint256(0x31164558df59313d3ca3903acf513b2eda293f9424839a72cebf9d8c78813700) + 6;
    uint256 private constant QUOTERS_SLOT =
        uint256(0x31164558df59313d3ca3903acf513b2eda293f9424839a72cebf9d8c78813700) + 2;
    uint256 private constant PROP_AMM_STATES_SLOT =
        uint256(0x31164558df59313d3ca3903acf513b2eda293f9424839a72cebf9d8c78813700) + 12;

    IDiamondProxy private app = IDiamondProxy(DIAMOND);
    address private trader = makeAddr("trader");
    address private upgradeTimelock = makeAddr("upgradeTimelock");
    bool private forked;

    /// @dev The twelve-word shape the live, pre-cut `getOfferConfig` returns under the same
    /// selector. The `IDiamondProxy` binding decodes the post-cut stored `OfferConfig` instead, so
    /// reads that may run before the cut go through `_offerView`.
    struct LegacyOfferConfigView {
        address tokenIn;
        uint8 access;
        uint8 direction;
        bytes32 quoterId;
        bytes32 feeConfigId;
        bytes32 proceedsVaultId;
        bytes32 liquidityVaultId;
        address tokenOut;
        uint8 tokenOutDecimals;
        uint8 tokenInDecimals;
        bool enabled;
        bool exists;
    }

    struct Observation {
        LegacyOfferConfigView offerView;
        bytes preview;
        bytes32[5] referenceSlots;
        bool tradeSucceeded;
        bytes tradeResult;
        // The managed token's total supply after the trade: a sell's burn shows here.
        uint256 managedSupplyAfterTrade;
        // The Prop AMM tracker of the offer's own quoter after the trade, in the fields it had before
        // the cut: its first five slots and `assetToken`. Zero for a NAV-quoted offer.
        bytes32[6] trackerAfterTrade;
    }

    function setUp() public {
        string memory rpcUrl = vm.envOr("ETH_MAINNET_RPC_URL", string(""));
        if (bytes(rpcUrl).length == 0) return;
        vm.createSelectFork(rpcUrl);
        forked = true;
    }

    function test_UpgradeKeepsLiveOffersAndTheirResults() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        bytes32[] memory ids = _liveOffers();
        // Live offers may be paused; previews and trades need them enabled before and after alike.
        for (uint256 i; i < ids.length; ++i) {
            // Before the cut `getOfferConfig` still returns the legacy twelve-word view.
            assertEq(_offerConfigLength(ids[i]), 12 * 32, "pre-cut getOfferConfig shape");
            // The old liquidity vault slot becomes the source vault. A buy that named one would
            // start paying from that vault's managed inventory instead of minting, so none may.
            LegacyOfferConfigView memory legacy = _offerView(ids[i]);
            if (legacy.direction == uint8(OfferDirection.AssetToManaged)) {
                assertEq(legacy.liquidityVaultId, bytes32(0), "live buy has a liquidity vault");
                // A Prop AMM buy that already names a destination would be repriced on the curve by
                // the cut, and revert while that destination is empty, so none may.
                if (_isPropAmmQuoterInStorage(legacy.quoterId)) {
                    assertEq(
                        uint256(vm.load(DIAMOND, bytes32(_offerSlot(ids[i]) + 8))),
                        0,
                        "live Prop AMM buy has a destination vault and would be repriced on the curve by the upgrade"
                    );
                }
            } else {
                assertTrue(legacy.liquidityVaultId != bytes32(0), "live sell has no liquidity vault");
            }
            if (!legacy.enabled) {
                vm.prank(SAFE);
                app.setOfferConfigEnabled(ids[i], true);
            }
        }

        Observation[] memory beforeUpgrade = _observe(ids);
        for (uint256 i; i < ids.length; ++i) {
            // Visible with -vv: whether the comparison covers a settled trade or a matching revert.
            emit log_named_bytes32("offer", ids[i]);
            emit log_named_string(
                "  takeOffer before upgrade", beforeUpgrade[i].tradeSucceeded ? "settled" : "reverted"
            );
            emit log_named_bytes("  takeOffer result", beforeUpgrade[i].tradeResult);
        }

        bytes32 canonicalPricerId = OnReIds._usdPricerId(ONYC);
        bytes memory pricerBefore = _pricerView(canonicalPricerId);

        _upgrade();
        // Instant offers work between the cut and the migration; only the stored instance ID is missing.
        _assertSame(beforeUpgrade, _observe(ids), "after cut");
        for (uint256 i; i < ids.length; ++i) {
            // Same selector, new layout: the stored `OfferConfig`, eighteen static words.
            assertEq(_offerConfigLength(ids[i]), 18 * 32, "post-cut getOfferConfig shape");
            OfferConfig memory offer = app.getOfferConfig(ids[i]);
            assertEq(offer.instanceId, 0);
            assertEq(
                uint8(offer.access),
                uint8(_isPermissioned(ids[i]) ? OfferAccess.Permissioned : OfferAccess.Permissionless)
            );
            assertEq(uint8(offer.execution), uint8(OfferExecution.Instant));
            // Live fee configs predate the binding, so they read unbound and serve any offer.
            assertEq(app.getFeeConfig(offer.feeConfigId).tokenDecimals, 0, "live fee config reads bound");
        }
        _assertCanonicalPricer(ids, canonicalPricerId, pricerBefore);
        _assertCustody(ids, beforeUpgrade);

        vm.prank(SAFE);
        assertEq(app.migrateOfferConfigs(ids), 3);
        _assertSame(beforeUpgrade, _observe(ids), "after migration");
        for (uint256 i; i < ids.length; ++i) {
            OfferConfig memory offer = app.getOfferConfig(ids[i]);
            // A formerly permissionless offer is instance 1 of its pair and a permissioned one
            // instance 0, under the same ID.
            assertEq(offer.instanceId, _isPermissioned(ids[i]) ? 0 : 1);
            assertEq(OnReIds._offerConfigId(offer.tokenIn, offer.tokenOut, offer.instanceId), ids[i]);
            assertEq(
                uint8(offer.access),
                uint8(_isPermissioned(ids[i]) ? OfferAccess.Permissioned : OfferAccess.Permissionless)
            );
            assertEq(uint8(offer.execution), uint8(OfferExecution.Instant));
        }
        _assertCanonicalPricer(ids, canonicalPricerId, pricerBefore);
        vm.prank(SAFE);
        assertEq(app.migrateOfferConfigs(ids), 0);
    }

    /// @dev Live offers have no Pricer selected, so after the upgrade they still price from ONyc's
    /// one deployed Pricer, which keeps its ID and stored state.
    function _assertCanonicalPricer(bytes32[] memory ids, bytes32 canonicalPricerId, bytes memory pricerBefore)
        private
        view
    {
        assertEq(_pricerView(canonicalPricerId), pricerBefore, "canonical Pricer changed");
        for (uint256 i; i < ids.length; ++i) {
            assertEq(app.getOfferConfig(ids[i]).pricerId, bytes32(0), "live offer has a Pricer selected");
            assertEq(uint256(vm.load(DIAMOND, bytes32(_offerSlot(ids[i]) + 7))), 0, "pricerId slot not empty");
        }
        uint256 nav = app.currentPrice(canonicalPricerId);
        assertEq(app.previewExecution(USDC_TO_ONYC, 1_000e6).price, nav, "NAV offer not priced by canonical Pricer");
        assertEq(app.marketStats(ONYC).nav, nav);
    }

    /// @dev A live sell's liquidity vault reads as its source, and no live offer has a destination
    /// or a Haircut vault, so buys keep minting and sells keep burning their whole net input, a
    /// Prop AMM sell included, until the Safe gives it a Haircut vault. The supply after each
    /// trade, compared across the cut, shows the burn did not change.
    function _assertCustody(bytes32[] memory ids, Observation[] memory beforeUpgrade) private {
        for (uint256 i; i < ids.length; ++i) {
            OfferConfig memory offer = app.getOfferConfig(ids[i]);
            assertEq(offer.sourceVaultId, beforeUpgrade[i].offerView.liquidityVaultId, "source vault changed");
            assertEq(offer.destinationVaultId, bytes32(0), "live offer has a destination vault");
            assertEq(uint256(vm.load(DIAMOND, bytes32(_offerSlot(ids[i]) + 8))), 0, "destination slot not empty");
            assertEq(offer.haircutVaultId, bytes32(0), "live offer has a Haircut vault");
            assertEq(uint256(vm.load(DIAMOND, bytes32(_offerSlot(ids[i]) + 9))), 0, "haircut slot not empty");
            if (_isPropAmmSellWithoutDestination(offer)) {
                // Visible with -vv: the offers that need a Haircut vault set by the Safe after the cut.
                emit log_named_bytes32("live Prop AMM sell without a Haircut vault", ids[i]);
            }
            if (_isPropAmmBuyWithoutDestination(offer)) {
                // Visible with -vv: the buys that stay at NAV until the Safe gives them a destination.
                // The observations compared across the cut show their previews, trades and tracker
                // writes are unchanged.
                emit log_named_bytes32("live Prop AMM buy without a destination, kept at NAV", ids[i]);
            }
            if (app.getQuoter(offer.quoterId).kind == QuoterKind.PropAmm) {
                // The appended buy-side fields read zero until the first trade after the cut writes them.
                assertEq(uint256(_trackerSlot(offer.quoterId, 5)) >> 160, 0, "buy count not empty");
                assertEq(uint256(_trackerSlot(offer.quoterId, 6)), 0, "previous net buys not empty");
                assertEq(app.getPropAmmState(offer.quoterId).currentBuyTradeCount, 0);
            }
        }
    }

    /// @dev A Prop AMM buy stored before buys were priced on the curve has no destination and keeps
    /// its NAV quote: the fallback that keeps such a deployed buy unchanged across the cut.
    function _isPropAmmBuyWithoutDestination(OfferConfig memory offer) private view returns (bool) {
        return offer.direction == OfferDirection.AssetToManaged && offer.destinationVaultId == bytes32(0)
            && app.getQuoter(offer.quoterId).kind == QuoterKind.PropAmm;
    }

    /// @dev Reads `quoters[quoterId].kind` from storage, so it works before and after the cut.
    function _isPropAmmQuoterInStorage(bytes32 quoterId) private view returns (bool) {
        bytes32 slot = keccak256(abi.encode(quoterId, QUOTERS_SLOT));
        return uint8(uint256(vm.load(DIAMOND, slot))) == uint8(QuoterKind.PropAmm);
    }

    function _trackerSlot(bytes32 quoterId, uint256 offset) private view returns (bytes32) {
        return vm.load(DIAMOND, bytes32(uint256(keccak256(abi.encode(quoterId, PROP_AMM_STATES_SLOT))) + offset));
    }

    function _isPropAmmSellWithoutDestination(OfferConfig memory offer) private view returns (bool) {
        return offer.direction == OfferDirection.ManagedToAsset && offer.destinationVaultId == bytes32(0)
            && app.getQuoter(offer.quoterId).kind == QuoterKind.PropAmm;
    }

    /// @dev The Safe step DEPLOYMENT.md describes: after the cut, each live Prop AMM sell without a
    /// destination gets a Haircut vault with one `updateOfferConfigReferences`. From then on a sell
    /// burns only the share it paid for, and the Haircut vault keeps the rest.
    function test_SafeGivesLivePropAmmSellsAHaircutVault() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _upgrade();
        bytes32[] memory ids = _liveOffers();
        vm.startPrank(SAFE);
        bytes32 haircutVaultId = app.createConfigurableVault(ConfigurableVaultKind.Haircut, 0, SAFE, 0);
        uint256 updated;
        for (uint256 i; i < ids.length; ++i) {
            OfferConfig memory offer = app.getOfferConfig(ids[i]);
            if (!_isPropAmmSellWithoutDestination(offer)) continue;
            app.updateOfferConfigReferences(
                ids[i],
                offer.quoterId,
                offer.feeConfigId,
                offer.proceedsVaultId,
                offer.sourceVaultId,
                bytes32(0),
                haircutVaultId
            );
            if (!offer.enabled) app.setOfferConfigEnabled(ids[i], true);
            ++updated;
        }
        vm.stopPrank();
        assertGt(updated, 0, "no live Prop AMM sell");

        for (uint256 i; i < ids.length; ++i) {
            OfferConfig memory offer = app.getOfferConfig(ids[i]);
            if (offer.haircutVaultId == bytes32(0)) continue;
            _assertPaidShareBurn(ids[i], offer, _withheldTradeAmount(ids[i], offer));
        }
    }

    /// @dev Executes one sale that the live curve and cadence haircut reduce, and checks that it burns
    /// exactly the paid share and that the Haircut vault receives the rest. Funds before previewing,
    /// since minting the input moves the TVL a hard-wall target reads.
    function _assertPaidShareBurn(bytes32 id, OfferConfig memory offer, uint256 amount) private {
        uint256 snapshot = vm.snapshotState();
        _fund(offer.tokenIn, offer.tokenOut, amount);
        ExecutionAccounting memory preview = app.previewExecution(id, amount);
        uint256 rawAmountOut = _navOutput(offer, preview);
        uint256 vaultBefore = app.configurableVaultBalance(offer.haircutVaultId, offer.tokenIn);
        uint256 supplyBefore = IERC20(offer.tokenIn).totalSupply();
        TakeOfferParams memory params;
        params.offerConfigId = id;
        params.grossInputAmount = amount;
        params.deadline = uint64(block.timestamp + 1 hours);
        vm.recordLogs();
        vm.prank(trader);
        assertEq(app.takeOffer(params), preview.amountOut, "preview and execution differ");
        uint256 burned = _burnedByDiamond(offer.tokenIn, vm.getRecordedLogs());
        uint256 retained = app.configurableVaultBalance(offer.haircutVaultId, offer.tokenIn) - vaultBefore;
        // Visible with -vv: the paid-share burn on the live pair.
        emit log_named_bytes32("offer", id);
        emit log_named_uint("  gross input", amount);
        emit log_named_uint("  NAV output", rawAmountOut);
        emit log_named_uint("  paid output", preview.amountOut);
        emit log_named_uint("  burned", burned);
        emit log_named_uint("  retained in the Haircut vault", retained);
        assertGt(retained, 0, "the sale retained nothing");
        assertEq(
            burned,
            Math.mulDiv(preview.netInputAmount, preview.amountOut, rawAmountOut, Math.Rounding.Ceil),
            "burn is not the paid share"
        );
        assertEq(burned + retained, preview.netInputAmount, "net input not split into burn and haircut");
        assertEq(supplyBefore - IERC20(offer.tokenIn).totalSupply(), burned, "supply drop is not the burn");
        vm.revertToState(snapshot);
    }

    /// @dev The smallest of a range of sale sizes the live Prop AMM pays less than the NAV output
    /// for. Fails rather than passing without a haircut: a sale the haircut does not reduce burns
    /// everything and retains nothing, which would satisfy the split checks vacuously.
    function _withheldTradeAmount(bytes32 id, OfferConfig memory offer) private returns (uint256) {
        for (uint256 tokens = 1_000; tokens <= 100_000_000; tokens *= 10) {
            uint256 amount = tokens * 10 ** offer.tokenInDecimals;
            uint256 snapshot = vm.snapshotState();
            _fund(offer.tokenIn, offer.tokenOut, amount);
            (bool ok, bytes memory data) =
                DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.previewExecution, (id, amount)));
            vm.revertToState(snapshot);
            // A larger sale only fails the same way, typically on the source vault's liquidity.
            if (!ok) break;
            ExecutionAccounting memory preview = abi.decode(data, (ExecutionAccounting));
            if (preview.amountOut < _navOutput(offer, preview)) return amount;
        }
        revert(
            "no live Prop AMM sale size is reduced by a haircut: set a curve or cadence haircut to rehearse the paid-share burn"
        );
    }

    /// @dev The NAV output before the haircut, at the preview's price: what a NAV sell pays.
    function _navOutput(OfferConfig memory offer, ExecutionAccounting memory preview) private pure returns (uint256) {
        return OnReMath._calculateRedemptionAssetOutAmount(
            preview.netInputAmount, preview.price, offer.tokenInDecimals, offer.tokenOutDecimals
        );
    }

    /// @dev The trade's burn: the token's `Transfer` from the Diamond to the zero address.
    function _burnedByDiamond(address token, Vm.Log[] memory logs) private pure returns (uint256 burned) {
        bytes32 transferTopic = keccak256("Transfer(address,address,uint256)");
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != token || logs[i].topics.length != 3 || logs[i].topics[0] != transferTopic) continue;
            if (logs[i].topics[1] != bytes32(uint256(uint160(DIAMOND))) || logs[i].topics[2] != bytes32(0)) continue;
            burned += abi.decode(logs[i].data, (uint256));
        }
    }

    function _pricerView(bytes32 pricerId) private view returns (bytes memory data) {
        bool ok;
        (ok, data) = DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.getPricer, (pricerId)));
        assertTrue(ok, "canonical Pricer missing");
    }

    function _isPermissioned(bytes32 id) private pure returns (bool) {
        return id == USDC_TO_ONYC_PERMISSIONED || id == USDG_TO_ONYC_PERMISSIONED;
    }

    function test_UpgradeAllowsASecondOfferOnALivePair() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _upgrade();
        OfferConfig memory live = app.getOfferConfig(USDC_TO_ONYC);

        vm.prank(SAFE);
        bytes32 offerId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: live.tokenIn,
                tokenOut: live.tokenOut,
                instanceId: 100,
                access: OfferAccess.Permissioned,
                execution: OfferExecution.Instant,
                quoterId: live.quoterId,
                feeConfigId: live.feeConfigId,
                proceedsVaultId: live.proceedsVaultId,
                sourceVaultId: live.sourceVaultId,
                destinationVaultId: live.destinationVaultId,
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );

        assertEq(offerId, OnReIds._offerConfigId(live.tokenIn, live.tokenOut, 100));
        assertTrue(app.getOfferConfig(offerId).exists);
        assertTrue(app.getOfferConfig(USDC_TO_ONYC).exists);
    }

    function test_UpgradeAllowsAWhitelistedOfferOnALivePair() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        _upgrade();
        OfferConfig memory live = app.getOfferConfig(USDC_TO_ONYC);

        vm.startPrank(SAFE);
        bytes32 offerId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: live.tokenIn,
                tokenOut: live.tokenOut,
                instanceId: 101,
                access: OfferAccess.Whitelisted,
                execution: OfferExecution.Instant,
                quoterId: live.quoterId,
                feeConfigId: live.feeConfigId,
                proceedsVaultId: live.proceedsVaultId,
                sourceVaultId: live.sourceVaultId,
                destinationVaultId: live.destinationVaultId,
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );
        app.addToWhitelist(offerId, trader);
        vm.stopPrank();

        uint256 amount = 1_000 * 10 ** live.tokenInDecimals;
        _fund(live.tokenIn, live.tokenOut, amount);
        TakeOfferParams memory params;
        params.offerConfigId = offerId;
        params.grossInputAmount = amount;
        params.deadline = uint64(block.timestamp + 1 hours);
        vm.prank(trader);
        assertGt(app.takeOffer(params), 0);
        assertEq(uint8(app.getOfferConfig(offerId).access), uint8(OfferAccess.Whitelisted));
        // No live offer reads as Whitelisted, and none has a whitelist.
        bytes32[] memory ids = _liveOffers();
        for (uint256 i; i < ids.length; ++i) {
            assertTrue(app.getOfferConfig(ids[i]).access != OfferAccess.Whitelisted);
            assertFalse(app.isWhitelisted(ids[i], trader));
        }
    }

    function test_UpgradeMakesTheUpgradeSafeTheSingleUpgrader() public {
        if (!forked) {
            vm.skip(true);
            return;
        }
        address boss = app.boss();
        address legacyCutFacet = IDiamondLoupe(DIAMOND).facetAddress(IDiamondCut.diamondCut.selector);
        address[] memory otherHolders = _upgrade();

        assertEq(app.upgrader(), UPGRADE_SAFE);
        assertEq(app.pendingUpgrader(), address(0));
        assertTrue(app.hasRole(UPGRADER_ROLE, UPGRADE_SAFE));
        address cutFacet = IDiamondLoupe(DIAMOND).facetAddress(IDiamondCut.diamondCut.selector);
        assertTrue(cutFacet != legacyCutFacet, "diamondCut not replaced");
        assertEq(cutFacet.codehash, keccak256(type(DiamondCutFacet).runtimeCode));
        for (uint256 i; i < otherHolders.length; ++i) {
            assertFalse(app.hasRole(UPGRADER_ROLE, otherHolders[i]), "live holder kept UPGRADER_ROLE");
            _expectCutUnauthorized(otherHolders[i]);
        }
        address[3] memory outsiders = [boss, DEPLOYER, upgradeTimelock];
        for (uint256 i; i < outsiders.length; ++i) {
            assertFalse(app.hasRole(UPGRADER_ROLE, outsiders[i]));
            _expectCutUnauthorized(outsiders[i]);
        }
        assertEq(app.boss(), boss);

        vm.startPrank(boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        app.grantRole(UPGRADER_ROLE, boss);
        vm.expectRevert(UpgraderRoleManagedSeparatelyError.selector);
        app.revokeRole(UPGRADER_ROLE, UPGRADE_SAFE);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, boss, UPGRADER_ROLE)
        );
        app.beginUpgraderTransfer(boss);
        vm.stopPrank();

        // The upgrade Safe keeps cutting and hands the upgrader to a timelock in two steps.
        vm.prank(UPGRADE_SAFE);
        IDiamondCut(DIAMOND).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
        vm.prank(UPGRADE_SAFE);
        app.beginUpgraderTransfer(upgradeTimelock);
        assertFalse(app.hasRole(UPGRADER_ROLE, upgradeTimelock));
        vm.prank(upgradeTimelock);
        app.acceptUpgraderTransfer();
        assertEq(app.upgrader(), upgradeTimelock);
        assertTrue(app.hasRole(UPGRADER_ROLE, upgradeTimelock));
        assertFalse(app.hasRole(UPGRADER_ROLE, UPGRADE_SAFE));
        _expectCutUnauthorized(UPGRADE_SAFE);
        vm.prank(upgradeTimelock);
        IDiamondCut(DIAMOND).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    /// @dev The live upgrade: Gemforge's cut goes through `PrepareUpgraderMigrationCut`, which adds
    /// the current `diamondCut` and the migration and simulates the result as the live upgrade
    /// Safe, listing every other live holder. Returns those other holders.
    function _upgrade() private returns (address[] memory otherHolders) {
        address[] memory holders = _currentRoleHolders(DIAMOND, UPGRADER_ROLE, DIAMOND_DEPLOYMENT_BLOCK);
        otherHolders = new address[](holders.length);
        uint256 count;
        bool executorHolds;
        for (uint256 i; i < holders.length; ++i) {
            if (holders[i] == UPGRADE_SAFE) executorHolds = true;
            else otherHolders[count++] = holders[i];
        }
        assertTrue(executorHolds, "the upgrade Safe no longer holds UPGRADER_ROLE");
        assembly ("memory-safe") {
            mstore(otherHolders, count)
        }

        IDiamondCut.FacetCut[] memory replaced = LibDiamondHelper.deployFacetsAndGetCuts(DIAMOND);
        bytes4[] memory stale = _staleSelectors(replaced);
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](replaced.length + (stale.length == 0 ? 0 : 1));
        for (uint256 i; i < replaced.length; ++i) {
            cut[i] = replaced[i];
        }
        if (stale.length != 0) {
            cut[replaced.length] = IDiamondCut.FacetCut({
                facetAddress: address(0), action: IDiamondCut.FacetCutAction.Remove, functionSelectors: stale
            });
        }

        PrepareUpgraderMigrationCutHarness script = new PrepareUpgraderMigrationCutHarness();
        script.configure(
            EnvironmentScript.Environment({
                chainId: block.chainid, diamond: DIAMOND, safe: SAFE, settlementAccount: address(0)
            })
        );
        script.run(abi.encodeCall(IDiamondCut.diamondCut, (cut, address(0), bytes(""))), UPGRADE_SAFE, otherHolders);
        assertEq(script.transactionCount(), 2, "Safe transactions other than the two CREATE2 deployments");
    }

    function _expectCutUnauthorized(address account) private {
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, account, UPGRADER_ROLE)
        );
        vm.prank(account);
        IDiamondCut(DIAMOND).diamondCut(new IDiamondCut.FacetCut[](0), address(0), "");
    }

    /// @dev Application selectors on-chain that the new build no longer has, such as the old
    /// `makeOfferConfig`. The cut and loupe facets are core and are left alone.
    function _staleSelectors(IDiamondCut.FacetCut[] memory cut) private view returns (bytes4[] memory stale) {
        IDiamondLoupe.Facet[] memory facets = IDiamondLoupe(DIAMOND).facets();
        address cutFacet = IDiamondLoupe(DIAMOND).facetAddress(IDiamondCut.diamondCut.selector);
        address loupeFacet = IDiamondLoupe(DIAMOND).facetAddress(IDiamondLoupe.facets.selector);
        bytes4[] memory found = new bytes4[](256);
        uint256 count;
        for (uint256 i; i < facets.length; ++i) {
            if (facets[i].facetAddress == cutFacet || facets[i].facetAddress == loupeFacet) continue;
            for (uint256 j; j < facets[i].functionSelectors.length; ++j) {
                if (!_contains(cut, facets[i].functionSelectors[j])) found[count++] = facets[i].functionSelectors[j];
            }
        }
        stale = new bytes4[](count);
        for (uint256 i; i < count; ++i) {
            stale[i] = found[i];
        }
    }

    function _contains(IDiamondCut.FacetCut[] memory cut, bytes4 selector) private pure returns (bool) {
        for (uint256 i; i < cut.length; ++i) {
            for (uint256 j; j < cut[i].functionSelectors.length; ++j) {
                if (cut[i].functionSelectors[j] == selector) return true;
            }
        }
        return false;
    }

    function _observe(bytes32[] memory ids) private returns (Observation[] memory observations) {
        observations = new Observation[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            Observation memory observation = observations[i];
            // Runs before and after the cut, so it reads the offer in either layout.
            LegacyOfferConfigView memory offer = _offerView(ids[i]);
            observation.offerView = offer;
            uint256 amount = 1_000 * 10 ** offer.tokenInDecimals;
            for (uint256 slot = 1; slot <= 5; ++slot) {
                observation.referenceSlots[slot - 1] = vm.load(DIAMOND, bytes32(_offerSlot(ids[i]) + slot));
            }
            // Preview and execute a real trade and roll it back, so each observation starts from the
            // same state. Fund first: minting the input moves the TVL a hard-wall target reads.
            uint256 snapshot = vm.snapshotState();
            _fund(offer.tokenIn, offer.tokenOut, amount);
            (, observation.preview) =
                DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.previewExecution, (ids[i], amount)));
            TakeOfferParams memory params;
            params.offerConfigId = ids[i];
            params.grossInputAmount = amount;
            params.deadline = uint64(block.timestamp + 1 hours);
            vm.prank(trader);
            (observation.tradeSucceeded, observation.tradeResult) =
                DIAMOND.call(abi.encodeCall(IDiamondProxy.takeOffer, (params)));
            observation.managedSupplyAfterTrade = IERC20(ONYC).totalSupply();
            if (_isPropAmmQuoterInStorage(offer.quoterId)) {
                for (uint256 slot; slot < 6; ++slot) {
                    observation.trackerAfterTrade[slot] = _trackerSlot(offer.quoterId, slot);
                }
                // The buy count appended after `assetToken` shares its slot.
                observation.trackerAfterTrade[5] &= bytes32(uint256(type(uint160).max));
            }
            vm.revertToState(snapshot);
        }
    }

    function _offerConfigLength(bytes32 id) private view returns (uint256) {
        (bool ok, bytes memory data) = DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.getOfferConfig, (id)));
        assertTrue(ok, "getOfferConfig reverted");
        return data.length;
    }

    /// @dev Reads `getOfferConfig` raw and decodes the layout the Diamond returns: the legacy
    /// twelve-word view before the cut, or the stored `OfferConfig` after it, reduced to the
    /// legacy fields so both can be compared.
    function _offerView(bytes32 id) private view returns (LegacyOfferConfigView memory offer) {
        (bool ok, bytes memory data) = DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.getOfferConfig, (id)));
        assertTrue(ok, "getOfferConfig reverted");
        if (data.length == 12 * 32) return abi.decode(data, (LegacyOfferConfigView));
        assertEq(data.length, 18 * 32, "unknown getOfferConfig shape");
        OfferConfig memory stored = abi.decode(data, (OfferConfig));
        offer = LegacyOfferConfigView({
            tokenIn: stored.tokenIn,
            access: uint8(stored.access),
            direction: uint8(stored.direction),
            quoterId: stored.quoterId,
            feeConfigId: stored.feeConfigId,
            proceedsVaultId: stored.proceedsVaultId,
            liquidityVaultId: stored.sourceVaultId,
            tokenOut: stored.tokenOut,
            tokenOutDecimals: stored.tokenOutDecimals,
            tokenInDecimals: stored.tokenInDecimals,
            enabled: stored.enabled,
            exists: stored.exists
        });
    }

    /// @dev The managed token is minted by the Diamond, its minter; the asset is dealt.
    function _fund(address tokenIn, address tokenOut, uint256 amount) private {
        if (_isManaged(tokenIn)) {
            vm.prank(DIAMOND);
            IManagedToken(tokenIn).mint(trader, amount);
        } else {
            assertTrue(_isManaged(tokenOut));
            deal(tokenIn, trader, amount);
        }
        vm.prank(trader);
        IERC20(tokenIn).approve(DIAMOND, amount);
    }

    function _isManaged(address token) private view returns (bool) {
        (bool ok, bytes memory data) = DIAMOND.staticcall(abi.encodeCall(IDiamondProxy.getManagedTokenConfig, (token)));
        return ok && data.length != 0;
    }

    function _assertSame(Observation[] memory expected, Observation[] memory actual, string memory stage) private pure {
        for (uint256 i; i < expected.length; ++i) {
            // The return layout changes at the cut; the fields both layouts carry must not.
            assertEq(
                abi.encode(actual[i].offerView),
                abi.encode(expected[i].offerView),
                string.concat("getOfferConfig changed ", stage)
            );
            assertEq(actual[i].preview, expected[i].preview, string.concat("previewExecution changed ", stage));
            assertEq(
                actual[i].tradeSucceeded, expected[i].tradeSucceeded, string.concat("takeOffer outcome changed ", stage)
            );
            assertEq(actual[i].tradeResult, expected[i].tradeResult, string.concat("takeOffer result changed ", stage));
            assertEq(
                actual[i].managedSupplyAfterTrade,
                expected[i].managedSupplyAfterTrade,
                string.concat("managed supply after takeOffer changed ", stage)
            );
            for (uint256 slot; slot < 6; ++slot) {
                assertEq(
                    actual[i].trackerAfterTrade[slot],
                    expected[i].trackerAfterTrade[slot],
                    string.concat("Prop AMM tracker after takeOffer changed ", stage)
                );
            }
            for (uint256 slot; slot < 5; ++slot) {
                assertEq(
                    actual[i].referenceSlots[slot],
                    expected[i].referenceSlots[slot],
                    string.concat("storage changed ", stage)
                );
            }
        }
    }

    function _liveOffers() private pure returns (bytes32[] memory ids) {
        ids = new bytes32[](5);
        ids[0] = USDC_TO_ONYC;
        ids[1] = USDG_TO_ONYC;
        ids[2] = ONYC_TO_USDG;
        ids[3] = USDC_TO_ONYC_PERMISSIONED;
        ids[4] = USDG_TO_ONYC_PERMISSIONED;
    }

    function _offerSlot(bytes32 offerId) private pure returns (uint256) {
        return uint256(keccak256(abi.encode(offerId, OFFER_CONFIGS_SLOT)));
    }
}
