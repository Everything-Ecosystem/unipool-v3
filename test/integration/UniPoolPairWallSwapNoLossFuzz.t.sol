// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairWallSwapNoLossFixture } from "./UniPoolPairWallSwapNoLossFixture.t.sol";

contract UniPoolPairWallSwapNoLossFuzzTest is UniPoolPairWallSwapNoLossFixture {
    /// forge-config: default.fuzz.runs = 64
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_noLoss_anyMatrixPairBookAndInput(
        uint256 shapeSeed,
        uint256 bookSeed,
        uint256 amountSeed,
        uint16 hint,
        bool isToken0Out
    ) public {
        Shape memory s = _seededShape(shapeSeed);
        _openShape(s);
        uint256 n = _randomBook(bookSeed, isToken0Out);
        Coverage memory cov;
        _assertNoLoss(isToken0Out, _amount(amountSeed, isToken0Out, n), hint, _shapeName(s), cov);
    }
}
