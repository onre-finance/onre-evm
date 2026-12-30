// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

/// @notice Finds the current holders of a role on a live contract the way an operator does before
/// an upgrader migration: from its whole `RoleGranted` history, keeping the accounts that still
/// hold the role at the fork block.
/// @dev Reads the history in ranges of `ONRE_LOGS_BLOCK_RANGE` blocks (default 10,000), since
/// public providers cap `eth_getLogs`, from `ONRE_LOGS_RPC_URL` if set, else from the fork's RPC.
/// A provider that serves only recent blocks (such as a non-archive public endpoint) cannot read
/// the history: then set `ONRE_LOGS_RPC_URL` to one that can. A range still refused after a few
/// retries fails the test; there is no fallback to a guessed list.
abstract contract ForkRoleHolders is Test {
    uint256 private constant MAX_HOLDERS = 64;
    uint256 private constant LOG_ATTEMPTS = 4;

    function _currentRoleHolders(address target, bytes32 role, uint256 fromBlock)
        internal
        returns (address[] memory holders)
    {
        address[] memory granted = _grantedAccounts(target, role, fromBlock, block.number);
        uint256 count;
        address[] memory found = new address[](granted.length);
        for (uint256 i; i < granted.length; ++i) {
            if (IAccessControl(target).hasRole(role, granted[i])) found[count++] = granted[i];
        }
        holders = new address[](count);
        for (uint256 i; i < count; ++i) {
            holders[i] = found[i];
            emit log_named_address("  current holder", found[i]);
        }
    }

    function _grantedAccounts(address target, bytes32 role, uint256 fromBlock, uint256 toBlock)
        private
        returns (address[] memory accounts)
    {
        uint256 range = vm.envOr("ONRE_LOGS_BLOCK_RANGE", uint256(10_000));
        string memory logsRpc = vm.envOr("ONRE_LOGS_RPC_URL", string(""));
        uint256 forkId = vm.activeFork();
        if (bytes(logsRpc).length != 0) vm.selectFork(vm.createFork(logsRpc));

        bytes32[] memory topics = new bytes32[](2);
        topics[0] = IAccessControl.RoleGranted.selector;
        topics[1] = role;
        address[] memory found = new address[](MAX_HOLDERS);
        uint256 count;
        for (uint256 start = fromBlock; start <= toBlock; start += range) {
            uint256 end = start + range - 1 > toBlock ? toBlock : start + range - 1;
            Vm.EthGetLogs[] memory logs = _getLogs(start, end, target, topics);
            for (uint256 i; i < logs.length; ++i) {
                address account = address(uint160(uint256(logs[i].topics[2])));
                if (!_isListed(found, count, account)) found[count++] = account;
            }
        }
        vm.selectFork(forkId);
        accounts = new address[](count);
        for (uint256 i; i < count; ++i) {
            accounts[i] = found[i];
        }
    }

    /// @dev Retries a refused range a few times, since public providers also rate-limit.
    function _getLogs(uint256 start, uint256 end, address target, bytes32[] memory topics)
        private
        returns (Vm.EthGetLogs[] memory)
    {
        for (uint256 attempt; attempt < LOG_ATTEMPTS; ++attempt) {
            try vm.eth_getLogs(start, end, target, topics) returns (Vm.EthGetLogs[] memory logs) {
                return logs;
            } catch {
                vm.sleep(2_000 * (attempt + 1));
            }
        }
        revert(
            string.concat(
                "eth_getLogs refused blocks ",
                vm.toString(start),
                "-",
                vm.toString(end),
                ": set ONRE_LOGS_RPC_URL to an endpoint that serves the history, or lower ONRE_LOGS_BLOCK_RANGE"
            )
        );
    }

    function _isListed(address[] memory list, uint256 count, address account) private pure returns (bool) {
        for (uint256 i; i < count; ++i) {
            if (list[i] == account) return true;
        }
        return false;
    }
}
