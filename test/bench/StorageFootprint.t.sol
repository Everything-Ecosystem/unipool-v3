// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairSwapFillFixture } from "../integration/UniPoolPairSwapFill.t.sol";
import { VmSafe } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract StorageFootprintBench is UniPoolPairSwapFillFixture {
    function _footprintSwap(uint256 nWalls, uint128 amountIn) internal {
        _footprintSwap(nWalls, amountIn, true);
    }

    function _footprintSwap(uint256 nWalls, uint128 amountIn, bool lent) internal {
        int24 st = _spotTick();
        for (uint256 i = 0; i < nWalls; i++) {
            _place(maker, true, 20_000e18, st - int16(int256(i)), lent);
        }
        if (nWalls != 0) {
            console2.log("FOOT|lent version before", IUniPoolPair(address(pair)).getExecTickVersion(st, true));
            console2.log("FOOT|dead version before", IUniPoolPair(address(pair)).getExecTickVersionDead(st, true));
            console2.log("FOOT|lent count before", IUniPoolPair(address(pair)).getExecBucket(st, true).count);
        }
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.startStateDiffRecording();
        uint256 g0 = gasleft();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        uint256 used = g0 - gasleft();
        VmSafe.AccountAccess[] memory acc = vm.stopAndReturnStateDiff();
        vm.stopPrank();
        if (nWalls != 0) {
            console2.log("FOOT|lent version after", IUniPoolPair(address(pair)).getExecTickVersion(st, true));
            console2.log("FOOT|dead version after", IUniPoolPair(address(pair)).getExecTickVersionDead(st, true));
            console2.log("FOOT|lent factor after", IUniPoolPair(address(pair)).getExecBucket(st, true).remainingFactor);
        }
        _report(acc, address(pair), nWalls, used);
    }

    function _report(VmSafe.AccountAccess[] memory acc, address pairAddr, uint256 nWalls, uint256 used) internal pure {
        // c[0] sloads, c[1] sstores, c[2] zero->nonzero, c[3] changed, c[4] unchanged, c[5] calls, c[6] delegatecalls,
        // c[7] distinct slots first touched by a read, c[8] distinct slots first touched by a write, c[9] seen count
        uint256[10] memory c;
        bytes32[] memory seen = new bytes32[](4096);
        for (uint256 i = 0; i < acc.length; i++) {
            if (acc[i].kind == VmSafe.AccountAccessKind.Call) c[5]++;
            if (acc[i].kind == VmSafe.AccountAccessKind.DelegateCall) c[6]++;
            for (uint256 j = 0; j < acc[i].storageAccesses.length; j++) {
                _tally(acc[i].storageAccesses[j], pairAddr, c, seen);
            }
        }
        console2.log("FOOT|walls", nWalls);
        console2.log("FOOT|gas", used);
        console2.log("FOOT|sloads", c[0]);
        console2.log("FOOT|sstores", c[1]);
        console2.log("FOOT|distinct slots first touched by a read", c[7]);
        console2.log("FOOT|distinct slots first touched by a write", c[8]);
        console2.log("FOOT|sstore zero->nonzero", c[2]);
        console2.log("FOOT|sstore changed", c[3]);
        console2.log("FOOT|sstore unchanged", c[4]);
        console2.log("FOOT|external calls", c[5]);
        console2.log("FOOT|delegatecalls (library seams)", c[6]);
    }

    function _tally(VmSafe.StorageAccess memory s, address pairAddr, uint256[10] memory c, bytes32[] memory seen)
        internal
        pure
    {
        if (s.account != pairAddr || s.reverted) return;
        bool isNew = true;
        for (uint256 k = 0; k < c[9]; k++) {
            if (seen[k] == s.slot) {
                isNew = false;
                break;
            }
        }
        if (isNew) {
            seen[c[9]++] = s.slot;
            if (s.isWrite) c[8]++;
            else c[7]++;
        }
        if (s.isWrite) {
            c[1]++;
            if (s.previousValue == bytes32(0) && s.newValue != bytes32(0)) c[2]++;
            else if (s.previousValue != s.newValue) c[3]++;
            else c[4]++;
        } else {
            c[0]++;
        }
    }

    function test_footprint_swap_walls0() public {
        _footprintSwap(0, 1_500_000e18);
    }

    function test_footprint_swap_deadWalls1() public {
        _footprintSwap(1, 1_500_000e18, false);
    }

    function test_footprint_swap_deadWalls8() public {
        _footprintSwap(8, 1_500_000e18, false);
    }

    function test_footprint_swap_walls1() public {
        _footprintSwap(1, 1_500_000e18);
    }

    function test_footprint_swap_walls8() public {
        _footprintSwap(8, 1_500_000e18);
    }

    function test_footprint_swap_walls20() public {
        _footprintSwap(20, 1_500_000e18);
    }
}
