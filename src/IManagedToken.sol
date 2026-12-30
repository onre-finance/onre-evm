// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IGetCCIPAdmin} from "@chainlink/contracts/src/v0.8/shared/interfaces/IGetCCIPAdmin.sol";

interface IManagedToken is IGetCCIPAdmin {
    struct InitializeParams {
        string name;
        string symbol;
        uint8 decimals;
        address admin;
        address ccipAdmin;
        // Required application Diamond; independent of the optional Buffer controller.
        address killSwitchController;
        address[] initialMinters;
        address[] initialBurners;
    }

    event MintAccessGrantedEvent(address indexed minter);
    event BurnAccessGrantedEvent(address indexed burner);
    event MintAccessRevokedEvent(address indexed minter);
    event BurnAccessRevokedEvent(address indexed burner);
    event CCIPAdminTransferredEvent(address indexed previousAdmin, address indexed newAdmin);
    event BufferControllerSet(address indexed oldController, address indexed newController);
    event KillSwitchControllerInitialized(address indexed controller);
    event MintLimitsSet(uint256 oldMaxSupply, uint256 newMaxSupply, uint256 oldMaxMintAmount, uint256 newMaxMintAmount);
    event UpgraderTransferStarted(address indexed currentUpgrader, address indexed pendingUpgrader);
    event UpgraderTransferCancelled(address indexed currentUpgrader, address indexed cancelledPendingUpgrader);
    event UpgraderTransferred(address indexed previousUpgrader, address indexed newUpgrader);

    error SenderNotMinterError(address sender);
    error SenderNotBurnerError(address sender);
    error SenderNotBufferControllerError(address sender);
    error BufferControllerHasNoCodeError(address controller);
    error InvalidKillSwitchControllerError(address controller);
    error NoChangeError();
    error ZeroAddressError();
    error MaxSupplyBelowCurrentSupplyError(uint256 maxSupply, uint256 currentSupply);
    error MaxSupplyExceededError(uint256 currentSupply, uint256 amount, uint256 maxSupply);
    error MaxMintAmountExceededError(uint256 amount, uint256 maxMintAmount);
    error UpgraderRoleManagedSeparatelyError();
    error NotPendingUpgraderError(address account);

    function mint(address to, uint256 amount) external;

    function burn(uint256 amount) external;

    function mintBuffer(uint256 amount) external;

    function burnBuffer(uint256 amount) external;

    function bufferController() external view returns (address);

    function setBufferController(address newController) external;

    function killSwitchController() external view returns (address);
}
