// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {SetupOffers} from "../script/SetupOffers.s.sol";
import {MigrateOfferConfigs} from "../script/MigrateOfferConfigs.s.sol";
import {ApproveSettlementTokens} from "../script/ApproveSettlementTokens.s.sol";
import {DepositLiquidityVault} from "../script/DepositLiquidityVault.s.sol";
import {DisableOffer} from "../script/DisableOffer.s.sol";
import {OfferConfiguration} from "../script/base/OfferConfiguration.sol";
import {EnvironmentScript} from "../script/base/EnvironmentScript.sol";
import {IDiamondProxy} from "../src/generated/IDiamondProxy.sol";
import {IDiamondCut} from "../src/diamond/contracts/interfaces/IDiamondCut.sol";
import {ManagedToken} from "../src/ManagedToken.sol";
import {OnReIds} from "../src/libraries/OnReIds.sol";
import {LibOnReStorage} from "../src/diamond/LibOnReStorage.sol";
import {
    OfferConfigNotFoundError,
    OfferConfigDisabledError,
    MinimumAmountOutNotMetError,
    ConfigurableVaultNotFoundError,
    HaircutVaultRequiredError,
    InvalidFlowQuoterError,
    InvalidOfferDirectionError,
    LiquidityVaultRequiredError
} from "../src/types/OnReAppErrors.sol";
import {
    ConfigurableVault,
    ConfigurableVaultKind,
    ExecutionAccounting,
    InitializeParams,
    MakeOfferConfigParams,
    OfferConfig,
    OfferAccess,
    OfferExecution,
    OfferFlow,
    OfferDirection,
    Pricer,
    PricingVector,
    TakeOfferParams,
    PricingDenomination,
    QuoterKind,
    PropAmmConfig
} from "../src/types/OnReTypes.sol";
import {OnReDiamondTestHelper} from "./helpers/OnReDiamondTestHelper.sol";
import {MockUsd} from "./helpers/OnReAppTestBase.sol";

/// @dev A token whose reported decimals can change after an offer stored them.
contract MockMutableDecimals is ERC20 {
    uint8 private tokenDecimals = 6;

    constructor() ERC20("Mutable", "MUT") {}

    function setDecimals(uint8 newDecimals) external {
        tokenDecimals = newDecimals;
    }

    function decimals() public view override returns (uint8) {
        return tokenDecimals;
    }
}

contract OfferScriptHarness is SetupOffers {
    Environment internal environment;
    Configuration internal offerConfig;

    function configure(Environment memory env, Configuration memory config) external {
        environment = env;
        offerConfig = config;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function _loadOfferConfiguration() internal view override returns (Configuration memory) {
        return offerConfig;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }

    function transactionData(uint256 index) external view returns (bytes memory) {
        return _txs[index].data;
    }

    function runMatching(OfferAccess access, OfferExecution execution, OfferDirection direction, QuoterKind kind)
        external
    {
        _setupMatchingOffers(access, execution, direction, kind);
    }
}

contract DepositScriptHarness is DepositLiquidityVault {
    Environment internal environment;
    Configuration internal offerConfig;

    function configure(Environment memory env, Configuration memory config) external {
        environment = env;
        offerConfig = config;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function _loadOfferConfiguration() internal view override returns (Configuration memory) {
        return offerConfig;
    }
}

contract DisableOfferHarness is DisableOffer {
    Environment internal environment;

    function configure(Environment memory env) external {
        environment = env;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }

    function transactionData(uint256 index) external view returns (bytes memory) {
        return _txs[index].data;
    }
}

contract SettlementApprovalHarness is ApproveSettlementTokens {
    Environment internal environment;
    Configuration internal offerConfig;

    function configure(Environment memory env, Configuration memory config) external {
        environment = env;
        offerConfig = config;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function _loadOfferConfiguration() internal view override returns (Configuration memory) {
        return offerConfig;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }
}

contract MigrationScriptHarness is MigrateOfferConfigs {
    Environment internal environment;
    Configuration internal offerConfig;

    function configure(Environment memory env, Configuration memory config) external {
        environment = env;
        offerConfig = config;
    }

    function _loadEnvironment() internal view override returns (Environment memory) {
        return environment;
    }

    function _loadOfferConfiguration() internal view override returns (Configuration memory) {
        return offerConfig;
    }

    function transactionCount() external view returns (uint256) {
        return _txs.length;
    }

    function transactionData(uint256 index) external view returns (bytes memory) {
        return _txs[index].data;
    }
}

/// @dev The twelve-word `getOfferConfig` result of a Diamond before the cut.
struct PreCutOfferConfigView {
    address tokenIn;
    uint8 flow;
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

/// @dev Stands in for the pre-cut view facet: same selector, legacy return layout, same
/// not-found error.
contract PreCutOfferViewFacet {
    function getOfferConfig(bytes32 offerConfigId) external view returns (PreCutOfferConfigView memory) {
        OfferConfig storage offer = LibOnReStorage._appStorage().offerConfigs[offerConfigId];
        if (!offer.exists) revert OfferConfigNotFoundError(offerConfigId);
        return PreCutOfferConfigView({
            tokenIn: offer.tokenIn,
            flow: uint8(offer.access),
            direction: uint8(offer.direction),
            quoterId: offer.quoterId,
            feeConfigId: offer.feeConfigId,
            proceedsVaultId: offer.proceedsVaultId,
            liquidityVaultId: offer.sourceVaultId,
            tokenOut: offer.tokenOut,
            tokenOutDecimals: offer.tokenOutDecimals,
            tokenInDecimals: offer.tokenInDecimals,
            enabled: offer.enabled,
            exists: offer.exists
        });
    }
}

contract OfferConfigurationHarness is OfferConfiguration {
    function offerId(OfferDefinition memory offer) external pure returns (bytes32) {
        return _offerId(offer);
    }

    function parse(string memory json) external view returns (Configuration memory) {
        return _parseOfferConfiguration(json);
    }
}

contract OfferScriptsTest is Test, OnReDiamondTestHelper {
    bytes32 private constant APP_STORAGE_LOCATION = 0x31164558df59313d3ca3903acf513b2eda293f9424839a72cebf9d8c78813700;
    /// @dev `offerConfigs` is the seventh member of `LibOnReStorage.AppStorage`.
    uint256 private constant OFFER_CONFIGS_MEMBER_INDEX = 6;

    IDiamondProxy internal app;
    ManagedToken internal managed;
    MockUsd internal usdc;
    MockUsd internal usdg;
    OfferScriptHarness internal setupScript;
    EnvironmentScript.Environment internal environment;
    OfferConfiguration.Configuration internal config;
    address internal settlement = makeAddr("settlement");
    address internal user = makeAddr("user");

    function setUp() public {
        vm.warp(1_792_000_000);
        app = _deployDiamondApp(
            InitializeParams(address(this), makeAddr("admin"), makeAddr("worker"), address(this), new address[](0))
        );
        managed = ManagedToken(
            app.deployManagedToken(
                address(new ManagedToken()),
                "ONyc",
                "ONyc",
                9,
                address(this),
                address(this),
                new address[](0),
                new address[](0)
            )
        );
        usdc = new MockUsd();
        usdg = new MockUsd();
        environment = EnvironmentScript.Environment(block.chainid, address(app), address(this), settlement);
        config.pricers
            .push(
                OfferConfiguration.PricerDefinition(
                    "onyc-usd",
                    address(managed),
                    PricingDenomination.Usd,
                    PricingVector(0, 1_789_776_000, 1_146_935_367, 104_555, 86_400),
                    3600
                )
            );
        config.quoters
            .push(
                OfferConfiguration.QuoterDefinition(
                    "nav-permissionless",
                    QuoterKind.NavPermissionless,
                    0,
                    address(0),
                    address(0),
                    PropAmmConfig(0, 0, 0, 0, 0, 0),
                    0
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "fees", ConfigurableVaultKind.Fee, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "proceeds", ConfigurableVaultKind.Proceeds, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.feeConfigs.push(OfferConfiguration.FeeDefinition("buy-fee", 0, 0, 0, "fees", 0));
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdc-to-onyc",
                    address(managed),
                    address(usdc),
                    OfferDirection.AssetToManaged,
                    uint64(uint8(OfferFlow.Permissionless)),
                    OfferAccess.Permissionless,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav-permissionless",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdg-to-onyc",
                    address(managed),
                    address(usdg),
                    OfferDirection.AssetToManaged,
                    uint64(uint8(OfferFlow.Permissionless)),
                    OfferAccess.Permissionless,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav-permissionless",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        setupScript = new OfferScriptHarness();
        setupScript.configure(environment, config);
    }

    function test_SetupSharesPricerAndVaultsWithNoLiquidity() public {
        setupScript.run();
        OfferConfig memory a = app.getOfferConfig(_offer(address(usdc)));
        OfferConfig memory b = app.getOfferConfig(_offer(address(usdg)));
        assertEq(a.proceedsVaultId, b.proceedsVaultId);
        assertEq(a.feeConfigId, b.feeConfigId);
        assertEq(a.quoterId, b.quoterId);
        assertEq(a.sourceVaultId, bytes32(0));
        assertEq(b.sourceVaultId, bytes32(0));
        assertEq(a.destinationVaultId, bytes32(0));
        assertEq(b.destinationVaultId, bytes32(0));
        assertEq(uint8(a.access), uint8(OfferAccess.Permissionless));
        assertEq(uint8(b.access), uint8(OfferAccess.Permissionless));
        Pricer memory pricer = app.getPricer(OnReIds._usdPricerId(address(managed)));
        assertEq(pricer.vectorCount, 1);
        assertEq(pricer.vectors[0].baseTime, config.pricers[0].vector.baseTime);
        assertEq(pricer.vectors[0].basePrice, config.pricers[0].vector.basePrice);
        assertEq(pricer.vectors[0].apr, config.pricers[0].vector.apr);
        bytes32 liquidityId = OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0);
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, liquidityId));
        app.getConfigurableVault(liquidityId);
    }

    function test_TakeBothAssetsSeparatesProceedsAndEnforcesNetMinimum() public {
        config.feeConfigs[0].basisPoints = 20;
        setupScript.configure(environment, config);
        setupScript.run();
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        uint256 a = _buy(usdc, 1000e6);
        uint256 b = _buy(usdg, 500e6);
        bytes32 proceeds = OnReIds._configurableVaultId(ConfigurableVaultKind.Proceeds, 0);
        bytes32 fees = OnReIds._configurableVaultId(ConfigurableVaultKind.Fee, 0);
        assertEq(app.configurableVaultBalance(proceeds, address(usdc)), 998e6);
        assertEq(app.configurableVaultBalance(proceeds, address(usdg)), 499e6);
        assertEq(app.configurableVaultBalance(fees, address(usdc)), 2e6);
        assertEq(app.configurableVaultBalance(fees, address(usdg)), 1e6);
        assertEq(managed.balanceOf(user), a + b);
        assertEq(managed.balanceOf(settlement), 0);
        assertEq(usdc.balanceOf(settlement), 0);
        assertEq(usdg.balanceOf(settlement), 0);
    }

    function test_RerunCreatesNoAdditionalTransactionsOrVectors() public {
        setupScript.run();
        assertGt(setupScript.transactionCount(), 0);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
        assertEq(app.getPricer(OnReIds._usdPricerId(address(managed))).vectorCount, 1);
    }

    function test_CreateDisabledOffersAndRerunWithoutTransactions() public {
        for (uint256 i; i < config.offers.length; ++i) {
            config.offers[i].enabled = false;
        }
        setupScript.configure(environment, config);
        setupScript.run();
        uint256 count = setupScript.transactionCount();
        for (uint256 i; i < config.offers.length; ++i) {
            bytes32 offerId = _offer(config.offers[i].assetToken);
            assertFalse(app.getOfferConfig(offerId).enabled);
            // Each creation is immediately followed by its disable call in the prepared batch.
            uint256 createIndex = count - 2 * (config.offers.length - i);
            assertEq(bytes4(setupScript.transactionData(createIndex)), IDiamondProxy.makeOfferConfig.selector);
            assertEq(
                setupScript.transactionData(createIndex + 1),
                abi.encodeCall(IDiamondProxy.setOfferConfigEnabled, (offerId, false))
            );
            vm.expectRevert(abi.encodeWithSelector(OfferConfigDisabledError.selector, offerId));
            app.previewExecution(offerId, 1e6);
            TakeOfferParams memory params;
            params.offerConfigId = offerId;
            params.grossInputAmount = 1e6;
            params.deadline = uint64(block.timestamp + 60);
            vm.expectRevert(abi.encodeWithSelector(OfferConfigDisabledError.selector, offerId));
            vm.prank(user);
            app.takeOffer(params);
        }
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ConfigDisablesExistingOffersAndRerunDoesNothing() public {
        setupScript.run();
        for (uint256 i; i < config.offers.length; ++i) {
            config.offers[i].enabled = false;
        }
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 2);
        assertFalse(app.getOfferConfig(_offer(address(usdc))).enabled);
        assertFalse(app.getOfferConfig(_offer(address(usdg))).enabled);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ConfigExplicitlyReenablesOnlySelectedOffer() public {
        for (uint256 i; i < config.offers.length; ++i) {
            config.offers[i].enabled = false;
        }
        setupScript.configure(environment, config);
        setupScript.run();
        config.offers[0].enabled = true;
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 1);
        assertTrue(app.getOfferConfig(_offer(address(usdc))).enabled);
        assertFalse(app.getOfferConfig(_offer(address(usdg))).enabled);
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        assertGt(_buy(usdc, 1000e6), 0);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_DisableBeforeUpdatingReferencesAndKeepDisabled() public {
        setupScript.run();
        config.offers[0].enabled = false;
        config.offers[1].enabled = false;
        config.offers[1].destinationVault = "liquidity";
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(
            setupScript.transactionData(1),
            abi.encodeCall(IDiamondProxy.setOfferConfigEnabled, (_offer(address(usdc)), false))
        );
        assertEq(
            setupScript.transactionData(2),
            abi.encodeCall(IDiamondProxy.setOfferConfigEnabled, (_offer(address(usdg)), false))
        );
        // A destination-only change is one full reference update.
        OfferConfig memory usdgOffer = app.getOfferConfig(_offer(address(usdg)));
        assertEq(
            setupScript.transactionData(3),
            abi.encodeCall(
                IDiamondProxy.updateOfferConfigReferences,
                (
                    _offer(address(usdg)),
                    usdgOffer.quoterId,
                    usdgOffer.feeConfigId,
                    usdgOffer.proceedsVaultId,
                    bytes32(0),
                    OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0),
                    bytes32(0)
                )
            )
        );
        assertEq(setupScript.transactionCount(), 4);
        assertFalse(app.getOfferConfig(_offer(address(usdg))).enabled);
        // Further reference updates work without temporarily re-enabling the disabled offer.
        config.offers[1].destinationVault = "none";
        config.offers[1].sourceVault = "liquidity";
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 1);
        assertEq(bytes4(setupScript.transactionData(0)), IDiamondProxy.updateOfferConfigReferences.selector);
        assertFalse(app.getOfferConfig(_offer(address(usdg))).enabled);
        assertEq(app.getOfferConfig(_offer(address(usdg))).destinationVaultId, bytes32(0));
        assertEq(
            app.getOfferConfig(_offer(address(usdg))).sourceVaultId,
            OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0)
        );
    }

    function test_ExistingPricingMismatchIsNotSilentlyChanged() public {
        setupScript.run();
        config.pricers[0].vector.basePrice += 1;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing pricing vector differs; update pricing explicitly");
        setupScript.run();
        assertEq(app.getPricer(OnReIds._usdPricerId(address(managed))).vectors[0].basePrice, 1_146_935_367);
    }

    function test_ExistingOfferLiquidityReferenceIsRemoved() public {
        setupScript.run();
        bytes32 vault = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 0, address(this), 1000);
        bytes32 offerId = _offer(address(usdc));
        OfferConfig memory offer = app.getOfferConfig(offerId);
        app.updateOfferConfigReferences(
            offerId, offer.quoterId, offer.feeConfigId, offer.proceedsVaultId, vault, vault, bytes32(0)
        );
        setupScript.run();
        assertEq(app.getOfferConfig(offerId).sourceVaultId, bytes32(0));
        assertEq(app.getOfferConfig(offerId).destinationVaultId, bytes32(0));
    }

    function test_MissingUsdGSettlementApprovalRollsBackTake() public {
        setupScript.run();
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        vm.prank(settlement);
        usdg.approve(address(app), 0);
        usdg.mint(user, 1000e6);
        vm.prank(user);
        usdg.approve(address(app), 1000e6);
        TakeOfferParams memory params;
        params.offerConfigId = _offer(address(usdg));
        params.grossInputAmount = 1000e6;
        params.deadline = uint64(block.timestamp + 60);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, address(app), 0, 1000e6)
        );
        vm.prank(user);
        app.takeOffer(params);
        assertEq(usdg.balanceOf(user), 1000e6);
        assertEq(usdg.balanceOf(address(app)), 0);
        assertEq(managed.totalSupply(), 0);
    }

    function test_DuplicateOfferIdentityIsRejectedBeforeSetup() public {
        config.offers[1].assetToken = address(usdc);
        setupScript.configure(environment, config);
        vm.expectRevert("Duplicate component identity");
        setupScript.run();
    }

    function test_UnusedBufferVaultDefinitionsDoNotRequireInitialization() public {
        _addBufferVaultDefinitions();
        setupScript.configure(environment, config);
        setupScript.run();
        assertTrue(app.getOfferConfig(_offer(address(usdc))).enabled);
        bytes32 managementVault = OnReIds._bufferManagementFeeVaultId(address(managed));
        vm.expectRevert(abi.encodeWithSelector(ConfigurableVaultNotFoundError.selector, managementVault));
        app.getConfigurableVault(managementVault);
    }

    function test_ReferencingMissingBufferVaultRequiresInitialization() public {
        _addBufferVaultDefinitions();
        config.feeConfigs[0].feeVault = "onyc-management-fees";
        setupScript.configure(environment, config);
        vm.expectRevert("Initialize BUFFER before using its vaults");
        setupScript.run();
    }

    function test_OffersCanReuseBothNamedBufferFeeVaults() public {
        app.initializeBuffer(address(managed));
        bytes32 managementVault = OnReIds._bufferManagementFeeVaultId(address(managed));
        bytes32 performanceVault = OnReIds._bufferPerformanceFeeVaultId(address(managed));
        app.updateConfigurableVault(managementVault, address(this), 0);
        app.updateConfigurableVault(performanceVault, address(this), 0);
        _addBufferVaultDefinitions();
        config.feeConfigs[0].basisPoints = 20;
        config.feeConfigs[0].feeVault = "onyc-management-fees";
        config.feeConfigs.push(OfferConfiguration.FeeDefinition("usdg-fee", 1, 50, 0, "onyc-performance-fees", 0));
        config.offers[1].feeConfig = "usdg-fee";
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(app.getFeeConfig(app.getOfferConfig(_offer(address(usdc))).feeConfigId).feeVaultId, managementVault);
        assertEq(app.getFeeConfig(app.getOfferConfig(_offer(address(usdg))).feeConfigId).feeVaultId, performanceVault);
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        _buy(usdc, 1000e6);
        _buy(usdg, 1000e6);
        assertEq(app.configurableVaultBalance(managementVault, address(usdc)), 2e6);
        assertEq(app.configurableVaultBalance(performanceVault, address(usdg)), 5e6);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function _addBufferVaultDefinitions() private {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "onyc-buffer-reserve",
                    ConfigurableVaultKind.BufferReserve,
                    0,
                    address(this),
                    0,
                    0,
                    0,
                    address(managed)
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "onyc-management-fees", ConfigurableVaultKind.Fee, 1, address(this), 0, 0, 0, address(managed)
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "onyc-performance-fees", ConfigurableVaultKind.Fee, 2, address(this), 0, 0, 0, address(managed)
                )
            );
    }

    function test_CreatePermissionedAndWorkerOffersFromExplicitDefinitions() public {
        _addNavQuoter();
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdc-permissioned",
                    address(managed),
                    address(usdc),
                    OfferDirection.AssetToManaged,
                    uint64(uint8(OfferFlow.Permissioned)),
                    OfferAccess.Permissioned,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdg-worker",
                    address(managed),
                    address(usdg),
                    OfferDirection.ManagedToAsset,
                    uint64(uint8(OfferFlow.Worker)),
                    OfferAccess.Permissionless,
                    OfferExecution.Worker,
                    "onyc-usd",
                    "nav",
                    "buy-fee",
                    "proceeds",
                    "liquidity",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 permissioned =
            OnReIds._offerConfigId(address(usdc), address(managed), uint64(uint8(OfferFlow.Permissioned)));
        bytes32 worker = OnReIds._offerConfigId(address(managed), address(usdg), uint64(uint8(OfferFlow.Worker)));
        assertEq(uint8(app.getOfferConfig(permissioned).access), uint8(OfferAccess.Permissioned));
        // The legacy `worker` key is a permissionless worker offer.
        assertEq(uint8(app.getOfferConfig(worker).access), uint8(OfferAccess.Permissionless));
        assertEq(uint8(app.getOfferConfig(worker).execution), uint8(OfferExecution.Worker));
        assertEq(app.getOfferConfig(worker).tokenIn, address(managed));
        assertEq(
            app.getOfferConfig(worker).sourceVaultId, OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0)
        );
        assertEq(app.getOfferConfig(worker).destinationVaultId, bytes32(0));
        assertTrue(app.getOfferConfig(_offer(address(usdc))).enabled);
    }

    function test_TwoOffersUseIndependentQuotersFeesAndFeeVaults() public {
        config.feeConfigs[0].basisPoints = 20;
        config.quoters
            .push(
                OfferConfiguration.QuoterDefinition(
                    "usdg-nav",
                    QuoterKind.NavPermissionless,
                    1,
                    address(0),
                    address(0),
                    PropAmmConfig(0, 0, 0, 0, 0, 0),
                    0
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "usdg-fees", ConfigurableVaultKind.Fee, 1, address(this), 0, 0, 0, address(0)
                )
            );
        config.feeConfigs.push(OfferConfiguration.FeeDefinition("usdg-fee", 1, 50, 0, "usdg-fees", 0));
        config.offers[1].quoter = "usdg-nav";
        config.offers[1].feeConfig = "usdg-fee";
        setupScript.configure(environment, config);
        setupScript.run();
        OfferConfig memory a = app.getOfferConfig(_offer(address(usdc)));
        OfferConfig memory b = app.getOfferConfig(_offer(address(usdg)));
        assertTrue(a.quoterId != b.quoterId);
        assertTrue(a.feeConfigId != b.feeConfigId);
        assertEq(app.getFeeConfig(a.feeConfigId).basisPoints, 20);
        assertEq(app.getFeeConfig(b.feeConfigId).basisPoints, 50);
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        uint256 outputA = _buy(usdc, 1000e6);
        uint256 outputB = _buy(usdg, 1000e6);
        assertGt(outputA, outputB);
        assertEq(app.configurableVaultBalance(a.proceedsVaultId, address(usdc)), 998e6);
        assertEq(app.configurableVaultBalance(b.proceedsVaultId, address(usdg)), 995e6);
        bytes32 feesA = app.getFeeConfig(a.feeConfigId).feeVaultId;
        bytes32 feesB = app.getFeeConfig(b.feeConfigId).feeVaultId;
        assertTrue(feesA != feesB);
        assertEq(app.configurableVaultBalance(feesA, address(usdc)), 2e6);
        assertEq(app.configurableVaultBalance(feesA, address(usdg)), 0);
        assertEq(app.configurableVaultBalance(feesB, address(usdg)), 5e6);
        assertEq(app.configurableVaultBalance(feesB, address(usdc)), 0);
    }

    function test_RejectPricerForDifferentManagedTokenBeforeSetup() public {
        config.pricers[0].managedToken = address(usdg);
        setupScript.configure(environment, config);
        vm.expectRevert("Offer pricer must be managed token USD pricer");
        setupScript.run();
    }

    function test_RejectUnknownNamedReferenceBeforeSetup() public {
        config.offers[0].quoter = "missing";
        setupScript.configure(environment, config);
        vm.expectRevert("Unknown component reference: missing");
        setupScript.run();
    }

    function test_PermissionedOfferAcceptsTheConfiguredNavQuoter() public {
        config.offers[0].access = OfferAccess.Permissioned;
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(uint8(app.getOfferConfig(_offer(address(usdc))).access), uint8(OfferAccess.Permissioned));
    }

    function test_CreateWorkerBuyOffer() public {
        _addNavQuoter();
        config.offers[0].execution = OfferExecution.Worker;
        config.offers[0].quoter = "nav";
        setupScript.configure(environment, config);
        setupScript.run();
        OfferConfig memory offer = app.getOfferConfig(_offer(address(usdc)));
        assertEq(uint8(offer.access), uint8(OfferAccess.Permissionless));
        assertEq(uint8(app.getOfferConfig(_offer(address(usdc))).execution), uint8(OfferExecution.Worker));
        assertEq(uint8(offer.direction), uint8(OfferDirection.AssetToManaged));
    }

    function test_CreateConfiguredPropAmmQuoterAndOffer() public {
        config.quoters
            .push(
                OfferConfiguration.QuoterDefinition(
                    "prop-usdc",
                    QuoterKind.PropAmm,
                    0,
                    address(managed),
                    address(usdc),
                    PropAmmConfig(300, 19000, 20, 2000, 20000, 3650),
                    0
                )
            );
        config.offers[0].quoter = "prop-usdc";
        // A Prop AMM buy prices its curve against its destination, so it must name one.
        setupScript.configure(environment, config);
        vm.expectRevert(abi.encodeWithSelector(LiquidityVaultRequiredError.selector, _offer(address(usdc))));
        setupScript.run();
        config.offers[0].destinationVault = "liquidity";
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 quoterId = OnReIds._quoterId(QuoterKind.PropAmm, 0);
        assertEq(app.getOfferConfig(_offer(address(usdc))).quoterId, quoterId);
        assertEq(
            app.getOfferConfig(_offer(address(usdc))).destinationVaultId,
            OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0)
        );
        assertEq(app.getPropAmmState(quoterId).assetToken, address(usdc));
        assertGt(setupScript.transactionCount(), 0);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ParseBaseSepoliaIncludesThreeBufferVaultsAndNoBufferFeeConfigs() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.Configuration memory parsed = reader.parse(vm.readFile("script/config/base-sepolia.json"));
        assertEq(parsed.vaults.length, 7);
        assertEq(parsed.feeConfigs.length, 2);
        uint256 bufferVaults;
        for (uint256 i; i < parsed.vaults.length; ++i) {
            if (parsed.vaults[i].bufferManagedToken != address(0)) ++bufferVaults;
        }
        assertEq(bufferVaults, 3);
    }

    function test_ParseProductionNamedDefinitions() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.Configuration memory parsed =
            reader.parse(vm.readFile("script/config/ethereum-mainnet-live.json"));
        assertEq(parsed.pricers.length, 1);
        assertEq(parsed.pricers[0].name, "onyc-usd");
        assertEq(parsed.offers.length, 3);
        uint256 buys;
        uint256 sells;
        for (uint256 i; i < parsed.offers.length; ++i) {
            assertFalse(parsed.offers[i].enabled);
            assertEq(parsed.offers[i].pricer, "onyc-usd");
            assertEq(parsed.offers[i].managedToken, parsed.pricers[0].managedToken);
            assertEq(uint8(parsed.offers[i].access), uint8(OfferAccess.Permissionless));
            assertEq(uint8(parsed.offers[i].execution), uint8(OfferExecution.Instant));
            assertEq(parsed.offers[i].instanceId, 1);
            if (parsed.offers[i].direction == OfferDirection.AssetToManaged) {
                assertEq(parsed.offers[i].sourceVault, "none");
                assertEq(parsed.offers[i].destinationVault, "none");
                assertEq(parsed.offers[i].haircutVault, "none");
                buys++;
            } else {
                assertEq(parsed.offers[i].name, "onyc-to-usdg-prop");
                // The legacy `liquidityVault` key names a sell's source.
                assertEq(parsed.offers[i].sourceVault, "usdg-liquidity");
                assertEq(parsed.offers[i].destinationVault, "none");
                // A Prop AMM sell without a destination keeps its haircut.
                assertEq(parsed.offers[i].haircutVault, "haircut");
                assertEq(parsed.offers[i].feeConfig, "usdg-prop-fee");
                assertEq(parsed.offers[i].quoter, "usdg-prop-amm");
                sells++;
            }
        }
        assertEq(buys, 2);
        assertEq(sells, 1);
    }

    function test_DepositUsesNamedOfferAssetAndVault() public {
        _addUsdGLiquidityReference();
        setupScript.configure(environment, config);
        setupScript.run();
        DepositScriptHarness deposit = new DepositScriptHarness();
        deposit.configure(environment, config);
        usdg.mint(address(this), 10e6);
        usdc.mint(address(this), 7e6);
        deposit.run("usdg-to-onyc", 5e6);
        bytes32 vaultId = OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0);
        assertEq(app.configurableVaultBalance(vaultId, address(usdg)), 5e6);
        assertEq(app.configurableVaultBalance(vaultId, address(usdc)), 0);
        assertEq(usdg.balanceOf(address(this)), 5e6);
        assertEq(usdc.balanceOf(address(this)), 7e6);
    }

    function test_DepositRequiresExistingSafeFunds() public {
        _addUsdGLiquidityReference();
        setupScript.configure(environment, config);
        setupScript.run();
        DepositScriptHarness deposit = new DepositScriptHarness();
        deposit.configure(environment, config);
        vm.expectRevert("Safe asset balance below deposit amount");
        deposit.run("usdg-to-onyc", 5e6);
        assertEq(usdg.totalSupply(), 0);
    }

    function test_DepositRefusesABuyWithOnlyASourceVault() public {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers[1].sourceVault = "liquidity";
        DepositScriptHarness deposit = new DepositScriptHarness();
        deposit.configure(environment, config);
        vm.expectRevert("Buy offer has no destination vault; stock a source vault with depositConfigurableVault");
        deposit.run("usdg-to-onyc", 5e6);
    }

    function test_CompatibilityScriptSelectionUsesOfferDefinitions() public {
        _addNavQuoter();
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdc-permissioned",
                    address(managed),
                    address(usdc),
                    OfferDirection.AssetToManaged,
                    uint64(uint8(OfferFlow.Permissioned)),
                    OfferAccess.Permissioned,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        setupScript.configure(environment, config);
        setupScript.runMatching(
            OfferAccess.Permissioned, OfferExecution.Instant, OfferDirection.AssetToManaged, QuoterKind.Nav
        );
        bytes32 permissionedId =
            OnReIds._offerConfigId(address(usdc), address(managed), uint64(uint8(OfferFlow.Permissioned)));
        assertEq(uint8(app.getOfferConfig(permissionedId).access), uint8(OfferFlow.Permissioned));
        assertEq(app.getOfferConfig(permissionedId).tokenIn, address(usdc));
        assertEq(app.getPricer(OnReIds._usdPricerId(address(managed))).managedToken, address(managed));
    }

    function _addUsdGLiquidityReference() private {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers[1].destinationVault = "liquidity";
    }

    function test_SetupAppliesLiquidityVaultSettingsAndRerunDoesNothing() public {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 1_000, 3_000, 500, address(0)
                )
            );
        config.offers[1].destinationVault = "liquidity";
        setupScript.configure(environment, config);
        setupScript.run();
        ConfigurableVault memory vault =
            app.getConfigurableVault(OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0));
        assertEq(vault.refillTargetBps, 1_000);
        assertEq(vault.refillShareBps, 3_000);
        assertEq(vault.hardWallTargetBps, 500);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_SetupAppliesTheCadenceStartShiftToANewPropAmmAndRerunDoesNothing() public {
        _addUsdGPropAmmSell("haircut");
        config.quoters[config.quoters.length - 1].cadenceU0MaxScaled = 1_000;
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(app.getPropAmmState(OnReIds._quoterId(QuoterKind.PropAmm, 0)).cadenceU0MaxScaled, 1_000);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ExistingCadenceStartShiftMismatchIsNotSilentlyChanged() public {
        _addUsdGPropAmmSell("haircut");
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 quoterId = OnReIds._quoterId(QuoterKind.PropAmm, 0);
        assertEq(app.getPropAmmState(quoterId).cadenceU0MaxScaled, 0);
        config.quoters[config.quoters.length - 1].cadenceU0MaxScaled = 1_000;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing Prop AMM config differs");
        setupScript.run();
    }

    function test_ParserReadsTheOptionalCadenceStartShift() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        string memory head =
            '{"pricers":{},"vaults":{},"feeConfigs":{},"offers":{},"quoters":{"a":{"kind":"propAmm","instanceId":0,"managedToken":"0x0000000000000000000000000000000000000001","assetToken":"0x0000000000000000000000000000000000000002","config":{"epochDurationSeconds":300,"curveExponentScaled":19000,"cadenceThreshold":20,"cadenceWaveScaled":2000,"wallSensitivityScaled":20000,"curvePegHaircutBps":3650}';
        assertEq(reader.parse(string.concat(head, "}}}")).quoters[0].cadenceU0MaxScaled, 0);
        assertEq(
            reader.parse(string.concat(head, ',"cadenceU0MaxScaled":1000}}}')).quoters[0].cadenceU0MaxScaled, 1_000
        );
    }

    /// @dev Inside `config` the value would otherwise be ignored and the shift stay off.
    function test_ParserRejectsACadenceStartShiftInsideThePropAmmConfig() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        vm.expectRevert("Set cadenceU0MaxScaled next to the Prop AMM config, not inside it");
        reader.parse(
            '{"pricers":{},"vaults":{},"feeConfigs":{},"offers":{},"quoters":{"a":{"kind":"propAmm","instanceId":0,"managedToken":"0x0000000000000000000000000000000000000001","assetToken":"0x0000000000000000000000000000000000000002","config":{"epochDurationSeconds":300,"curveExponentScaled":19000,"cadenceThreshold":20,"cadenceWaveScaled":2000,"wallSensitivityScaled":20000,"curvePegHaircutBps":3650,"cadenceU0MaxScaled":1000}}}}'
        );
    }

    /// @dev The committed deployments keep today's pricing: no config turns the start shift on.
    function test_CommittedConfigsLeaveTheCadenceStartShiftOff() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        string[3] memory files = [
            "script/config/ethereum-mainnet-live.json",
            "script/config/ethereum-mainnet-test.json",
            "script/config/base-sepolia.json"
        ];
        for (uint256 f; f < files.length; ++f) {
            OfferConfiguration.Configuration memory parsed = reader.parse(vm.readFile(files[f]));
            for (uint256 i; i < parsed.quoters.length; ++i) {
                assertEq(parsed.quoters[i].cadenceU0MaxScaled, 0);
            }
        }
    }

    function test_ExistingLiquidityVaultSettingsMismatchIsNotSilentlyChanged() public {
        _addUsdGLiquidityReference();
        setupScript.configure(environment, config);
        setupScript.run();
        config.vaults[config.vaults.length - 1].refillShareBps = 3_000;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing vault differs from config");
        setupScript.run();
    }

    function test_SetupBindsANewFeeConfigRightAfterCreatingIt() public {
        config.feeConfigs[0].tokenDecimals = 6;
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 feeId = OnReIds._feeConfigId(0);
        assertEq(app.getFeeConfig(feeId).tokenDecimals, 6);
        bool found;
        for (uint256 i; i < setupScript.transactionCount(); ++i) {
            if (bytes4(setupScript.transactionData(i)) != IDiamondProxy.createFeeConfig.selector) continue;
            assertEq(
                setupScript.transactionData(i + 1),
                abi.encodeCall(IDiamondProxy.setFeeConfigTokenDecimals, (feeId, uint8(6)))
            );
            found = true;
        }
        assertTrue(found);
        // Both 6-decimal offers were created on the bound config and trade.
        vm.warp(block.timestamp + 3600);
        _approveSettlement();
        assertGt(_buy(usdc, 1000e6), 0);
        assertGt(_buy(usdg, 1000e6), 0);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_SetupBindsAnExistingUnboundFeeConfig() public {
        setupScript.run();
        bytes32 feeId = OnReIds._feeConfigId(0);
        assertEq(app.getFeeConfig(feeId).tokenDecimals, 0);

        config.feeConfigs[0].tokenDecimals = 6;
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 1);
        assertEq(
            setupScript.transactionData(0), abi.encodeCall(IDiamondProxy.setFeeConfigTokenDecimals, (feeId, uint8(6)))
        );
        assertEq(app.getFeeConfig(feeId).tokenDecimals, 6);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ExistingFeeConfigBindingMismatchStopsSetup() public {
        // A second config that no offer uses, so only the binding check applies to it.
        config.feeConfigs.push(OfferConfiguration.FeeDefinition("spare-fee", 1, 0, 0, "fees", 6));
        config.feeConfigs[0].tokenDecimals = 6;
        setupScript.configure(environment, config);
        setupScript.run();

        config.feeConfigs[1].tokenDecimals = 9;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing fee config tokenDecimals differ from config");
        setupScript.run();

        // A config entry left at 0 does not unbind a bound config either.
        config.feeConfigs[1].tokenDecimals = 6;
        config.feeConfigs[0].tokenDecimals = 0;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing fee config tokenDecimals differ from config");
        setupScript.run();
        assertEq(app.getFeeConfig(OnReIds._feeConfigId(0)).tokenDecimals, 6);
    }

    function test_RejectOfferWhoseFeeConfigDecimalsDifferBeforeSetup() public {
        config.feeConfigs[0].tokenDecimals = 9;
        setupScript.configure(environment, config);
        vm.expectRevert("Offer input token decimals differ from its fee config tokenDecimals");
        setupScript.run();
    }

    function test_FilteredSetupChecksFeeBindingAgainstOffersItDoesNotProcess() public {
        // `buy-fee` is shared by the two 6-decimal buys and a 9-decimal sell.
        _addUsdGSellOnBuyFee();
        config.feeConfigs[0].tokenDecimals = 6;
        setupScript.configure(environment, config);
        // The buy-only selection does not set up the sell, but it would still bind `buy-fee`.
        vm.expectRevert("Offer input token decimals differ from its fee config tokenDecimals");
        setupScript.runMatching(
            OfferAccess.Permissionless,
            OfferExecution.Instant,
            OfferDirection.AssetToManaged,
            QuoterKind.NavPermissionless
        );
        vm.expectRevert("Offer input token decimals differ from its fee config tokenDecimals");
        setupScript.run();

        // Unbound, the same selection sets up only the buys and leaves the config unbound.
        config.feeConfigs[0].tokenDecimals = 0;
        setupScript.configure(environment, config);
        setupScript.runMatching(
            OfferAccess.Permissionless,
            OfferExecution.Instant,
            OfferDirection.AssetToManaged,
            QuoterKind.NavPermissionless
        );
        assertEq(app.getFeeConfig(OnReIds._feeConfigId(0)).tokenDecimals, 0);
        assertTrue(app.getOfferConfig(_offer(address(usdc))).exists);
    }

    function test_ExistingOfferIsCheckedAgainstItsStoredInputDecimals() public {
        MockMutableDecimals token = new MockMutableDecimals();
        // First in the list, so its check runs before the other offers'.
        config.offers[0].assetToken = address(token);
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 offerId = _offer(address(token));
        assertEq(app.getOfferConfig(offerId).tokenInDecimals, 6);

        // The token now reports 9, which would match a 9-decimal binding, but the offer stored 6.
        token.setDecimals(9);
        config.feeConfigs[0].tokenDecimals = 9;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing offer stored input decimals differ from the token's decimals");
        setupScript.run();
        config.feeConfigs[0].tokenDecimals = 6;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing offer stored input decimals differ from the token's decimals");
        setupScript.run();
    }

    function _addUsdGSellOnBuyFee() private {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "onyc-to-usdg",
                    address(managed),
                    address(usdg),
                    OfferDirection.ManagedToAsset,
                    1,
                    OfferAccess.Permissionless,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav-permissionless",
                    "buy-fee",
                    "proceeds",
                    "liquidity",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
    }

    function test_ParserReadsOptionalFeeConfigTokenDecimals() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.Configuration memory parsed = reader.parse(
            '{"pricers":{},"quoters":{},"vaults":{},"feeConfigs":{"a":{"instanceId":0,"basisPoints":0,"minimumFeeAmount":0,"feeVault":"v"},"b":{"instanceId":1,"basisPoints":0,"minimumFeeAmount":0,"feeVault":"v","tokenDecimals":6}},"offers":{}}'
        );
        assertEq(parsed.feeConfigs[0].tokenDecimals, 0);
        assertEq(parsed.feeConfigs[1].tokenDecimals, 6);

        vm.expectRevert("Fee config tokenDecimals exceeds maximum");
        reader.parse(
            '{"pricers":{},"quoters":{},"vaults":{},"feeConfigs":{"a":{"instanceId":0,"basisPoints":0,"minimumFeeAmount":0,"feeVault":"v","tokenDecimals":19}},"offers":{}}'
        );
    }

    function test_ProductionConfigsLeaveFeeConfigsUnbound() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        string[3] memory files = [
            "script/config/ethereum-mainnet-live.json",
            "script/config/ethereum-mainnet-test.json",
            "script/config/base-sepolia.json"
        ];
        for (uint256 f; f < files.length; ++f) {
            OfferConfiguration.Configuration memory parsed = reader.parse(vm.readFile(files[f]));
            for (uint256 i; i < parsed.feeConfigs.length; ++i) {
                assertEq(parsed.feeConfigs[i].tokenDecimals, 0);
            }
        }
    }

    function test_ParserRejectsLiquiditySettingsOnOtherVaultKinds() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        vm.expectRevert("Only Liquidity vaults have refillShareBps or hardWallTargetBps");
        reader.parse(
            '{"pricers":{},"quoters":{},"vaults":{"proceeds":{"kind":"proceeds","instanceId":0,"withdrawalDestination":"0x0000000000000000000000000000000000000001","refillTargetBps":0,"hardWallTargetBps":500}},"feeConfigs":{},"offers":{}}'
        );
    }

    function test_ParserRejectsUnknownFlow() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        vm.expectRevert("Unknown offer flow");
        reader.parse(
            '{"pricers":{},"quoters":{},"vaults":{},"feeConfigs":{},"offers":{"bad":{"managedToken":"0x0000000000000000000000000000000000000001","assetToken":"0x0000000000000000000000000000000000000002","direction":"assetToManaged","flow":"typo"}}}'
        );
    }

    function test_ProductionOffersResolveToTheirLiveIds() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.Configuration memory parsed =
            reader.parse(vm.readFile("script/config/ethereum-mainnet-live.json"));

        // Pinned in OnReOfferCompatibility.t.sol: the IDs these offers were created with.
        assertEq(
            reader.offerId(parsed.offers[_index(parsed, "usdc-to-onyc")]),
            0xc157e1b42a0d156ed9cdf581d84aa25bcc7f4791874ea5bedcbeddd05fda1cbd
        );
        assertEq(
            reader.offerId(parsed.offers[_index(parsed, "usdg-to-onyc")]),
            0x97e2af726c8996c5cf593102de2f73798fe2edb30b4cb1c120e29446fc1b35cc
        );
        assertEq(
            reader.offerId(parsed.offers[_index(parsed, "onyc-to-usdg-prop")]),
            0x86092dbbf68dd31d80637436a5709cacee0b8dfc80749269d769089ca48b1535
        );
    }

    function test_ParserReadsInstanceIdAccessAndExecution() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.OfferDefinition memory offer =
            reader.parse(_offerJson('"instanceId":7,"access":"permissioned","execution":"worker"')).offers[0];

        assertEq(offer.instanceId, 7);
        assertEq(uint8(offer.access), uint8(OfferAccess.Permissioned));
        assertEq(uint8(offer.execution), uint8(OfferExecution.Worker));
    }

    function test_ParserMapsALegacyFlowToItsInstance() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.OfferDefinition memory offer = reader.parse(_offerJson('"flow":"permissioned"')).offers[0];
        assertEq(offer.instanceId, 0);
        assertEq(uint8(offer.access), uint8(OfferAccess.Permissioned));
        assertEq(uint8(offer.execution), uint8(OfferExecution.Instant));

        offer = reader.parse(_offerJson('"flow":"permissionless"')).offers[0];
        assertEq(offer.instanceId, 1);
        assertEq(uint8(offer.access), uint8(OfferAccess.Permissionless));
        assertEq(uint8(offer.execution), uint8(OfferExecution.Instant));

        offer = reader.parse(_offerJson('"flow":"worker"')).offers[0];
        assertEq(offer.instanceId, 2);
        assertEq(uint8(offer.access), uint8(OfferAccess.Permissionless));
        assertEq(uint8(offer.execution), uint8(OfferExecution.Worker));
    }

    function test_ParserMapsTheLegacyLiquidityVaultByDirection() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        // A buy's liquidity vault was where its refill went: its destination.
        OfferConfiguration.OfferDefinition memory offer =
            reader.parse(_custodyJson("assetToManaged", '"liquidityVault":"pool"')).offers[0];
        assertEq(offer.sourceVault, "none");
        assertEq(offer.destinationVault, "pool");
        // A sell's liquidity vault was where its output came from: its source.
        offer = reader.parse(_custodyJson("managedToAsset", '"liquidityVault":"pool"')).offers[0];
        assertEq(offer.sourceVault, "pool");
        assertEq(offer.destinationVault, "none");
    }

    function test_ParserReadsSourceAndDestinationVaults() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.OfferDefinition memory offer =
            reader.parse(_custodyJson("managedToAsset", '"sourceVault":"out","destinationVault":"in"')).offers[0];
        assertEq(offer.sourceVault, "out");
        assertEq(offer.destinationVault, "in");
        offer = reader.parse(_custodyJson("assetToManaged", '"destinationVault":"in"')).offers[0];
        assertEq(offer.sourceVault, "none");
        assertEq(offer.destinationVault, "in");
        offer = reader.parse(_custodyJson("assetToManaged", '"sourceVault":"out"')).offers[0];
        assertEq(offer.sourceVault, "out");
        assertEq(offer.destinationVault, "none");
    }

    function test_ParserRejectsMixedOrMissingCustodyKeys() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        vm.expectRevert("Use either liquidityVault or sourceVault and destinationVault");
        reader.parse(_custodyJson("managedToAsset", '"liquidityVault":"pool","sourceVault":"pool"'));
        vm.expectRevert("Use either liquidityVault or sourceVault and destinationVault");
        reader.parse(_custodyJson("assetToManaged", '"liquidityVault":"pool","destinationVault":"pool"'));
        vm.expectRevert("Offer custody vaults not set");
        reader.parse(_custodyJson("assetToManaged", '"comment":"no custody keys"'));
    }

    function test_ParserReadsTheOptionalHaircutVault() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.OfferDefinition memory offer =
            reader.parse(_custodyJson("managedToAsset", '"sourceVault":"out","haircutVault":"cut"')).offers[0];
        assertEq(offer.sourceVault, "out");
        assertEq(offer.haircutVault, "cut");
        offer = reader.parse(_custodyJson("managedToAsset", '"sourceVault":"out"')).offers[0];
        assertEq(offer.haircutVault, "none");

        OfferConfiguration.Configuration memory parsed = reader.parse(
            '{"pricers":{},"quoters":{},"vaults":{"cut":{"kind":"haircut","instanceId":3,"withdrawalDestination":"0x0000000000000000000000000000000000000003","refillTargetBps":0}},"feeConfigs":{},"offers":{}}'
        );
        assertEq(uint8(parsed.vaults[0].kind), uint8(ConfigurableVaultKind.Haircut));
        assertEq(parsed.vaults[0].instanceId, 3);
    }

    /// @dev The Safe step after the cut for a live Prop AMM sell that predates the Haircut vault:
    /// naming one in the config makes setup create the vault and update the offer's references.
    function test_SetupGivesAPropAmmSellItsHaircutVault() public {
        _addUsdGPropAmmSell("haircut");
        setupScript.configure(environment, config);
        setupScript.run();
        bytes32 offerId = OnReIds._offerConfigId(address(managed), address(usdg), 1);
        bytes32 haircutVaultId = OnReIds._configurableVaultId(ConfigurableVaultKind.Haircut, 0);
        assertEq(app.getOfferConfig(offerId).haircutVaultId, haircutVaultId);
        assertEq(uint8(app.getConfigurableVault(haircutVaultId).kind), uint8(ConfigurableVaultKind.Haircut));
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);

        // An offer stored before the field reads zero; setup restores the configured vault.
        uint256 slot =
            uint256(keccak256(abi.encode(offerId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX)));
        vm.store(address(app), bytes32(slot + 9), bytes32(0));
        OfferConfig memory offer = app.getOfferConfig(offerId);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 1);
        assertEq(
            setupScript.transactionData(0),
            abi.encodeCall(
                IDiamondProxy.updateOfferConfigReferences,
                (
                    offerId,
                    offer.quoterId,
                    offer.feeConfigId,
                    offer.proceedsVaultId,
                    offer.sourceVaultId,
                    bytes32(0),
                    haircutVaultId
                )
            )
        );
        assertEq(app.getOfferConfig(offerId).haircutVaultId, haircutVaultId);
    }

    function test_SetupRefusesAPropAmmSellWithoutAHaircutVault() public {
        _addUsdGPropAmmSell("none");
        setupScript.configure(environment, config);
        vm.expectRevert(
            abi.encodeWithSelector(
                HaircutVaultRequiredError.selector, OnReIds._offerConfigId(address(managed), address(usdg), 1)
            )
        );
        setupScript.run();
    }

    function _addUsdGPropAmmSell(string memory haircutVault) private {
        config.quoters
            .push(
                OfferConfiguration.QuoterDefinition(
                    "prop-usdg",
                    QuoterKind.PropAmm,
                    0,
                    address(managed),
                    address(usdg),
                    PropAmmConfig(300, 19000, 20, 2000, 20000, 3650),
                    0
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "haircut", ConfigurableVaultKind.Haircut, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "onyc-to-usdg",
                    address(managed),
                    address(usdg),
                    OfferDirection.ManagedToAsset,
                    1,
                    OfferAccess.Permissionless,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "prop-usdg",
                    "buy-fee",
                    "proceeds",
                    "liquidity",
                    "none",
                    haircutVault,
                    true,
                    new address[](0)
                )
            );
    }

    function test_SetupCreatesAnOfferWithItsDestinationAndRerunDoesNothing() public {
        config.vaults
            .push(
                OfferConfiguration.VaultDefinition(
                    "liquidity", ConfigurableVaultKind.Liquidity, 0, address(this), 0, 0, 0, address(0)
                )
            );
        config.offers[1].destinationVault = "liquidity";
        setupScript.configure(environment, config);
        setupScript.run();
        for (uint256 i; i < setupScript.transactionCount(); ++i) {
            // Creation sets the destination; no reference update follows.
            assertTrue(bytes4(setupScript.transactionData(i)) != IDiamondProxy.updateOfferConfigReferences.selector);
        }
        OfferConfig memory offer = app.getOfferConfig(_offer(address(usdg)));
        assertEq(offer.sourceVaultId, bytes32(0));
        assertEq(offer.destinationVaultId, OnReIds._configurableVaultId(ConfigurableVaultKind.Liquidity, 0));
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_ParserRejectsAmbiguousOrIncompleteOfferModes() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();

        vm.expectRevert("Use either flow or access and execution");
        reader.parse(_offerJson('"flow":"worker","instanceId":2,"access":"permissionless","execution":"worker"'));
        vm.expectRevert("Offer access and execution not set");
        reader.parse(_offerJson('"instanceId":2,"access":"permissionless"'));
        vm.expectRevert("Unknown offer access");
        reader.parse(_offerJson('"instanceId":2,"access":"typo","execution":"instant"'));
        vm.expectRevert("Unknown offer execution");
        reader.parse(_offerJson('"instanceId":2,"access":"permissionless","execution":"typo"'));
    }

    function test_ParserReadsAWhitelistedOfferAndItsWhitelist() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();
        OfferConfiguration.OfferDefinition memory offer = reader.parse(
            _offerJson(
                '"instanceId":9,"access":"whitelisted","execution":"instant","whitelist":["0x0000000000000000000000000000000000000003","0x0000000000000000000000000000000000000004"]'
            )
        )
        .offers[0];
        assertEq(uint8(offer.access), uint8(OfferAccess.Whitelisted));
        assertEq(offer.whitelist.length, 2);
        assertEq(offer.whitelist[0], address(3));
        assertEq(offer.whitelist[1], address(4));

        // The key is optional, and existing entries without it read an empty whitelist.
        offer = reader.parse(_offerJson('"instanceId":9,"access":"whitelisted","execution":"instant"')).offers[0];
        assertEq(offer.whitelist.length, 0);
        offer = reader.parse(_offerJson('"flow":"worker"')).offers[0];
        assertEq(offer.whitelist.length, 0);
    }

    function test_ParserRejectsAWhitelistOutsideWhitelistedInstantOffers() public {
        OfferConfigurationHarness reader = new OfferConfigurationHarness();

        vm.expectRevert("Only whitelisted offers have a whitelist");
        reader.parse(
            _offerJson(
                '"instanceId":9,"access":"permissioned","execution":"instant","whitelist":["0x0000000000000000000000000000000000000003"]'
            )
        );
        // The key is rejected even when empty.
        vm.expectRevert("Only whitelisted offers have a whitelist");
        reader.parse(_offerJson('"instanceId":9,"access":"permissionless","execution":"instant","whitelist":[]'));
        vm.expectRevert("Whitelisted offers require instant execution");
        reader.parse(_offerJson('"instanceId":9,"access":"whitelisted","execution":"worker"'));
        // The legacy flow key has no whitelisted form.
        vm.expectRevert("Unknown offer flow");
        reader.parse(_offerJson('"flow":"whitelisted"'));
    }

    function test_SetupCreatesAWhitelistedOfferAndAddsItsAccounts() public {
        address router = makeAddr("router");
        config.offers[0].instanceId = 9;
        config.offers[0].access = OfferAccess.Whitelisted;
        config.offers[0].quoter = "nav-permissionless";
        config.offers[0].whitelist = new address[](2);
        config.offers[0].whitelist[0] = user;
        config.offers[0].whitelist[1] = router;
        setupScript.configure(environment, config);
        setupScript.run();

        bytes32 offerId = OnReIds._offerConfigId(address(usdc), address(managed), 9);
        assertEq(uint8(app.getOfferConfig(offerId).access), uint8(OfferAccess.Whitelisted));
        assertTrue(app.isWhitelisted(offerId, user));
        assertTrue(app.isWhitelisted(offerId, router));
        bytes memory expected = abi.encodeCall(IDiamondProxy.addToWhitelist, (offerId, router));
        bool prepared;
        for (uint256 i; i < setupScript.transactionCount(); ++i) {
            if (keccak256(setupScript.transactionData(i)) == keccak256(expected)) prepared = true;
        }
        assertTrue(prepared);

        // A listed account is not added again, and an entry the config drops is kept.
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
        config.offers[0].whitelist = new address[](1);
        config.offers[0].whitelist[0] = user;
        setupScript.configure(environment, config);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
        assertTrue(app.isWhitelisted(offerId, router));
    }

    function test_RejectExistingOfferWithDifferentMode() public {
        setupScript.run();
        // Same pair and instance ID as the live permissionless offer.
        config.offers[0].access = OfferAccess.Permissioned;
        setupScript.configure(environment, config);

        vm.expectRevert("Existing offer mode differs; choose another instanceId");
        setupScript.run();
    }

    function test_SetupRefusesAnUnmigratedLegacyWorkerOfferDeclaredWhitelisted() public {
        setupScript.run();
        // A permissionless worker offer at instance 2 of the USDC buy pair, as the legacy
        // layout stored it: flow 2 in the access byte, no instance ID, Instant execution.
        OfferConfig memory live = app.getOfferConfig(_offer(address(usdc)));
        bytes32 legacyId = app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: address(usdc),
                tokenOut: address(managed),
                instanceId: 2,
                access: OfferAccess.Permissionless,
                execution: OfferExecution.Worker,
                quoterId: live.quoterId,
                feeConfigId: live.feeConfigId,
                proceedsVaultId: live.proceedsVaultId,
                sourceVaultId: bytes32(0),
                destinationVaultId: bytes32(0),
                haircutVaultId: bytes32(0),
                pricerId: bytes32(0)
            })
        );
        app.setOfferConfigEnabled(legacyId, false);
        _storeLegacyFirstSlot(legacyId, address(usdc), OfferFlow.Worker);
        assertEq(uint8(app.getOfferConfig(legacyId).access), uint8(OfferAccess.Whitelisted));

        // The config declares a whitelisted, enabled offer at that ID, with no whitelist.
        config.offers[0].instanceId = 2;
        config.offers[0].access = OfferAccess.Whitelisted;
        setupScript.configure(environment, config);
        vm.expectRevert("Existing offer is not migrated; run migrateOfferConfigs first");
        setupScript.run();
        assertFalse(app.getOfferConfig(legacyId).enabled);

        // Once migrated it is a permissionless worker offer, and the mode check names the mistake.
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = legacyId;
        app.migrateOfferConfigs(ids);
        vm.expectRevert("Existing offer mode differs; choose another instanceId");
        setupScript.run();
    }

    function test_SetupAcceptsMigratedAndInstanceZeroLegacyOffers() public {
        config.offers[0].instanceId = 0;
        config.offers[0].access = OfferAccess.Permissioned;
        setupScript.configure(environment, config);
        setupScript.run();
        // Instance 0 offers were stored identically by the legacy layout and need no migration.
        bytes32 permissionedId = OnReIds._offerConfigId(address(usdc), address(managed), 0);
        _storeLegacyFirstSlot(permissionedId, address(usdc), OfferFlow.Permissioned);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);

        // A legacy permissionless offer is accepted again once migrated.
        _storeLegacyFirstSlot(_offer(address(usdg)), address(usdg), OfferFlow.Permissionless);
        vm.expectRevert("Existing offer is not migrated; run migrateOfferConfigs first");
        setupScript.run();
        bytes32[] memory ids = new bytes32[](1);
        ids[0] = _offer(address(usdg));
        app.migrateOfferConfigs(ids);
        setupScript.run();
        assertEq(setupScript.transactionCount(), 0);
    }

    function test_MigrationScriptPreparesTheCallBeforeTheCut() public {
        setupScript.run();
        _storeLegacyFirstSlot(_offer(address(usdc)), address(usdc), OfferFlow.Permissionless);
        // A configured offer not yet on chain exercises the pre-cut not-found path.
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdc-to-onyc-whitelisted",
                    address(managed),
                    address(usdc),
                    OfferDirection.AssetToManaged,
                    9,
                    OfferAccess.Whitelisted,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav-permissionless",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        _restorePreCutViews();

        MigrationScriptHarness migration = new MigrationScriptHarness();
        migration.configure(environment, config);
        migration.run();

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = _offer(address(usdc));
        ids[1] = _offer(address(usdg));
        assertEq(migration.transactionCount(), 1);
        assertEq(migration.transactionData(0), abi.encodeCall(IDiamondProxy.migrateOfferConfigs, (ids)));
        // Not simulated: the legacy offer's first slot still has no instance ID above direction.
        bytes32 firstSlot = vm.load(
            address(app), keccak256(abi.encode(ids[0], uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX))
        );
        assertEq(uint256(firstSlot) >> 176, 0);
    }

    function test_MigrationScriptSkipsOffersNotYetCreated() public {
        setupScript.run();
        config.offers
            .push(
                OfferConfiguration.OfferDefinition(
                    "usdc-to-onyc-whitelisted",
                    address(managed),
                    address(usdc),
                    OfferDirection.AssetToManaged,
                    9,
                    OfferAccess.Whitelisted,
                    OfferExecution.Instant,
                    "onyc-usd",
                    "nav-permissionless",
                    "buy-fee",
                    "proceeds",
                    "none",
                    "none",
                    "none",
                    true,
                    new address[](0)
                )
            );
        MigrationScriptHarness migration = new MigrationScriptHarness();
        migration.configure(environment, config);
        migration.run();

        bytes32[] memory ids = new bytes32[](2);
        ids[0] = _offer(address(usdc));
        ids[1] = _offer(address(usdg));
        assertEq(migration.transactionCount(), 1);
        assertEq(migration.transactionData(0), abi.encodeCall(IDiamondProxy.migrateOfferConfigs, (ids)));
    }

    function test_MigrationScriptStopsWhenNoConfiguredOfferExists() public {
        MigrationScriptHarness migration = new MigrationScriptHarness();
        migration.configure(environment, config);
        vm.expectRevert("No configured offer exists on chain; nothing to migrate");
        migration.run();
    }

    /// @dev Makes the Diamond look as it does before the cut: no `migrateOfferConfigs`, and a
    /// `getOfferConfig` that returns the legacy twelve-word view under the same selector.
    function _restorePreCutViews() private {
        bytes4[] memory removed = new bytes4[](1);
        removed[0] = IDiamondProxy.migrateOfferConfigs.selector;
        bytes4[] memory replaced = new bytes4[](1);
        replaced[0] = IDiamondProxy.getOfferConfig.selector;
        IDiamondCut.FacetCut[] memory cut = new IDiamondCut.FacetCut[](2);
        cut[0] = IDiamondCut.FacetCut({
            facetAddress: address(0), action: IDiamondCut.FacetCutAction.Remove, functionSelectors: removed
        });
        cut[1] = IDiamondCut.FacetCut({
            facetAddress: address(new PreCutOfferViewFacet()),
            action: IDiamondCut.FacetCutAction.Replace,
            functionSelectors: replaced
        });
        IDiamondCut(address(app)).diamondCut(cut, address(0), "");
        // Shorter than the eighteen-word `OfferConfig` the typed binding decodes.
        assertEq(_preCutOfferView(_offer(address(usdc))).length, 12 * 32);
    }

    function _preCutOfferView(bytes32 offerId) private view returns (bytes memory result) {
        bool ok;
        (ok, result) = address(app).staticcall(abi.encodeCall(IDiamondProxy.getOfferConfig, (offerId)));
        assertTrue(ok);
    }

    function test_DisableOfferDisablesAnEnabledOffer() public {
        setupScript.run();
        bytes32 offerId = _offer(address(usdc));
        assertTrue(app.getOfferConfig(offerId).enabled);

        DisableOfferHarness disable = new DisableOfferHarness();
        disable.configure(environment);
        disable.run(offerId);

        assertEq(disable.transactionCount(), 1);
        assertEq(disable.transactionData(0), abi.encodeCall(IDiamondProxy.setOfferConfigEnabled, (offerId, false)));
        // The simulation ran as the Safe.
        assertFalse(app.getOfferConfig(offerId).enabled);
    }

    function test_DisableOfferEndsCleanlyWhenAlreadyDisabled() public {
        setupScript.run();
        bytes32 offerId = _offer(address(usdc));
        app.setOfferConfigEnabled(offerId, false);

        DisableOfferHarness disable = new DisableOfferHarness();
        disable.configure(environment);
        disable.run(offerId);

        assertEq(disable.transactionCount(), 0);
        assertFalse(app.getOfferConfig(offerId).enabled);
    }

    function test_RevertWhen_DisableOfferTargetsAMissingOffer() public {
        setupScript.run();
        bytes32 missing = OnReIds._offerConfigId(address(usdc), address(managed), 99);
        DisableOfferHarness disable = new DisableOfferHarness();
        disable.configure(environment);

        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missing));
        disable.run(missing);
    }

    function test_DisableOfferWorksBeforeTheCut() public {
        setupScript.run();
        bytes32 offerId = _offer(address(usdc));
        _restorePreCutViews();

        DisableOfferHarness disable = new DisableOfferHarness();
        disable.configure(environment);
        disable.run(offerId);
        assertEq(disable.transactionCount(), 1);
        assertEq(disable.transactionData(0), abi.encodeCall(IDiamondProxy.setOfferConfigEnabled, (offerId, false)));
        assertFalse(abi.decode(_preCutOfferView(offerId), (PreCutOfferConfigView)).enabled);

        // Run again: the offer is now disabled, which also ends cleanly before the cut.
        disable.run(offerId);
        assertEq(disable.transactionCount(), 0);

        bytes32 missing = OnReIds._offerConfigId(address(usdc), address(managed), 99);
        vm.expectRevert(abi.encodeWithSelector(OfferConfigNotFoundError.selector, missing));
        disable.run(missing);
    }

    function _storeLegacyFirstSlot(bytes32 offerId, address tokenIn, OfferFlow flow) private {
        uint256 firstSlot = uint256(uint160(tokenIn)) | uint256(uint8(flow)) << 160;
        firstSlot |= uint256(uint8(OfferDirection.AssetToManaged)) << 168;
        vm.store(
            address(app),
            keccak256(abi.encode(offerId, uint256(APP_STORAGE_LOCATION) + OFFER_CONFIGS_MEMBER_INDEX)),
            bytes32(firstSlot)
        );
    }

    function test_MigrationScriptCoversEveryConfiguredOffer() public {
        setupScript.run();
        MigrationScriptHarness migration = new MigrationScriptHarness();
        migration.configure(environment, config);

        migration.run();

        assertEq(migration.transactionCount(), 1);
        assertEq(app.getOfferConfig(_offer(address(usdc))).instanceId, 1);
        assertEq(uint8(app.getOfferConfig(_offer(address(usdc))).access), uint8(OfferFlow.Permissionless));
    }

    function _offerJson(string memory mode) private pure returns (string memory) {
        return string.concat(
            '{"pricers":{},"quoters":{},"vaults":{},"feeConfigs":{},"offers":{"offer":{"managedToken":"0x0000000000000000000000000000000000000001","assetToken":"0x0000000000000000000000000000000000000002","direction":"assetToManaged",',
            mode,
            ',"pricer":"p","quoter":"q","feeConfig":"f","proceedsVault":"v","liquidityVault":"none","enabled":true}}}'
        );
    }

    /// @dev One offer with the given direction; `custody` replaces the vault keys.
    function _custodyJson(string memory direction, string memory custody) private pure returns (string memory) {
        return string.concat(
            '{"pricers":{},"quoters":{},"vaults":{},"feeConfigs":{},"offers":{"offer":{"managedToken":"0x0000000000000000000000000000000000000001","assetToken":"0x0000000000000000000000000000000000000002","direction":"',
            direction,
            '","instanceId":1,"access":"permissionless","execution":"instant","pricer":"p","quoter":"q","feeConfig":"f","proceedsVault":"v",',
            custody,
            ',"enabled":true}}}'
        );
    }

    function _index(OfferConfiguration.Configuration memory parsed, string memory name) private pure returns (uint256) {
        for (uint256 i; i < parsed.offers.length; ++i) {
            if (keccak256(bytes(parsed.offers[i].name)) == keccak256(bytes(name))) return i;
        }
        revert("offer not found");
    }

    function _addNavQuoter() private {
        config.quoters
            .push(
                OfferConfiguration.QuoterDefinition(
                    "nav", QuoterKind.Nav, 0, address(0), address(0), PropAmmConfig(0, 0, 0, 0, 0, 0), 0
                )
            );
    }

    function test_SettlementApprovalsResetPartialAllowancesAndSkipDuplicates() public {
        vm.prank(settlement);
        usdc.approve(address(app), 1);
        SettlementApprovalHarness approvals = new SettlementApprovalHarness();
        approvals.configure(environment, config);
        approvals.run();
        assertEq(approvals.transactionCount(), 4); // reset + USDC, ONyc once, USDG
        assertEq(usdc.allowance(settlement, address(app)), type(uint256).max);
        assertEq(usdg.allowance(settlement, address(app)), type(uint256).max);
        assertEq(managed.allowance(settlement, address(app)), type(uint256).max);
        approvals.run();
        assertEq(approvals.transactionCount(), 0);
    }

    function _approveSettlement() private {
        SettlementApprovalHarness approvals = new SettlementApprovalHarness();
        approvals.configure(environment, config);
        approvals.run();
    }

    function _offer(address asset) private view returns (bytes32) {
        return OnReIds._offerConfigId(asset, address(managed), uint64(uint8(OfferFlow.Permissionless)));
    }

    function _buy(MockUsd asset, uint256 input) private returns (uint256 output) {
        asset.mint(user, input);
        vm.prank(user);
        asset.approve(address(app), input);
        ExecutionAccounting memory preview = app.previewExecution(_offer(address(asset)), input);
        TakeOfferParams memory params;
        params.offerConfigId = _offer(address(asset));
        params.grossInputAmount = input;
        params.deadline = uint64(block.timestamp + 60);
        params.minimumAmountOut = preview.amountOut + 1;
        vm.expectRevert(
            abi.encodeWithSelector(MinimumAmountOutNotMetError.selector, preview.amountOut + 1, preview.amountOut)
        );
        vm.prank(user);
        app.takeOffer(params);
        params.minimumAmountOut = preview.amountOut;
        vm.prank(user);
        output = app.takeOffer(params);
        assertEq(output, preview.amountOut);
    }
}
