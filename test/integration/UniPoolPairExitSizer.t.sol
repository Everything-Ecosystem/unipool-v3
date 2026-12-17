// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/console2.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { PreviewBudgetHarness } from "./UniPoolPairViewCascadeAdversarial.t.sol";
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;
using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for PreviewBudgetHarness;
using OrderBook for IUniPoolPair;

contract UniPoolPairExitSizerTest is UniPoolPairSupplyExitDriver {
    uint256 internal probesAtZero;

    uint256 internal probesBelowFull;

    uint256 internal probesAtFull;

    uint256 internal maxExcessSeen;

    uint256 internal excessProbes;

    function _probeAssets(address who, string memory where) internal returns (uint128 quoted_) {
        _stabilize();
        _checkIdentity(string.concat(where, " / at the quote"));
        _assertPhysicalArmIsNotBinding(true, where);

        (, uint128 held,) = _v().getSupplyPosition(who, true);
        uint256 index = pair.ledger0().supplyIndex;
        uint256 fullValue = SupplyIndex._toUnderlying(held, index);

        quoted_ = _v().getMaxUnlendAssets(who, true);
        assertLe(quoted_, fullValue, "the sizer quoted more underlying than the position is worth");

        uint128 burn = quoted_ == 0 ? 0 : uint128(SupplyIndex._sharesToBurnFor(quoted_, index));
        assertLe(burn, held, "the quoted withdrawal would burn more shares than the position holds");

        if (quoted_ == 0) probesAtZero++;
        else if (quoted_ == fullValue) probesAtFull++;
        else probesBelowFull++;

        (Arm arm, Arms memory a) = _classifyRefusal(
            who, true, SupplyIndex._sharesToBurnFor(uint256(quoted_) + 1, index), uint256(quoted_) + 1
        );
        _bumpRefusal(arm);
        _logArms(where, arm, a);
        console2.log("  quote (assets) / position value", quoted_, fullValue);
        console2.log("  front the quote needs          ", _frontNeeded(true, _principalFor(who, true, burn), quoted_));

        _assertAttainable(who, quoted_, burn, index, where);
        _assertMaximal(who, quoted_, where);
        _assertNotBelowConvertedShareQuote(who, quoted_, index, where);
    }

    function _assertAttainable(address who, uint128 quoted, uint128 burn, uint256 index, string memory where) internal {
        if (quoted == 0) return;
        uint256 snap = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(who);
        vm.prank(who);
        (uint128 burned,) = pair.unlendAssets(true, quoted, address(0));
        assertEq(token0.balanceOf(who) - balBefore, quoted, "the sized withdrawal did not pay its exact quote");
        assertEq(burned, burn, "the sized withdrawal burned other than the door's ceil");
        assertEq(burned, SupplyIndex._sharesToBurnFor(quoted, index), "the burn is not the production ceil");
        _checkIdentity(string.concat(where, " / after the sized withdrawal"));
        vm.revertToState(snap);
    }

    function _assertMaximal(address who, uint128 quoted, string memory where) internal {
        if (quoted == type(uint128).max) return;
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        try pair.unlendAssets(true, quoted + 1, address(0)) returns (uint128, uint128) {
            assertTrue(false, string.concat("unlendAssets accepted MORE than the sizer quoted @", where));
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector
                    || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector,
                string.concat("the refusal one wei past the sizer is not an exit-gate revert @", where)
            );
        }
        vm.revertToState(snap);
    }

    function _assertNotBelowConvertedShareQuote(address who, uint128 quoted, uint256 index, string memory where)
        internal
    {
        uint128 shareQuote = _v().getMaxUnlendShares(who, true);
        uint256 converted = SupplyIndex._toUnderlying(shareQuote, index);
        assertGe(
            uint256(quoted),
            converted,
            string.concat("the assets sizer quoted BELOW the converted share sizer @", where)
        );
        if (quoted > converted) {
            excessProbes++;
            if (quoted - converted > maxExcessSeen) maxExcessSeen = quoted - converted;
            console2.log("  EXCESS over convertToAssets(maxRedeem)", quoted - converted);
        }
    }

    function _squeezeIntoTheFrontBoundRegime() internal {
        _lend0(lender, 400_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
        _ladderBorrowT0(borrower, 9950);
        pair.updateState();
    }

    function _openSmallLiveLoan() internal {
        _seasonAndLend(200_000e18);
        _growToken0Index(100_000e18, 365 days, 20_000);
        pair.updateState();
        _borrowToken0(borrower, 400e18);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        pair.updateState();
    }

    function _placeNonLentT0(address who, uint128 amount, int24 tick) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();
    }

    function _logPhysicalGap(string memory where) internal view {
        Arms memory a = _arms(true, 0);
        console2.log(string.concat("PHYSICAL GAP [", where, "]"));
        console2.log("  physicalCollective (X+margin)", a.physicalAlgebraic);
        console2.log("  envelopePre                  ", a.envelopePre);
        console2.log("  slack                        ", a.physicalAlgebraic - int256(a.envelopePre));
        console2.log("  X                            ", _X(true));
        console2.log("  margin                       ", _margin(true));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_isExactWhenTheEnvelopeArmSaturates() public {
        _seasonAndLend(400_000e18);
        uint256 borrowed = _ladderBorrowT0(borrower, 9900);
        assertGt(borrowed, 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();

        uint128 quoted = _probeAssets(lender, "R1 envelope saturated");
        assertGt(armCapacityRefusals, 0, "REGIME 1 not reached: the capacity precondition never refused");
        assertGt(probesBelowFull, 0, "REGIME 1 vacuous: the quote was not strictly inside the position");
        assertGt(quoted, 0, "REGIME 1 vacuous: the sizer quoted zero");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_isExactWhenTheEnvelopeArmBindsStrictly() public {
        _squeezeIntoTheFrontBoundRegime();

        uint128 quoted = _probeAssets(lender, "R2 envelope strictly positive");
        assertGt(armEnvelopeRefusals, 0, "REGIME 2 not reached: the envelope arm never refused");
        assertGt(quoted, 0, "REGIME 2 vacuous: the sizer quoted zero");
        assertGt(probesBelowFull, 0, "REGIME 2 vacuous: the quote was not strictly inside the position");
        assertGt(_arms(true, 0).envelopePre, 0, "REGIME 2 vacuous: the envelope was already saturated");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_isExactWhenTheEnvelopeArmBindsStrictly() public {
        _squeezeIntoTheFrontBoundRegime();
        _stabilize();
        _assertPhysicalArmIsNotBinding(true, "R2 / share door");

        (, uint128 held,) = _v().getSupplyPosition(lender, true);
        uint256 index = pair.ledger0().supplyIndex;
        uint128 quoted = _v().getMaxUnlendShares(lender, true);
        (Arm arm, Arms memory a) =
            _classifyRefusal(lender, true, uint256(quoted) + 1, SupplyIndex._toUnderlying(uint256(quoted) + 1, index));
        _bumpRefusal(arm);
        _logArms("R2 / share door", arm, a);
        console2.log("  quote (shares) / held", quoted, held);
        assertEq(uint256(arm), uint256(Arm.ENVELOPE), "REGIME 2 not reached on the share door");
        assertGt(quoted, 0, "REGIME 2 vacuous on the share door");
        assertLt(quoted, held, "REGIME 2 vacuous on the share door: the whole position was quoted");

        uint256 snap = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        (uint256 withdrawn,) = pair.unlendShares(true, quoted, address(0));
        assertEq(withdrawn, SupplyIndex._toUnderlying(quoted, index), "the sized share exit paid other than its image");
        assertEq(token0.balanceOf(lender) - balBefore, withdrawn, "the sized share exit did not deliver its payout");
        _checkIdentity("R2 / after the sized share exit");
        vm.revertToState(snap);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, quoted + 1, address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_frontableCeiling_receivableArmSetsTheCeilingValue() public {
        _openSmallLiveLoan();
        _stabilize();

        Arms memory a = _arms(true, 0);
        console2.log("R3 ceiling / envelopePre", a.ceiling, a.envelopePre);
        console2.log("R3 receivable           ", a.receivable);
        assertGt(a.receivable, 0, "R3 vacuous: the receivable is zero");
        assertLt(a.receivable, a.envelopePre, "R3 not reached: the receivable is not the ceiling's binding arm");
        assertEq(a.ceiling, a.receivable, "R3 not reached: the ceiling is not the receivable");

        _probeAssets(lender, "R3 receivable sets the ceiling");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_isExactWhenTheReceivableArmIsZero() public {
        _seasonAndLend(400_000e18);
        _lend0(lender2, 400_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
        _repayLadderT0(borrower);
        pair.updateState();
        assertEq(pair.ledger0().totalBorrowed, 0, "setup: a token0 loan survived, so the receivable is not zero");

        uint128 firstOut = _v().getMaxUnlendAssets(lender2, true);
        if (firstOut > 0) {
            vm.prank(lender2);
            pair.unlendAssets(true, firstOut, address(0));
        }

        _probeAssets(lender, "R3 receivable at zero");
        assertEq(_arms(true, 0).receivable, 0, "the zero-receivable regime did not materialise");
        assertEq(pair.frontableCeilingOf(true), 0, "the zero-ceiling regime did not materialise");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_frontableCeiling_physicalCollectiveArmNeverBinds() public {
        _seasonAndLend(200_000e18);
        _assertPhysicalArmIsNotBinding(true, "R4 / idle token0");
        _assertPhysicalArmIsNotBinding(false, "R4 / idle token1");

        _placeNonLentT0(maker, 600_000e18, _spotTick() - 6);
        _placeNonLentT0(maker, 600_000e18, _spotTick() - 12);
        _stabilize();
        _assertPhysicalArmIsNotBinding(true, "R4 / heavy non-lent order escrow");
        _logPhysicalGap("R4 / heavy non-lent order escrow");

        _ladderBorrowT0(borrower, 10_000);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _stabilize();
        _assertPhysicalArmIsNotBinding(true, "R4 / drained and over-utilized");
        _logPhysicalGap("R4 / drained and over-utilized");

        _probeAssets(lender, "R4 / drained and over-utilized");
        assertEq(armPhysicalRefusals, 0, "the physical-collective arm refused an exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_exceedsTheConvertedShareQuote() public {
        _squeezeIntoTheFrontBoundRegime();
        _stabilize();

        uint256 index = pair.ledger0().supplyIndex;
        uint128 shareQuote = _v().getMaxUnlendShares(lender, true);
        uint256 converted = SupplyIndex._toUnderlying(shareQuote, index);
        uint128 assetQuote = _v().getMaxUnlendAssets(lender, true);

        console2.log("supply index L (RAY)       ", index);
        console2.log("one share, in raw units    ", SupplyIndex._priceOfShares(1, index));
        console2.log("maxRedeem (shares)         ", uint256(shareQuote));
        console2.log("convertToAssets(maxRedeem) ", converted);
        console2.log("maxWithdraw (assets)       ", uint256(assetQuote));
        console2.log("EXCESS, in raw units       ", uint256(assetQuote) - converted);

        assertGt(uint256(assetQuote), converted, "the EXCEEDS regime did not materialise");

        uint256 snap = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(lender);
        vm.prank(lender);
        pair.unlendAssets(true, uint128(converted + 1), address(0));
        assertEq(token0.balanceOf(lender) - balBefore, converted + 1, "the wei past the converted quote did not arrive");
        _checkIdentity("exceeds / after withdrawing past the converted quote");
        vm.revertToState(snap);

        assertEq(
            SupplyIndex._sharesToBurnFor(converted + 1, index),
            uint256(shareQuote) + 1,
            "the excess wei does not ride the share the share door refused"
        );
        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendShares(true, shareQuote + 1, address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_coversAllReachableRegimes() public {
        _lend0(lender, 400_000e18);
        _probeAssets(lender, "walk / idle");

        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
        _ladderBorrowT0(borrower, 9950);
        pair.updateState();
        _probeAssets(lender, "walk / envelope binds strictly");

        vm.warp(vm.getBlockTimestamp() + 400 days);
        pair.updateState();
        _probeAssets(lender, "walk / envelope saturated");

        _repayLadderT0(borrower);
        pair.updateState();
        _growToken0Index(20_000e18, 365 days, 20_000);
        _setToken0BaseRate(200);
        pair.updateState();
        _borrowToken0(borrower, 400e18);
        vm.warp(vm.getBlockTimestamp() + 3 hours);
        pair.updateState();
        _probeAssets(lender, "walk / receivable sets the ceiling");
        assertEq(
            _arms(true, 0).ceiling,
            _arms(true, 0).receivable,
            "walk: the receivable segment did not make the receivable the ceiling"
        );
        assertLt(
            _arms(true, 0).receivable,
            _arms(true, 0).envelopePre,
            "walk: the receivable segment did not put the receivable below the envelope"
        );

        console2.log("quote classes: zero / below-full / at-full", probesAtZero, probesBelowFull, probesAtFull);
        console2.log("refusals: capacity / envelope", armCapacityRefusals, armEnvelopeRefusals);
        console2.log("refusals: receivable / physical", armReceivableRefusals, armPhysicalRefusals);
        console2.log("refusals: share domain", armDomainRefusals);
        console2.log("probes with a strict excess / largest excess", excessProbes, maxExcessSeen);
        assertGt(armEnvelopeRefusals, 0, "COVERAGE: the envelope arm never refused strictly");
        assertGt(armCapacityRefusals, 0, "COVERAGE: the capacity precondition never refused");
        assertGt(probesBelowFull, 0, "COVERAGE: the sizer never landed strictly inside the position");
        assertGt(excessProbes, 0, "COVERAGE: the EXCEEDS regime was never entered");
        assertEq(armPhysicalRefusals, 0, "the physical-collective arm refused an exit");
    }

    /// forge-config: default.fuzz.runs = 96
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_getMaxUnlendAssets_quotedAssetsAreAcceptedAndOneMoreIsRefused(
        uint96 lendSeed,
        uint96 borrowSeed,
        uint32 warpSeed,
        bool closeTheLoan
    ) public {
        uint128 lendAmount = uint128(bound(uint256(lendSeed), 1e18, 500_000e18));
        uint256 borrowUtilBps = bound(uint256(borrowSeed), 0, 10_000);
        uint256 warpSecs = bound(uint256(warpSeed), 1 days, 400 days);

        _seasonAndLend(lendAmount);
        _ladderBorrowT0(borrower, borrowUtilBps);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        if (closeTheLoan) _repayLadderT0(borrower);

        _probeAssets(lender, "fuzzed lent-exit state");
        _assertWedgeBoth();
        assertEq(armPhysicalRefusals, 0, "the physical-collective arm refused an exit");
    }

    /// forge-config: default.fuzz.runs = 96
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_getMaxUnlendAssets_isExactInTheFrontBoundRegime(
        uint96 lendSeed,
        uint32 warpSeed,
        uint16 squeezeSeed
    ) public {
        uint128 lendAmount = uint128(bound(uint256(lendSeed), 50_000e18, 500_000e18));
        uint256 warpSecs = bound(uint256(warpSeed), 30 days, 400 days);
        uint256 squeezeBps = bound(uint256(squeezeSeed), 9500, 9999);

        _lend0(lender, lendAmount);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        _ladderBorrowT0(borrower, squeezeBps);
        pair.updateState();

        _probeAssets(lender, "fuzzed front-bound state");
        _assertWedgeBoth();
        assertEq(armPhysicalRefusals, 0, "the physical-collective arm refused an exit");
    }

    function _probe(address who, string memory where) internal returns (uint128 quoted_) {
        _stabilize();
        _checkIdentity(string.concat(where, " / at the quote"));
        _assertPhysicalArmIsNotBinding(true, where);

        (, uint128 held,) = _v().getSupplyPosition(who, true);
        quoted_ = _v().getMaxUnlendShares(who, true);
        assertLe(quoted_, held, "the sizer quoted more shares than the position holds");

        if (quoted_ == 0) probesAtZero++;
        else if (quoted_ == held) probesAtFull++;
        else probesBelowFull++;

        uint256 index = pair.ledger0().supplyIndex;
        (Arm arm, Arms memory a) =
            _classifyRefusal(who, true, uint256(quoted_) + 1, SupplyIndex._toUnderlying(uint256(quoted_) + 1, index));
        _bumpRefusal(arm);
        _logArms(where, arm, a);

        if (quoted_ < held) {
            uint256 overSnap = vm.snapshotState();
            vm.prank(who);
            try pair.unlendShares(true, quoted_ + 1, address(0)) returns (uint256, uint128) {
                assertTrue(false, "unlendShares accepted MORE shares than the sizer quoted");
            } catch (bytes memory err) {
                bytes4 sel = bytes4(err);
                assertTrue(
                    sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
                        || sel == IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
                    "the refusal one share past the sizer is not a capacity-family revert"
                );
            }
            vm.revertToState(overSnap);
        }

        if (quoted_ > 0) {
            uint256 exitSnap = vm.snapshotState();
            uint256 expected = SupplyIndex._toUnderlying(quoted_, pair.ledger0().supplyIndex);
            uint256 balBefore = token0.balanceOf(who);
            vm.prank(who);
            (uint256 withdrawn,) = pair.unlendShares(true, quoted_, address(0));
            assertEq(withdrawn, expected, "the sized exit paid something other than its shares' image");
            assertEq(token0.balanceOf(who) - balBefore, withdrawn, "the sized exit did not deliver its payout");
            _checkIdentity(string.concat(where, " / after the sized exit"));
            vm.revertToState(exitSnap);

            uint256 assetSnap = vm.snapshotState();
            vm.prank(who);
            (uint128 burned,) = pair.unlendAssets(true, uint128(expected), address(0));
            assertLe(burned, quoted_, "unlendAssets burned MORE shares than the sizer quoted for the same value");
            _checkIdentity(string.concat(where, " / after the sibling asset door"));
            vm.revertToState(assetSnap);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_isExactWhenTheCapacityGateBinds() public {
        _seasonAndLend(400_000e18);
        uint256 borrowed = _ladderBorrowT0(borrower, 9900);
        assertGt(borrowed, 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        uint128 quoted = _probe(lender, "capacity-bound");
        console2.log("capacity-bound quote / borrowed", quoted, borrowed);
        assertGt(probesBelowFull, 0, "the capacity gate never bound: the maximality probe was vacuous");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_isExactWhenTheFrontingCeilingIsZero() public {
        _seasonAndLend(400_000e18);
        _lend0(lender2, 400_000e18);
        _ladderBorrowT0(borrower, 5000);
        vm.warp(vm.getBlockTimestamp() + 200 days);
        pair.updateState();
        _repayLadderT0(borrower);
        pair.updateState();
        assertEq(pair.ledger0().totalBorrowed, 0, "setup: every token0 loan is closed, so the front ceiling is 0");

        uint128 firstOut = _v().getMaxUnlendShares(lender2, true);
        vm.prank(lender2);
        pair.unlendShares(true, firstOut, address(0));

        _probe(lender, "zero-ceiling");
        assertEq(pair.frontableCeilingOf(true), 0, "the zero-ceiling regime did not materialise");
        assertGt(probesAtFull + probesBelowFull, 0, "the zero-ceiling probe never ran");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_isZeroWhenTheSideIsOverTheCap() public {
        _seasonAndLend(100_000e18);
        _ladderBorrowT0(borrower, 10_000);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        uint256 gross = uint256(pair.ledger0().totalBorrowed) + pair.ledger0().frontedYield;
        vm.assume(gross > 0);
        _probe(lender, "over-utilized");
    }

    /// forge-config: default.fuzz.runs = 96
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_getMaxUnlendShares_quotedSharesAreAcceptedAndOneMoreIsRefused(
        uint96 lendSeed,
        uint96 borrowSeed,
        uint32 warpSeed,
        bool closeTheLoan
    ) public {
        uint128 lendAmount = uint128(bound(uint256(lendSeed), 1e18, 500_000e18));
        uint256 borrowUtilBps = bound(uint256(borrowSeed), 0, 10_000);
        uint256 warpSecs = bound(uint256(warpSeed), 1 days, 400 days);

        _seasonAndLend(lendAmount);
        _ladderBorrowT0(borrower, borrowUtilBps);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();
        if (closeTheLoan) _repayLadderT0(borrower);

        _probe(lender, "fuzzed lent-exit state");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendShares_coversAllThreeBoundClasses() public {
        _seasonAndLend(400_000e18);
        _probe(lender, "class walk / idle");
        _ladderBorrowT0(borrower, 9900);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        pair.updateState();
        _probe(lender, "class walk / borrowed");
        _repayLadderT0(borrower);
        pair.updateState();
        _probe(lender, "class walk / repaid");
        _ladderBorrowT0(borrower, 10_000);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _probe(lender, "class walk / over-utilized");
        console2.log("bound classes seen: zero / below-full / at-full", probesAtZero, probesBelowFull, probesAtFull);
        assertGt(probesBelowFull, 0, "COVERAGE: the sizer never landed strictly inside the position");
        assertGt(probesAtFull, 0, "COVERAGE: the sizer never quoted the whole position");
    }

    function _pendingCascade() internal {
        _seasonAndLend(400_000e18);
        uint256 borrowed = _ladderBorrowT0(borrower, 9900);
        assertGt(borrowed, 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
    }

    function _projectedValue(address who) internal view returns (uint256 value_) {
        (,, value_) = _v().getSupplyPosition(who, true);
    }

    function _cascadePending() internal view returns (bool) {
        (uint256 p0, uint256 p1) = _v().previewReserves();
        (uint256 r0, uint256 r1) = _v().getReserves();
        return p0 != r0 || p1 != r1;
    }

    function _stabilizeToFixedPoint() internal returns (uint256 rounds_) {
        for (; rounds_ < 16; ++rounds_) {
            if (!_cascadePending() && uint256(_v().getLastUpdateTimestamp()) == vm.getBlockTimestamp()) return rounds_;
            pair.distributeProtocolFees();
        }
        revert("the cascade never reached a fixed point");
    }

    function _tryUnlendAssets(address who, uint256 amount) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        (ok_,) = address(pair)
            .call(abi.encodeWithSignature("unlendAssets(bool,uint128,address)", true, uint128(amount), address(0)));
        vm.revertToState(snap);
    }

    function _tryUnlendShares(address who, uint256 amount) internal returns (bool ok_) {
        uint256 snap = vm.snapshotState();
        vm.prank(who);
        (ok_,) = address(pair)
            .call(abi.encodeWithSignature("unlendShares(bool,uint128,address)", true, uint128(amount), address(0)));
        vm.revertToState(snap);
    }

    function _bisectTrueMaxAssets(address who, uint256 ceiling) internal returns (uint256 max_) {
        if (ceiling == 0) return 0;
        if (ceiling > type(uint128).max) ceiling = type(uint128).max;
        if (_tryUnlendAssets(who, ceiling)) return ceiling;
        uint256 lo = 1;
        uint256 hi = ceiling;
        while (lo < hi) {
            uint256 mid = lo + (hi - lo) / 2;
            if (_tryUnlendAssets(who, mid)) lo = mid + 1;
            else hi = mid;
        }
        max_ = lo - 1;
    }

    function _logSide(string memory tag) internal view {
        Ledger memory l = pair.ledger0();
        console2.log(tag);
        console2.log("  totalBorrowed / frontedYield", uint256(l.totalBorrowed), uint256(l.frontedYield));
        console2.log("  sideCap / frontableCeiling", _v().getSideCap(true), pair.frontableCeilingOf(true));
    }

    /// @notice The twin of the sizer suites that does NOT call {_stabilize} before it measures.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_staleIndex_quotesTheAccruedFigure_andTheDoorTakesItOneSecondLater() public {
        _seasonAndLend(400_000e18);
        _ladderBorrowT0(borrower, 9000);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _stabilize();

        uint128 quotedAtT = _v().getMaxUnlendShares(lender, true);
        assertGt(quotedAtT, 0, "setup: the sizer must quote something for staleness to matter");
        _check("stale / at the quote");

        vm.warp(vm.getBlockTimestamp() + 1);
        uint128 unaccrued = _v().getMaxUnlendShares(lender, true);

        uint256 snap = vm.snapshotState();
        pair.updateState();
        uint128 accrued = _v().getMaxUnlendShares(lender, true);
        vm.revertToState(snap);

        console2.log("quote at t / read at t+1s / accrued read at t+1s", quotedAtT, unaccrued, accrued);
        assertEq(unaccrued, accrued, "the sizer did not price the second of un-accrued interest");
        assertLt(unaccrued, quotedAtT, "the second did not move the quote: the probe is vacuous");
        assertTrue(_tryUnlendShares(lender, unaccrued), "the door refused its own un-accrued quote");
        assertFalse(_tryUnlendShares(lender, uint256(unaccrued) + 1), "the door accepted one past the quote");

        vm.prank(lender);
        pair.unlendShares(true, unaccrued, address(0));
        _check("stale / after the un-accrued quote");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_pendingCascade_bothSizersAreExactWithoutStabilizing() public {
        _pendingCascade();

        uint128 rawAssets = _v().getMaxUnlendAssets(lender, true);
        uint128 rawShares = _v().getMaxUnlendShares(lender, true);
        assertGt(rawAssets, 0, "setup: the asset sizer quoted nothing");
        assertGt(rawShares, 0, "setup: the share sizer quoted nothing");

        assertEq(
            uint256(rawAssets),
            _bisectTrueMaxAssets(lender, _projectedValue(lender)),
            "the asset sizer is not what the door accepts on the unstabilized side"
        );
        assertTrue(_tryUnlendShares(lender, rawShares), "the door refused the unstabilized share quote");
        assertFalse(
            _tryUnlendShares(lender, uint256(rawShares) + 1), "the door accepted one past the unstabilized share quote"
        );

        uint256 snap = vm.snapshotState();
        _stabilizeToFixedPoint();
        uint128 fixedPointAssets = _v().getMaxUnlendAssets(lender, true);
        uint128 fixedPointShares = _v().getMaxUnlendShares(lender, true);
        vm.revertToState(snap);

        console2.log("getMaxUnlendAssets  unstabilized / fixed-point", uint256(rawAssets), uint256(fixedPointAssets));
        console2.log("getMaxUnlendShares  unstabilized / fixed-point", uint256(rawShares), uint256(fixedPointShares));
        console2.log("assets ratio x1000", (uint256(rawAssets) * 1000) / fixedPointAssets);
        console2.log("shares ratio x1000", (uint256(rawShares) * 1000) / fixedPointShares);

        assertGe(rawAssets, fixedPointAssets, "stabilizing first grew the asset quote");
        assertGe(rawShares, fixedPointShares, "stabilizing first grew the share quote");
        _check("cascade / exact");
    }

    function test_oneEntryPointPreambleReachesTheCascadeFixedPoint() public {
        _pendingCascade();
        assertTrue(_cascadePending(), "setup: no cascade is pending");

        (uint256 loansAtEntry,) = LiveLoans.count(_v());
        pair.distributeProtocolFees();
        assertEq(uint256(_v().getLastUpdateTimestamp()), vm.getBlockTimestamp(), "one preamble did not accrue");
        (uint256 loansAfterOne,) = LiveLoans.count(_v());
        bool stillPending = _cascadePending();

        pair.distributeProtocolFees();
        (uint256 loansAfterTwo,) = LiveLoans.count(_v());
        pair.distributeProtocolFees();
        (uint256 loansAfterThree,) = LiveLoans.count(_v());

        console2.log("loans at entry / after one preamble", loansAtEntry, loansAfterOne);
        console2.log("loans after two / after three preambles", loansAfterTwo, loansAfterThree);
        console2.log("cascade still pending after ONE preamble");
        console2.log(stillPending ? 1 : 0);

        assertFalse(stillPending, "one preamble left the cascade short of its fixed point");
        assertLt(loansAfterOne, loansAtEntry, "the first preamble drained nothing: the probe is vacuous");
        assertEq(loansAfterTwo, loansAfterOne, "a second preamble still found work the first was allowed to do");
        assertEq(loansAfterThree, loansAfterTwo, "a third preamble still found work");
        _check("fixed point");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_isExactAcrossASizedExit() public {
        _pendingCascade();

        uint128 first = _v().getMaxUnlendAssets(lender, true);
        assertGt(first, 0, "setup: the sizer quoted nothing to follow");
        vm.prank(lender);
        pair.unlendAssets(true, first, address(0));
        _check("sized exit / after the first quote");

        assertEq(uint256(_v().getLastUpdateTimestamp()), vm.getBlockTimestamp(), "the door's preamble did not accrue");
        assertFalse(_cascadePending(), "the door's preamble left the cascade short of its fixed point");
        _logSide("state at the second quote");

        uint128 second = _v().getMaxUnlendAssets(lender, true);
        uint256 trueMaxAtSecond = _bisectTrueMaxAssets(lender, _projectedValue(lender));

        _stabilizeToFixedPoint();
        uint128 third = _v().getMaxUnlendAssets(lender, true);
        uint256 trueMaxAtFixedPoint = _bisectTrueMaxAssets(lender, _projectedValue(lender));

        console2.log("first sized exit", uint256(first));
        console2.log("second quote / the door's true max there", uint256(second), trueMaxAtSecond);
        console2.log("fixed-point quote / the door's true max there", uint256(third), trueMaxAtFixedPoint);

        assertEq(uint256(second), trueMaxAtSecond, "the second read is not what the door accepts");
        assertEq(uint256(third), trueMaxAtFixedPoint, "the sizer is not exact even at the cascade fixed point");
        _check("sized exit / measured");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_getMaxUnlendAssets_isExactAtTheCascadeFixedPoint() public {
        _pendingCascade();
        uint256 rounds = _stabilizeToFixedPoint();
        console2.log("preamble calls needed to reach the fixed point", rounds);

        uint128 quoted = _v().getMaxUnlendAssets(lender, true);
        assertGt(quoted, 0, "the sizer quoted nothing");
        assertTrue(_tryUnlendAssets(lender, quoted), "the sizer over-quoted at the fixed point");
        assertFalse(_tryUnlendAssets(lender, uint256(quoted) + 1), "the sizer under-quoted at the fixed point");
        console2.log("exact quote at the cascade fixed point", uint256(quoted));
        _check("fixed point / exact");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_followingTheSizerNaively_neverHitsARefusal_andKeepsTheSameValue() public {
        _pendingCascade();

        uint256 naive = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(lender);
        uint256 reverts;
        uint256 exits;
        for (uint256 k; k < 4; ++k) {
            uint128 q = _v().getMaxUnlendAssets(lender, true);
            if (q == 0) break;
            vm.prank(lender);
            (bool ok,) =
                address(pair).call(abi.encodeWithSignature("unlendAssets(bool,uint128,address)", true, q, address(0)));
            if (!ok) {
                reverts++;
                break;
            }
            exits++;
        }
        uint256 naiveCash = token0.balanceOf(lender) - balBefore;
        uint256 naiveResidual = _projectedValue(lender);
        _check("naive");
        vm.revertToState(naive);

        uint256 informed = vm.snapshotState();
        balBefore = token0.balanceOf(lender);
        _stabilizeToFixedPoint();
        uint128 q1 = _v().getMaxUnlendAssets(lender, true);
        vm.prank(lender);
        pair.unlendAssets(true, q1, address(0));
        uint256 informedCash = token0.balanceOf(lender) - balBefore;
        uint256 informedResidual = _projectedValue(lender);
        _check("informed");
        vm.revertToState(informed);

        console2.log("naive reverts / naive sized exits taken", reverts, exits);
        console2.log("cash out    naive / informed", naiveCash, informedCash);
        console2.log("residual    naive / informed", naiveResidual, informedResidual);
        console2.log("total value naive / informed", naiveCash + naiveResidual, informedCash + informedResidual);

        assertEq(reverts, 0, "the naive sequence hit a refusal: the sizer still over-quotes its own door");
        assertGt(exits, 0, "the naive sequence never exited: the comparison is vacuous");
        assertGe(naiveCash, informedCash, "stabilizing first paid the lender more cash than following the sizer");
        assertEq(
            naiveCash + naiveResidual,
            informedCash + informedResidual,
            "following the sizer naively moved value against the informed path"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_followingTheSizerNeverLeavesThePoolShort() public {
        _pendingCascade();
        uint128 quotedShares = _v().getMaxUnlendShares(lender, true);
        uint128 quotedAssets = _v().getMaxUnlendAssets(lender, true);

        if (quotedShares > 0) {
            uint256 s = vm.snapshotState();
            vm.prank(lender);
            pair.unlendShares(true, quotedShares, address(0));
            _check("sized share exit");
            vm.revertToState(s);
        }
        if (quotedAssets > 0) {
            uint256 s = vm.snapshotState();
            vm.prank(lender);
            pair.unlendAssets(true, quotedAssets, address(0));
            _check("sized asset exit");
            vm.revertToState(s);
        }
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_followingTheSizerIsNeverWorseInValue(uint96 lendSeed, uint96 borrowSeed, uint32 warpSeed) public {
        uint128 lendAmount = uint128(bound(uint256(lendSeed), 1e18, 500_000e18));
        uint256 utilBps = bound(uint256(borrowSeed), 1000, 10_000);
        uint256 warpSecs = bound(uint256(warpSeed), 1 days, 400 days);

        _seasonAndLend(lendAmount);
        _ladderBorrowT0(borrower, utilBps);
        vm.warp(vm.getBlockTimestamp() + warpSecs);
        pair.updateState();

        uint256 naive = vm.snapshotState();
        uint256 balBefore = token0.balanceOf(lender);
        for (uint256 k; k < 3; ++k) {
            uint128 q = _v().getMaxUnlendAssets(lender, true);
            if (q == 0) break;
            vm.prank(lender);
            (bool ok,) =
                address(pair).call(abi.encodeWithSignature("unlendAssets(bool,uint128,address)", true, q, address(0)));
            assertTrue(ok, "the door refused a quote the sizer had just given");
        }
        uint256 naiveTotal = token0.balanceOf(lender) - balBefore + _projectedValue(lender);
        _check("fuzz / naive");
        vm.revertToState(naive);

        uint256 informed = vm.snapshotState();
        balBefore = token0.balanceOf(lender);
        _stabilizeToFixedPoint();
        uint128 q1 = _v().getMaxUnlendAssets(lender, true);
        if (q1 > 0) {
            vm.prank(lender);
            pair.unlendAssets(true, q1, address(0));
        }
        uint256 informedTotal = token0.balanceOf(lender) - balBefore + _projectedValue(lender);
        _check("fuzz / informed");
        vm.revertToState(informed);

        assertGe(naiveTotal + 4, informedTotal, "following the sizer naively left the lender worse off in value");
    }

    function _onePreamble() internal {
        pair.distributeProtocolFees();
    }

    function _assertSolvent(string memory where) internal {
        _checkIdentity(where);
        assertGe(_X(true), 0, string.concat("token0 backing excess is negative @", where));
        assertGe(_X(false), 0, string.concat("token1 backing excess is negative @", where));
    }

    function _armStandingCascade() internal {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9900), 0, "setup: the ladder placed no token0 borrow");
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        (uint256 previewed0, uint256 previewed1) = _v().previewReserves();
        assertTrue(
            previewed0 != pair.ledger0().pricingReserve || previewed1 != pair.ledger1().pricingReserve,
            "setup: no liquidation cascade is pending"
        );
    }

    /// @notice The escrow half of the same question, on a pair that actually carries lent escrow.
    /// A cascade of HEALTHY loans is attribution-neutral — it writes the same amount off the reserve and off
    /// the debt — so the adversarial fixture above cannot move the free reserve or the escrow split at all. These
    /// probes need standing supply and a cascade deep enough to write juniors down; the driver below has both, and the
    /// oracle is again the production operand the gate reads, one preamble later.
    function test_getFreeReserve_matchesTheSliceTheSwapResidualGateReads() public {
        _armStandingCascade();
        _assertSolvent("free-reserve / before the preamble");

        uint256 stale = pair.committedFreeReserve(true);
        uint256 quoted = _v().getFreeReserve(true);

        uint256 snap = vm.snapshotState();
        _onePreamble();
        uint256 gate = pair.committedFreeReserve(true);
        _assertSolvent("free-reserve / after the preamble");
        vm.revertToState(snap);

        assertEq(quoted, gate, "getFreeReserve != the slice the swap residual gate reads after its own preamble");
        assertTrue(stale != gate, "the preamble moved no residual depth: the probe is vacuous");
    }

    function test_getAvailableEscrows_matchTheSplitTheExitGatesRead() public {
        _armStandingCascade();
        _assertSolvent("escrow-split / before the preamble");

        (,, uint256 staleSupply) = pair.committedEscrowAvailability(true);
        uint256 quotedOrder = _v().getAvailableOrderEscrow(true);
        uint256 quotedCollat = _v().getAvailableCollateralEscrow(true);
        uint256 quotedSupply = _v().getAvailableSupplyEscrow(true);

        uint256 snap = vm.snapshotState();
        _onePreamble();
        (uint256 gateOrder, uint256 gateCollat, uint256 gateSupply) = pair.committedEscrowAvailability(true);
        _assertSolvent("escrow-split / after the preamble");
        vm.revertToState(snap);

        assertEq(quotedOrder, gateOrder, "the order escrow split is not the one the exit gates read");
        assertEq(quotedCollat, gateCollat, "the collateral escrow split is not the one the exit gates read");
        assertEq(quotedSupply, gateSupply, "the supply escrow split is not the one the exit gates read");
        assertTrue(staleSupply != gateSupply, "the preamble moved no attribution: the probe is vacuous");
    }

    function test_getEscrowPayoutBase_matchesTheBudgetsTheGatesSpend() public {
        _armStandingCascade();
        _assertSolvent("payout-base / before the preamble");

        uint256 staleExit = pair.committedEscrowExitBase(true);
        (uint256 quotedOrderBase, uint256 quotedExitBase) = _v().getEscrowPayoutBase(true);

        uint256 snap = vm.snapshotState();
        _onePreamble();
        uint256 gateOrderBase = pair.flipOrderEscrowBase(true);
        uint256 gateExitBase = pair.committedEscrowExitBase(true);
        _assertSolvent("payout-base / after the preamble");
        vm.revertToState(snap);

        assertEq(quotedOrderBase, gateOrderBase, "the order payout budget is not the one a fill or cancel spends");
        assertEq(quotedExitBase, gateExitBase, "the exit payout budget is not the one a grown-value exit spends");
        assertTrue(staleExit != gateExitBase, "the preamble moved no payout budget: the probe is vacuous");
    }

    function test_theEscrowViewsAreInertToOneSecondOfAccrual() public {
        _seasonAndLend(400_000e18);
        assertGt(_ladderBorrowT0(borrower, 9000), 0, "setup: the ladder placed no token0 borrow");
        _stabilize();
        vm.warp(vm.getBlockTimestamp() + 1);
        assertGt(
            _v().previewInterestMultiplier0(vm.getBlockTimestamp()),
            pair.ledger0().interestMultiplier,
            "setup: the stored token0 multiplier is already current, the accrual probe is vacuous"
        );

        uint256 cap = _v().getSideCap(true);
        uint256 free = _v().getFreeReserve(true);
        uint256 supplyEscrow = _v().getAvailableSupplyEscrow(true);
        (uint256 orderBase, uint256 exitBase) = _v().getEscrowPayoutBase(true);

        _onePreamble();
        assertEq(cap, pair.committedSideCap(true), "one second of accrual moved the side cap out from under the view");
        assertEq(free, pair.committedFreeReserve(true), "one second of accrual moved the free reserve");
        (,, uint256 gateSupply) = pair.committedEscrowAvailability(true);
        assertEq(supplyEscrow, gateSupply, "one second of accrual moved the supply escrow split");
        assertEq(orderBase, pair.flipOrderEscrowBase(true), "one second of accrual moved the order payout budget");
        assertEq(exitBase, pair.committedEscrowExitBase(true), "one second of accrual moved the exit payout budget");
        _assertSolvent("one-second / after the preamble");
    }
}
