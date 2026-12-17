// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, Order, SwapParams } from "../../src/UniPoolTypes.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { LentMirrorBase } from "./UniPoolPairLentMirrorFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

abstract contract LentCustodyMirrorFixture is LentMirrorBase {
    bool internal strict;
    bool internal alone;

    function _mirror(int24 tick) internal view returns (uint256 mirror_) {
        mirror_ = _harness().lentBucketAt(tick, 0).filledYieldValue;
    }

    function _memberPrincipal(Life memory l) internal view returns (uint256 sum_) {
        ExecBucket memory b = _view().getExecBucket(l.tick, true);
        for (uint256 i; i < SLICERS + JOINERS; ++i) {
            if (l.who[i] == address(0) || _order(l.ids[i]).owner == address(0)) continue;
            Order memory o = _order(l.ids[i]);
            sum_ += ExecMath._memberResting(o.inputAmount, o.entryFactor, b.scale - o.entryScale, b.remainingFactor);
        }
    }

    function _afterStep(Life memory l, string memory when) internal view override {
        uint256 orderBalance = pair.ledger0().orderBalance;
        uint256 lentOrderTotal = pair.ledger0().lentOrderTotal;
        assertLe(lentOrderTotal, orderBalance, string.concat(when, ": lentOrderTotal above orderBalance"));
        if (!strict) return;
        uint256 mirror = _mirror(l.tick);
        if (_version(l.tick) == 0) {
            assertLe(_wallPrincipal(l.tick), mirror, string.concat(when, ": the lent wall rests above its mirror"));
            assertLe(_memberPrincipal(l), mirror, string.concat(when, ": the members rest above the mirror"));
        } else {
            assertEq(mirror, 0, string.concat(when, ": a consumed bucket kept custody"));
        }
        if (alone) {
            assertEq(orderBalance, mirror, string.concat(when, ": orderBalance is not the bucket's mirror"));
            assertEq(lentOrderTotal, mirror, string.concat(when, ": lentOrderTotal is not the bucket's mirror"));
        }
    }

    function _onFill(uint128 quotedOut, uint128 quotedIn, uint128 out, uint128 used) internal pure override {
        assertEq(quotedOut, out, "quoteFillTick and fillTick disagree on the output");
        assertEq(quotedIn, used, "quoteFillTick and fillTick disagree on the input");
    }

    function _assertEmptied(Life memory l) internal view {
        assertEq(pair.ledger0().orderBalance, 0, "lent custody survives in orderBalance");
        assertEq(pair.ledger0().lentOrderTotal, 0, "lent custody survives in lentOrderTotal");
        assertEq(_mirror(l.tick), 0, "the mirror survives");
        _assertPoolNotShort();
    }

    function testFuzz_lentBucket_lastExit_leavesNoCustody(uint256 seed) public {
        (strict, alone) = (true, true);
        (bool done, Life memory l) =
            _life(seed, Mode({ consumeWhole: false, growWhileResting: false, preUpgrade: false, coResident: false }));
        vm.assume(done);
        _assertEmptied(l);
    }

    function testFuzz_lentBucket_wholeConsume_leavesNoCustody(uint256 seed) public {
        (strict, alone) = (true, true);
        (bool done, Life memory l) =
            _life(seed, Mode({ consumeWhole: true, growWhileResting: false, preUpgrade: false, coResident: false }));
        vm.assume(done);
        _assertEmptied(l);
    }

    function testFuzz_lentBucket_coResidentCustodyIsNeverReleased(uint256 seed, bool consumeWhole) public {
        strict = true;
        (bool done, Life memory l) = _life(
            seed, Mode({ consumeWhole: consumeWhole, growWhileResting: false, preUpgrade: false, coResident: true })
        );
        vm.assume(done);
        assertEq(pair.ledger0().orderBalance, l.placedV, "the side holds other than the co-resident's custody");
        assertEq(pair.ledger0().lentOrderTotal, l.placedV, "the lent total is other than the co-resident's");
        uint256 before = token0.balanceOf(makerA);
        vm.prank(makerA);
        pair.cancelOrder(l.idV, 0, true, address(0));
        assertEq(token0.balanceOf(makerA) - before, l.placedV, "the co-resident's cancel paid other than it escrowed");
        assertEq(pair.ledger0().orderBalance, 0, "custody survives the last exit");
        assertEq(pair.ledger0().lentOrderTotal, 0, "lent occupancy survives the last exit");
        _assertPoolNotShort();
    }

    function testFuzz_lentBucket_olderThanTheMirror_releasesNothingItDoesNotOwn(uint256 seed, bool consumeWhole)
        public
    {
        (bool done, Life memory l) = _life(
            seed, Mode({ consumeWhole: consumeWhole, growWhileResting: false, preUpgrade: true, coResident: true })
        );
        vm.assume(done);
        assertGe(pair.ledger0().orderBalance, l.placedV, "a release drew on the co-resident's orderBalance");
        assertGe(pair.ledger0().lentOrderTotal, l.placedV, "a release drew on the co-resident's lentOrderTotal");
        assertLe(
            pair.ledger0().orderBalance - l.placedV,
            2 * (SLICERS + JOINERS) + 8,
            "the older bucket strands more than main does"
        );
        uint256 before = token0.balanceOf(makerA);
        vm.prank(makerA);
        pair.cancelOrder(l.idV, 0, true, address(0));
        assertEq(token0.balanceOf(makerA) - before, l.placedV, "the co-resident's cancel paid other than it escrowed");
        _assertPoolNotShort();
    }

    function testFuzz_swapQuoteLedger_matchesTheExecution_acrossALentWholeConsume(uint256 seed, uint256 bps) public {
        Life memory l;
        l.seed = seed;
        l.tick = _spotTick() - 2;
        _placeMakers(l, false);
        _tryFillFraction(l, _bound(_rand(seed, "f", 0), 300, 5000));
        vm.assume(_version(l.tick) == 0);
        _placeMakers(l, true);
        _sliceMakers(l);

        uint128 amountIn = uint128(uint256(_costOf(_wallPrincipal(l.tick), l.tick)) * _bound(bps, 2000, 30_000) / 1e4);
        vm.assume(amountIn != 0);
        (uint256 takerOut, uint256 custodyDebit, uint256 lentPrincipalFilled) = _harness().quoteSwapLedger(amountIn);
        uint256 orderBalance = pair.ledger0().orderBalance;
        uint256 lentOrderTotal = pair.ledger0().lentOrderTotal;

        token1.mint(taker, amountIn);
        uint256 before = token0.balanceOf(taker);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();

        assertEq(token0.balanceOf(taker) - before, takerOut, "the quote and the swap disagree on the output");
        assertEq(orderBalance - pair.ledger0().orderBalance, custodyDebit, "the quoted custody debit is off");
        assertEq(lentOrderTotal - pair.ledger0().lentOrderTotal, lentPrincipalFilled, "the quoted lent debit is off");
    }
}

contract UniPoolPairLentCustodyMirrorTest is LentCustodyMirrorFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installHarness();
    }
}

contract UniPoolPairLentCustodyMirrorInput6Test is LentCustodyMirrorFixture {
    function setUp() public {
        _deploy(6, 18, 2_000_000e6, 1000e18);
        _installHarness();
    }
}

contract UniPoolPairLentCustodyMirrorGrownTest is LentCustodyMirrorFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installHarness();
        _seasonTo(105 * RAY / 100);
    }
}

contract UniPoolPairLentCustodyMirrorGrownHighTest is LentCustodyMirrorFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installHarness();
        _seasonTo(3 * RAY);
    }
}

contract UniPoolPairLentCustodyMirrorGrowingTest is LentCustodyMirrorFixture {
    function setUp() public {
        _deploy(18, 18, 2_000_000e18, 1_000_000e18);
        _installHarness();
        _seasonTo(105 * RAY / 100);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentBucket_growing_lastExit_leavesNoCustody(uint256 seed) public {
        (strict, alone) = (true, true);
        (bool done, Life memory l) =
            _life(seed, Mode({ consumeWhole: false, growWhileResting: true, preUpgrade: false, coResident: false }));
        vm.assume(done);
        _assertEmptied(l);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_lentBucket_growing_wholeConsume_leavesNoCustody(uint256 seed) public {
        (strict, alone) = (true, true);
        (bool done, Life memory l) =
            _life(seed, Mode({ consumeWhole: true, growWhileResting: true, preUpgrade: false, coResident: false }));
        vm.assume(done);
        _assertEmptied(l);
    }
}
