// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolPairSwapWithHintFuzzTest is UniPoolPairSwapWithHintFixture {
    struct Case {
        uint256 n;
        uint256 units;
        bool lent;
        bool isToken0Out;
        uint128 amountIn;
        uint16 hint;
        uint256 change;
    }

    function setUp() public virtual override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan accrues interest across the runs");
    }

    function _case(uint256 bookSeed, uint256 amountSeed, uint256 hintSeed, bool isToken0Out)
        internal
        returns (Case memory c_)
    {
        c_.isToken0Out = isToken0Out;
        c_.n = bound(bookSeed, 0, 20);
        c_.units = bound(bookSeed >> 8, 1000, isToken0Out ? 300_000 : 150_000);
        c_.lent = (bookSeed >> 40) % 2 == 0;
        uint256 displace = (bookSeed >> 48) % 4;
        if (displace == 1) _otherSwap(uint128(_reserveIn(!isToken0Out) / 100), !isToken0Out);
        if (displace == 2) _otherSwap(uint128(_reserveIn(isToken0Out) / 30), isToken0Out);
        _walls(c_.n, c_.units, isToken0Out, c_.lent);
        uint256 reserveIn = _reserveIn(isToken0Out);
        c_.amountIn = uint128(bound(amountSeed, reserveIn / 10_000, reserveIn));
        uint256 k;
        try _p().quoteSwapPlan(isToken0Out, c_.amountIn) returns (uint16 plan) {
            k = plan;
        } catch { }
        uint256 mode = hintSeed % 5;
        uint256 delta = bound(hintSeed >> 8, 1, 24);
        if (mode == 0) c_.hint = uint16(k);
        else if (mode == 1) c_.hint = uint16(k + delta);
        else if (mode == 2) c_.hint = uint16(k > delta ? k - delta : 0);
        else if (mode == 3) c_.hint = uint16(hintSeed >> 32);
        c_.change = (hintSeed >> 64) % 6;
    }

    function _change(Case memory c, uint256 changeSeed) internal {
        uint256 reserveIn = _reserveIn(c.isToken0Out);
        if (c.change == 1) _otherSwap(uint128(bound(changeSeed, reserveIn / 1000, reserveIn / 20)), c.isToken0Out);
        if (c.change == 2) _otherSwap(uint128(bound(changeSeed, reserveIn / 1000, reserveIn / 20)), !c.isToken0Out);
        if (c.change == 3 && c.n > 1) {
            _fillWall(c.isToken0Out, wallTicks[1], uint128(bound(changeSeed, reserveIn / 10_000, reserveIn / 50)));
        }
        if (c.change == 4) _nextBlock(bound(changeSeed, 1, 3600));
        if (c.change == 5) {
            c.amountIn = uint128(uint256(c.amountIn) * bound(changeSeed, 900, 1100) / 1000);
            if (c.amountIn == 0) c.amountIn = 1;
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_swapWithHint_booksExactlyTheUnhintedSwap(
        uint256 bookSeed,
        uint256 amountSeed,
        uint256 hintSeed,
        uint256 changeSeed,
        bool isToken0Out
    ) public {
        Case memory c = _case(bookSeed, amountSeed, hintSeed, isToken0Out);
        _change(c, changeSeed);
        _assertStaleHintBooksTheSwap(c.isToken0Out, c.amountIn, c.hint, "fuzzed book, hint and state change");
    }

    /// forge-config: default.fuzz.runs = 600
    function testFuzz_swapWithHint_everyHintAroundThePlanBooksTheSwap(
        uint256 bookSeed,
        uint256 amountSeed,
        bool isToken0Out
    ) public {
        Case memory c = _case(bookSeed, amountSeed, 0, isToken0Out);
        _assertHintsBookTheSwap(c.isToken0Out, c.amountIn, c.hint, c.hint, "fuzzed book, the hint family");
    }
}
