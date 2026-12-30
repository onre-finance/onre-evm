// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IManagedToken} from "./IManagedToken.sol";
import {IBufferController} from "./IBufferController.sol";
import {IAppConfig} from "./IAppConfig.sol";
import {KilledError} from "./types/OnReAppErrors.sol";
import {IGetCCIPAdmin} from "@chainlink/contracts/src/v0.8/shared/interfaces/IGetCCIPAdmin.sol";
import {IBurnMintERC20} from "@chainlink/contracts/src/v0.8/shared/token/ERC20/IBurnMintERC20.sol";
import {AccessControlUpgradeable} from "@openzeppelin/contracts-upgradeable/access/AccessControlUpgradeable.sol";
import {ERC20Upgradeable} from "@openzeppelin/contracts-upgradeable/token/ERC20/ERC20Upgradeable.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {
    IERC20 as ChainlinkIERC20
} from "@chainlink/contracts/src/v0.8/vendor/openzeppelin-solidity/v4.8.3/contracts/token/ERC20/IERC20.sol";

contract ManagedToken is Initializable, IManagedToken, ERC20Upgradeable, AccessControlUpgradeable, UUPSUpgradeable {
    using EnumerableSet for EnumerableSet.AddressSet;

    bytes32 public constant UPGRADER_ROLE = keccak256("UPGRADER_ROLE");

    EnumerableSet.AddressSet private _minters;
    EnumerableSet.AddressSet private _burners;

    address private _ccipAdmin;
    address private _bufferController;

    uint8 private _decimals;
    address private _killSwitchController;

    // Append-only proxy storage. Zero preserves unlimited minting on existing proxies after upgrade.
    uint256 public maxSupply;
    uint256 public maxMintAmount;

    // The single account allowed to upgrade this proxy; `hasRole(UPGRADER_ROLE, ·)` answers from it.
    // Zero only on a proxy upgraded from an earlier implementation until `migrateUpgrader` runs.
    address private _upgrader;
    address private _pendingUpgrader;

    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    function initialize(IManagedToken.InitializeParams calldata params) external initializer {
        if (params.admin == address(0) || params.ccipAdmin == address(0)) {
            revert ZeroAddressError();
        }

        __ERC20_init(params.name, params.symbol);
        __AccessControl_init();

        _decimals = params.decimals;
        _ccipAdmin = params.ccipAdmin;
        _grantRole(DEFAULT_ADMIN_ROLE, params.admin);
        _setUpgrader(params.admin);
        _initializeKillSwitchController(params.killSwitchController);

        uint256 initialMintersLength = params.initialMinters.length;
        for (uint256 i = 0; i < initialMintersLength; ++i) {
            _addMinter(params.initialMinters[i]);
        }

        uint256 initialBurnersLength = params.initialBurners.length;
        for (uint256 i = 0; i < initialBurnersLength; ++i) {
            _addBurner(params.initialBurners[i]);
        }
    }

    /// @notice Installs the single upgrader on a proxy upgraded from an implementation where
    /// `UPGRADER_ROLE` was an ordinary role. Pass it as the data of that `upgradeToAndCall`.
    /// @dev The caller, who must hold an old role entry, becomes the upgrader; from then on only
    /// the slot authorizes. `otherHolders`, the other old holders from the token's `RoleGranted` /
    /// `RoleRevoked` history, only has its entries cleared so the role events read correctly: an
    /// address without one is skipped, and an entry left in place authorizes nothing. Runs at
    /// most once per proxy, and never on a proxy initialized by this implementation. No transfer
    /// can be pending while the slot is zero, since only the upgrader can start one. If a proxy
    /// was upgraded without this call, any old holder can still make it directly and become the
    /// upgrader, which is the recovery path.
    function migrateUpgrader(address[] calldata otherHolders) external reinitializer(2) {
        if (_upgrader != address(0)) revert NoChangeError();
        // With the slot still zero, `hasRole` reads the old role entries.
        _checkRole(UPGRADER_ROLE);

        uint256 length = otherHolders.length;
        for (uint256 i = 0; i < length; ++i) {
            address holder = otherHolders[i];
            if (holder != msg.sender) _revokeRole(UPGRADER_ROLE, holder);
        }
        _upgrader = msg.sender;
        emit UpgraderTransferred(address(0), msg.sender);
    }

    /// @notice The single account allowed to upgrade this proxy; it alone holds `UPGRADER_ROLE`.
    function upgrader() external view returns (address) {
        return _upgrader;
    }

    function pendingUpgrader() external view returns (address) {
        return _pendingUpgrader;
    }

    /// @notice Starts handing the upgrader over; only the current upgrader may call it, and
    /// `newUpgrader` becomes the upgrader only once it calls `acceptUpgraderTransfer`.
    /// Replaces any pending transfer. The token admin has no say over it.
    function beginUpgraderTransfer(address newUpgrader) external onlyUpgrader {
        if (newUpgrader == address(0)) revert ZeroAddressError();
        address currentUpgrader = _upgrader;
        address previousPendingUpgrader = _pendingUpgrader;
        if (newUpgrader == currentUpgrader || newUpgrader == previousPendingUpgrader) revert NoChangeError();

        if (previousPendingUpgrader != address(0)) {
            emit UpgraderTransferCancelled(currentUpgrader, previousPendingUpgrader);
        }
        _pendingUpgrader = newUpgrader;
        emit UpgraderTransferStarted(currentUpgrader, newUpgrader);
    }

    function cancelUpgraderTransfer() external onlyUpgrader {
        address cancelledPendingUpgrader = _pendingUpgrader;
        if (cancelledPendingUpgrader == address(0)) revert NoChangeError();

        _pendingUpgrader = address(0);
        emit UpgraderTransferCancelled(_upgrader, cancelledPendingUpgrader);
    }

    function acceptUpgraderTransfer() external {
        address newUpgrader = _pendingUpgrader;
        if (msg.sender != newUpgrader) revert NotPendingUpgraderError(msg.sender);

        _pendingUpgrader = address(0);
        _setUpgrader(newUpgrader);
    }

    /// @notice For `UPGRADER_ROLE`, true for `upgrader()` alone, whatever the role entries say; on
    /// a proxy upgraded from an earlier implementation and not yet migrated, the slot is zero and
    /// the old entries still answer. `getRoleAdmin(UPGRADER_ROLE)` still reports
    /// `DEFAULT_ADMIN_ROLE`, but the token admin can neither grant, revoke nor take it over.
    function hasRole(bytes32 role, address account) public view override returns (bool) {
        if (role == UPGRADER_ROLE) {
            address currentUpgrader = _upgrader;
            if (currentUpgrader != address(0)) return account == currentUpgrader;
        }
        return super.hasRole(role, account);
    }

    /// @dev `UPGRADER_ROLE` changes only through the upgrader transfer.
    function grantRole(bytes32 role, address account) public override {
        if (role == UPGRADER_ROLE) revert UpgraderRoleManagedSeparatelyError();
        super.grantRole(role, account);
    }

    /// @dev `UPGRADER_ROLE` changes only through the upgrader transfer.
    function revokeRole(bytes32 role, address account) public override {
        if (role == UPGRADER_ROLE) revert UpgraderRoleManagedSeparatelyError();
        super.revokeRole(role, account);
    }

    /// @dev The upgrader cannot renounce: it can only be handed over.
    function renounceRole(bytes32 role, address callerConfirmation) public override {
        if (role == UPGRADER_ROLE) revert UpgraderRoleManagedSeparatelyError();
        super.renounceRole(role, callerConfirmation);
    }

    function decimals() public view override returns (uint8) {
        return _decimals;
    }

    function killSwitchController() external view returns (address) {
        return _killSwitchController;
    }

    /// @notice Sets local-chain mint limits in token base units; zero disables the respective limit.
    /// @dev Token-admin only. A nonzero supply cap must be at least the current total supply.
    /// Does not accrue Buffer and remains callable while killed.
    function setMintLimits(uint256 maxSupply_, uint256 maxMintAmount_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        uint256 supply = totalSupply();
        if (maxSupply_ != 0 && maxSupply_ < supply) revert MaxSupplyBelowCurrentSupplyError(maxSupply_, supply);
        uint256 oldMaxSupply = maxSupply;
        uint256 oldMaxMintAmount = maxMintAmount;
        if (maxSupply_ == oldMaxSupply && maxMintAmount_ == oldMaxMintAmount) revert NoChangeError();
        maxSupply = maxSupply_;
        maxMintAmount = maxMintAmount_;
        emit MintLimitsSet(oldMaxSupply, maxSupply_, oldMaxMintAmount, maxMintAmount_);
    }

    function getCCIPAdmin() external view override returns (address) {
        return _ccipAdmin;
    }

    function setCCIPAdmin(address newAdmin) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newAdmin == address(0)) {
            revert ZeroAddressError();
        }

        address previousAdmin = _ccipAdmin;
        if (newAdmin == previousAdmin) revert NoChangeError();
        _ccipAdmin = newAdmin;
        emit CCIPAdminTransferredEvent(previousAdmin, newAdmin);
    }

    function bufferController() external view returns (address) {
        return _bufferController;
    }

    function setBufferController(address newController) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newController == address(0)) revert ZeroAddressError();
        if (newController.code.length == 0) revert BufferControllerHasNoCodeError(newController);
        address oldController = _bufferController;
        if (newController == oldController) revert NoChangeError();
        _bufferController = newController;
        emit BufferControllerSet(oldController, newController);
    }

    function getMinters() external view returns (address[] memory) {
        return _minters.values();
    }

    function getBurners() external view returns (address[] memory) {
        return _burners.values();
    }

    function minterCount() external view returns (uint256) {
        return _minters.length();
    }

    function burnerCount() external view returns (uint256) {
        return _burners.length();
    }

    function isMinter(address account) external view returns (bool) {
        return _minters.contains(account);
    }

    function isBurner(address account) external view returns (bool) {
        return _burners.contains(account);
    }

    function grantMintRole(address account) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _addMinter(account);
    }

    function revokeMintRole(address account) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _removeMinter(account);
    }

    function grantBurnRole(address account) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _addBurner(account);
    }

    function revokeBurnRole(address account) public onlyRole(DEFAULT_ADMIN_ROLE) {
        _removeBurner(account);
    }

    function grantMintAndBurnRoles(address account) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _addMinter(account);
        _addBurner(account);
    }

    function revokeMintAndBurnRoles(address account) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _removeMinter(account);
        _removeBurner(account);
    }

    function mint(address to, uint256 amount) external onlyMinter {
        _notifyBufferController(amount, true);
        _mint(to, amount);
    }

    /// @notice Mints Buffer accrual to the configured controller without recursively notifying it.
    function mintBuffer(uint256 amount) external {
        address sender = msg.sender;
        if (sender != _bufferController) revert SenderNotBufferControllerError(sender);
        _mint(sender, amount);
    }

    /// @notice Burns the configured controller's Buffer tokens without recursively notifying it.
    function burnBuffer(uint256 amount) external {
        address sender = msg.sender;
        if (sender != _bufferController) revert SenderNotBufferControllerError(sender);
        _burn(sender, amount);
    }

    function burn(uint256 amount) public onlyBurner {
        _notifyBufferController(amount, false);
        _burn(msg.sender, amount);
    }

    function burn(address account, uint256 amount) public {
        burnFrom(account, amount);
    }

    /// @notice Burns tokens as an authorized burner; allowance is required only for another account.
    function burnFrom(address account, uint256 amount) public onlyBurner {
        if (account != msg.sender) {
            _spendAllowance(account, msg.sender, amount);
        }
        _notifyBufferController(amount, false);
        _burn(account, amount);
    }

    function supportsInterface(bytes4 interfaceId) public view override(AccessControlUpgradeable) returns (bool) {
        return interfaceId == type(IManagedToken).interfaceId || interfaceId == type(ChainlinkIERC20).interfaceId
            || interfaceId == type(IBurnMintERC20).interfaceId || interfaceId == type(IGetCCIPAdmin).interfaceId
            || super.supportsInterface(interfaceId);
    }

    modifier onlyMinter() {
        address sender = msg.sender;
        if (!_minters.contains(sender)) {
            revert SenderNotMinterError(sender);
        }
        _;
    }

    modifier onlyBurner() {
        address sender = msg.sender;
        if (!_burners.contains(sender)) {
            revert SenderNotBurnerError(sender);
        }
        _;
    }

    /// @dev Authority comes from the upgrader slot; the role entry only mirrors it.
    modifier onlyUpgrader() {
        if (msg.sender != _upgrader) revert AccessControlUnauthorizedAccount(msg.sender, UPGRADER_ROLE);
        _;
    }

    // solhint-disable-next-line no-empty-blocks
    function _authorizeUpgrade(address) internal override onlyUpgrader {}

    /// @dev Moves the upgrader slot and its role entry together. The slot is cleared while the
    /// entries move so that `_revokeRole` and `_grantRole`, which consult `hasRole`, see the entries.
    function _setUpgrader(address newUpgrader) private {
        address previousUpgrader = _upgrader;
        _upgrader = address(0);
        _revokeRole(UPGRADER_ROLE, previousUpgrader);
        _grantRole(UPGRADER_ROLE, newUpgrader);
        _upgrader = newUpgrader;
        emit UpgraderTransferred(previousUpgrader, newUpgrader);
    }

    function _initializeKillSwitchController(address controller) private {
        if (controller.code.length == 0) revert InvalidKillSwitchControllerError(controller);
        // Validate the application interface, including when it is already killed.
        IAppConfig(controller).appConfig();
        _killSwitchController = controller;
        emit KillSwitchControllerInitialized(controller);
    }

    function _update(address from, address to, uint256 value) internal override {
        // Covers Buffer mint/burn too, without invoking the recursive supply callback.
        if (from == address(0) || to == address(0)) {
            address controller = _killSwitchController;
            (bool killed,,) = IAppConfig(controller).appConfig();
            if (killed) revert KilledError();
        }
        if (from == address(0)) {
            uint256 mintCap = maxMintAmount;
            if (mintCap != 0 && value > mintCap) revert MaxMintAmountExceededError(value, mintCap);
            uint256 supplyCap = maxSupply;
            if (supplyCap != 0) {
                uint256 supply = totalSupply();
                // Use subtraction to avoid overflowing when the requested mint is extremely large.
                if (supply > supplyCap || value > supplyCap - supply) {
                    revert MaxSupplyExceededError(supply, value, supplyCap);
                }
            }
        }
        super._update(from, to, value);
    }

    function _addMinter(address account) internal {
        if (account == address(0)) {
            revert ZeroAddressError();
        }
        if (!_minters.add(account)) return;

        emit MintAccessGrantedEvent(account);
    }

    function _removeMinter(address account) internal {
        if (!_minters.remove(account)) return;

        emit MintAccessRevokedEvent(account);
    }

    function _addBurner(address account) internal {
        if (account == address(0)) {
            revert ZeroAddressError();
        }
        if (!_burners.add(account)) return;

        emit BurnAccessGrantedEvent(account);
    }

    function _removeBurner(address account) internal {
        if (!_burners.remove(account)) return;

        emit BurnAccessRevokedEvent(account);
    }

    function _notifyBufferController(uint256 amount, bool isMint) private {
        address controller = _bufferController;
        if (controller == address(0)) return;
        IBufferController(controller).onBeforeSupplyChange(amount, isMint);
    }
}
