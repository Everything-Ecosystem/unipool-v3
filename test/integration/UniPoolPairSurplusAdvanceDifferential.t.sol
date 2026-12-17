// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    LiquidationResult,
    LoanId,
    LoanInfo,
    MoveLoanTickParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { SkimNobodyIsOwedFixture } from "./UniPoolPairSkimTakesOnlyWhatNobodyIsOwed.t.sol";

abstract contract SurplusAdvanceDifferentialFixture is SkimNobodyIsOwedFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant DOOR_FILL_TICK = 0;
    uint256 internal constant DOOR_SWAP = 1;
    uint256 internal constant DOOR_CANCEL = 2;
    uint256 internal constant DOOR_UNLEND = 3;
    uint256 internal constant DOOR_UNLEND_COLLATERAL = 4;
    uint256 internal constant DOOR_COLLATERAL_REPAY = 5;
    uint256 internal constant DOOR_REPAY = 6;
    uint256 internal constant DOOR_REPAY_PART = 7;
    uint256 internal constant DOOR_MOVE = 8;
    uint256 internal constant DOOR_BURN = 9;
    uint256 internal constant DOOR_MINT = 10;
    uint256 internal constant DOOR_LIQUIDATE = 11;
    uint256 internal constant DOOR_SKIM = 12;
    uint256 internal constant DOOR_DONATE = 13;
    uint256 internal constant DOORS = 14;
    uint256 internal constant CASES = 80;

    bytes32 internal constant SURPLUS_ADVANCE_UPDATED = keccak256("SurplusAdvanceUpdated(bool,uint128)");

    address internal constant SUPPLIER = address(0xF4ED);

    LoanId internal carolLoan;

    struct DoorCensus {
        uint256 cases;
        uint256 doorsRan;
        uint256 isolatedRan;
        uint256 doorsRefused;
        uint256 doorsAdvanced;
        uint256 sequencesRan;
        uint256 sequencesAdvanced;
        uint256 paidDoors;
        uint256 largestRoundingKept;
    }

    function _advanceOf(bool isT0) internal view returns (uint256 advance_) {
        (bool ok, bytes memory ret) = address(pair).staticcall(abi.encodeWithSignature("getSurplusAdvance(bool)", isT0));
        if (ok && ret.length == 32) advance_ = abi.decode(ret, (uint256));
    }

    function _advances() internal view returns (uint256 advances_) {
        advances_ = _advanceOf(true) + _advanceOf(false);
    }

    function _doorName(uint256 door) internal pure returns (string memory name_) {
        string[14] memory names = [
            "fillTick",
            "swap",
            "cancel",
            "unlend",
            "unlendCollateral",
            "collateralRepay",
            "repay",
            "repayPart",
            "move",
            "burn",
            "mint",
            "liquidate",
            "skim",
            "donate"
        ];
        name_ = names[door];
    }

    function _matrixCase(uint256 index) internal pure returns (uint256 curve_, uint16 rate_, bool isToken0_) {
        uint16[4] memory rates = [uint16(0), 1, 100, 10_000];
        curve_ = index % 10;
        rate_ = rates[(index / 10) % 4];
        isToken0_ = (index / 40) % 2 == 0;
    }

    function _lendAs(address who, uint256 amount) internal {
        _side().mint(who, amount);
        vm.startPrank(who);
        _side().approve(address(pair), type(uint256).max);
        try pair.lendAssets(sideIs0, uint128(amount), address(0)) { } catch { }
        vm.stopPrank();
    }

    function _carolLends(uint256 amount) internal {
        (bool ok, int24 liqTick) = _liqTick(!sideIs0, 40);
        if (!ok) return;
        uint256 n = debts.length;
        _borrowAt(!sideIs0, amount, liqTick);
        if (debts.length == n) return;
        carolLoan = debts[n];
        debts.pop();
        vm.startPrank(borrower);
        try pair.lendCollateral(carolLoan, LoanBook.batchOf(address(pair), carolLoan)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        } catch {
            carolLoan = LoanId.wrap(0);
        }
        vm.stopPrank();
    }

    function _borrowHalfTheRoom(bool isToken0) internal {
        uint256 opened = debts.length;
        for (uint256 j; j < 24 && debts.length < opened + 2; ++j) {
            uint256 cap = pair.committedSideCap(isToken0);
            uint256 reached = _gross(isToken0);
            if (reached >= cap) return;
            (bool ok, int24 liqTick) = _liqTick(isToken0, int16(int256(40 + 7 * j)));
            if (!ok) return;
            uint256 amount = FixedPointMathLib.min((cap - reached) / 3, _borrowRoom(liqTick, isToken0));
            if (amount < 1e15) continue;
            _borrowAt(isToken0, amount, liqTick);
        }
    }

    function _buildNormal(uint256 curve, uint16 rate, bool isToken0) internal returns (bool ok_) {
        _open(curve, rate);
        sideIs0 = isToken0;
        int24 spot = _spotTick();
        uint256 scale = sideIs0 ? 1 : 2;
        _lendAs(SUPPLIER, 120e18 / scale);
        int24[3] memory offsets = [int24(2), 4, 8];
        for (uint256 k; k < 3 && memberIds.length == 0; ++k) {
            sharedTick = sideIs0 ? spot - offsets[k] : spot + offsets[k];
            _join(address(0x5E10), 150e18 / scale);
            _join(address(0x5E11), 90e18 / scale);
        }
        (, nonLentId) = _placeAs(nonLentMaker, sharedTick, 30e18 / scale, false);
        _carolLends(10e18 * scale);
        _borrowHalfTheRoom(sideIs0);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        pair.stabilize();
        _check("the normal book, built");
        ok_ = memberIds.length != 0 && debts.length != 0;
        if (!ok_) {
            emit log_named_uint("  lent members joined", memberIds.length);
            emit log_named_uint("  loans opened", debts.length);
        }
    }

    function _supplierValue() internal view returns (uint256 value_) {
        (,, value_) = _views().getSupplyPosition(SUPPLIER, sideIs0);
    }

    function _unlendAll() internal returns (bool ok_, uint256 due_, uint256 paid_) {
        (, uint128 shares,) = _views().getSupplyPosition(SUPPLIER, sideIs0);
        if (shares == 0) return (false, 0, 0);
        due_ = _supplierValue();
        uint256 before = _side().balanceOf(SUPPLIER);
        vm.prank(SUPPLIER);
        try pair.unlendShares(sideIs0, shares, address(0)) {
            ok_ = true;
            paid_ = _side().balanceOf(SUPPLIER) - before;
        } catch { }
    }

    function _unlendCollateral() internal returns (bool ok_) {
        if (LoanId.unwrap(carolLoan) == 0) return false;
        vm.prank(borrower);
        try pair.unlendCollateral(carolLoan, LoanBook.batchOf(address(pair), carolLoan)) returns (bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _repayLoan(LoanId id, uint256 parts, bool requireCash)
        internal
        returns (bool ok_, uint256 collateralDue_, uint256 collateralPaid_)
    {
        if (LoanId.unwrap(id) == 0) return (false, 0, 0);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        LoanInfo memory l;
        try _views().getLoan(batch, id) returns (LoanInfo memory info) {
            l = info;
        } catch {
            return (false, 0, 0);
        }
        if (l.owner == address(0) || l.amount == 0) return (false, 0, 0);
        MockERC20 debtToken = l.isToken0 ? token0 : token1;
        MockERC20 collateralToken = l.isToken0 ? token1 : token0;
        debtToken.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = id;
        params.amount = uint128(uint256(l.amount) / parts);
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        params.requireCash = requireCash;
        collateralDue_ = l.isLent ? _lentCollateralValue(id) : uint256(l.collateral) / parts;
        uint256 before = collateralToken.balanceOf(borrower);
        vm.startPrank(borrower);
        debtToken.approve(address(pair), type(uint256).max);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = true;
            collateralPaid_ = collateralToken.balanceOf(borrower) - before;
        } catch { }
        vm.stopPrank();
    }

    function _lentCollateralValue(LoanId id) internal returns (uint256 value_) {
        uint256 snap = vm.snapshotState();
        vm.prank(borrower);
        try pair.unlendCollateral(id, LoanBook.batchOf(address(pair), id)) returns (bytes memory batch) {
            try _views().getLoan(batch, id) returns (LoanInfo memory info) {
                value_ = info.collateral;
            } catch { }
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _move() internal returns (bool ok_) {
        LoanId id = debts[0];
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        LoanInfo memory l;
        try _views().getLoan(batch, id) returns (LoanInfo memory info) {
            l = info;
        } catch {
            return false;
        }
        if (l.owner == address(0)) return false;
        (sideIs0 ? token1 : token0).mint(borrower, FUNDS);
        vm.startPrank(borrower);
        (sideIs0 ? token1 : token0).approve(address(pair), type(uint256).max);
        int24[2] memory steps = [int24(6), -6];
        for (uint256 k; k < 2 && !ok_; ++k) {
            MoveLoanTickParams memory move = MoveLoanTickParams({
                loanId: id,
                tick: l.tick + steps[k],
                maxCollateralIn: type(uint128).max,
                to: address(0),
                callbackData: ""
            });
            try pair.moveLoanTick(move, batch) returns (uint128, bytes memory kept) {
                LoanBook.keep(LoanBook.BOOK, address(pair), kept);
                ok_ = true;
            } catch { }
        }
        vm.stopPrank();
    }

    function _burn() internal returns (bool ok_, uint256[2] memory due_, uint256[2] memory paid_) {
        pair.stabilize();
        uint256 amount = lpOf(address(pair)).balanceOf(lp) / 10;
        if (amount == 0) return (false, due_, paid_);
        uint256 supply = _views().getLPSupply();
        (uint256 basis0, uint256 basis1) = _views().getMintBasis();
        (uint256 r0, uint256 r1) = _views().getReserves();
        due_[0] = FixedPointMathLib.max(basis0, r0).fullMulDiv(amount, supply);
        due_[1] = FixedPointMathLib.max(basis1, r1).fullMulDiv(amount, supply);
        vm.prank(lp);
        try pair.burn(amount, lp) returns (uint128 a0, uint128 a1) {
            ok_ = true;
            paid_ = [uint256(a0), uint256(a1)];
        } catch { }
    }

    function _mint() internal returns (bool ok_) {
        pair.stabilize();
        (uint256 basis0, uint256 basis1) = _views().getMintBasis();
        if (basis0 == 0 || basis1 == 0) return false;
        uint256 a0 = 25e18;
        uint256 a1 = a0.fullMulDiv(basis1, basis0);
        token0.mint(lp, a0);
        token1.mint(lp, a1);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(uint128(a0), uint128(a1), lp, "") {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _liquidate() internal returns (bool ok_) {
        uint256 debt = _ledger(true).totalBorrowed + _ledger(false).totalBorrowed;
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 amountIn = (sideIs0 ? r1 : r0) * 3;
        _takerIn().mint(taker, amountIn);
        vm.startPrank(taker);
        _takerIn().approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: uint128(amountIn), amountOut: 0, isToken0Out: sideIs0, to: taker, callBackData: "" })
        ) { }
            catch { }
        vm.stopPrank();
        for (uint256 step; step < 12 && !ok_; ++step) {
            LiquidationResult memory r = pair.liquidate(type(uint256).max);
            ok_ = r.liquidatedTicks0 + r.liquidatedTicks1 != 0
                || _ledger(true).totalBorrowed + _ledger(false).totalBorrowed < debt;
            vm.warp(vm.getBlockTimestamp() + 30 days);
            pair.updateState();
        }
        pair.stabilize();
    }

    function _skimBothSides(SkimCensus memory sc) internal returns (bool ok_) {
        ok_ = _judgedSkim(sideIs0, type(uint256).max, sc).ran;
        _judgedSkim(!sideIs0, type(uint256).max, sc);
    }

    function _door(uint256 door, SkimCensus memory sc, DoorCensus memory t) internal returns (bool ok_) {
        if (door == DOOR_FILL_TICK) {
            ok_ = _act(WHOLE_OFFER, FILL_ALL);
        } else if (door == DOOR_SWAP) {
            uint128 amountIn = _offer(SWAP, 7);
            ok_ = amountIn != 0 && _act(SWAP, amountIn);
        } else if (door == DOOR_CANCEL) {
            uint256 due = _value(memberIds[0]).value;
            uint256 paid;
            (ok_, paid) = _tryCancel(0, 0);
            if (ok_) _assertPaidAtMostItsDue(paid, due, t, "a hand cancel paid past its order's value");
        } else if (door == DOOR_UNLEND) {
            uint256 due;
            uint256 paid;
            (ok_, due, paid) = _unlendAll();
            if (ok_) _assertPaidAtMostItsDue(paid, due, t, "an unlend paid past its supply position's value");
        } else if (door == DOOR_UNLEND_COLLATERAL) {
            ok_ = _unlendCollateral();
        } else if (door == DOOR_COLLATERAL_REPAY) {
            uint256 due;
            uint256 paid;
            (ok_, due, paid) = _repayLoan(carolLoan, 1, true);
            if (ok_ && due != 0) {
                _assertPaidAtMostItsDue(paid, due, t, "a repay returned past its loan's collateral value");
            }
        } else if (door == DOOR_REPAY) {
            (ok_,,) = _repayLoan(debts[0], 1, false);
        } else if (door == DOOR_REPAY_PART) {
            (ok_,,) = _repayLoan(debts[0], 2, false);
        } else if (door == DOOR_MOVE) {
            ok_ = _move();
        } else if (door == DOOR_BURN) {
            uint256[2] memory due;
            uint256[2] memory paid;
            (ok_, due, paid) = _burn();
            assertTrue(ok_, "an LP burn refused on a normal book");
            assertGt(paid[0], 0, "a burn paid no token0");
            assertGt(paid[1], 0, "a burn paid no token1");
            assertLe(paid[0], due[0], "a burn paid past its token0 share");
            assertLe(paid[1], due[1], "a burn paid past its token1 share");
        } else if (door == DOOR_MINT) {
            ok_ = _mint();
        } else if (door == DOOR_LIQUIDATE) {
            ok_ = _liquidate();
        } else if (door == DOOR_SKIM) {
            ok_ = _skimBothSides(sc);
        } else {
            _side().mint(address(pair), 3e18 + 17);
            _takerIn().mint(address(pair), 1e18 + 3);
            ok_ = _skimBothSides(sc);
        }
    }

    function _assertPaidAtMostItsDue(uint256 paid, uint256 due, DoorCensus memory t, string memory why) internal pure {
        assertLe(paid, due, why);
        ++t.paidDoors;
        if (due - paid > t.largestRoundingKept) t.largestRoundingKept = due - paid;
    }

    function _fingerprint(Vm.Log[] memory logs) internal view returns (bytes32 fp_) {
        fp_ = keccak256(abi.encode(_ledger(true), _ledger(false)));
        (uint256 reserve0, uint256 reserve1) = _views().getReserves();
        fp_ = keccak256(
            abi.encode(fp_, _views().getFrontedYield(true), _views().getFrontedYield(false), reserve0, reserve1)
        );
        (int256 ownerless0, uint256 skimmable0) = _views().getRoundingSurplus(true);
        (int256 ownerless1, uint256 skimmable1) = _views().getRoundingSurplus(false);
        fp_ = keccak256(abi.encode(fp_, ownerless0, skimmable0, ownerless1, skimmable1, _views().getLPSupply()));
        address[8] memory actors =
            [address(pair), taker, borrower, lp, SUPPLIER, nonLentMaker, SKIM_TO, address(0x5E10)];
        for (uint256 i; i < actors.length; ++i) {
            fp_ = keccak256(abi.encode(fp_, token0.balanceOf(actors[i]), token1.balanceOf(actors[i])));
        }
        fp_ = keccak256(abi.encode(fp_, token0.balanceOf(address(0x5E11)), token1.balanceOf(address(0x5E11))));
        for (uint256 i; i < 2; ++i) {
            (uint128 raw, uint128 shares, uint256 value) = _views().getSupplyPosition(SUPPLIER, i == 0);
            fp_ = keccak256(abi.encode(fp_, raw, shares, value));
        }
        for (uint256 k; k < memberIds.length; ++k) {
            fp_ = keccak256(abi.encode(fp_, _value(memberIds[k])));
        }
        fp_ = keccak256(abi.encode(fp_, _value(nonLentId)));
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].topics.length != 0 && logs[k].topics[0] == SURPLUS_ADVANCE_UPDATED) continue;
            fp_ = keccak256(abi.encode(fp_, logs[k].topics, logs[k].data));
        }
    }

    function _runDoor(uint256 index, uint256 door, SkimCensus memory sc, DoorCensus memory t, bool sequence)
        internal
        returns (bool ran_)
    {
        uint256 advancesBefore = _advances();
        vm.recordLogs();
        ran_ = _door(door, sc, t);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _check(string.concat("after the door ", _doorName(door)));
        bool advanced = _advances() != advancesBefore;
        emit log_named_bytes32(
            string.concat(
                sequence ? "sequence " : "door ",
                vm.toString(index),
                " ",
                _doorName(door),
                ran_ ? " ran" : " refused",
                advanced ? " advanced" : ""
            ),
            _fingerprint(logs)
        );
        if (ran_) {
            ++t.doorsRan;
            if (!sequence) ++t.isolatedRan;
            if (advanced) ++t.doorsAdvanced;
        } else {
            ++t.doorsRefused;
        }
    }

    function _clearDoors() internal {
        _clearCase();
        carolLoan = LoanId.wrap(0);
    }

    function _runCase(uint256 index, SkimCensus memory sc, DoorCensus memory t) internal {
        (uint256 curve, uint16 rate, bool isToken0) = _matrixCase(index);
        uint256 root = vm.snapshotState();
        if (!_buildNormal(curve, rate, isToken0)) {
            emit log_named_uint("case without a normal book", index);
            vm.revertToStateAndDelete(root);
            _clearDoors();
            return;
        }
        ++t.cases;
        assertEq(_advances(), 0, "a normal book stood on a surplus advance");
        for (uint256 door; door < DOORS; ++door) {
            uint256 freePointer = FrameMemory.mark();
            uint256 snap = vm.snapshotState();
            _runDoor(index, door, sc, t, false);
            vm.revertToStateAndDelete(snap);
            FrameMemory.release(freePointer);
        }
        ++t.sequencesRan;
        uint256 advancesBefore = _advances();
        for (uint256 door; door < DOORS; ++door) {
            uint256 freePointer = FrameMemory.mark();
            _runDoor(index, door, sc, t, true);
            FrameMemory.release(freePointer);
        }
        if (_advances() != advancesBefore) ++t.sequencesAdvanced;
        vm.revertToStateAndDelete(root);
        _clearDoors();
    }

    function _logDoorCensus(DoorCensus memory t) internal {
        emit log_named_uint("normal books", t.cases);
        emit log_named_uint("doors that ran", t.doorsRan);
        emit log_named_uint("  each alone on a normal book", t.isolatedRan);
        emit log_named_uint("  that moved a surplus advance", t.doorsAdvanced);
        emit log_named_uint("doors refused", t.doorsRefused);
        emit log_named_uint("door sequences", t.sequencesRan);
        emit log_named_uint("  that left a surplus advance", t.sequencesAdvanced);
        emit log_named_uint("payouts checked against their due", t.paidDoors);
        emit log_named_uint("largest rounding a payout left in the pool (wei)", t.largestRoundingKept);
    }

    function _runCases(uint256 from, uint256 to) internal returns (DoorCensus memory t_) {
        SkimCensus memory sc = _freshSkimCensus();
        for (uint256 index = from; index < to; ++index) {
            uint256 freePointer = FrameMemory.mark();
            _runCase(index, sc, t_);
            FrameMemory.release(freePointer);
        }
        _logDoorCensus(t_);
        _logSkimCensus(sc);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairSurplusAdvanceDifferentialTest is SurplusAdvanceDifferentialFixture {
    function test_surplusAdvance_normalBookOnTheDefaultCurve_everyDoorPaysAtMostItsDueAndAdvancesNothing() public {
        DoorCensus memory t = _runCases(2, 3);
        assertEq(t.cases, 1, "the normal book did not build");
        assertEq(t.doorsAdvanced, 0, "a door on a normal book moved the surplus advance");
        assertEq(t.isolatedRan, DOORS, "a door refused on a normal book");
    }

    function test_surplusAdvance_normalBookOnTheToken1Side_everyDoorPaysAtMostItsDueAndAdvancesNothing() public {
        DoorCensus memory t = _runCases(42, 43);
        assertEq(t.cases, 1, "the normal book did not build");
        assertEq(t.doorsAdvanced, 0, "a door on a normal book moved the surplus advance");
        assertEq(t.isolatedRan, DOORS, "a door refused on a normal book");
    }

    function test_surplusAdvance_everyDoorOnEveryCurveTokenAndRate_paysAtMostItsDue() public {
        DoorCensus memory t = _runCases(0, CASES);
        assertEq(t.cases, CASES * 4 / 5, "the cases that build a normal book moved: curves 8 and 9 open no loan here");
        assertGt(t.paidDoors, t.cases * 2, "too few payouts checked against their due");
        assertGe(t.isolatedRan, t.cases * (DOORS - 2), "too many doors refused on a normal book");
    }
}

