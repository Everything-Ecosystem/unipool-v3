// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";
import { SafeCastLib } from "solady-0.1/utils/SafeCastLib.sol";

import { BorrowParams, LoanId, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { BPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

abstract contract UniPoolPairRepegOncePerBlockFixture is UniPoolPairWallSwapMatrixFixture {
    uint8 internal constant SWAP = 0;
    uint8 internal constant FILL = 1;
    uint8 internal constant DONATE = 2;
    uint8 internal constant STABILIZE = 3;
    uint8 internal constant FORCE = 4;
    uint256 internal constant MIXES = 6;
    uint256 internal constant WAIT = 240;

    address internal donor = address(0xD0D0);
    address internal attacker = address(0xA77);
    bool internal wallsSellToken0;

    struct Call {
        bool ok;
        uint256 steps;
        bytes4 err;
    }

    struct Preview {
        bool available;
        uint256 candidate;
        uint256 virtualPriceCandidate;
        bool gatePassed;
        uint256 valueLost;
        uint256 need0;
        uint256 need1;
    }

    struct Tally {
        uint256 cases;
        uint256 firstStepped;
        uint256 candidateLeft;
        uint256 nextStepped;
    }

    function _shape(uint256 curve) internal pure returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: curve, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }

    function _mix(uint256 i) internal pure returns (uint8[3] memory mix_) {
        uint8[3][MIXES] memory mixes = [
            [SWAP, SWAP, SWAP],
            [SWAP, FILL, DONATE],
            [FILL, DONATE, SWAP],
            [DONATE, SWAP, FILL],
            [FILL, SWAP, FILL],
            [DONATE, FILL, DONATE]
        ];
        mix_ = mixes[i];
    }

    function _kindName(uint8 kind) internal pure returns (string memory name_) {
        name_ = kind == SWAP ? "swap" : kind == FILL ? "fillTick" : "repegDonate";
    }

    function _label(Shape memory s, bool isToken0Out, string memory what) internal view returns (string memory label_) {
        label_ = string.concat(_shapeName(s), isToken0Out ? ", pushed token0 out, " : ", pushed token1 out, ", what);
    }

    function _scale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _oracleStamp() internal view returns (uint64 stamp_) {
        (,, stamp_,,) = _p().getOracleState();
    }

    function _lastStep() internal view returns (uint256 stamp_) {
        stamp_ = pair.lastStepTimestamp();
    }

    function _virtualPrice() internal view returns (uint256 virtualPrice_) {
        (,,,, virtualPrice_) = _p().getOracleState();
    }

    function _preview() internal view returns (Preview memory v_) {
        (v_.available, v_.candidate, v_.virtualPriceCandidate, v_.gatePassed, v_.valueLost, v_.need0, v_.need1) =
            _p().previewRepeg();
    }

    function _countOf(Vm.Log[] memory logs, bytes32 selector) internal view returns (uint256 n_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics.length != 0 && logs[i].topics[0] == selector) {
                ++n_;
            }
        }
    }

    function _openEveryStep(Shape memory s) internal {
        _openShape(s);
        (uint64 allowedExtraProfit,, uint64 maTime) = _p().getRepegParams();
        factory.setRepegParams(allowedExtraProfit, 0, maTime, _pairList());
    }

    function _drift(bool isToken0Out) internal returns (bool ok_) {
        ok_ = _otherSwap(uint128(_reserveIn(isToken0Out) / 5), isToken0Out);
        _nextBlock(12);
        _placeWalls(!isToken0Out);
        _nextBlock(WAIT);
    }

    function _placeWalls(bool sellToken0) internal {
        wallsSellToken0 = sellToken0;
        _walls(3, 20_000, sellToken0, false);
    }

    function _swapAs(address who, bool isToken0Out, uint256 amountIn) internal returns (bool ok_, uint256 out_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(who, amountIn);
        uint256 before = tout.balanceOf(who);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: who, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
        out_ = tout.balanceOf(who) - before;
    }

    function _donate(uint256 amount0, uint256 amount1) internal returns (bool ok_, bytes4 err_) {
        token0.mint(donor, amount0);
        token1.mint(donor, amount1);
        vm.startPrank(donor);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try _p().repegDonate(uint128(amount0), uint128(amount1)) returns (bool) {
            ok_ = true;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _fundingDonation() internal view returns (bool found_, uint256 amount0_, uint256 amount1_) {
        Preview memory v = _preview();
        if (!v.available) return (false, 0, 0);
        if (v.gatePassed) return (true, 1, 0);
        if (v.need0 < type(uint128).max) return (true, v.need0, 0);
        if (v.need1 < type(uint128).max) return (true, 0, v.need1);
    }

    function _call(uint8 kind, bool isToken0Out, bool first) internal returns (Call memory c_) {
        vm.recordLogs();
        if (kind == SWAP) {
            (c_.ok,) = _swapAs(taker, !isToken0Out, _reserveIn(!isToken0Out) / 1000);
        } else if (kind == FILL) {
            c_.ok = _fillWall(wallsSellToken0, wallTicks[1], uint128(_unit(!wallsSellToken0) * 1000));
        } else if (first) {
            (bool found, uint256 amount0, uint256 amount1) = _fundingDonation();
            if (found) (c_.ok, c_.err) = _donate(amount0, amount1);
        } else {
            (uint256 r0, uint256 r1) = _p().getReserves();
            (c_.ok, c_.err) = _donate(r0 / 10, r1 / 10);
        }
        c_.steps = _countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector);
    }

    function _assertNextBlockStepsAgain(Tally memory t, string memory what) internal {
        uint256 snap = vm.snapshotState();
        _nextBlock(1);
        Preview memory v = _preview();
        if (v.gatePassed) {
            Call memory c = _call(SWAP, true, true);
            assertTrue(c.ok, string.concat(what, ": the next block's swap goes through"));
            assertEq(c.steps, 1, string.concat(what, ": the next block's first call steps again"));
            assertEq(_scale(), v.candidate, string.concat(what, ": at the previewed candidate"));
            ++t.nextStepped;
        } else if (v.need0 < type(uint128).max) {
            uint256 scaleBefore = _scale();
            (bool ok,) = _donate(v.need0, 0);
            assertTrue(ok, string.concat(what, ": the next block's previewed donation commits"));
            assertTrue(_scale() != scaleBefore, string.concat(what, ": and moves the scale"));
            ++t.nextStepped;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _runMix(Tally memory t, uint8[3] memory mix, bool isToken0Out, string memory what) internal {
        uint256 snap = vm.snapshotState();
        uint256 scaleBefore = _scale();
        Call memory first = _call(mix[0], isToken0Out, true);
        if (!first.ok) {
            vm.revertToStateAndDelete(snap);
            return;
        }
        ++t.cases;
        assertEq(_oracleStamp(), vm.getBlockTimestamp(), string.concat(what, ": the first call advanced the oracle"));
        assertLe(first.steps, 1, string.concat(what, ": the first call steps at most once"));
        if (first.steps == 1) {
            ++t.firstStepped;
            assertTrue(_scale() != scaleBefore, string.concat(what, ": the first call's step moved the scale"));
            assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and stamped the step's date"));
            if (_preview().available) ++t.candidateLeft;
        }
        uint256 scaleAfterFirst = _scale();
        for (uint256 k = 1; k < 3; ++k) {
            string memory later = string.concat(what, ", then ", _kindName(mix[k]));
            Call memory c = _call(mix[k], isToken0Out, false);
            assertEq(c.steps, 0, string.concat(later, ": no second step in the block"));
            assertEq(_scale(), scaleAfterFirst, string.concat(later, ": the scale holds for the rest of the block"));
            if (mix[k] == DONATE) {
                assertFalse(c.ok, string.concat(later, ": the donation is refused"));
                assertEq(c.err, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, later);
            } else {
                assertTrue(c.ok, string.concat(later, ": goes through"));
            }
        }
        _check(what);
        _assertNextBlockStepsAgain(t, what);
        vm.revertToStateAndDelete(snap);
    }

    function _everyMix(Tally memory t, Shape memory s, bool isToken0Out) internal {
        uint256 snap = vm.snapshotState();
        if (_drift(isToken0Out)) {
            for (uint256 m; m < MIXES; ++m) {
                uint8[3] memory mix = _mix(m);
                string memory what =
                    _label(s, isToken0Out, string.concat(_kindName(mix[0]), " first, mix ", vm.toString(m)));
                _runMix(t, mix, isToken0Out, what);
            }
        }
        vm.revertToStateAndDelete(snap);
    }

    function _mixesOn(uint256 fromCurve, uint256 toCurve) internal returns (Tally memory t_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            _everyMix(t_, s, true);
            _everyMix(t_, s, false);
            vm.revertToStateAndDelete(root);
        }
    }

    function _assertTally(Tally memory t, uint256 curves) internal pure {
        assertEq(t.cases, curves * 2 * MIXES, "every mix ran on every curve, in both directions");
        assertEq(t.firstStepped, t.cases, "the first call stepped in every case");
        assertEq(t.candidateLeft, t.cases, "a candidate step was left after it in every case");
        assertEq(t.nextStepped, t.cases, "the next block stepped again in every case");
    }

    function _firstCallTakesThePreviewedStep(uint8 kind, bool isToken0Out, string memory what)
        internal
        returns (bool stepped_)
    {
        uint256 snap = vm.snapshotState();
        Preview memory v = _preview();
        Call memory c = _call(kind, isToken0Out, true);
        if (c.ok && c.steps == 1) {
            assertEq(_scale(), v.candidate, string.concat(what, ": the first call commits the previewed candidate"));
            stepped_ = true;
        }
        if (c.ok && v.gatePassed && kind != DONATE) {
            assertEq(c.steps, 1, string.concat(what, ": the first call takes the step the preview clears"));
        }
        if (c.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _firstCallsOn(uint256 fromCurve, uint256 toCurve) internal returns (uint256[3] memory stepped_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            for (uint256 d; d < 2; ++d) {
                bool isToken0Out = d == 0;
                uint256 snap = vm.snapshotState();
                if (_drift(isToken0Out)) {
                    for (uint8 kind; kind < 3; ++kind) {
                        string memory what = _label(s, isToken0Out, string.concat(_kindName(kind), " first"));
                        if (_firstCallTakesThePreviewedStep(kind, isToken0Out, what)) ++stepped_[kind];
                    }
                }
                vm.revertToStateAndDelete(snap);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _assertSpentStepPreviewMatchesTheDoors(string memory what) internal {
        Preview memory v = _preview();
        assertFalse(v.gatePassed, string.concat(what, ": the preview reports the gate closed"));
        assertEq(v.need0, type(uint128).max, string.concat(what, ": no token0 donation funds it"));
        assertEq(v.need1, type(uint128).max, string.concat(what, ": no token1 donation funds it"));
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 snap = vm.snapshotState();
        (bool ok0, bytes4 err0) = _donate(r0 / 10, 0);
        vm.revertToState(snap);
        (bool ok1, bytes4 err1) = _donate(0, r1 / 10);
        vm.revertToState(snap);
        assertFalse(ok0 || ok1, string.concat(what, ": the door refuses both tokens"));
        assertEq(err0, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
        assertEq(err1, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
        vm.recordLogs();
        bool[] memory forced = factory.forceRepeg(_pairList());
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(forced[0], v.available, string.concat(what, ": the forced call commits iff the preview says so"));
        if (forced[0]) {
            assertEq(_countOf(logs, IUniPoolPairCore.RepegForced.selector), 1, what);
            assertEq(_scale(), v.candidate, string.concat(what, ": the forced call commits the previewed scale"));
            assertEq(_virtualPrice(), v.virtualPriceCandidate, string.concat(what, ": at the previewed price"));
            _check(string.concat(what, ", forced"));
        }
        vm.revertToStateAndDelete(snap);
    }

    function _assertNoSecondStep(string memory what) internal {
        uint256 snap = vm.snapshotState();
        uint256 scale = _scale();
        Preview memory v = _preview();
        assertFalse(v.gatePassed, string.concat(what, ": once stepped, the preview reports the gate closed"));
        assertEq(v.need0, type(uint128).max, string.concat(what, ": once stepped, no token0 donation funds a step"));
        assertEq(v.need1, type(uint128).max, string.concat(what, ": once stepped, no token1 donation funds a step"));
        Call memory swap = _call(SWAP, true, false);
        assertTrue(swap.ok, string.concat(what, ": a later swap goes through"));
        assertEq(swap.steps, 0, string.concat(what, ": a later swap takes no second step"));
        (uint256 r0, uint256 r1) = _p().getReserves();
        (bool ok0, bytes4 err0) = _donate(r0 / 10, 0);
        (bool ok1, bytes4 err1) = _donate(0, r1 / 10);
        assertFalse(ok0 || ok1, string.concat(what, ": a later donation is refused"));
        assertEq(err0, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
        assertEq(err1, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
        assertEq(_scale(), scale, string.concat(what, ": the scale holds for the rest of the block"));
        vm.revertToStateAndDelete(snap);
    }

    function _previewedStepCommits(string memory what) internal returns (bool stepped_) {
        Preview memory v = _preview();
        if (!v.available) return false;
        uint256 amount0;
        uint256 amount1;
        if (v.gatePassed) amount0 = 1;
        else if (v.need0 < type(uint128).max) amount0 = v.need0;
        else if (v.need1 < type(uint128).max) amount1 = v.need1;
        else return false;
        if (!v.gatePassed) {
            uint256 snap = vm.snapshotState();
            (bool below, bytes4 err) = _donate(amount0 == 0 ? 0 : amount0 - 1, amount1 == 0 ? 0 : amount1 - 1);
            assertFalse(below, string.concat(what, ": one wei under the previewed donation is refused"));
            assertEq(err, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
            vm.revertToStateAndDelete(snap);
        }
        vm.recordLogs();
        (bool ok,) = _donate(amount0, amount1);
        assertTrue(ok, string.concat(what, ": the previewed donation commits"));
        assertEq(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector), 1, what);
        assertEq(_scale(), v.candidate, string.concat(what, ": at the previewed candidate"));
        assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and stamps the step's date"));
        _check(string.concat(what, ", previewed step"));
        stepped_ = true;
    }

    function _forcedStepTakesTheBlock(Tally memory t, bool isToken0Out, string memory what) internal {
        uint256 snap = vm.snapshotState();
        Preview memory v = _preview();
        uint256 scaleBefore = _scale();
        vm.recordLogs();
        bool forced = factory.forceRepeg(_pairList())[0];
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (!forced) {
            vm.revertToStateAndDelete(snap);
            return;
        }
        ++t.cases;
        assertEq(_countOf(logs, IUniPoolPairCore.RepegForced.selector), 1, what);
        assertEq(_scale(), v.candidate, string.concat(what, ": the forced step lands on the previewed candidate"));
        assertTrue(_scale() != scaleBefore, string.concat(what, ": and moves the scale"));
        assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": the forced step stamps the step's date"));
        ++t.firstStepped;
        _check(what);
        for (uint8 kind; kind < 3; ++kind) {
            string memory later = string.concat(what, ", then ", _kindName(kind));
            Call memory c = _call(kind, isToken0Out, false);
            assertEq(c.steps, 0, string.concat(later, ": no step after the forced one in its block"));
            if (kind == DONATE) {
                assertFalse(c.ok, string.concat(later, ": the donation is refused"));
                assertEq(c.err, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, later);
            } else {
                assertTrue(c.ok, string.concat(later, ": goes through"));
            }
        }
        _assertNoSecondStep(what);
        if (_preview().available) ++t.candidateLeft;
        _check(what);
        _assertNextBlockStepsAgain(t, what);
        vm.revertToStateAndDelete(snap);
    }

    function _forcedFirstOn(uint256 fromCurve, uint256 toCurve) internal returns (Tally memory t_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            for (uint256 d; d < 2; ++d) {
                bool isToken0Out = d == 0;
                uint256 snap = vm.snapshotState();
                if (_drift(isToken0Out)) _forcedStepTakesTheBlock(t_, isToken0Out, _label(s, isToken0Out, "forced"));
                vm.revertToStateAndDelete(snap);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _assertPreviewIsTheDoorNextBlock(string memory what) internal returns (bool exact_) {
        uint256 snap = vm.snapshotState();
        _nextBlock(1);
        Preview memory v = _preview();
        if (v.gatePassed) {
            (bool ok,) = _donate(1, 0);
            assertTrue(ok, string.concat(what, ": next block, the cleared gate takes a wei"));
            exact_ = true;
        } else if (v.need0 < type(uint128).max) {
            uint256 inner = vm.snapshotState();
            (bool ok,) = _donate(v.need0, 0);
            assertTrue(ok, string.concat(what, ": next block, the previewed donation commits"));
            vm.revertToState(inner);
            (bool below, bytes4 err) = _donate(v.need0 - 1, 0);
            assertFalse(below, string.concat(what, ": and one wei less does not"));
            assertEq(err, IUniPoolPairCore.UniPoolPairRepegDonationInsufficient.selector, what);
            exact_ = true;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _previewAfterTheStepOn(uint256 fromCurve, uint256 toCurve)
        internal
        returns (uint256 spent_, uint256 exact_)
    {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            for (uint256 d; d < 2; ++d) {
                bool isToken0Out = d == 0;
                uint256 snap = vm.snapshotState();
                if (_drift(isToken0Out) && _call(SWAP, isToken0Out, true).ok) {
                    string memory what = _label(s, isToken0Out, "after a swap in the block");
                    assertEq(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": the swap took the step"));
                    _assertSpentStepPreviewMatchesTheDoors(what);
                    ++spent_;
                    if (_assertPreviewIsTheDoorNextBlock(what)) ++exact_;
                }
                vm.revertToStateAndDelete(snap);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _tryBorrowTight(bool isToken0, uint128 amount, int24 margin) internal returns (bool ok_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, isToken0 ? r1 : r0);
        BorrowParams memory params = _borrowParams(isToken0, amount, margin);
        vm.startPrank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        try pair.borrow(params) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _dueLiquidation() internal returns (bool due_) {
        (, uint256 r1) = _p().getReserves();
        if (!_tryBorrowTight(false, uint128(r1 * 3 / 100), 2)) return false;
        if (!_otherSwap(uint128(_reserveIn(false) / 4), false)) return false;
        _nextBlock(600);
        uint256 snap = vm.snapshotState();
        uint256 debt = _p().getTotalBorrowed1();
        pair.stabilize();
        due_ = _p().getTotalBorrowed1() < debt;
        vm.revertToStateAndDelete(snap);
    }

    function _liquidationLeavesTheStepOpen(Shape memory s, bool viaItsOwnPreamble) internal returns (bool reached_) {
        string memory what = string.concat(
            _shapeName(s), viaItsOwnPreamble ? ", the swap's own preamble liquidates" : ", liquidate then swap"
        );
        Preview memory before = _preview();
        uint256 debt = _p().getTotalBorrowed1();
        uint256 steps;
        if (!viaItsOwnPreamble) {
            vm.recordLogs();
            pair.stabilize();
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(_countOf(logs, IUniPoolPairCore.RepegCommitted.selector), 0, what);
            assertGt(_countOf(logs, IUniPoolPairCore.CurveCheckpointRefreshed.selector), 0, what);
            assertEq(_oracleStamp(), vm.getBlockTimestamp(), string.concat(what, ": the liquidation advanced it"));
            assertLt(_lastStep(), vm.getBlockTimestamp(), string.concat(what, ": and left the block's step open"));
            assertEq(_preview().candidate, before.candidate, string.concat(what, ": the step the preview named"));
        }
        Call memory c = _call(SWAP, false, false);
        assertTrue(c.ok, string.concat(what, ": the swap goes through"));
        assertLt(_p().getTotalBorrowed1(), debt, string.concat(what, ": the tight loan was liquidated"));
        assertLe(c.steps, 1, string.concat(what, ": the swap steps at most once"));
        steps = c.steps;
        if (steps == 1) {
            assertEq(_scale(), before.candidate, string.concat(what, ": the swap after it takes the previewed step"));
        } else if (_previewedStepCommits(what)) {
            steps = 1;
        }
        _check(what);
        if (steps == 1) {
            assertEq(_lastStep(), vm.getBlockTimestamp(), what);
            _assertNoSecondStep(what);
            reached_ = true;
        }
    }

    function _liquidationsOn(uint256 fromCurve, uint256 toCurve) internal returns (uint256 reached_) {
        for (uint256 curve = fromCurve; curve < toCurve; ++curve) {
            uint256 root = vm.snapshotState();
            Shape memory s = _shape(curve);
            _openEveryStep(s);
            if (_dueLiquidation()) {
                uint256 snap = vm.snapshotState();
                if (_liquidationLeavesTheStepOpen(s, false)) ++reached_;
                vm.revertToState(snap);
                if (_liquidationLeavesTheStepOpen(s, true)) ++reached_;
                vm.revertToStateAndDelete(snap);
            }
            vm.revertToStateAndDelete(root);
        }
    }

    function _openQuietPool() internal {
        _openShape(_shape(4));
        (, uint16 kink) = _p().getUtilizationFee();
        (,, uint24 burn) = _p().getFeesPips();
        (uint24 makerLent, uint24 makerNonLent) = _p().getMakerFeesPips();
        factory.setDynamicFee(0, 0, _pairList());
        factory.setUtilizationFee(0, kink, _pairList());
        factory.setFees(500, 0, burn, 0, 0, 0, 0, _pairList());
        factory.setUtilizationFee(0, uint16(BPS), _pairList());
        factory.setMakerFees(makerLent, makerNonLent, _pairList());
        _nextBlock(_p().getPriceDecay() + 1);
        pair.updateState();
    }

    function _wayBack(bool pushIsToken0Out, uint256 amountIn, uint256 pieces)
        internal
        returns (uint256 back_, uint256 steps_)
    {
        vm.recordLogs();
        uint256 piece = amountIn / pieces;
        for (uint256 i; i < pieces; ++i) {
            uint256 size = i + 1 == pieces ? amountIn - piece * (pieces - 1) : piece;
            (bool ok, uint256 out) = _swapAs(attacker, !pushIsToken0Out, size);
            assertTrue(ok, "every piece goes through");
            back_ += out;
        }
        steps_ = _countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector);
    }

    function _baseCase(bool pushIsToken0Out, uint256[3] memory expected) internal {
        _openQuietPool();
        uint256 paid = _reserveIn(pushIsToken0Out) / 5;
        (bool pushed, uint256 there) = _swapAs(attacker, pushIsToken0Out, paid);
        assertTrue(pushed, "the push goes through");
        _nextBlock(WAIT);
        uint256[3] memory pieces = [uint256(1), 5, 20];
        for (uint256 i; i < 3; ++i) {
            uint256 snap = vm.snapshotState();
            string memory what = string.concat("base case, way back in ", vm.toString(pieces[i]), " pieces");
            (uint256 back, uint256 steps) = _wayBack(pushIsToken0Out, there, pieces[i]);
            assertEq(steps, 1, string.concat(what, ": one step in the block"));
            assertEq(back, expected[i], what);
            _check(what);
            vm.revertToStateAndDelete(snap);
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairRepegOncePerBlockTest is UniPoolPairRepegOncePerBlockFixture {
    function testFuzz_repeg_aBlockOfRandomCallsStepsAtMostOnce(uint256 seed) public {
        Shape memory s = Shape({
            tier: _matrixTier(seed), curve: (seed >> 8) % CURVES, fee: STATIC_FEE, decimals0: 18, decimals1: 18
        });
        _openEveryStep(s);
        bool isToken0Out = (seed >> 24) % 2 == 0;
        uint256[3] memory shares = [uint256(5), 10, 20];
        uint256[4] memory waits = [uint256(12), 120, WAIT, 900];
        _otherSwap(uint128(_reserveIn(isToken0Out) / shares[(seed >> 32) % 3]), isToken0Out);
        _nextBlock(12);
        _placeWalls((seed >> 36) % 2 == 0);
        _nextBlock(waits[(seed >> 40) % 4]);
        uint256 calls = 2 + (seed >> 48) % 5;
        uint256 steps;
        bool stepped;
        for (uint256 i; i < calls; ++i) {
            uint8 kind = uint8((seed >> (56 + 3 * i)) % 5);
            if (kind == FORCE) {
                bool forced = factory.forceRepeg(_pairList())[0];
                if (forced) stepped = true;
                continue;
            }
            uint256 c;
            if (kind == STABILIZE) {
                vm.recordLogs();
                pair.stabilize();
                c = _countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector);
                assertEq(c, 0, "a liquidation takes no step");
            } else {
                c = _call(kind, (seed >> (80 + i)) % 2 == 0, !stepped).steps;
            }
            if (stepped) assertEq(c, 0, "no step after the block's step");
            steps += c;
            if (c != 0) stepped = true;
            assertEq(_lastStep() == vm.getBlockTimestamp(), stepped, "the step's date is the block's iff it stepped");
        }
        assertLe(steps, 1, _shapeName(s));
        _check(_shapeName(s));
        _nextBlock(1);
        assertLe(_call(SWAP, isToken0Out, true).steps, 1, "the next block steps at most once too");
    }

    function test_repeg_genesisLeavesTheStepDateAtZero() public {
        _openEveryStep(_shape(4));
        assertEq(_lastStep(), 0, "the genesis block's swaps take no step: the oracle sits on the scale");
    }

    function test_setRepegParams_atItsBounds_leavesBothClocksOfItsSlot() public {
        _openEveryStep(_shape(4));
        assertTrue(_drift(true), "the drift goes through");
        assertEq(_call(SWAP, true, true).steps, 1, "the first swap of the block steps");
        uint256 stepDate = _lastStep();
        uint64 oracleDate = _oracleStamp();
        uint64[2][3] memory bounds =
            [[uint64(1e18 - 1), uint64(FactoryConstants.MAX_MA_TIME)], [uint64(0), 1], [uint64(2e12), 866]];
        for (uint256 i; i < bounds.length; ++i) {
            factory.setRepegParams(bounds[i][0], bounds[i][0], bounds[i][1], _pairList());
            (uint64 allowedExtraProfit, uint64 adjustmentStep, uint64 maTime) = _p().getRepegParams();
            assertEq(allowedExtraProfit, bounds[i][0], "the profit buffer reads back");
            assertEq(adjustmentStep, bounds[i][0], "the step reads back");
            assertEq(maTime, bounds[i][1], "the EMA window reads back");
            assertEq(_lastStep(), stepDate, "the step's date does not move");
            assertEq(_oracleStamp(), oracleDate, "the oracle's date does not move");
        }
    }

    function test_repeg_nearTheEndOfUint40_bothClocksStampExactly_theSecondPastItRevertsOnTheCheckedCast() public {
        vm.warp(type(uint40).max - 30 days);
        _openEveryStep(_shape(4));
        assertTrue(_drift(true), "the drift goes through");
        Call memory c = _call(SWAP, true, true);
        assertEq(c.steps, 1, "the first swap of the block steps");
        assertEq(_lastStep(), vm.getBlockTimestamp(), "the step's date");
        assertEq(_oracleStamp(), vm.getBlockTimestamp(), "the oracle's date");
        vm.warp(type(uint40).max);
        c = _call(SWAP, false, true);
        assertTrue(c.ok, "a swap at the last uint40 second goes through");
        assertEq(_oracleStamp(), type(uint40).max, "the oracle's date at the last uint40 second");
        if (c.steps == 0) assertTrue(factory.forceRepeg(_pairList())[0], "or the forced step commits");
        assertEq(_lastStep(), type(uint40).max, "the step's date at the last uint40 second");
        _check("the last uint40 second");
        vm.warp(uint256(type(uint40).max) + 1);
        MockERC20Flex tin = _tokenIn(true);
        uint256 amountIn = _reserveIn(true) / 1000;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        vm.expectRevert(SafeCastLib.Overflow.selector);
        pair.swap(
            SwapParams({ amountIn: uint128(amountIn), amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        );
        vm.stopPrank();
    }

    function test_repeg_baseCase_pushToken0Out_wayBackInOneFiveAndTwentyPieces_paysAsPinned() public {
        _baseCase(
            true,
            [uint256(206_516_749_639_773_158_183_637), 206_941_761_079_029_431_498_033, 206_993_791_178_661_919_554_647]
        );
    }

    function test_repeg_baseCase_pushToken1Out_wayBackInOneFiveAndTwentyPieces_paysAsPinned() public {
        _baseCase(
            false,
            [uint256(427_060_223_737_493_770_357_250), 428_724_589_536_112_247_594_603, 428_858_479_682_253_107_364_145]
        );
    }

    function test_repeg_defaultCurve_twoStepsInOneBlockAreImpossibleWhateverTheMixOfSwapFillAndDonate() public {
        _assertTally(_mixesOn(4, 5), 1);
    }

    function test_repeg_firstCallOfTheBlock_takesThePreviewedStep_defaultCurve() public {
        uint256[3] memory stepped = _firstCallsOn(4, 5);
        assertEq(stepped[SWAP], 2, "a swap takes the step, both directions");
        assertEq(stepped[FILL], 2, "a fillTick takes the step, both directions");
        assertEq(stepped[DONATE], 2, "a donation takes the step, both directions");
    }

    function test_previewRepeg_afterTheBlocksStep_refusesEveryDonationAndQuotesTheNextBlockExactly_defaultCurve()
        public
    {
        (uint256 spent, uint256 exact) = _previewAfterTheStepOn(4, 5);
        assertEq(spent, 2, "both directions reached a spent step");
        assertEq(exact, 2, "the next block quoted a donation the door takes, both directions");
    }

    function test_repeg_liquidationEarlierInTheBlock_leavesTheStepToTheNextCallThatPassesTheGate_defaultCurve() public {
        assertEq(_liquidationsOn(4, 5), 2, "both liquidation doors");
    }

    function test_repeg_forceRepegTakesTheBlocksStep_noLaterCallStepsAfterIt_defaultCurve() public {
        Tally memory t = _forcedFirstOn(4, 5);
        assertEq(t.cases, 2, "the forced step committed in both directions");
        assertEq(t.firstStepped, t.cases, "the forced step moved the scale");
        assertEq(t.nextStepped, t.cases, "the next block stepped again");
    }

    function test_repeg_everyCurve_forceRepegTakesTheBlocksStep_noLaterCallStepsAfterIt() public {
        Tally memory t = _forcedFirstOn(0, CURVES);
        assertEq(t.cases, 2 * CURVES, "every curve, both directions");
        assertEq(t.nextStepped, 2 * CURVES, "the next block stepped again");
    }

    function test_repeg_everyCurveCurveModel_twoStepsInOneBlockAreImpossibleWhateverTheMix() public {
        _assertTally(_mixesOn(0, CURVES), CURVES);
    }

    function test_repeg_everyCurve_firstCallOfTheBlockTakesThePreviewedStep() public {
        uint256[3] memory stepped = _firstCallsOn(0, CURVES);
        assertEq(stepped[SWAP], CURVES * 2, "a swap takes the step on every curve, both directions");
        assertEq(stepped[FILL], CURVES * 2, "a fillTick takes the step on every curve, both directions");
        assertEq(stepped[DONATE], CURVES * 2, "a donation takes the step on every curve, both directions");
    }

    function test_previewRepeg_everyCurve_afterTheBlocksStepRefusesEveryDonationAndQuotesTheNextBlockExactly() public {
        (uint256 spent, uint256 exact) = _previewAfterTheStepOn(0, CURVES);
        assertEq(spent, CURVES * 2, "every curve reached a spent step in both directions");
        assertEq(exact, CURVES * 2, "the next block quoted a donation the door takes on every curve");
    }

    function test_repeg_everyCurve_liquidationEarlierInTheBlockLeavesTheStepToTheNextCallThatPassesTheGate() public {
        assertGe(_liquidationsOn(0, CURVES), CURVES, "a step followed the liquidation in its block across the curves");
    }
}

contract UniPoolPairRepegOncePerBlockHandler {
    UniPoolPairRepegOncePerBlockInvariantBase internal immutable SUITE;

    constructor(UniPoolPairRepegOncePerBlockInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function fill(uint256 seed) external {
        SUITE.actFill(seed);
    }

    function donate(uint256 seed) external {
        SUITE.actDonate(seed);
    }

    function borrow(uint256 seed) external {
        SUITE.actBorrow(seed);
    }

    function settle() external {
        SUITE.actSettle();
    }

    function nextBlock(uint256 seed) external {
        SUITE.actNextBlock(seed);
    }
}

abstract contract UniPoolPairRepegOncePerBlockInvariantBase is UniPoolPairRepegOncePerBlockFixture {
    UniPoolPairRepegOncePerBlockHandler internal handler;
    uint256 internal stampSeen;
    uint256 internal stepsInBlock;
    uint256 internal maxStepsInABlock;
    uint256 internal steps;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public override {
        super.setUp();
        _openEveryStep(_invariantShape());
        _placeWalls(true);
        handler = new UniPoolPairRepegOncePerBlockHandler(this);
        bytes4[] memory selectors = new bytes4[](8);
        selectors[0] = UniPoolPairRepegOncePerBlockHandler.swap.selector;
        selectors[1] = UniPoolPairRepegOncePerBlockHandler.swap.selector;
        selectors[2] = UniPoolPairRepegOncePerBlockHandler.fill.selector;
        selectors[3] = UniPoolPairRepegOncePerBlockHandler.donate.selector;
        selectors[4] = UniPoolPairRepegOncePerBlockHandler.borrow.selector;
        selectors[5] = UniPoolPairRepegOncePerBlockHandler.settle.selector;
        selectors[6] = UniPoolPairRepegOncePerBlockHandler.nextBlock.selector;
        selectors[7] = UniPoolPairRepegOncePerBlockHandler.nextBlock.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function _track(uint256 stepped) internal {
        if (vm.getBlockTimestamp() != stampSeen) (stampSeen, stepsInBlock) = (vm.getBlockTimestamp(), 0);
        stepsInBlock += stepped;
        steps += stepped;
        if (stepsInBlock > maxStepsInABlock) maxStepsInABlock = stepsInBlock;
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        uint256 amountIn = _reserveIn(isToken0Out) * (1 + (seed >> 8) % 1000) / 10_000;
        vm.recordLogs();
        _swapAs(taker, isToken0Out, amountIn);
        _track(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector));
    }

    function actFill(uint256 seed) external {
        if (wallTicks.length == 0) return;
        vm.recordLogs();
        _fillWall(
            wallsSellToken0, wallTicks[seed % wallTicks.length], uint128(_unit(!wallsSellToken0) * (1 + seed % 200))
        );
        _track(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector));
    }

    function actDonate(uint256 seed) external {
        bool found;
        uint256 amount0;
        uint256 amount1;
        if (seed % 2 == 0) (found, amount0, amount1) = _fundingDonation();
        if (!found) {
            (uint256 r0, uint256 r1) = _p().getReserves();
            uint256 share = 1 + (seed >> 8) % 100;
            if (seed % 4 == 1) amount0 = r0 * share / 1000;
            else amount1 = r1 * share / 1000;
        }
        vm.recordLogs();
        _donate(amount0, amount1);
        _track(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector));
    }

    function actBorrow(uint256 seed) external {
        (uint256 r0, uint256 r1) = _p().getReserves();
        bool isToken0 = seed % 2 == 0;
        _tryBorrowTight(
            isToken0, uint128((isToken0 ? r0 : r1) * (1 + (seed >> 8) % 30) / 1000), int24(int256(1 + (seed >> 16) % 4))
        );
    }

    function actSettle() external {
        vm.recordLogs();
        pair.stabilize();
        _track(_countOf(vm.getRecordedLogs(), IUniPoolPairCore.RepegCommitted.selector));
    }

    function actNextBlock(uint256 seed) external {
        _nextBlock(1 + seed % 600);
    }

    function invariant_noBlockStepsTwice() public view {
        assertLe(maxStepsInABlock, 1, "one recentering step per block at most");
    }

    function invariant_poolIsNeverShort() public {
        _check("one step per block");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegOncePerBlockInvariantDefaultCurve is UniPoolPairRepegOncePerBlockInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(4);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegOncePerBlockInvariantFlatCurve is UniPoolPairRepegOncePerBlockInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(0);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairRepegOncePerBlockInvariantSteepCurve is UniPoolPairRepegOncePerBlockInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = _shape(8);
    }
}
