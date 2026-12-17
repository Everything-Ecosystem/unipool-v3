// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairFillTickFixture } from "./UniPoolPairFillTick.t.sol";

/// @dev Never-blocked property under action SEQUENCES on a loan-free pool: after ANY reachable sequence of
/// burn / fill / swap / mint, the pool either still quotes, or is a proportionally-shrunk (OutOfBounds) state a
/// plain proportional mint heals in one call. Ratio-breaking voluntary commits are typed-reverted at the source
/// (the residual swap guard + the fee-commit gates), so the only voluntary road out of the quoting domain is the
/// proportional scale exit — whose healer is the ordinary mint. Reverting actions are no-ops (state unchanged).
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract NeverBlockedSequence is UniPoolPairFillTickFixture {
    function testFuzz_burnFillSwapMintSequenceNeverBlocks(uint256 seed) public {
        for (uint256 i; i < 8; ++i) {
            uint256 action = seed % 5;
            seed /= 5;
            uint256 mag = (seed % 9000) + 1;
            seed /= 9000;
            if (action == 0) {
                try this.extBurn(mag) { } catch { }
            } else if (action == 1) {
                try this.extFill(mag) { } catch { }
            } else if (action == 2) {
                try this.extSwap(mag, true) { } catch { }
            } else if (action == 3) {
                try this.extSwap(mag, false) { } catch { }
            } else {
                try this.extMint(mag) { } catch { }
            }
            if (_probeBlocked()) {
                _healByProportionalMint();
                assertFalse(_probeBlocked(), "a proportional mint always heals the scale exit");
            }
        }
    }

    function extBurn(uint256 bps) external {
        uint256 bal = lpOf(address(pair)).balanceOf(lp) * bps / 10_000;
        if (bal == 0) return;
        vm.startPrank(lp);
        pair.burn(bal, lp);
        vm.stopPrank();
    }

    function extFill(uint256 mag) external {
        int24 tick = _spotTick();
        uint128 amt = uint128(mag * 1e18);
        _place(maker, true, amt, tick, false);
        _fill(filler, true, tick, amt, 0);
    }

    function extSwap(uint256 mag, bool dir) external {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amt = uint128(((dir ? r1 : r0) * mag) / 10_000 + 1);
        if (dir) token1.mint(taker, amt);
        else token0.mint(taker, amt);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: dir, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function extMint(uint256 mag) external {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 a0 = uint128((r0 * mag) / 10_000 + 1);
        uint128 a1 = uint128((r1 * mag) / 10_000 + 1);
        token0.mint(maker, a0);
        token1.mint(maker, a1);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(a0, a1, maker, "");
        vm.stopPrank();
    }

    function _healByProportionalMint() internal {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 a0;
        uint128 a1;
        if (r0 == 0 || r1 == 0) {
            (a0, a1) = (uint128(2_000_000e18), uint128(1_000_000e18));
        } else {
            (a0, a1) = (uint128(r0 * 1e6), uint128(r1 * 1e6));
        }
        token0.mint(maker, a0);
        token1.mint(maker, a1);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(a0, a1, maker, "");
        vm.stopPrank();
    }

    function _probeBlocked() internal returns (bool) {
        (, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amt = uint128(r1 / 10_000 + 1);
        token1.mint(taker, amt);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })) {
            vm.stopPrank();
            return false;
        } catch {
            vm.stopPrank();
            return true;
        }
    }
}
