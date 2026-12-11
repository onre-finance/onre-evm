// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {
    ConfigurableVaultKind,
    OfferAccess,
    OfferDirection,
    OfferExecution,
    PricingDenomination,
    QuoterKind
} from "./OnReTypes.sol";

event ManagedTokenRegistered(address indexed managedToken, uint8 decimals);
event ManagedTokenDeployed(
    address indexed managedToken,
    address indexed admin,
    address indexed ccipAdmin,
    address implementation,
    string name,
    string symbol,
    uint8 decimals
);
event ManagedTokenEnabledSet(address indexed managedToken, bool enabled);
event ExcludedSupplyAddressAdded(address indexed managedToken, address indexed account);
event ExcludedSupplyAddressRemoved(address indexed managedToken, address indexed account);

event PricerCreated(bytes32 indexed pricerId, address indexed managedToken, PricingDenomination denomination);
/// @dev Emitted next to `PricerCreated`, which predates instance IDs. The instance is part of
/// the Pricer ID and is not stored, so this event is its on-chain record.
event PricerInstanceCreated(bytes32 indexed pricerId, uint64 instanceId);
event PricingVectorAdded(
    bytes32 indexed pricerId, uint64 startTime, uint64 baseTime, uint256 basePrice, uint256 apr, uint64 priceFixDuration
);
event PricingVectorDeleted(bytes32 indexed pricerId, uint64 startTime);
event PricingVectorEvicted(bytes32 indexed pricerId, uint64 startTime);
event AllPricingVectorsDeleted(bytes32 indexed pricerId, uint8 vectorsDeletedCount);
event PricerEnabledSet(bytes32 indexed pricerId, bool enabled);

event QuoterCreated(bytes32 indexed quoterId, QuoterKind indexed kind, uint64 indexed instanceId);
event QuoterEnabledSet(bytes32 indexed quoterId, bool enabled);
event PropAmmConfigured(
    bytes32 indexed quoterId,
    address indexed assetToken,
    address indexed managedToken,
    uint16 curvePegHaircutBps,
    uint32 curveExponentScaled,
    uint32 cadenceThreshold,
    uint32 cadenceWaveScaled,
    uint64 epochDurationSeconds,
    uint32 wallSensitivityScaled
);

event FeeConfigCreated(
    bytes32 indexed feeConfigId,
    uint64 indexed instanceId,
    uint16 basisPoints,
    uint256 minimumFeeAmount,
    bytes32 feeVaultId
);
event FeeConfigUpdated(bytes32 indexed feeConfigId, uint16 basisPoints, uint256 minimumFeeAmount, bytes32 feeVaultId);
event FeeConfigEnabledSet(bytes32 indexed feeConfigId, bool enabled);
/// @dev Emitted once per fee config, when it is bound to an input-token decimals value.
event FeeConfigTokenDecimalsSet(bytes32 indexed feeConfigId, uint8 tokenDecimals);

/// @dev `access` sits in the position that held the legacy `flow`; both encode as `uint8`. The
/// custody split added `destinationVaultId` and the paid-share burn `haircutVaultId`, each of which
/// changed the topic.
event OfferConfigCreated(
    bytes32 indexed offerConfigId,
    address indexed tokenIn,
    address indexed tokenOut,
    OfferAccess access,
    OfferDirection direction,
    bytes32 quoterId,
    bytes32 feeConfigId,
    bytes32 proceedsVaultId,
    bytes32 sourceVaultId,
    bytes32 destinationVaultId,
    bytes32 haircutVaultId
);
/// @dev Emitted next to `OfferConfigCreated`, which does not carry the instance ID or execution.
event OfferConfigModeSet(
    bytes32 indexed offerConfigId, uint64 instanceId, OfferAccess access, OfferExecution execution
);
event OfferConfigReferencesUpdated(
    bytes32 indexed offerConfigId,
    bytes32 quoterId,
    bytes32 feeConfigId,
    bytes32 proceedsVaultId,
    bytes32 sourceVaultId,
    bytes32 destinationVaultId,
    bytes32 haircutVaultId
);
event OfferConfigEnabledSet(bytes32 indexed offerConfigId, bool enabled);
event OfferPressureQuoterSet(bytes32 indexed offerConfigId, bytes32 previousPressureQuoterId, bytes32 pressureQuoterId);
/// @dev Zero means the managed token's canonical USD Pricer.
event OfferPricerSet(bytes32 indexed offerConfigId, bytes32 previousPricerId, bytes32 pricerId);
/// @dev `account` can now take the Whitelisted offer.
event OfferWhitelistEntryAdded(bytes32 indexed offerConfigId, address indexed account);
/// @dev `account` can no longer take the Whitelisted offer.
event OfferWhitelistEntryRemoved(bytes32 indexed offerConfigId, address indexed account);
/// @dev `access` sits in the position that held the legacy `flow`, as in `OfferConfigCreated`;
/// the topic is unchanged.
event OfferExecuted(
    bytes32 indexed offerConfigId,
    address indexed user,
    OfferAccess indexed access,
    uint256 grossInputAmount,
    uint256 feeAmount,
    uint256 netInputAmount,
    uint256 amountOut,
    uint256 price,
    uint256 liquidityRefillAmount,
    uint256 proceedsAmount
);

event FulfillmentRequested(
    bytes32 indexed fulfillmentRequestId,
    bytes32 indexed offerConfigId,
    address indexed user,
    uint64 requestId,
    uint256 inputAmount
);
event FulfillmentRequestCancelled(
    bytes32 indexed fulfillmentRequestId,
    bytes32 indexed offerConfigId,
    address indexed user,
    uint256 returnedAmount,
    address cancelledBy
);
event FulfillmentRequestFilled(
    bytes32 indexed fulfillmentRequestId,
    bytes32 indexed offerConfigId,
    address indexed user,
    uint256 fulfilledInputAmount,
    uint256 totalFulfilledInputAmount,
    uint256 feeAmount,
    uint256 amountOut,
    uint256 price,
    bool fullyFulfilled
);

event ConfigurableVaultCreated(
    bytes32 indexed vaultId,
    ConfigurableVaultKind indexed kind,
    uint64 indexed instanceId,
    address withdrawalDestination,
    uint16 refillTargetBps
);
event ConfigurableVaultUpdated(bytes32 indexed vaultId, address withdrawalDestination, uint16 refillTargetBps);
event LiquidityVaultSettingsSet(bytes32 indexed vaultId, uint16 refillShareBps, uint16 hardWallTargetBps);
event ConfigurableVaultAccrued(bytes32 indexed vaultId, address indexed token, uint256 amount, uint256 newBalance);
event ConfigurableVaultWithdrawn(
    bytes32 indexed vaultId, address indexed token, address indexed destination, uint256 amount
);

event BufferInitialized(
    address indexed managedToken,
    bytes32 indexed reserveVaultId,
    bytes32 managementFeeVaultId,
    bytes32 performanceFeeVaultId,
    uint64 timestamp
);
event BufferGrossAprUpdated(address indexed managedToken, uint64 oldGrossApr, uint64 newGrossApr);
event BufferFeeConfigUpdated(
    address indexed managedToken,
    uint16 oldManagementFeeBasisPoints,
    uint16 newManagementFeeBasisPoints,
    uint16 oldPerformanceFeeBasisPoints,
    uint16 newPerformanceFeeBasisPoints,
    bool oldPerformanceFeeHighWatermarkEnabled,
    bool newPerformanceFeeHighWatermarkEnabled
);
event BufferAccrued(
    address indexed managedToken,
    uint256 secondsElapsed,
    uint256 aprDelta,
    uint256 bufferMintAmount,
    uint256 reserveMintAmount,
    uint256 managementFeeMintAmount,
    uint256 performanceFeeMintAmount,
    uint256 oldPreviousSupply,
    uint256 newPreviousSupply,
    uint256 oldPerformanceFeeHighWatermark,
    uint256 newPerformanceFeeHighWatermark,
    uint256 currentNav,
    uint64 timestamp
);
event BufferSupplyChangeRecorded(
    address indexed managedToken,
    bool indexed isMint,
    uint256 amount,
    uint256 oldPreviousSupply,
    uint256 newPreviousSupply
);
event BufferBurnedForNav(
    address indexed managedToken,
    uint256 burnAmount,
    uint256 assetAdjustmentAmount,
    uint256 totalAssets,
    uint256 targetNav
);

event ApproverAdded(address indexed approver);
event ApproverRemoved(address indexed approver);
event PermissionlessSettlementAccountUpdated(address indexed previousAccount, address indexed newAccount);
event KillSwitchSet(bool isKilled);

event BossTransferStarted(address indexed currentBoss, address indexed pendingBoss);
event BossTransferCancelled(address indexed currentBoss, address indexed cancelledPendingBoss);
event BossTransferred(address indexed previousBoss, address indexed newBoss);

event UpgraderTransferStarted(address indexed currentUpgrader, address indexed pendingUpgrader);
event UpgraderTransferCancelled(address indexed currentUpgrader, address indexed cancelledPendingUpgrader);
event UpgraderTransferred(address indexed previousUpgrader, address indexed newUpgrader);
