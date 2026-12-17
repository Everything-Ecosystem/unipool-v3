// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolPairAvailability as Availability } from "../../../src/libraries/UniPoolPairAvailability.sol";

contract UniPoolPairEscrowSplitThreeLegsTest is Test {
    struct Pools {
        uint256 orderBalance;
        uint256 lentOrderTotal;
        uint256 collateralBalance;
        uint256 lentCollatTotal;
        uint256 supplyBalance;
    }

    struct Legs {
        uint256 order;
        uint256 collat;
        uint256 supply;
    }

    function test_calcEscrowAvailability_threeLegsCeilTheOrderThenTheCollateralAndSupplyTakesTheRest() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 100, 150, 103);

        assertEq(availO, 500 - 52, "order leg: ceil(103 * 250 / 500) = ceil(51.5)");
        assertEq(availC, 400 - 21, "collateral leg: ceil(51 * 100 / 250) = ceil(20.4) of the remainder");
        assertEq(availS, 150 - 30, "supply leg: the exact complement 103 - 52 - 21");
        assertEq((500 - availO) + (400 - availC) + (150 - availS), 103, "the legs conserve the spill");
    }

    function test_calcEscrowAvailability_supplyAbsorbsBothCeilsBelowItsProRataShare() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 100, 150, 103);

        uint256 supplyLeg = 150 - availS;
        assertLt(supplyLeg * 500, 103 * 150, "the supply leg sits under its pro-rata share 30.9");
        assertGt((400 - availC) * 500, 103 * 100, "the collateral leg sits over its pro-rata share 20.6");
        assertGt((500 - availO) * 500, 103 * 250, "the order leg sits over its pro-rata share 51.5");
    }

    function test_calcEscrowAvailability_everySpillUpToTheLendableTotalSplitsCeilCeilRest() public pure {
        Pools memory p = Pools({
            orderBalance: 500, lentOrderTotal: 250, collateralBalance: 400, lentCollatTotal: 100, supplyBalance: 150
        });
        for (uint256 spill; spill <= 500; ++spill) {
            _assertSplit(p, spill);
        }
    }

    function test_calcEscrowAvailability_unevenWeightsSplitCeilCeilRestAtEverySpill() public pure {
        Pools memory p = Pools({
            orderBalance: 1001, lentOrderTotal: 333, collateralBalance: 777, lentCollatTotal: 211, supplyBalance: 97
        });
        for (uint256 spill; spill <= 641; ++spill) {
            _assertSplit(p, spill);
        }
    }

    function test_calcEscrowAvailability_fullLendableSpillLeavesEachPoolAtItsNonLentFloor() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 100, 150, 500);

        assertEq(availO, 500 - 250, "the order pool is down to its non-lent part");
        assertEq(availC, 400 - 100, "the collateral pool is down to its non-lent part");
        assertEq(availS, 0, "the supply pool is spent");
    }

    function test_calcEscrowAvailability_spillPastTheLendableTotalClampsEveryLegToItsPool() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 100, 150, 600);

        assertEq(availO, 500 - 250, "the order leg clamps at its lendable pool, not ceil(600 * 250 / 500) = 300");
        assertEq(availC, 400 - 100, "the collateral leg clamps at its lendable pool, not ceil(350 * 100 / 250) = 140");
        assertEq(availS, 0, "the supply leg clamps at its balance");
    }

    function test_calcEscrowAvailability_weightsOverTheirBalancesWeighAtTheBalance() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(200, 250, 100, 300, 150, 103);

        assertEq(availO, 200 - 46, "order weight min(250, 200): ceil(103 * 200 / 450)");
        assertEq(availC, 100 - 23, "collateral weight min(300, 100): ceil(57 * 100 / 250)");
        assertEq(availS, 150 - 34, "supply takes 103 - 46 - 23");
    }

    function test_calcEscrowAvailability_supplyIsTheOnlyOtherLegWhenNoCollateralIsLent() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 0, 150, 103);

        assertEq(availO, 500 - 65, "order leg: ceil(103 * 250 / 400)");
        assertEq(availC, 400, "an unlent collateral pool takes nothing");
        assertEq(availS, 150 - 38, "supply takes the whole remainder");
    }

    function test_calcEscrowAvailability_orderTakesTheWholeSpillWhenNoOtherPoolIsLendable() public pure {
        (uint256 availO, uint256 availC, uint256 availS) =
            Availability._calcEscrowAvailability(500, 250, 400, 0, 0, 103);

        assertEq(availO, 500 - 103, "the order pool is the only lendable weight");
        assertEq(availC, 400, "collateral untouched");
        assertEq(availS, 0, "no supply");
    }

    function _assertSplit(Pools memory p, uint256 spill) internal pure {
        Legs memory want = _expected(p, spill);
        (uint256 availO, uint256 availC, uint256 availS) = Availability._calcEscrowAvailability(
            p.orderBalance, p.lentOrderTotal, p.collateralBalance, p.lentCollatTotal, p.supplyBalance, spill
        );
        assertEq(p.orderBalance - availO, want.order, "order leg is the ceil of its slice");
        assertEq(p.collateralBalance - availC, want.collat, "collateral leg is the ceil of the re-proportioned rest");
        assertEq(p.supplyBalance - availS, want.supply, "supply leg is the exact complement");
        assertEq(want.order + want.collat + want.supply, spill, "the legs conserve the spill");
        assertGe(availO, p.orderBalance - p.lentOrderTotal, "the order pool keeps its non-lent floor");
        assertGe(availC, p.collateralBalance - p.lentCollatTotal, "the collateral pool keeps its non-lent floor");
        assertGe(
            want.order * (p.lentOrderTotal + p.lentCollatTotal + p.supplyBalance),
            spill * p.lentOrderTotal,
            "the order leg never under-takes its pro-rata share"
        );
    }

    function _expected(Pools memory p, uint256 spill) internal pure returns (Legs memory legs) {
        uint256 total = p.lentOrderTotal + p.lentCollatTotal + p.supplyBalance;
        legs.order = _ceilDiv(spill * p.lentOrderTotal, total);
        uint256 rest = spill - legs.order;
        legs.collat = _ceilDiv(rest * p.lentCollatTotal, p.lentCollatTotal + p.supplyBalance);
        legs.supply = rest - legs.collat;
    }

    function _ceilDiv(uint256 a, uint256 b) internal pure returns (uint256) {
        return a == 0 ? 0 : (a - 1) / b + 1;
    }
}
