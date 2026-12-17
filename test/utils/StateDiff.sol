// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

function netStorageWrites(Vm.AccountAccess[] memory accesses) pure returns (bytes32 hash_, uint256 slots_) {
    uint256 cap;
    for (uint256 i; i < accesses.length; ++i) {
        cap += accesses[i].storageAccesses.length;
    }
    address[] memory accounts = new address[](cap);
    bytes32[] memory keys = new bytes32[](cap);
    bytes32[] memory initial = new bytes32[](cap);
    bytes32[] memory last = new bytes32[](cap);
    uint256 n;
    for (uint256 i; i < accesses.length; ++i) {
        for (uint256 j; j < accesses[i].storageAccesses.length; ++j) {
            Vm.StorageAccess memory a = accesses[i].storageAccesses[j];
            if (!a.isWrite || a.reverted) continue;
            uint256 k;
            while (k < n && (accounts[k] != a.account || keys[k] != a.slot)) {
                ++k;
            }
            if (k == n) {
                accounts[n] = a.account;
                keys[n] = a.slot;
                initial[n] = a.previousValue;
                ++n;
            }
            last[k] = a.newValue;
        }
    }
    uint256 sum;
    for (uint256 k; k < n; ++k) {
        if (initial[k] == last[k]) continue;
        unchecked {
            sum += uint256(keccak256(abi.encode(accounts[k], keys[k], initial[k], last[k])));
        }
        ++slots_;
    }
    hash_ = bytes32(sum);
}

function logsHash(Vm.Log[] memory logs) pure returns (bytes32 hash_) {
    for (uint256 i; i < logs.length; ++i) {
        hash_ = keccak256(abi.encode(hash_, logs[i].emitter, logs[i].topics, logs[i].data));
    }
}
