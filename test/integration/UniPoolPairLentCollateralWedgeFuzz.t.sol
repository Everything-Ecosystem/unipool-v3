// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LoanId, LoanInfo, TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../src/libraries/UniPoolPairSupplyIndex.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairLentCollateralWedgeFixture } from "./UniPoolPairLentCollateralWedge.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

abstract contract UniPoolPairLentCollateralWedgeFuzzTest is UniPoolPairLentCollateralWedgeFixture {
    struct Run {
        uint256 rnd;
        uint256 steps;
        uint256 lends;
        uint256 unlends;
        uint256 partials;
        uint256 closes;
        uint256 rehomes;
        uint256 transfers;
        uint256 liquidations;
        uint256 wedgedReleases;
        bool laddered;
    }

    struct Tally {
        uint256 lent;
        uint256 nonLentCustody;
        uint256 live;
    }

    uint256 internal constant SLOTS = 4;

    LoanId[SLOTS] internal slot;
    address[SLOTS] internal holder;
    bool[SLOTS] internal used;
    uint256[SLOTS] internal optAt;

    function _draw(Run memory r) internal pure returns (uint256 v_) {
        r.rnd = uint256(keccak256(abi.encode(r.rnd)));
        v_ = r.rnd;
    }

    function _live(uint256 i) internal view returns (bool live_, LoanInfo memory loan_) {
        if (!used[i]) return (false, loan_);
        loan_ = _loan(slot[i]);
        live_ = loan_.owner != address(0) && ipair.getTickVersion(loan_.tick, false) == uint232(loan_.tickVersion);
    }

    function _openSlot(uint256 i, Run memory r) internal {
        uint128 amount = uint128(_reserve(false) / (300 + (_draw(r) % 4000)) + (_draw(r) % 9973));
        holder[i] = address(uint160(0xA000 + i * 7 + (_draw(r) % 3)));
        slot[i] = _borrowFor(holder[i], false, amount, int16(int256(20 + (_draw(r) % 40))));
        used[i] = true;
        if (_draw(r) % 3 != 0) _lend(i, r);
    }

    function testFuzz_lentCollateralLifecycle_keepsTheShareImageAndTheWedgeExact(uint256 seed) public {
        _lifecycle(seed);
    }

    function test_lentCollateralLifecycle_coverage_everyOperationFires() public {
        Run memory total;
        for (uint256 k; k < 6; ++k) {
            uint256 snap = vm.snapshotState();
            Run memory r = _lifecycle(uint256(keccak256(abi.encode("wedge lifecycle", k))));
            total.lends += r.lends;
            total.unlends += r.unlends;
            total.partials += r.partials;
            total.closes += r.closes;
            total.rehomes += r.rehomes;
            total.transfers += r.transfers;
            total.liquidations += r.liquidations;
            total.wedgedReleases += r.wedgedReleases;
            total.steps += r.steps;
            vm.revertToState(snap);
        }
        emit log_named_uint("steps", total.steps);
        emit log_named_uint("lends", total.lends);
        emit log_named_uint("unlends", total.unlends);
        emit log_named_uint("partials", total.partials);
        emit log_named_uint("closes", total.closes);
        emit log_named_uint("rehomes", total.rehomes);
        emit log_named_uint("transfers", total.transfers);
        emit log_named_uint("liquidations", total.liquidations);
        emit log_named_uint("wedgedReleases", total.wedgedReleases);
        assertGt(total.lends, 0, "COVERAGE: opt-ins");
        assertGt(total.unlends, 0, "COVERAGE: opt-outs");
        assertGt(total.partials, 0, "COVERAGE: partial repays");
        assertGt(total.closes, 0, "COVERAGE: full closes");
        assertGt(total.rehomes, 0, "COVERAGE: re-homed closes");
        assertGt(total.transfers, 0, "COVERAGE: loan transfers");
        assertGt(total.liquidations, 0, "COVERAGE: liquidations");
        assertGt(total.wedgedReleases, 0, "COVERAGE: partial slices that release wedge");
    }

    function _lifecycle(uint256 seed) internal returns (Run memory r_) {
        r_.rnd = seed;
        _rates(true, 0, 2000, 0, 0);
        _borrowSpread(_reserve(true) / 30, 300);
        for (uint256 i; i < SLOTS; ++i) {
            _openSlot(i, r_);
        }
        r_.steps = 12 + (_draw(r_) % 13);
        for (uint256 s; s < r_.steps; ++s) {
            _step(r_);
            _checkBook();
        }
    }

    function _step(Run memory r) internal {
        ipair.liquidate(100);
        uint256 op = _draw(r) % 12;
        if (op > 9) op = 2;
        uint256 i = _draw(r) % SLOTS;
        (bool live, LoanInfo memory loan) = _live(i);
        if (op == 0) {
            _accrueChecked(1 hours + (_draw(r) % 20 days));
        } else if (!live) {
            if (op > 6) _openSlot(i, r);
        } else if (op == 1) {
            if (!loan.isLent) _lend(i, r);
            else _unlend(i, r);
        } else if (op == 2 || op == 3) {
            _partial(i, loan, r);
        } else if (op == 4) {
            _close(i, loan, r);
        } else if (op == 5) {
            if (!r.laddered) {
                _ladderTowardCap();
                r.laddered = true;
            }
            _close(i, loan, r);
        } else if (op == 6) {
            _transfer(i, r);
        } else if (op == 7) {
            _liquidateAll(r);
        } else if (loan.isLent) {
            _unlend(i, r);
        } else {
            _lend(i, r);
        }
    }

    function _lend(uint256 i, Run memory r) internal {
        uint256 lAtLend = _lc();
        Toggle memory t = _lendRecorded(holder[i], slot[i]);
        optAt[i] = lAtLend;
        LoanInfo memory loan = _loan(slot[i]);
        assertEq(
            uint256(loan.collateralWedge),
            loan.collateral - _price(loan.collateralShares, lAtLend),
            "the opt-in stores the custody past the shares' price"
        );
        assertLe(loan.collateralWedge, (lAtLend - 1) / RAY, "the wedge stays under one share price");
        assertEq(t.collateralWedge, loan.collateralWedge, "the event carries the stored wedge");
        r.lends++;
    }

    function _unlend(uint256 i, Run memory r) internal {
        LoanInfo memory loan = _loan(slot[i]);
        uint256 expected = _img(loan.collateralShares) + loan.collateralWedge;
        vm.prank(holder[i]);
        try ipair.unlendCollateral(slot[i], LoanBook.batchOf(address(ipair), slot[i])) returns (bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(ipair), lbBatch1);
            LoanInfo memory plain = _loan(slot[i]);
            assertEq(plain.collateral, expected, "the opt-out books the image plus the wedge");
            _assertWithinGrowth(i, plain.collateral, loan, "the opt-out never books past the custody plus growth");
            assertEq(plain.collateralWedge, 0, "and zeroes the wedge");
            r.unlends++;
        } catch { }
        _backedBoth();
    }

    function _partial(uint256 i, LoanInfo memory loan, Run memory r) internal {
        assertEq(_loan(slot[i]).owner, holder[i], "a live loan is its holder's");
        uint256 pick = _draw(r) % 4;
        uint256 slice;
        if (pick == 0 && loan.collateralShares > 0) slice = uint256(loan.amount) / loan.collateralShares + 1;
        else if (pick == 1 && loan.collateralWedge > 1) slice = uint256(loan.amount) * 3 / (2 * loan.collateralWedge);
        else slice = uint256(loan.amount) * (1 + (_draw(r) % 95)) / 100 + (_draw(r) % 7);
        if (slice == 0 || slice >= loan.amount) return;
        uint256 entitlement0 = loan.isLent ? _img(loan.collateralShares) + loan.collateralWedge : loan.collateral;
        try this.partialRepay(holder[i], slot[i], uint128(slice)) returns (Close memory c) {
            assertTrue(c.found, "LoanRepaid emitted");
            LoanInfo memory survivor = _loan(slot[i]);
            uint256 entitlement1 =
                survivor.isLent ? _img(survivor.collateralShares) + survivor.collateralWedge : survivor.collateral;
            if (loan.isLent && c.data.collateralPayout == 0 && c.data.collateralWithdrawn > 0) {
                assertEq(c.back, 0, "a re-homed slice pays no cash");
                uint256 released = _img(c.data.collateralSharesWithdrawn) + c.data.collateralWedgeWithdrawn;
                assertLe(entitlement1 + released, entitlement0, "it moves the shares and leaves the wedge to the pool");
                assertGe(entitlement1 + released + 1, entitlement0, "and loses under one raw past the wedge");
            } else {
                assertLe(c.back + entitlement1, entitlement0, "a slice never pays past the entitlement");
                assertGe(c.back + entitlement1 + 1, entitlement0, "and loses under one raw of it");
            }
            if (c.data.collateralWedgeWithdrawn > 0) r.wedgedReleases++;
            r.partials++;
        } catch { }
        _backedBoth();
    }

    function partialRepay(address who, LoanId id, uint128 amount) external returns (Close memory c_) {
        require(msg.sender == address(this), "self");
        c_ = _repayLogged(who, id, amount);
    }

    function _close(uint256 i, LoanInfo memory loan, Run memory r) internal {
        assertEq(_loan(slot[i]).owner, holder[i], "a live loan is its holder's");
        (uint128 rawBefore,,) = ipair.getSupplyPosition(holder[i], true);
        uint256 entitlement = loan.isLent ? _img(loan.collateralShares) + loan.collateralWedge : loan.collateral;
        Close memory c = _repayRecorded(holder[i], slot[i], loan.amount);
        (uint128 rawAfter,,) = ipair.getSupplyPosition(holder[i], true);
        if (rawAfter > rawBefore) {
            assertEq(
                rawAfter - rawBefore,
                FixedPointMathLib.min(loan.collateral - loan.collateralWedge, _img(loan.collateralShares)),
                "a re-home carries the lent principal, capped at the shares' image"
            );
            assertEq(c.back, 0, "and pays no cash: the wedge stays with the pool");
            assertEq(c.data.collateralPayout, 0, "the event reports no cash");
            r.rehomes++;
        } else {
            assertEq(c.back, entitlement, "a cash close pays the image plus the wedge");
            if (loan.isLent) _assertWithinGrowth(i, c.back, loan, "a close never pays past the custody plus growth");
            else assertEq(c.back, loan.collateral, "a plain close returns the custody");
        }
        assertEq(c.data.collateralWedgeWithdrawn, loan.collateralWedge, "a close releases the whole wedge");
        assertEq(c.data.collateralWithdrawn, loan.collateral, "and the whole custody");
        r.closes++;
    }

    function _transfer(uint256 i, Run memory r) internal {
        assertEq(_loan(slot[i]).owner, holder[i], "a live loan is its holder's");
        LoanInfo memory loan = _loan(slot[i]);
        address to = address(uint160(0xB000 + (_draw(r) % 5)));
        vm.prank(holder[i]);
        ipair.transferLoan(slot[i], to);
        holder[i] = to;
        LoanInfo memory moved = _loan(slot[i]);
        assertEq(moved.owner, to, "the loan changed hands");
        assertEq(moved.collateralWedge, loan.collateralWedge, "the packed wedge survives the transfer");
        r.transfers++;
    }

    function _liquidateAll(Run memory r) internal {
        _swap(false, uint128(_reserve(true) / (2 + (_draw(r) % 4))));
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        ipair.updateState();
        ipair.liquidate(100);
        r.liquidations++;
        _backedBoth();
    }

    function _checkBook() internal view {
        Tally memory b;
        for (uint256 i; i < SLOTS; ++i) {
            (bool live, LoanInfo memory loan) = _live(i);
            if (!live) continue;
            b.live++;
            if (!loan.isLent) {
                assertEq(loan.collateralWedge, 0, "a non-lent loan carries no wedge");
                assertEq(loan.collateralShares, 0, "a non-lent loan owns no share");
                b.nonLentCustody += loan.collateral;
                continue;
            }
            assertGt(loan.collateralShares, 0, "a live lent loan owns at least one share");
            assertGe(
                (loan.collateral - loan.collateralWedge) * RAY,
                uint256(loan.collateralShares) * optAt[i],
                "a lent principal covers the price its shares cost at the opt-in"
            );
            b.lent += loan.collateral - loan.collateralWedge;
            b.nonLentCustody += loan.collateralWedge;
            _checkTick(loan);
        }
        Ledger memory l = _ledger(true);
        assertEq(l.lentCollatTotal, b.lent, "lentCollatTotal is the sum of the live shares' prices");
        assertEq(
            uint256(l.collateralBalance) - l.lentCollatTotal,
            b.nonLentCustody,
            "the non-lent floor is every non-lent collateral plus every wedge"
        );
        _backedBoth();
    }

    function _assertWithinGrowth(uint256 i, uint256 paid, LoanInfo memory loan, string memory what) internal view {
        assertLe(paid * RAY, uint256(loan.collateral) * RAY + uint256(loan.collateralShares) * (_lc() - optAt[i]), what);
    }

    function _checkTick(LoanInfo memory loan) internal view {
        TickData memory td = _tick(loan);
        uint256 collateral;
        uint256 lent;
        uint256 shares;
        for (uint256 j; j < SLOTS; ++j) {
            (bool live, LoanInfo memory other) = _live(j);
            if (!live || other.tick != loan.tick || other.tickVersion != loan.tickVersion) continue;
            collateral += other.collateral;
            if (!other.isLent) continue;
            lent += other.collateral - other.collateralWedge;
            shares += other.collateralShares;
        }
        assertEq(td.collateral, collateral, "tick collateral is the sum of its loans' custody");
        assertEq(td.lentCollateral, lent, "tick lent collateral is the sum of its shares' prices");
        assertEq(td.collateralShares, shares, "tick shares are the sum of its loans' shares");
    }

    function testFuzz_lendUnlend_atAnyIndex_neverGainsAndLosesAtMostOneRaw(uint256 indexSeed, uint256 amountSeed)
        public
    {
        _deploy(_config(_collateralConfig()));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        uint256 index = bound(indexSeed, RAY + 1, 1000 * RAY);
        Ledger memory g = _ledger(true);
        uint256 reserveShares = (uint256(g.pricingReserve) * RAY + index - 1) / index;
        pair.forceSideLedger(true, g.pricingReserve, uint128(reserveShares), 0, index);
        _assertNotShort();

        uint128 amount = uint128(bound(amountSeed, _reserve(false) / 20_000, _reserve(false) / 200));
        LoanId id = _borrowFor(borrower, false, amount, 40);
        uint128 custody = _loan(id).collateral;
        Ledger memory l0 = _ledger(true);
        int256 x0 = _excess(true);
        vm.prank(borrower);
        ipair.lendCollateral(id);
        LoanInfo memory lent = _loan(id);
        assertEq(
            uint256(lent.collateralWedge),
            custody - _price(lent.collateralShares, index),
            "the wedge is the custody past the shares' price"
        );
        assertLe(lent.collateralWedge, (index - 1) / RAY, "the wedge is bounded by one share price");
        assertLe(
            uint256(lent.collateralShares) * index + uint256(lent.collateralWedge) * RAY,
            uint256(custody) * RAY,
            "the borrower's claim never tops the custody"
        );
        _assertNotShort();

        vm.prank(borrower);
        ipair.unlendCollateral(id);
        LoanInfo memory back = _loan(id);
        Ledger memory l1 = _ledger(true);
        assertEq(
            back.collateral,
            SupplyIndex._toUnderlying(lent.collateralShares, index) + lent.collateralWedge,
            "the opt-out books the image plus the wedge"
        );
        assertLe(back.collateral, custody, "a round trip at a constant index never gains");
        assertGe(back.collateral + 1, custody, "and loses at most one raw unit");
        assertEq(back.collateralWedge, 0, "with no wedge left");
        assertEq(l1.lentCollatTotal, l0.lentCollatTotal, "the lent bucket closes where it opened");
        assertEq(l0.collateralBalance - l1.collateralBalance, custody - back.collateral, "custody sheds the loss");
        assertEq(_excess(true) - x0, int256(uint256(custody - back.collateral)), "and the pool keeps it");
        assertEq(l1.totalSupplyShares, l0.totalSupplyShares, "no share survives the cycle");
        _assertNotShort();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedgeFuzz18Test is UniPoolPairLentCollateralWedgeFuzzTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 0;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedgeFuzz6Test is UniPoolPairLentCollateralWedgeFuzzTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 1;
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentCollateralWedgeFuzz8Test is UniPoolPairLentCollateralWedgeFuzzTest {
    function _collateralConfig() internal pure override returns (uint256 pick_) {
        pick_ = 4;
    }
}
