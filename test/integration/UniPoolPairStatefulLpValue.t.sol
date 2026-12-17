// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { LoanTickKey, UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

struct LpValueMark {
    bool priced;
    uint256 value;
    uint256 priceScale;
    uint256 liquidations;
    uint256 fronted;
    uint256 supply;
    int256 receivable0;
    int256 receivable1;
}

struct LpReceivableDrop {
    bytes4 action;
    bool isToken0;
    int256 receivableBefore;
    int256 receivableAfter;
    uint256 supplyBefore;
    uint256 supplyAfter;
}

struct LpValueDrop {
    bytes4 action;
    uint256 valueBefore;
    uint256 valueAfter;
    uint256 priceScale;
    uint256 lpSupply;
    uint256 reserve0;
    uint256 reserve1;
}

abstract contract LpValueActions is UniPoolPairInvariantHandler {
    using FixedPointMathLib for uint256;

    uint256 public constant LP_VALUE_SOLVER_DUST = 1000;
    uint256 public constant LP_RECEIVABLE_DUST = 1000;

    LpValueMark internal lpValueMark;
    LpValueDrop internal lpValueFirstDrop;
    LpReceivableDrop internal lpReceivableFirstDrop;

    uint256 public lpValueAtTheStart;
    uint256 public lpValueChecks;
    uint256 public lpValueRises;
    uint256 public lpValueUnpriced;
    uint256 public lpValueDropsWithinTheDust;
    uint256 public lpValueLargestDropWithinTheDust;
    uint256 public lpValueDropsOnARepeg;
    uint256 public lpValueDropsOnALiquidation;
    uint256 public lpValueDropsOnAFronting;
    uint256 public lpValueLargestDropOnARepeg;
    uint256 public lpValueLargestDropOnALiquidation;
    uint256 public lpValueUnexplainedDrops;
    uint256 public lpValueLargestUnexplainedDrop;
    uint256 public lpValuePriceScaleMoves;
    uint256 public lpValueLiquidatingActions;
    uint256 public lpValueRepegsPastTheProfitGate;
    uint256 public lpReceivableRises;
    uint256 public lpReceivableDropsOnALiquidation;
    uint256 public lpReceivableUnexplainedDrops;
    uint256 public lpReceivableLargestUnexplainedDrop;

    function lpValueNow() external view returns (uint256 value_) {
        value_ = lpValueMark.value;
    }

    function lpValueFirstUnexplainedDrop() external view returns (LpValueDrop memory drop_) {
        drop_ = lpValueFirstDrop;
    }

    function lpReceivableFirstUnexplainedDrop() external view returns (LpReceivableDrop memory drop_) {
        drop_ = lpReceivableFirstDrop;
    }

    function lpReceivable(bool isToken0) external view returns (int256 receivable_, uint256 supply_) {
        (receivable_, supply_) = (isToken0 ? lpValueMark.receivable0 : lpValueMark.receivable1, lpValueMark.supply);
    }

    function lpValuePerShare() public view returns (bool priced_, uint256 value_, uint256 priceScale_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            pairViews.getCurveParams();
        priceScale_ = priceScale;
        (uint256 r0, uint256 r1) = pairViews.getReserves();
        uint256 supply = pairViews.getLPSupply();
        if (supply == 0 || r0 == 0 || r1 == 0 || pairViews.getCurveStatus() != 0) return (false, 0, priceScale);
        (uint256 d, bool ok) =
            CryptoSwapMath._tryGetD(ann, gamma, r0 * precision0, (r1 * precision1).fullMulDiv(priceScale, WAD));
        if (!ok) return (false, 0, priceScale);
        value_ = WAD * CryptoSwapMath._getXcp(d, priceScale) / supply;
        priced_ = true;
    }

    function _initLpValue() internal {
        lpValueMark = _lpValueMarkNow();
        lpValueAtTheStart = lpValueMark.value;
    }

    function _snap() internal virtual override {
        super._snap();
        _lpValueSettle();
    }

    function _lpValueSettle() internal {
        LpValueMark memory was = lpValueMark;
        LpValueMark memory now_ = _lpValueMarkNow();
        lpValueChecks++;
        bool scaleMoved = now_.priceScale != was.priceScale;
        bool liquidated = now_.liquidations != was.liquidations;
        if (scaleMoved) lpValuePriceScaleMoves++;
        if (liquidated) lpValueLiquidatingActions++;
        if (scaleMoved && !liquidated) _lpValueCheckTheProfitGate();
        _lpReceivableSettle(true, was.receivable0, now_.receivable0, was.supply, now_.supply, liquidated);
        _lpReceivableSettle(false, was.receivable1, now_.receivable1, was.supply, now_.supply, liquidated);
        if (!now_.priced || !was.priced) {
            if (!now_.priced) lpValueUnpriced++;
            now_.value = now_.priced ? now_.value : was.value;
            now_.priced = now_.priced || was.priced;
            lpValueMark = now_;
            return;
        }
        if (now_.value >= was.value) {
            if (now_.value > was.value) lpValueRises++;
        } else {
            _lpValueClassifyDrop(was, now_, scaleMoved, liquidated);
        }
        lpValueMark = now_;
    }

    function _lpValueClassifyDrop(LpValueMark memory was, LpValueMark memory now_, bool scaleMoved, bool liquidated)
        internal
    {
        uint256 drop = was.value - now_.value;
        if (liquidated) {
            lpValueDropsOnALiquidation++;
            lpValueLargestDropOnALiquidation = FixedPointMathLib.max(lpValueLargestDropOnALiquidation, drop);
        } else if (scaleMoved) {
            lpValueDropsOnARepeg++;
            lpValueLargestDropOnARepeg = FixedPointMathLib.max(lpValueLargestDropOnARepeg, drop);
        } else if (drop <= LP_VALUE_SOLVER_DUST) {
            lpValueDropsWithinTheDust++;
            lpValueLargestDropWithinTheDust = FixedPointMathLib.max(lpValueLargestDropWithinTheDust, drop);
        } else if (now_.fronted > was.fronted) {
            lpValueDropsOnAFronting++;
        } else {
            if (lpValueUnexplainedDrops == 0) {
                (uint256 r0, uint256 r1) = pairViews.getReserves();
                lpValueFirstDrop = LpValueDrop({
                    action: msg.sig,
                    valueBefore: was.value,
                    valueAfter: now_.value,
                    priceScale: now_.priceScale,
                    lpSupply: pairViews.getLPSupply(),
                    reserve0: r0,
                    reserve1: r1
                });
            }
            lpValueUnexplainedDrops++;
            lpValueLargestUnexplainedDrop = FixedPointMathLib.max(lpValueLargestUnexplainedDrop, drop);
        }
    }

    function _lpReceivableSettle(
        bool isToken0,
        int256 was,
        int256 now_,
        uint256 supplyWas,
        uint256 supplyNow,
        bool liquidated
    ) internal {
        int256 scaledWas = was * int256(supplyNow);
        int256 scaledNow = now_ * int256(supplyWas);
        if (scaledNow > scaledWas) lpReceivableRises++;
        if (scaledNow + int256(LP_RECEIVABLE_DUST * supplyWas) >= scaledWas) return;
        if (liquidated) {
            lpReceivableDropsOnALiquidation++;
            return;
        }
        if (lpReceivableUnexplainedDrops == 0) {
            lpReceivableFirstDrop = LpReceivableDrop({
                action: msg.sig,
                isToken0: isToken0,
                receivableBefore: was,
                receivableAfter: now_,
                supplyBefore: supplyWas,
                supplyAfter: supplyNow
            });
        }
        lpReceivableUnexplainedDrops++;
        uint256 drop = uint256(scaledWas - scaledNow) / supplyWas;
        lpReceivableLargestUnexplainedDrop = FixedPointMathLib.max(lpReceivableLargestUnexplainedDrop, drop);
    }

    function _lpValueCheckTheProfitGate() internal {
        (,,, uint256 xcpProfit, uint256 virtualPrice) = pairViews.getOracleState();
        if (virtualPrice * virtualPrice <= xcpProfit * WAD) lpValueRepegsPastTheProfitGate++;
    }

    function _lpValueMarkNow() internal view returns (LpValueMark memory mark_) {
        (mark_.priced, mark_.value, mark_.priceScale) = lpValuePerShare();
        uint256 count = loanTicks.length;
        for (uint256 i; i < count; ++i) {
            LoanTickKey memory key = loanTicks[i];
            mark_.liquidations += pairViews.getTickVersion(key.tick, key.isToken0);
        }
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        mark_.fronted = uint256(l0.frontedYield) + l1.frontedYield;
        mark_.supply = pairViews.getLPSupply();
        (uint256 basis0, uint256 basis1) = pairViews.getMintBasis();
        mark_.receivable0 = int256(basis0) - int256(uint256(l0.pricingReserve));
        mark_.receivable1 = int256(basis1) - int256(uint256(l1.pricingReserve));
    }
}

contract LpValueHandler is LpValueActions {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    {
        _initLpValue();
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
contract UniPoolPairStatefulLpValueTest is UniPoolPairStatefulWalk {
    LpValueHandler internal lpValue;

    function invariant_lpValuePerShareFallsOnlyOnARepegALiquidationOrAFronting() public view {
        _assertEveryStatefulIdentity();
        _assertLpValueNeverFellUnexplained();
    }

    function afterInvariant() external view override {
        console.log("lp value checks / rises:", lpValue.lpValueChecks(), lpValue.lpValueRises());
        console.log("lp value at the start / now:", lpValue.lpValueAtTheStart(), lpValue.lpValueNow());
        console.log(
            "drops within the dust / largest:",
            lpValue.lpValueDropsWithinTheDust(),
            lpValue.lpValueLargestDropWithinTheDust()
        );
        console.log("drops on a repeg / largest:", lpValue.lpValueDropsOnARepeg(), lpValue.lpValueLargestDropOnARepeg());
        console.log(
            "drops on a liquidation / largest:",
            lpValue.lpValueDropsOnALiquidation(),
            lpValue.lpValueLargestDropOnALiquidation()
        );
        console.log("drops on a fronting:", lpValue.lpValueDropsOnAFronting());
        console.log(
            "receivable rises / drops on a liquidation:",
            lpValue.lpReceivableRises(),
            lpValue.lpReceivableDropsOnALiquidation()
        );
        console.log(
            "price scale moves / liquidating actions:",
            lpValue.lpValuePriceScaleMoves(),
            lpValue.lpValueLiquidatingActions()
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_lpValuePerShareNeverFallsUnexplained() public {
        _walk(11, 96, 16);
        assertGt(lpValue.lpValueRises(), 0, "the walk never raised the value of a share");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_lpValuePerShareNeverFallsUnexplained() public {
        _walk(12, 96, 16);
        assertGt(lpValue.lpValueRises(), 0, "the walk never raised the value of a share");
    }

    function test_lpValue_swapsInBothDirections_raiseItByTheirFees() public {
        uint256 start = lpValue.lpValueNow();
        assertGt(start, 0, "the value of a share is priced at genesis");

        for (uint256 i; i < 6; ++i) {
            uint256 before = lpValue.lpValueNow();
            lpValue.swapExactIn(i % 2 == 0, 20_000e18 + i * 1e18);
            assertGt(lpValue.lpValueNow(), before, "a swap's fee did not raise the value of a share");
        }

        assertEq(lpValue.lpValueRises(), 6, "every swap was a rise");
        _assertLpValueNeverFellUnexplained();
    }

    function test_lpValue_ordersSupplyAndCells_leaveItWhereItWas() public {
        uint256 start = lpValue.lpValueNow();

        lpValue.placeLimitOrder(true, false, 5, 10_000e18);
        lpValue.placeLimitOrder(false, true, 7, 10_000e18);
        lpValue.supplyLend(true, 50_000e18);
        lpValue.supplyLend(false, 50_000e18);
        lpValue.placeLiquidityPosition(0, 1, 10_000e18);

        assertEq(lpValue.ordersPlaced(), 2, "both orders rest");
        assertEq(lpValue.liquidityDeposits(), 1, "the cell holds a position");
        assertEq(lpValue.lpValueNow(), start, "a claim beside the reserve moved the value of a share");
        _assertLpValueNeverFellUnexplained();
    }

    function test_lpValue_mintAndBurn_neverLowerIt() public {
        uint256 start = lpValue.lpValueNow();

        lpValue.mintLiquidity(100_000e18);
        uint256 afterMint = lpValue.lpValueNow();
        lpValue.burnLiquidity(type(uint256).max / 3);
        uint256 afterBurn = lpValue.lpValueNow();

        assertEq(lpValue.lpMints(), 1, "the mint landed");
        assertEq(lpValue.lpBurns(), 1, "the burn landed");
        assertGe(afterMint + lpValue.LP_VALUE_SOLVER_DUST(), start, "a mint lowered the value of a share");
        assertGt(afterBurn, afterMint, "a burn's fee did not raise the value of the shares left");
        _assertLpValueNeverFellUnexplained();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lpValue_aLoansInterestRaisesTheSharesClaimOnTheBorrowedToken_neverThePricedReserve() public {
        lpValue.openLoan(false, 200_001e18, 40);
        assertEq(lpValue.loansOpened(), 1, "the loan is open");
        uint256 priced = lpValue.lpValueNow();
        (int256 before,) = lpValue.lpReceivable(false);

        lpValue.warpAndAccrue(1 days);
        lpValue.warpAndAccrue(1 days);
        (int256 accrued, uint256 supply) = lpValue.lpReceivable(false);
        lpValue.repayLoan(0, type(uint256).max);

        assertEq(lpValue.loanRepays(), 1, "the loan is repaid");
        assertGt(accrued, before, "two days of interest did not raise the shares' claim on the borrowed token");
        (int256 repaid, uint256 supplyAfter) = lpValue.lpReceivable(false);
        assertEq(supplyAfter, supply, "no share was minted or burned");
        assertGe(repaid, accrued, "the repay lowered the claim the interest had raised");
        assertGe(lpValue.lpValueNow(), priced, "the interest lowered the value of the priced reserve");
        _assertLpValueNeverFellUnexplained();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lpValue_aLiquidationIsToldFromALeak() public {
        lpValue.openLoan(false, 200_001e18, 40);
        lpValue.openLoan(true, 200_001e18, 40);
        assertEq(lpValue.loansOpened(), 2, "a loan on either side");

        lpValue.crashPastTheLowestLoan(false);
        lpValue.liquidateSome(25);
        lpValue.crashPastTheLowestLoan(true);
        lpValue.liquidateSome(25);

        assertGt(lpValue.lpValueLiquidatingActions(), 0, "no action liquidated");
        _assertLpValueNeverFellUnexplained();
        _assertEveryStatefulIdentity();
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        lpValue = new LpValueHandler(pair, token0, token1);
        handler_ = lpValue;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        _assertLpValueNeverFellUnexplained();
    }

    function _assertLpValueNeverFellUnexplained() internal view {
        if (lpValue.lpValueUnexplainedDrops() != 0) {
            LpValueDrop memory drop = lpValue.lpValueFirstUnexplainedDrop();
            console.log("first unexplained drop, action:", vm.toString(abi.encodePacked(drop.action)));
            console.log("value before / after:", drop.valueBefore, drop.valueAfter);
            console.log("price scale / lp supply:", drop.priceScale, drop.lpSupply);
            console.log("reserves:", drop.reserve0, drop.reserve1);
        }
        assertEq(
            lpValue.lpValueUnexplainedDrops(),
            0,
            "the value of an LP share fell with no repeg, liquidation or fronting to explain it"
        );
        assertEq(lpValue.lpValueRepegsPastTheProfitGate(), 0, "a repeg left less than the profit gate reserves");
        if (lpValue.lpReceivableUnexplainedDrops() != 0) {
            LpReceivableDrop memory fall = lpValue.lpReceivableFirstUnexplainedDrop();
            console.log(
                "first unexplained fall of the shares' claim, action:", vm.toString(abi.encodePacked(fall.action))
            );
            console.log("on token0:", fall.isToken0);
            console.log("claim past the priced reserve before / after:");
            console.logInt(fall.receivableBefore);
            console.logInt(fall.receivableAfter);
            console.log("lp supply before / after:", fall.supplyBefore, fall.supplyAfter);
        }
        assertEq(
            lpValue.lpReceivableUnexplainedDrops(),
            0,
            "the shares' claim past the priced reserve fell per share with no liquidation to explain it"
        );
    }
}
