// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LoanId, LoanInfo, TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLentCollateralWedgeFixture } from "./UniPoolPairLentCollateralWedge.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

abstract contract UniPoolPairLentCollateralLoopTest is UniPoolPairLentCollateralWedgeFixture {
    struct Others {
        LoanInfo lent;
        uint256 lentValue;
        uint128 supplyRaw;
        uint128 supplyShares;
        uint256 supplyValue;
        uint256 lpBasis;
        uint256 mintBasis0;
        uint256 mintBasis1;
    }

    struct Start {
        uint128 collateral;
        Ledger ledger;
        int256 excess;
        int256 ownerless;
        TickData tick;
        Others others;
    }

    struct Cycle {
        uint256 loss;
        uint256 growthRay;
        bool shed;
    }

    uint256 internal constant CYCLES_IN_ONE_BLOCK = 300;
    uint256 internal constant CYCLES_ACROSS_ACCRUAL = 200;

    LoanId internal heirLoan;

    function _plainOffLattice(uint128 amount) internal returns (LoanId id_) {
        uint256 index = _lc();
        for (uint256 i; i < 64; ++i) {
            uint256 jitter = uint256(keccak256(abi.encode(amount, i))) % (amount / 97 + 977);
            id_ = _borrowFor(borrower, false, amount + uint128(i * (amount / 97 + 977) + jitter), 40);
            uint128 custody = _loan(id_).collateral;
            if (custody > _price(SupplyIndex._toShares(custody, index), index)) return id_;
            _repayFor(borrower, id_, _loan(id_).amount, address(0), false);
        }
        revert("setup: no custody lands off the share lattice");
    }

    function _neighbours(uint128 amount) internal {
        _lend(entrant, true, uint128(_reserve(true) / 300 + 11));
        heirLoan = _openLent(heir, amount / 3 + 13, 40);
    }

    function _others() internal view returns (Others memory o_) {
        o_.lent = _loan(heirLoan);
        o_.lentValue = _img(o_.lent.collateralShares) + o_.lent.collateralWedge;
        (o_.supplyRaw, o_.supplyShares, o_.supplyValue) = ipair.getSupplyPosition(entrant, true);
        o_.lpBasis = _lpBasis(true);
        (o_.mintBasis0, o_.mintBasis1) = ipair.getMintBasis();
    }

    function _assertOthersUnchanged(Others memory a, Others memory b) internal pure {
        assertEq(b.lent.collateral, a.lent.collateral, "the other lent loan keeps its custody");
        assertEq(b.lent.collateralShares, a.lent.collateralShares, "and its shares");
        assertEq(b.lent.collateralWedge, a.lent.collateralWedge, "and its wedge");
        assertEq(b.lentValue, a.lentValue, "and its exit value");
        assertEq(b.supplyRaw, a.supplyRaw, "the supplier keeps its principal");
        assertEq(b.supplyShares, a.supplyShares, "and its shares");
        assertEq(b.supplyValue, a.supplyValue, "and their value");
        assertEq(b.lpBasis, a.lpBasis, "the LPs keep their basis");
        assertEq(b.mintBasis0, a.mintBasis0, "the token0 mint basis is unchanged");
        assertEq(b.mintBasis1, a.mintBasis1, "the token1 mint basis is unchanged");
    }

    function _start(LoanId id) internal view returns (Start memory s_) {
        s_.collateral = _loan(id).collateral;
        s_.ledger = _ledger(true);
        s_.excess = _excess(true);
        (s_.ownerless,) = ipair.getRoundingSurplus(true);
        s_.tick = _tick(_loan(id));
        s_.others = _others();
    }

    function _cycle(LoanId id, uint256 span) internal returns (Cycle memory c_) {
        uint128 before = _loan(id).collateral;
        uint256 indexAtLend = _lc();
        vm.prank(borrower);
        ipair.lendCollateral(id);
        LoanInfo memory lent = _loan(id);
        uint256 imageAtLend = _img(lent.collateralShares);
        if (span > 0) _accrueChecked(span);
        uint256 imageAtUnlend = _img(lent.collateralShares);
        c_.growthRay = (_lc() - indexAtLend) * lent.collateralShares;
        vm.prank(borrower);
        ipair.unlendCollateral(id);
        uint128 back = _loan(id).collateral;
        assertEq(back, imageAtUnlend + lent.collateralWedge, "the opt-out books the image plus the wedge");
        assertLe(uint256(back) * RAY, uint256(before) * RAY + c_.growthRay, "a cycle never pays past the growth");
        assertGe(back + imageAtLend + 1, before + imageAtUnlend, "and loses at most one raw against it");
        c_.loss = before + imageAtUnlend - back - imageAtLend;
        c_.shed = c_.loss > 0;
        _backedBoth();
    }

    function _assertBookClosed(LoanId id, Start memory s) internal view {
        LoanInfo memory loan = _loan(id);
        Ledger memory l = _ledger(true);
        assertFalse(loan.isLent, "the loop ends opted out");
        assertEq(loan.collateralShares, 0, "with no share claim");
        assertEq(loan.collateralWedge, 0, "and no wedge");
        assertEq(l.lentCollatTotal, s.ledger.lentCollatTotal, "the lent bucket closes where it opened");
        assertEq(
            uint256(l.collateralBalance) + s.collateral,
            uint256(s.ledger.collateralBalance) + loan.collateral,
            "the custody aggregate moves by the loan's own custody only"
        );
        TickData memory td = _tick(loan);
        assertEq(td.lentCollateral, s.tick.lentCollateral, "the tick's lent subset closes where it opened");
        assertEq(td.collateralShares, s.tick.collateralShares, "and its shares");
        assertEq(
            uint256(td.collateral) + s.collateral,
            uint256(s.tick.collateral) + loan.collateral,
            "the tick's custody moves by the loan's own custody only"
        );
        _backedBoth();
    }

    function test_lendUnlendCollateral_hundredsOfCyclesInOneBlock_loseAtMostOneRawEachAndNeverGain() public {
        LoanId id = _plainOffLattice(uint128(_reserve(false) / 500 + 7));
        _neighbours(uint128(_reserve(false) / 500 + 7));
        Start memory s = _start(id);
        uint256 t0 = vm.getBlockTimestamp();
        uint256 kept;
        uint256 shed;
        for (uint256 i; i < CYCLES_IN_ONE_BLOCK; ++i) {
            Cycle memory c = _cycle(id, 0);
            assertEq(c.growthRay, 0, "no index move inside one block");
            kept += c.loss;
            if (c.shed) ++shed;
        }
        uint128 end = _loan(id).collateral;
        Ledger memory l = _ledger(true);
        (int256 ownerless,) = ipair.getRoundingSurplus(true);

        assertEq(vm.getBlockTimestamp(), t0, "every cycle ran in one block");
        assertGt(shed, 0, "COVERAGE: the opt-in's rounding bit");
        assertLe(end, s.collateral, "the loop never gains");
        assertEq(s.collateral - end, kept, "the loop loses exactly the cycles' rounding units");
        assertLe(kept, CYCLES_IN_ONE_BLOCK, "at most one raw per cycle");
        assertEq(l.totalSupplyShares, s.ledger.totalSupplyShares, "no share minted or burned net");
        assertEq(l.supplyIndex, s.ledger.supplyIndex, "the index never moved");
        assertEq(l.pricingReserve, s.ledger.pricingReserve, "the curve reserve is untouched");
        assertEq(l.reserveShares, s.ledger.reserveShares, "and the LP reserve's shares");
        assertEq(s.ledger.collateralBalance - l.collateralBalance, kept, "the custody sheds what the pool kept");
        assertEq(_excess(true) - s.excess, int256(kept), "the pool keeps it");
        assertEq(ownerless - s.ownerless, int256(kept), "as ownerless surplus");
        _assertBookClosed(id, s);
        _assertOthersUnchanged(s.others, _others());
    }

    function test_lendUnlendCollateral_hundredsOfCyclesAcrossAccrual_payOnlyTheSharesGrowth() public {
        _rates(true, 0, 2000, 0, 0);
        LoanId id = _plainOffLattice(uint128(_reserve(false) / 500 + 7));
        _neighbours(uint128(_reserve(false) / 500 + 7));
        _borrowSpread(_reserve(true) / 30, 450);
        Start memory s = _start(id);
        uint256 lossBound;
        uint256 growthRay;
        uint256 shed;
        for (uint256 i; i < CYCLES_ACROSS_ACCRUAL; ++i) {
            Cycle memory c = _cycle(id, 1 hours + i * 61);
            lossBound += c.loss;
            growthRay += c.growthRay;
            if (c.shed) ++shed;
        }
        uint128 end = _loan(id).collateral;

        assertGt(end, s.collateral, "COVERAGE: the loop grew the custody");
        assertGt(shed, 0, "COVERAGE: the opt-in's rounding bit");
        assertLe(uint256(end) * RAY, uint256(s.collateral) * RAY + growthRay, "never past the shares' real growth");
        assertLe(lossBound, CYCLES_ACROSS_ACCRUAL, "at most one raw per cycle under the floored growth");
        _assertBookClosed(id, s);
    }

    function testFuzz_lendUnlendCollateralLoop_neverGainsPastTheGrowthAndLosesAtMostOneRawPerCycle(
        uint256 cycleSeed,
        uint256 indexSeed,
        uint256 amountSeed,
        uint256 spanSeed,
        uint8 regime,
        bool accrue
    ) public {
        if (regime % 3 == 1) _forceIndex(bound(indexSeed, 4 * RAY, 64 * RAY));
        if (regime % 3 == 2) _forceIndex(bound(indexSeed, 64 * RAY, 1000 * RAY));
        _rates(true, 0, 2000, 0, 0);
        _rates(false, 0, 2000, 0, 0);
        uint128 amount = uint128(bound(amountSeed, _reserve(false) / 20_000, _reserve(false) / 200));
        LoanId id = _plainOffLattice(amount);
        _neighbours(amount);
        vm.warp(vm.getBlockTimestamp() + 3 days + 17);
        ipair.updateState();
        if (accrue) _standingDebt();
        assertGt(ipair.getInterestMultiplier1(), RAY, "setup: the debt side left genesis");
        assertGt(_lc(), RAY, "setup: the collateral side left genesis");

        Start memory s = _start(id);
        uint256 cycles = bound(cycleSeed, 1, 48);
        uint256 lossBound;
        uint256 growthRay;
        for (uint256 i; i < cycles; ++i) {
            Cycle memory c = _cycle(id, accrue ? 1 hours + (uint256(keccak256(abi.encode(spanSeed, i))) % 1 days) : 0);
            lossBound += c.loss;
            growthRay += c.growthRay;
        }
        uint128 end = _loan(id).collateral;

        assertLe(uint256(end) * RAY, uint256(s.collateral) * RAY + growthRay, "never past the shares' real growth");
        assertLe(lossBound, cycles, "at most one raw per cycle");
        _assertBookClosed(id, s);
        if (accrue) return;
        assertEq(s.collateral - end, lossBound, "in one block the loop loses exactly its rounding units");
        assertEq(_ledger(true).totalSupplyShares, s.ledger.totalSupplyShares, "no share minted or burned net");
        assertEq(_excess(true) - s.excess, int256(lossBound), "the pool keeps them");
        _assertOthersUnchanged(s.others, _others());
    }

    function _forceIndex(uint256 index) internal {
        _open(_config(_collateralConfig()));
        Ledger memory g = _ledger(true);
        uint256 reserveShares = SupplyIndex._toShares(g.pricingReserve, index);
        uint256 dust = g.pricingReserve - SupplyIndex._toUnderlying(reserveShares, index);
        pair.forceSideLedger(true, g.pricingReserve, uint128(reserveShares), uint128(dust), index);
        assertEq(_lpBasis(true), g.pricingReserve, "setup: the forced reserve values exactly the curve reserve");
        _assertNotShort();
    }

    function _standingDebt() internal {
        int16 offset = 450;
        (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(true, offset), true);
        uint256 room = (onTick < inRange ? onTick : inRange) / 2;
        uint256 want = _reserve(true) / 40 + 3;
        _borrowFor(seasoner, true, uint128(want < room ? want : room), offset);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralLoop18Test is UniPoolPairLentCollateralLoopTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralLoop6Test is UniPoolPairLentCollateralLoopTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 1;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralLoop8Test is UniPoolPairLentCollateralLoopTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 4;
    }
}
