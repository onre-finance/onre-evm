// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

error ZeroAddressError();
error InvalidAmountError();
error InvalidFeeError();
error InvalidBasisPointsError();
error InvalidTokenError();
error InvalidManagedTokenImplementationError(address implementation);
error InvalidDecimalsError();
error InvalidApprovalError();
error InvalidPermissionlessSettlementAccountError(address account);
error PermissionlessSettlementAccountNotSetError();
error InvalidOfferDirectionError();
error InvalidFlowQuoterError();
error TakeOfferDeadlineExpiredError(uint64 deadline);
error MinimumAmountOutNotMetError(uint256 minimumAmountOut, uint256 actualAmountOut);
error WorkerOfferRequiresFulfillmentRequestError(bytes32 offerConfigId);
error KilledError();
error ExactAssetTransferRequiredError(address asset, uint256 expectedAmount, uint256 receivedAmount);
error ExactAssetDebitRequiredError(address asset, uint256 expectedAmount, uint256 debitedAmount);
error ExcludedSupplyAddressAlreadyExistsError(address managedToken, address account);
error ExcludedSupplyAddressNotFoundError(address managedToken, address account);
error TooManyExcludedSupplyAddressesError(address managedToken);
error TokenNotRegisteredError(address managedToken);
error TokenAlreadyRegisteredError(address managedToken);
error PricerAlreadyExistsError(bytes32 pricerId);
error PricerNotFoundError(bytes32 pricerId);
error PricerDisabledError(bytes32 pricerId);
error InvalidOfferPricerError(bytes32 offerConfigId, bytes32 pricerId);
error QuoterAlreadyExistsError(bytes32 quoterId);
error QuoterNotFoundError(bytes32 quoterId);
error QuoterDisabledError(bytes32 quoterId);
error PropAmmConfigurationRequiredError();
error InvalidQuoterKindError(bytes32 quoterId, uint8 expectedKind, uint8 actualKind);
error UnsupportedQuoterKindError(bytes32 quoterId, uint8 kind);
error InvalidPropAmmPairError(bytes32 quoterId, address tokenIn, address tokenOut);
error InvalidOfferPressureQuoterError(bytes32 offerConfigId, bytes32 quoterId, bytes32 pressureQuoterId);
error FeeConfigAlreadyExistsError(bytes32 feeConfigId);
error FeeConfigNotFoundError(bytes32 feeConfigId);
error FeeConfigDisabledError(bytes32 feeConfigId);
error FeeConfigTokenDecimalsAlreadySetError(bytes32 feeConfigId, uint8 tokenDecimals);
error FeeConfigTokenDecimalsMismatchError(
    bytes32 feeConfigId, uint8 feeConfigTokenDecimals, uint8 offerTokenInDecimals
);
error ConfigurableVaultAlreadyExistsError(bytes32 vaultId);
error ConfigurableVaultNotFoundError(bytes32 vaultId);
error InvalidConfigurableVaultKindError(bytes32 vaultId, uint8 expectedKind, uint8 actualKind);
error UnsupportedConfigurableVaultKindError(uint8 kind);
error BufferAlreadyExistsError(address managedToken);
error BufferNotFoundError(address managedToken);
error InvalidBufferAprError(uint256 grossApr);
error InvalidBufferControllerError(address managedToken, address controller);
error BufferSupplyMismatchError(address managedToken, uint256 expectedSupply, uint256 actualSupply);
error BufferReserveExcludedFromSupplyError(address managedToken);
error InvalidAssetAdjustmentAmountError();
error NoBurnNeededError();
error MissingConfigurableVaultDestinationError(bytes32 vaultId);
error OfferConfigAlreadyExistsError(bytes32 offerConfigId);
error OfferConfigNotFoundError(bytes32 offerConfigId);
error OfferConfigDisabledError(bytes32 offerConfigId);
error OfferConfigNotMigratableError(bytes32 offerConfigId);
/// @dev The offer is still in its pre-instance-ID form; run `migrateOfferConfigs` first.
error OfferConfigMigrationRequiredError(bytes32 offerConfigId);
/// @dev A Whitelisted offer must use Instant execution.
error UnsupportedOfferExecutionError(bytes32 offerConfigId);
/// @dev Only Whitelisted offers have a whitelist.
error OfferNotWhitelistedError(bytes32 offerConfigId);
/// @dev The trader is not on the Whitelisted offer's whitelist.
error NotWhitelistedError(bytes32 offerConfigId, address account);
error WhitelistEntryAlreadyExistsError(bytes32 offerConfigId, address account);
error WhitelistEntryNotFoundError(bytes32 offerConfigId, address account);
error FulfillmentRequestAlreadyExistsError(bytes32 fulfillmentRequestId);
error FulfillmentRequestNotFoundError(bytes32 fulfillmentRequestId);
error FulfillmentAmountExceedsRemainingError(bytes32 fulfillmentRequestId, uint256 amount, uint256 remaining);
error LiquidityVaultRequiredError(bytes32 offerConfigId);
/// @dev A Prop AMM sell without a destination keeps its haircut in a Haircut vault, so it must name one.
error HaircutVaultRequiredError(bytes32 offerConfigId);
/// @dev Only a Prop AMM sell without a destination retains a haircut; every other offer names no Haircut vault.
error UnexpectedHaircutVaultError(bytes32 offerConfigId);
error InsufficientLiquidityError(bytes32 vaultId, address token, uint256 availableAmount, uint256 requiredAmount);
error ZeroBalanceError();
error InsufficientBalanceError(uint256 availableAmount, uint256 requestedAmount);
error UnauthorizedError(address sender);
error UnsupportedRoleError(bytes32 role);
error BossRoleManagedSeparatelyError();
error NotPendingBossError(address account);
error UpgraderRoleManagedSeparatelyError();
error NotPendingUpgraderError(address account);
error BothApproversFilledError();
error ApproverAlreadyExistsError(address approver);
error NotApproverError(address approver);
error NoChangeError();
error TooManyVectorsError();
error DuplicateVectorStartTimeError(uint64 startTime);
error InvalidVectorOrderError();
error VectorBaseTimeAfterStartTimeError(uint64 baseTime, uint64 startTime);
error VectorStartTimeInPastError(uint64 startTime, uint64 currentTime);
error VectorNotFoundError(uint64 startTime);
error VectorIndexOutOfBoundsError(uint8 vectorIndex, uint8 vectorCount);
error NoActiveVectorError(bytes32 pricerId);
error InvalidPricerAprError(uint64 apr);
