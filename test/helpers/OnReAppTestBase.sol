// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Test} from "forge-std/Test.sol";
import {IDiamondProxy} from "../../src/generated/IDiamondProxy.sol";
import {IManagedToken} from "../../src/IManagedToken.sol";
import {ManagedToken} from "../../src/ManagedToken.sol";
import {LibOnRePropAmmMath} from "../../src/libraries/LibOnRePropAmmMath.sol";
import {
    ApprovalMessage,
    ConfigurableVaultKind,
    InitializeParams,
    MakeOfferConfigParams,
    OfferAccess,
    OfferExecution,
    OfferFlow,
    PricingDenomination,
    PricingVector,
    PropAmmConfig,
    QuoterKind,
    TakeOfferParams
} from "../../src/types/OnReTypes.sol";
import {OnReDiamondTestHelper} from "./OnReDiamondTestHelper.sol";

abstract contract OnReAppTestBase is Test, OnReDiamondTestHelper {
    bytes32 internal constant APPROVAL_TYPEHASH = keccak256("ApprovalMessage(address user,uint64 expiry)");
    bytes32 internal constant APP_STORAGE_LOCATION = 0x31164558df59313d3ca3903acf513b2eda293f9424839a72cebf9d8c78813700;
    uint256 internal constant APPROVER_KEY = 0xA11CE;

    IDiamondProxy internal app;
    ManagedToken internal managedToken;
    address internal managedTokenImplementation;
    MockUsd internal usd;

    address internal worker = makeAddr("worker");
    address internal admin = makeAddr("admin");
    address internal user = makeAddr("user");
    address internal permissionlessSettlementAccount = makeAddr("permissionlessSettlementAccount");
    address internal vaultDestination = makeAddr("vaultDestination");
    address internal approver;

    bytes32 internal pricerId;
    bytes32 internal navQuoterId;
    bytes32 internal navPermissionlessQuoterId;
    bytes32 internal feeVaultId;
    bytes32 internal proceedsVaultId;
    bytes32 internal liquidityVaultId;
    bytes32 internal haircutVaultId;
    bytes32 internal feeConfigId;
    bytes32 internal permissionedOfferId;
    bytes32 internal permissionlessOfferId;
    bytes32 internal workerOfferId;

    function setUp() public virtual {
        vm.warp(1);
        approver = vm.addr(APPROVER_KEY);

        address[] memory approvers = new address[](1);
        approvers[0] = approver;
        managedTokenImplementation = address(new ManagedToken());
        app = _deployDiamondApp(
            InitializeParams({
                boss: address(this), admin: admin, worker: worker, upgrader: makeAddr("upgrader"), approvers: approvers
            })
        );

        managedToken = _deployManagedTokenThroughDiamond(9);
        usd = new MockUsd();

        app.setPermissionlessSettlementAccount(permissionlessSettlementAccount);
        _approvePermissionlessSettlementToken(address(usd));
        _approvePermissionlessSettlementToken(address(managedToken));
        pricerId = app.createPricer(address(managedToken), PricingDenomination.Usd);
        app.addPricingVector(
            pricerId, PricingVector({startTime: 1, baseTime: 1, basePrice: 1e9, apr: 0, priceFixDuration: 1 days})
        );

        navQuoterId = app.createQuoter(QuoterKind.Nav, 0);
        navPermissionlessQuoterId = app.createQuoter(QuoterKind.NavPermissionless, 0);

        feeVaultId = app.createConfigurableVault(ConfigurableVaultKind.Fee, 0, vaultDestination, 0);
        proceedsVaultId = app.createConfigurableVault(ConfigurableVaultKind.Proceeds, 0, vaultDestination, 0);
        liquidityVaultId = app.createConfigurableVault(ConfigurableVaultKind.Liquidity, 0, vaultDestination, 0);
        haircutVaultId = app.createConfigurableVault(ConfigurableVaultKind.Haircut, 0, vaultDestination, 0);
        feeConfigId = app.createFeeConfig(0, 100, 0, feeVaultId);

        permissionedOfferId = _makeOffer(
            address(usd), address(managedToken), OfferFlow.Permissioned, navQuoterId, feeConfigId, liquidityVaultId
        );
        permissionlessOfferId = _makeOffer(
            address(usd),
            address(managedToken),
            OfferFlow.Permissionless,
            navPermissionlessQuoterId,
            feeConfigId,
            liquidityVaultId
        );
        workerOfferId = _makeOffer(
            address(managedToken), address(usd), OfferFlow.Worker, navQuoterId, feeConfigId, liquidityVaultId
        );
    }

    /// @dev `liquidityVault` has the meaning the single liquidity vault had before custody was split:
    /// a sell's source, or a buy's destination. A Prop AMM sell, which has no destination here, keeps
    /// its haircut in the shared Haircut vault.
    function _makeOffer(
        address tokenIn,
        address tokenOut,
        OfferFlow flow,
        bytes32 quoter,
        bytes32 feeConfig,
        bytes32 liquidityVault
    ) internal returns (bytes32) {
        bool isSell = _isRegisteredManagedToken(tokenIn);
        return app.makeOfferConfig(
            MakeOfferConfigParams({
                tokenIn: tokenIn,
                tokenOut: tokenOut,
                instanceId: uint64(uint8(flow)),
                access: flow == OfferFlow.Permissioned ? OfferAccess.Permissioned : OfferAccess.Permissionless,
                execution: flow == OfferFlow.Worker ? OfferExecution.Worker : OfferExecution.Instant,
                quoterId: quoter,
                feeConfigId: feeConfig,
                proceedsVaultId: proceedsVaultId,
                sourceVaultId: isSell ? liquidityVault : bytes32(0),
                destinationVaultId: isSell ? bytes32(0) : liquidityVault,
                haircutVaultId: isSell && _isPropAmmQuoter(quoter) ? haircutVaultId : bytes32(0),
                pricerId: bytes32(0)
            })
        );
    }

    /// @dev Reads `managedTokenConfigs[token].exists` from storage, so a pending `vm.expectRevert`
    /// still applies to the call that follows.
    function _isRegisteredManagedToken(address token) internal view returns (bool) {
        bytes32 slot = keccak256(abi.encode(token, APP_STORAGE_LOCATION));
        return (uint256(vm.load(address(app), slot)) >> 16) & 0xff != 0;
    }

    /// @dev Reads `quoters[quoter].kind` from storage, for the same reason as `_isRegisteredManagedToken`.
    function _isPropAmmQuoter(bytes32 quoter) internal view returns (bool) {
        bytes32 slot = keccak256(abi.encode(quoter, uint256(APP_STORAGE_LOCATION) + 2));
        return uint8(uint256(vm.load(address(app), slot))) == uint8(QuoterKind.PropAmm);
    }

    function _createConfiguredPropAmm(uint64 instanceId, PropAmmConfig memory config)
        internal
        returns (bytes32 quoterId)
    {
        quoterId = app.createQuoter(QuoterKind.PropAmm, instanceId);
        app.configurePropAmm(quoterId, address(usd), address(managedToken), config);
    }

    function _fundAndApproveUsd(address account, uint256 amount) internal {
        usd.mint(account, amount);
        vm.prank(account);
        usd.approve(address(app), amount);
    }

    function _approvePermissionlessSettlementToken(address token) internal {
        vm.prank(permissionlessSettlementAccount);
        IERC20(token).approve(address(app), type(uint256).max);
    }

    function _basePropAmmTestConfig() internal pure returns (PropAmmConfig memory) {
        return PropAmmConfig({
            curvePegHaircutBps: 700,
            curveExponentScaled: 25_000,
            cadenceThreshold: 20,
            cadenceWaveScaled: 10_000,
            epochDurationSeconds: 86_400,
            wallSensitivityScaled: 20_000
        });
    }

    function _depositLiquidity(uint256 amount) internal {
        usd.mint(address(this), amount);
        usd.approve(address(app), amount);
        app.depositConfigurableVault(liquidityVaultId, address(usd), amount);
    }

    function _takeOfferParams(bytes32 offerConfigId, uint256 grossInputAmount)
        internal
        view
        returns (TakeOfferParams memory params)
    {
        params.offerConfigId = offerConfigId;
        params.grossInputAmount = grossInputAmount;
        params.deadline = uint64(block.timestamp + 1 days);
    }

    function _permissionedTakeOfferParams(
        bytes32 offerConfigId,
        uint256 grossInputAmount,
        ApprovalMessage memory approval,
        bytes memory signature
    ) internal view returns (TakeOfferParams memory params) {
        params = _takeOfferParams(offerConfigId, grossInputAmount);
        params.approval = approval;
        params.signature = signature;
    }

    function _signApproval(ApprovalMessage memory approval) internal view returns (bytes memory) {
        return _signApprovalWithKey(approval, APPROVER_KEY);
    }

    function _signApprovalWithKey(ApprovalMessage memory approval, uint256 key) internal view returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _approvalDigest(approval));
        return abi.encodePacked(r, s, v);
    }

    function _approvalDigest(ApprovalMessage memory approval) internal view returns (bytes32) {
        bytes32 domainTypehash =
            keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
        bytes32 domainSeparator =
            keccak256(abi.encode(domainTypehash, keccak256("OnReApp"), keccak256("1"), block.chainid, address(app)));
        bytes32 structHash = keccak256(abi.encode(APPROVAL_TYPEHASH, approval.user, approval.expiry));
        return keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash));
    }

    function _deployToken(address burner) internal returns (ManagedToken token) {
        return _deployToken(burner, 9);
    }

    function _deployToken(address burner, uint8 decimals_) internal returns (ManagedToken token) {
        address[] memory initialMinters = new address[](2);
        initialMinters[0] = address(this);
        initialMinters[1] = burner;
        address[] memory initialBurners = new address[](1);
        initialBurners[0] = burner;
        IManagedToken.InitializeParams memory params = IManagedToken.InitializeParams({
            name: "OnRe USD",
            symbol: "ONusd",
            decimals: decimals_,
            admin: address(this),
            ccipAdmin: address(this),
            killSwitchController: address(app),
            initialMinters: initialMinters,
            initialBurners: initialBurners
        });
        token = ManagedToken(
            address(new ERC1967Proxy(managedTokenImplementation, abi.encodeCall(ManagedToken.initialize, (params))))
        );
    }

    function _deployManagedTokenThroughDiamond(uint8 decimals_) internal returns (ManagedToken token) {
        address[] memory initialMinters = new address[](1);
        initialMinters[0] = address(this);
        token = ManagedToken(
            app.deployManagedToken(
                managedTokenImplementation,
                "OnRe USD",
                "ONusd",
                decimals_,
                address(this),
                address(this),
                initialMinters,
                new address[](0)
            )
        );
    }
}

contract PropAmmMathHarness {
    uint256 private constant HARD_WALL_SCALE = 1_000_000_000_000;

    function baseCurveOutput(uint256 rawAmount, uint256 effectiveLiquidity, uint16 pegBps, uint32 exponent)
        external
        pure
        returns (uint256)
    {
        uint256 utilization = rawAmount * HARD_WALL_SCALE / effectiveLiquidity;
        uint256 haircut = LibOnRePropAmmMath._redemptionHaircutScaled(utilization, pegBps, exponent);
        return rawAmount * (HARD_WALL_SCALE - haircut) / HARD_WALL_SCALE;
    }

    function cadenceTarget(uint256 utilization, uint256 waveYScaled) external pure returns (uint256) {
        return LibOnRePropAmmMath._cadenceWaveTargetHaircutScaled(utilization, waveYScaled);
    }

    function utilizationPower(uint256 utilization, uint32 exponentScaled) external pure returns (uint256) {
        return LibOnRePropAmmMath._utilizationPowerScaled(utilization, exponentScaled);
    }
}

contract MockUsd is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }
}

contract MockHighDecimals is ERC20 {
    constructor() ERC20("High Decimals", "HIGH") {}

    function decimals() public pure override returns (uint8) {
        return 19;
    }
}

contract MockSenderPaysFeeToken is ERC20 {
    address private immutable feeSource;

    constructor(address feeSource_) ERC20("Sender Pays Fee", "SPF") {
        feeSource = feeSource_;
    }

    function decimals() public pure override returns (uint8) {
        return 9;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IERC165).interfaceId || interfaceId == type(IManagedToken).interfaceId;
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (from == feeSource && to != address(0)) {
            _burn(from, 1);
        }
    }
}

contract MockRecipientPaysFeeToken is ERC20 {
    address private immutable feeRecipient;

    constructor(address feeRecipient_) ERC20("Recipient Pays Fee", "RPF") {
        feeRecipient = feeRecipient_;
    }

    function decimals() public pure override returns (uint8) {
        return 9;
    }

    function mint(address account, uint256 amount) external {
        _mint(account, amount);
    }

    function _update(address from, address to, uint256 amount) internal override {
        super._update(from, to, amount);
        if (to == feeRecipient && from != address(0)) {
            _burn(to, 1);
        }
    }
}
