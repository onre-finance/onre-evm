// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Vm} from "forge-std/Vm.sol";
import {IDiamondLoupe} from "../src/diamond/contracts/interfaces/IDiamondLoupe.sol";
import "../src/types/OnReAppEvents.sol";
import "../src/types/OnReTypes.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import "./helpers/OnReAppTestBase.sol";

/// @notice Pins what deployed offers and their integrators depend on: offer IDs,
/// the `OfferConfig` storage layout, and the user-facing ABI.
/// @dev The literals below were computed from `origin/main` before the offer
/// identity rework. They must never change.
contract OnReOfferCompatibilityTest is OnReAppTestBase {
    // Ethereum mainnet tokens of the three live offers (script/config/ethereum-mainnet-live.json).
    address private constant ONYC = 0xaD6cbfC79DA040713BFFB939f16927c15BAdc837;
    address private constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    address private constant USDG = 0xe343167631d89B6Ffc58B88d6b7fB0228795491D;

    bytes32 private constant USDC_TO_ONYC_OFFER_ID = 0xc157e1b42a0d156ed9cdf581d84aa25bcc7f4791874ea5bedcbeddd05fda1cbd;
    bytes32 private constant USDG_TO_ONYC_OFFER_ID = 0x97e2af726c8996c5cf593102de2f73798fe2edb30b4cb1c120e29446fc1b35cc;
    bytes32 private constant ONYC_TO_USDG_OFFER_ID = 0x86092dbbf68dd31d80637436a5709cacee0b8dfc80749269d769089ca48b1535;

    /// @dev `offerConfigs` is the seventh member of `LibOnReStorage.AppStorage`.
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;

    bytes32 private constant OFFER_EXECUTED_TOPIC = 0xe97aa63f080aafac8f3fec798a034ae24510afd7ee9d260de1ba87a74b488a63;
    /// @dev The custody split appended `destinationVaultId` to both admin events, and the paid-share
    /// burn `haircutVaultId`, so their topics changed twice: `OfferConfigCreated` from
    /// 0x31e9ba6d...5c5c to 0x02866bf6...3657, `OfferConfigReferencesUpdated` from 0x4a9e16bb...8380 to
    /// 0x55e1fca3...d93c.
    bytes32 private constant OFFER_CONFIG_CREATED_TOPIC =
        0x352046f9fd9b32d2d7a765c498c591042f09253595d0109fc2c952988bfac28c;
    bytes32 private constant OFFER_CONFIG_REFERENCES_UPDATED_TOPIC =
        0xb248378314a8de66fb5210a170012cb5441168b52301d1a1cd59169fece4e009;

    function test_LiveMainnetOfferIdsAreStable() public pure {
        assertEq(_legacyOfferId(USDC, ONYC, OfferFlow.Permissionless), USDC_TO_ONYC_OFFER_ID);
        assertEq(_legacyOfferId(USDG, ONYC, OfferFlow.Permissionless), USDG_TO_ONYC_OFFER_ID);
        assertEq(_legacyOfferId(ONYC, USDG, OfferFlow.Permissionless), ONYC_TO_USDG_OFFER_ID);
    }

    function test_InstanceDerivationReproducesLiveMainnetOfferIds() public pure {
        // A formerly permissionless offer is instance 1 of its pair.
        assertEq(OnReIds._offerConfigId(USDC, ONYC, 1), USDC_TO_ONYC_OFFER_ID);
        assertEq(OnReIds._offerConfigId(USDG, ONYC, 1), USDG_TO_ONYC_OFFER_ID);
        assertEq(OnReIds._offerConfigId(ONYC, USDG, 1), ONYC_TO_USDG_OFFER_ID);
    }

    function test_OfferIdsOfEveryLegacyFlowAreStable() public view {
        assertEq(permissionedOfferId, _legacyOfferId(address(usd), address(managedToken), OfferFlow.Permissioned));
        assertEq(permissionlessOfferId, _legacyOfferId(address(usd), address(managedToken), OfferFlow.Permissionless));
        assertEq(workerOfferId, _legacyOfferId(address(managedToken), address(usd), OfferFlow.Worker));
    }

    function test_OfferConfigStorageLayoutIsStable() public {
        // Slot 0, low 22 bytes: tokenIn, then one byte each for access and direction. The access
        // byte held the legacy flow, and Permissioned (0) and Permissionless (1) kept their values.
        assertEq(
            _offerSlot(permissionedOfferId, 0) & bytes32(uint256(type(uint176).max)),
            bytes32(
                uint256(uint160(address(usd))) | uint256(uint8(OfferFlow.Permissioned)) << 160
                    | uint256(uint8(OfferDirection.AssetToManaged)) << 168
            )
        );
        assertEq(
            _offerSlot(permissionlessOfferId, 0) & bytes32(uint256(type(uint176).max)),
            bytes32(
                uint256(uint160(address(usd))) | uint256(uint8(OfferFlow.Permissionless)) << 160
                    | uint256(uint8(OfferDirection.AssetToManaged)) << 168
            )
        );
        // Slot 0, formerly unused high bytes: instanceId (8 bytes), then execution (1 byte).
        assertEq(uint256(_offerSlot(permissionlessOfferId, 0)) >> 176, 1);
        assertEq(uint256(_offerSlot(workerOfferId, 0)) >> 176, uint256(2) | uint256(uint8(OfferExecution.Worker)) << 64);
        // The one deliberate change: a worker offer stores Permissionless access where the
        // legacy flow byte held Worker (2). `migrateOfferConfigs` rewrites offers stored that way.
        assertEq(
            _offerSlot(workerOfferId, 0) & bytes32(uint256(type(uint176).max)),
            bytes32(
                uint256(uint160(address(managedToken))) | uint256(uint8(OfferAccess.Permissionless)) << 160
                    | uint256(uint8(OfferDirection.ManagedToAsset)) << 168
            )
        );
        assertEq(_offerSlot(permissionlessOfferId, 1), navPermissionlessQuoterId);
        assertEq(_offerSlot(permissionlessOfferId, 2), feeConfigId);
        assertEq(_offerSlot(permissionlessOfferId, 3), proceedsVaultId);
        // Slot 4 held the single liquidity vault and now holds the source vault: a sell's, as before.
        assertEq(_offerSlot(workerOfferId, 4), liquidityVaultId);
        assertEq(_offerSlot(permissionlessOfferId, 4), bytes32(0));
        // Slot 5: tokenOut, tokenOutDecimals, tokenInDecimals, enabled, exists.
        assertEq(
            _offerSlot(permissionlessOfferId, 5),
            bytes32(
                uint256(uint160(address(managedToken))) | uint256(9) << 160 | uint256(6) << 168 | uint256(1) << 176
                    | uint256(1) << 184
            )
        );
        // Appended after pressureQuoterId (6) and pricerId (7): the destination vault, then the
        // Haircut vault, which only a Prop AMM sell without a destination sets.
        assertEq(_offerSlot(permissionlessOfferId, 8), liquidityVaultId);
        assertEq(_offerSlot(workerOfferId, 8), bytes32(0));
        assertEq(_offerSlot(workerOfferId, 9), bytes32(0));
        bytes32 propAmmSellId = _makeOffer(
            address(managedToken),
            address(usd),
            OfferFlow.Permissionless,
            _createConfiguredPropAmm(0, _basePropAmmTestConfig()),
            feeConfigId,
            liquidityVaultId
        );
        assertEq(_offerSlot(propAmmSellId, 9), haircutVaultId);
    }

    /// @dev Live Prop AMM trackers keep their first six slots; the buy count packs into the free
    /// bytes after `assetToken`, the previous net buys take a new seventh slot and the cadence start
    /// shift a new eighth one.
    function test_PropAmmStateStorageLayoutIsStable() public {
        PropAmmConfig memory config = _basePropAmmTestConfig();
        config.epochDurationSeconds = 100;
        bytes32 propAmmId = _createConfiguredPropAmm(0, config);
        app.updateFeeConfig(feeConfigId, 0, 0, feeVaultId);
        app.updateOfferConfigReferences(
            permissionlessOfferId, propAmmId, feeConfigId, proceedsVaultId, bytes32(0), liquidityVaultId, bytes32(0)
        );
        bytes32 sellOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Permissionless, propAmmId, feeConfigId, liquidityVaultId
        );
        _depositLiquidity(10_000_000);
        managedToken.mint(user, 1_100_000_000);
        _fundAndApproveUsd(user, 3_001_000);
        vm.startPrank(user);
        managedToken.approve(address(app), 1_100_000_000);
        app.takeOffer(_takeOfferParams(sellOfferId, 1_000_000_000));
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 3_000_000));
        // The next epoch carries 2 USD of net buys and starts a count in each direction.
        vm.warp(101);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 1_000));
        app.takeOffer(_takeOfferParams(sellOfferId, 100_000_000));
        vm.stopPrank();

        assertEq(_propAmmSlot(propAmmId, 0), bytes32(uint256(100_000))); // currentSellValueStable
        assertEq(_propAmmSlot(propAmmId, 1), bytes32(uint256(1_000))); // currentBuyValueStable
        assertEq(_propAmmSlot(propAmmId, 2), bytes32(0)); // previousNetSellValueStable
        assertEq(
            _propAmmSlot(propAmmId, 3),
            bytes32(
                uint256(100) | uint256(25_000) << 64 | uint256(20) << 96 | uint256(10_000) << 128 | uint256(20_000)
                    << 160 | uint256(700) << 192
            )
        );
        assertEq(
            _propAmmSlot(propAmmId, 4),
            bytes32(uint256(uint160(address(managedToken))) | uint256(101) << 160 | uint256(1) << 224)
        );
        assertEq(_propAmmSlot(propAmmId, 5), bytes32(uint256(uint160(address(usd))) | uint256(1) << 160));
        assertEq(_propAmmSlot(propAmmId, 6), bytes32(uint256(2_000_000))); // previousNetBuyValueStable

        // The start shift reads zero until it is set, and setting it writes only its own slot.
        assertEq(_propAmmSlot(propAmmId, 7), bytes32(0)); // cadenceU0MaxScaled
        bytes32[7] memory slotsBefore;
        for (uint256 i; i < slotsBefore.length; ++i) {
            slotsBefore[i] = _propAmmSlot(propAmmId, i);
        }
        app.setPropAmmCadenceU0Max(propAmmId, 1_234);
        for (uint256 i; i < slotsBefore.length; ++i) {
            assertEq(_propAmmSlot(propAmmId, i), slotsBefore[i]);
        }
        assertEq(_propAmmSlot(propAmmId, 7), bytes32(uint256(1_234)));

        // `getPropAmmState` keeps its selector and returns the stored struct: sixteen static words,
        // the three new fields last.
        (bool ok, bytes memory data) =
            address(app).staticcall(abi.encodeWithSelector(app.getPropAmmState.selector, propAmmId));
        assertTrue(ok);
        assertEq(app.getPropAmmState.selector, bytes4(0xfb955a85));
        assertEq(data.length, 16 * 32);
        assertEq(_word(data, 12), uint256(uint160(address(usd)))); // assetToken
        assertEq(_word(data, 13), 1); // currentBuyTradeCount
        assertEq(_word(data, 14), 2_000_000); // previousNetBuyValueStable
        assertEq(_word(data, 15), 1_234); // cadenceU0MaxScaled
    }

    /// @dev The start shift has its own setter, so the Prop AMM config call and event are unchanged.
    function test_PropAmmConfigCallAndEventAreStable() public view {
        assertEq(app.configurePropAmm.selector, bytes4(0x8608149c));
        assertEq(
            PropAmmConfigured.selector, bytes32(0x3942fe10fe3150053ae0a01b0512d5639278bc978a47063b5c4afb5e9deba442)
        );
        assertEq(app.setPropAmmCadenceU0Max.selector, bytes4(0xf8d23ad3));
        assertEq(
            PropAmmCadenceU0MaxSet.selector, bytes32(0x0507731aaaac1f65110b1d704390c9cfa4f04774a36db425fb61a33c827c2bdc)
        );
    }

    function test_UserFacingSelectorsAreStable() public view {
        assertEq(app.takeOffer.selector, bytes4(0x2b337c21));
        assertEq(app.previewExecution.selector, bytes4(0xceaf1761));
        assertEq(app.createFulfillmentRequest.selector, bytes4(0x0753f8e5));
        assertEq(app.cancelFulfillmentRequest.selector, bytes4(0x8067a539));
        assertEq(app.fulfillWorkerRequest.selector, bytes4(0xeb00c4a8));
        assertEq(app.getOfferConfig.selector, bytes4(0x87982501));
    }

    function test_OfferAdminSelectorsChangedWithCustody() public view {
        // Calls prepared against the old selectors find no facet and must be rebuilt.
        assertEq(app.makeOfferConfig.selector, bytes4(0x58fd8082));
        assertEq(app.updateOfferConfigReferences.selector, bytes4(0x4701bd20));
        IDiamondLoupe loupe = IDiamondLoupe(address(app));
        assertTrue(loupe.facetAddress(bytes4(0x58fd8082)) != address(0));
        assertTrue(loupe.facetAddress(bytes4(0x4701bd20)) != address(0));
        // makeOfferConfig before the destination; the five-argument updateOfferConfigReferences.
        assertEq(loupe.facetAddress(bytes4(0x1dc58eb8)), address(0));
        assertEq(loupe.facetAddress(bytes4(0x937e47d8)), address(0));
        // makeOfferConfig and the six-argument updateOfferConfigReferences before the Haircut vault.
        assertEq(loupe.facetAddress(bytes4(0xae7cfefa)), address(0));
        assertEq(loupe.facetAddress(bytes4(0xcf205f63)), address(0));
    }

    function test_GetOfferConfigReturnsTheStoredOfferConfig() public view {
        // Same selector as the legacy twelve-word view, but the layout is now the stored struct:
        // eighteen static words, with instanceId and execution between direction and quoterId.
        _assertOfferConfigWords(
            permissionedOfferId,
            address(usd),
            address(managedToken),
            OfferAccess.Permissioned,
            0,
            OfferExecution.Instant,
            navQuoterId
        );
        _assertOfferConfigWords(
            permissionlessOfferId,
            address(usd),
            address(managedToken),
            OfferAccess.Permissionless,
            1,
            OfferExecution.Instant,
            navPermissionlessQuoterId
        );
        _assertOfferConfigWords(
            workerOfferId,
            address(managedToken),
            address(usd),
            OfferAccess.Permissionless,
            2,
            OfferExecution.Worker,
            navQuoterId
        );
    }

    function test_GetOfferConfigV2IsGone() public view {
        (bool ok,) = address(app).staticcall(abi.encodeWithSelector(0xea293f7a, permissionlessOfferId));
        assertFalse(ok);
    }

    function test_OfferEventTopicsAreStable() public pure {
        // Carrying `OfferAccess` instead of the legacy `OfferFlow` keeps `uint8`; the destination
        // and Haircut vaults are the new last fields.
        assertEq(
            keccak256(
                "OfferConfigCreated(bytes32,address,address,uint8,uint8,bytes32,bytes32,bytes32,bytes32,bytes32,bytes32)"
            ),
            OFFER_CONFIG_CREATED_TOPIC
        );
        assertEq(OfferConfigCreated.selector, OFFER_CONFIG_CREATED_TOPIC);
        assertEq(
            keccak256("OfferConfigReferencesUpdated(bytes32,bytes32,bytes32,bytes32,bytes32,bytes32,bytes32)"),
            OFFER_CONFIG_REFERENCES_UPDATED_TOPIC
        );
        assertEq(OfferConfigReferencesUpdated.selector, OFFER_CONFIG_REFERENCES_UPDATED_TOPIC);
        assertEq(
            keccak256("OfferExecuted(bytes32,address,uint8,uint256,uint256,uint256,uint256,uint256,uint256,uint256)"),
            OFFER_EXECUTED_TOPIC
        );
        assertEq(OfferExecuted.selector, OFFER_EXECUTED_TOPIC);
    }

    function test_OfferExecutedKeepsItsTopicsAndIndexesAccess() public {
        _fundAndApproveUsd(user, 100e6);
        vm.recordLogs();
        vm.prank(user);
        app.takeOffer(_takeOfferParams(permissionlessOfferId, 100e6));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != OFFER_EXECUTED_TOPIC) continue;
            found = true;
            assertEq(logs[i].topics.length, 4);
            assertEq(logs[i].topics[1], permissionlessOfferId);
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(user))));
            // The indexed `access` sits where the legacy `flow` did, with the same value.
            assertEq(logs[i].topics[3], bytes32(uint256(uint8(OfferAccess.Permissionless))));
            assertEq(uint8(OfferAccess.Permissionless), uint8(OfferFlow.Permissionless));
            assertEq(logs[i].data.length, 7 * 32);
        }
        assertTrue(found);
    }

    function _assertOfferConfigWords(
        bytes32 offerId,
        address tokenIn,
        address tokenOut,
        OfferAccess access,
        uint64 instanceId,
        OfferExecution execution,
        bytes32 quoterId
    ) private view {
        (bool ok, bytes memory data) = address(app).staticcall(abi.encodeWithSelector(0x87982501, offerId));
        assertTrue(ok);
        assertEq(data.length, 18 * 32);
        bool isBuy = tokenOut == address(managedToken);
        assertEq(_word(data, 0), uint256(uint160(tokenIn)));
        assertEq(_word(data, 1), uint8(access));
        assertEq(_word(data, 2), uint8(isBuy ? OfferDirection.AssetToManaged : OfferDirection.ManagedToAsset));
        assertEq(_word(data, 3), instanceId);
        assertEq(_word(data, 4), uint8(execution));
        assertEq(bytes32(_word(data, 5)), quoterId);
        assertEq(bytes32(_word(data, 6)), feeConfigId);
        assertEq(bytes32(_word(data, 7)), proceedsVaultId);
        // Source vault: the sell's liquidity vault. A buy keeps its liquidity vault as destination.
        assertEq(bytes32(_word(data, 8)), isBuy ? bytes32(0) : liquidityVaultId);
        assertEq(_word(data, 9), uint256(uint160(tokenOut)));
        assertEq(_word(data, 10), isBuy ? 9 : 6);
        assertEq(_word(data, 11), isBuy ? 6 : 9);
        assertEq(_word(data, 12), 1); // enabled
        assertEq(_word(data, 13), 1); // exists
        assertEq(_word(data, 14), 0); // pressureQuoterId
        assertEq(_word(data, 15), 0); // pricerId
        assertEq(bytes32(_word(data, 16)), isBuy ? liquidityVaultId : bytes32(0)); // destinationVaultId
        assertEq(_word(data, 17), 0); // haircutVaultId: none of these is a Prop AMM sell
        // The typed getter decodes the same bytes.
        assertEq(keccak256(abi.encode(app.getOfferConfig(offerId))), keccak256(data));
    }

    function _word(bytes memory data, uint256 index) private pure returns (uint256 value) {
        assembly ("memory-safe") {
            value := mload(add(add(data, 0x20), mul(index, 0x20)))
        }
    }

    /// @dev The original derivation, restated here so the pin does not depend on `OnReIds`.
    function _legacyOfferId(address tokenIn, address tokenOut, OfferFlow flow) private pure returns (bytes32) {
        return keccak256(abi.encode(keccak256("onre.offer_config"), tokenIn, tokenOut, flow));
    }

    /// @dev `propAmmStates` is the thirteenth member of `LibOnReStorage.AppStorage`.
    function _propAmmSlot(bytes32 quoterId, uint256 offset) private view returns (bytes32) {
        uint256 mappingSlot = uint256(APP_STORAGE_LOCATION) + 12;
        return vm.load(address(app), bytes32(uint256(keccak256(abi.encode(quoterId, mappingSlot))) + offset));
    }

    function _offerSlot(bytes32 offerId, uint256 offset) private view returns (bytes32) {
        uint256 mappingSlot = uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX;
        return vm.load(address(app), bytes32(uint256(keccak256(abi.encode(offerId, mappingSlot))) + offset));
    }
}
