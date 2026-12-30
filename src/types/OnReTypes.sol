// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

enum PricingDenomination {
    Usd
}

/// @dev Legacy combined mode of offers created before instance IDs. It is in no ABI: its
/// ordinals only recognise such offers, whose IDs hashed the flow where the instance ID is
/// hashed now and whose access byte holds it (`migrateOfferConfigs`), and name the legacy
/// `flow` key of the setup configs. Its `Worker` (2) shares its value with
/// `OfferAccess.Whitelisted`.
enum OfferFlow {
    Permissioned,
    Permissionless,
    Worker
}

/// @notice Who may trade: users holding an approver signature, anyone, or the accounts the
/// boss has whitelisted on the offer.
/// @dev Ordinals match Solana's `OfferAccess`. `Whitelisted` (2) offers execute instantly only,
/// and an approval never opens them.
enum OfferAccess {
    Permissioned,
    Permissionless,
    Whitelisted
}

/// @notice How a trade settles: atomically in `takeOffer`, or as an escrowed request the worker fills.
enum OfferExecution {
    Instant,
    Worker
}

enum OfferDirection {
    AssetToManaged,
    ManagedToAsset
}

enum QuoterKind {
    Nav,
    /// @dev Deprecated alias of `Nav`. It cannot be removed: its ordinal is stored in existing
    /// quoters and hashed into quoter IDs. Access is a property of the offer, not of the quoter.
    NavPermissionless,
    PropAmm
}

enum ConfigurableVaultKind {
    Fee,
    Proceeds,
    Liquidity,
    BufferReserve,
    /// @dev Managed tokens a Prop AMM sell without a destination withheld as its haircut: kept as
    /// protocol revenue instead of burned. Withdrawn by the admin only, never refilled. Appended,
    /// so stored ordinals keep their meaning.
    Haircut
}

struct InitializeParams {
    /// @dev Initial DEFAULT_ADMIN_ROLE holder with full application authority.
    address boss;
    /// @dev Initial ADMIN_ROLE holder; can only enable the kill switch.
    address admin;
    /// @dev Initial WORKER_ROLE holder; can fulfill or administratively cancel requests.
    address worker;
    /// @dev Initial UPGRADER_ROLE holder; can execute Diamond cuts.
    address upgrader;
    address[] approvers;
}

struct ManagedTokenConfig {
    uint8 decimals;
    bool enabled;
    bool exists;
}

struct PricingVector {
    uint64 startTime;
    uint64 baseTime;
    uint64 basePrice;
    uint64 apr;
    uint64 priceFixDuration;
}

struct Pricer {
    PricingVector[10] vectors;
    address managedToken;
    PricingDenomination denomination;
    uint8 vectorCount;
    bool enabled;
    bool exists;
}

struct Quoter {
    QuoterKind kind;
    uint64 instanceId;
    bool enabled;
    bool exists;
}

struct PropAmmConfig {
    uint64 epochDurationSeconds;
    uint32 curveExponentScaled;
    uint32 cadenceThreshold;
    uint32 cadenceWaveScaled;
    uint32 wallSensitivityScaled;
    uint16 curvePegHaircutBps;
}

/// @dev Stored per quoter ID. Values are in asset base units. Existing states must keep their slot
/// layout: only append new fields at the end.
struct PropAmmState {
    uint256 currentSellValueStable;
    uint256 currentBuyValueStable;
    uint256 previousNetSellValueStable;
    PropAmmConfig config;
    address managedToken;
    uint64 epochStart;
    uint32 currentSellTradeCount;
    address assetToken;
    /// @dev Buy cadence count of the stored epoch. Packed into the free bytes of the `assetToken`
    /// slot, so states stored before it read zero.
    uint32 currentBuyTradeCount;
    /// @dev Net buys of the previous epoch, decaying like `previousNetSellValueStable`. Appended in
    /// a new slot, so states stored before it read zero.
    uint256 previousNetBuyValueStable;
    /// @dev Utilization the cadence wave of each direction starts from once that direction's trade
    /// count has reached `cadenceThreshold`, ramped below it. Scale 10,000 (10,000 = utilization 1.0,
    /// the maximum); a utilization, not basis points of haircut. Zero disables the shift. Appended in
    /// a new slot, so states stored before it read zero.
    uint32 cadenceU0MaxScaled;
}

struct FeeConfig {
    bytes32 feeVaultId;
    uint64 feeConfigId;
    uint16 basisPoints;
    bool enabled;
    bool exists;
    uint256 minimumFeeAmount;
    /// @dev Input-token decimals this config's `minimumFeeAmount` is denominated in. Zero means
    /// unbound: any offer may use the config. A nonzero value is set once and never changes, and
    /// only offers whose input token has these decimals may use the config. A 0-decimals input
    /// token therefore cannot be bound. Appended in a new slot, so existing configs read zero.
    uint8 tokenDecimals;
}

struct ConfigurableVault {
    ConfigurableVaultKind kind;
    uint64 vaultId;
    address withdrawalDestination;
    uint16 refillTargetBps;
    bool exists;
    /// @dev Share of a buy's net input routed to this Liquidity vault, capped by its remaining
    /// deficit to `refillTargetBps`; the rest goes to proceeds. Zero disables buy refills and
    /// 10,000 fills the whole deficit first. Appended in a new slot, so existing vaults read zero.
    uint16 refillShareBps;
    /// @dev Prop AMM hard-wall target as a fraction of managed-token TVL, separate from the refill
    /// target. Zero means no separate target; see `OnReMath._curveTargetBps`.
    uint16 hardWallTargetBps;
}

struct BufferState {
    bytes32 reserveVaultId;
    bytes32 managementFeeVaultId;
    bytes32 performanceFeeVaultId;
    uint256 previousSupply;
    uint256 performanceFeeHighWatermark;
    uint64 lastAccrualTimestamp;
    uint64 grossApr;
    uint16 managementFeeBasisPoints;
    uint16 performanceFeeBasisPoints;
    bool performanceFeeHighWatermarkEnabled;
    bool exists;
}

/// @dev Stored per offer ID. Existing offers must keep their slot layout: only pack new
/// fields into free bytes of a slot or append them after `exists`.
struct OfferConfig {
    address tokenIn;
    /// @dev Occupies the byte that held the legacy `OfferFlow`: Permissioned and Permissionless
    /// keep their values. A legacy Worker value (2) reads as `Whitelisted` until
    /// `migrateOfferConfigs` rewrites it; its stored `instanceId` does not reproduce its ID.
    OfferAccess access;
    OfferDirection direction;
    /// @dev Identity within the directed pair: the offer ID is derived from `(tokenIn, tokenOut, instanceId)`.
    uint64 instanceId;
    OfferExecution execution;
    bytes32 quoterId;
    bytes32 feeConfigId;
    bytes32 proceedsVaultId;
    /// @dev Output-token custody, a Liquidity vault: the output is paid from its inventory. Zero
    /// mints the managed output of a buy; a sell requires one. Holds what was `liquidityVaultId`.
    bytes32 sourceVaultId;
    address tokenOut;
    uint8 tokenOutDecimals;
    uint8 tokenInDecimals;
    bool enabled;
    bool exists;
    /// @dev Prop AMM quoter whose pair tracker records this offer's volume while a NAV quoter
    /// prices it; zero when unlinked. A Prop AMM-quoted offer always records into its own quoter.
    bytes32 pressureQuoterId;
    /// @dev Pricer that prices this offer's trades; zero selects the managed token's canonical
    /// USD Pricer (instance 0). Token-wide values never follow this choice.
    bytes32 pricerId;
    /// @dev Input-token custody, a Liquidity vault; zero when absent. A buy routes its refill
    /// share of the net input here, a sell the whole net managed input, which is then not burned.
    bytes32 destinationVaultId;
    /// @dev Haircut vault receiving the managed input a Prop AMM sell without a destination did not
    /// pay for, instead of burning it. Set exactly on those offers, zero on every other. An offer
    /// stored before this field reads zero and burns its whole net input, as it always did.
    bytes32 haircutVaultId;
}

struct MakeOfferConfigParams {
    address tokenIn;
    address tokenOut;
    uint64 instanceId;
    OfferAccess access;
    OfferExecution execution;
    bytes32 quoterId;
    bytes32 feeConfigId;
    bytes32 proceedsVaultId;
    /// @dev Zero mints a buy's output; required for a sell.
    bytes32 sourceVaultId;
    /// @dev Zero when absent.
    bytes32 destinationVaultId;
    /// @dev Required for a Prop AMM sell without a destination; zero for every other offer.
    bytes32 haircutVaultId;
    /// @dev Zero selects the managed token's canonical USD Pricer.
    bytes32 pricerId;
}

struct FulfillmentRequest {
    bytes32 offerConfigId;
    uint256 inputAmount;
    uint256 fulfilledInputAmount;
    uint64 requestId;
    address user;
    bool exists;
}

struct MarketStats {
    uint256 apy;
    uint256 circulatingSupply;
    uint256 nav;
    int256 navAdjustment;
    uint256 tvl;
    uint64 lastUpdatedAt;
    uint64 lastUpdatedBlock;
}

struct ApprovalMessage {
    address user;
    uint64 expiry;
}

struct TakeOfferParams {
    bytes32 offerConfigId;
    uint256 grossInputAmount;
    uint256 minimumAmountOut;
    uint64 deadline;
    ApprovalMessage approval;
    bytes signature;
}

struct QuoteResult {
    uint256 price;
    uint256 amountOut;
}

struct ExecutionAccounting {
    uint256 price;
    uint256 grossInputAmount;
    uint256 feeAmount;
    uint256 netInputAmount;
    uint256 amountOut;
    uint256 liquidityRefillAmount;
    uint256 proceedsAmount;
}
