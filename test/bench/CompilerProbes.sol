// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { TickGrid } from "../../src/UniPoolTypes.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { MathUtils } from "../../src/libraries/MathUtils.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";

// Tier A probes for tools/cbench. Re-exports the hot arithmetic as public library functions so the
// bytecode bench can reach it: the pair's own seams all open with Utils._getMainStorage(), which a
// storage-less harness cannot satisfy, and the rest of this math is internal and therefore has no
// selector of its own.
//
// Not a test file (no .t.sol), so `forge build --skip test` compiles it with src under the variant
// being measured, which is the point — a probe compiled under different settings than its subject
// would measure nothing.
//
// Every probe loops `reps` times over an input that moves with the iteration and accumulates the
// result. A fixed input would let the optimizer hoist the call out of the loop and the probe would
// measure an empty loop; varying it is also what keeps a variant from winning by common-subexpression
// elimination that the real call sites never get.
library CompilerProbes {
    function dSolve(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 reps)
        public
        pure
        returns (uint256 acc_)
    {
        for (uint256 i; i < reps; ++i) {
            acc_ += CryptoSwapMath._getD(ann, gamma, x0 + i * 1e18, x1);
        }
    }

    function ySolve(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 reps) public pure returns (uint256 acc_) {
        for (uint256 i; i < reps; ++i) {
            (uint256 y, bool ok) = CryptoSwapMath._tryGetY(ann, gamma, x + i * 1e18, d);
            require(ok, "probe: y solve failed");
            acc_ += y;
        }
    }

    function ySolveSeeded(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 seed, uint256 reps)
        public
        pure
        returns (uint256 acc_)
    {
        for (uint256 i; i < reps; ++i) {
            (uint256 y, bool ok) = CryptoSwapMath._tryGetYSeeded(ann, gamma, x + i * 1e18, d, seed);
            require(ok, "probe: seeded y solve failed");
            acc_ += y;
        }
    }

    function cardanoSeed(uint256 ann, uint256 gamma, uint256 x, uint256 d, uint256 reps)
        public
        pure
        returns (uint256 acc_)
    {
        for (uint256 i; i < reps; ++i) {
            acc_ += CryptoSwapMath._cardanoYSeed(ann, gamma, x + i * 1e18, d);
        }
    }

    function spotPrice(uint256 ann, uint256 gamma, uint256 x0, uint256 x1, uint256 d, uint256 reps)
        public
        pure
        returns (uint256 acc_)
    {
        for (uint256 i; i < reps; ++i) {
            acc_ += CryptoSwapMath._getP(ann, gamma, x0 + i * 1e18, x1, d);
        }
    }

    function priceAtTick(uint24 tier, uint16 rangeSize, int24 tick, uint256 reps) public pure returns (uint256 acc_) {
        TickGrid grid = TickMath._buildGrid(TickMath._calcLnBase(tier), rangeSize);
        for (uint256 i; i < reps; ++i) {
            acc_ += TickMath._calcPriceAtTick(tick + int24(int256(i)), grid);
        }
    }

    function tickAtPrice(uint24 tier, uint16 rangeSize, uint256 price, uint256 reps) public pure returns (int256 acc_) {
        TickGrid grid = TickMath._buildGrid(TickMath._calcLnBase(tier), rangeSize);
        for (uint256 i; i < reps; ++i) {
            acc_ += TickMath._calcTickAtPrice(price + i * 1e15, TickMath.Rounding.Down, grid);
        }
    }

    function fullMulDiv(uint128 x, uint256 y, uint256 d, uint256 reps) public pure returns (uint256 acc_) {
        for (uint256 i; i < reps; ++i) {
            acc_ += MathUtils.fullMulDiv(x + uint128(i), y, d);
        }
    }
}
