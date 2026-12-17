// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickMath } from "../../../src/libraries/TickMath.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";

contract TicksYieldPinRoundTripTest is Test {
    function _ticks() internal pure returns (int24[3] memory ticks_) {
        ticks_ = [int24(-2000), int24(0), int24(5000)];
    }

    function _multipliers() internal pure returns (uint256[2] memory multipliers_) {
        multipliers_ = [RAY, 2 * RAY];
    }

    function _yields() internal pure returns (uint256[3] memory yields_) {
        yields_ = [RAY, 10 * RAY, uint256(type(uint128).max)];
    }

    function _label(string memory what, int24 tick, uint256 m, uint256 y) internal pure returns (string memory label_) {
        label_ = string.concat(what, " tick ", vm.toString(tick), " M ", vm.toString(m), " Y ", vm.toString(y));
    }

    function test_calcTickAtPrice_roundedUpTickPriceComesBackRoundingDownForEveryYield() public pure {
        int24[3] memory ticks = _ticks();
        uint256[2] memory ms = _multipliers();
        uint256[3] memory ys = _yields();
        for (uint256 i; i < ticks.length; ++i) {
            for (uint256 j; j < ms.length; ++j) {
                uint256 price = Ticks._calcPriceAtTick(ticks[i], ms[j], RAY, true, OnePercentGrid.GRID);
                assertEq(
                    price,
                    FixedPointMathLib.fullMulDivUp(
                        TickMath._calcPriceAtTick(ticks[i], OnePercentGrid.GRID), RAY, ms[j]
                    ),
                    "the rounded-up liquidation price of the tick"
                );
                for (uint256 k; k < ys.length; ++k) {
                    assertEq(
                        Ticks._calcPriceAtTick(ticks[i], ms[j], ys[k], true, OnePercentGrid.GRID),
                        price,
                        _label("price ignores Y:", ticks[i], ms[j], ys[k])
                    );
                    assertEq(
                        Ticks._calcTickAtPrice(price, ms[j], ys[k], false, OnePercentGrid.GRID),
                        ticks[i],
                        _label("rounded-down tick of the rounded-up price:", ticks[i], ms[j], ys[k])
                    );
                }
            }
        }
    }

    function test_calcTickAtPrice_roundedDownTickPriceComesBackRoundingUpForEveryYield() public pure {
        int24[3] memory ticks = _ticks();
        uint256[2] memory ms = _multipliers();
        uint256[3] memory ys = _yields();
        for (uint256 i; i < ticks.length; ++i) {
            for (uint256 j; j < ms.length; ++j) {
                uint256 price = Ticks._calcPriceAtTick(ticks[i], ms[j], RAY, false, OnePercentGrid.GRID);
                assertEq(
                    price,
                    FixedPointMathLib.fullMulDiv(TickMath._calcPriceAtTick(ticks[i], OnePercentGrid.GRID), RAY, ms[j]),
                    "the rounded-down liquidation price of the tick"
                );
                for (uint256 k; k < ys.length; ++k) {
                    assertEq(
                        Ticks._calcPriceAtTick(ticks[i], ms[j], ys[k], false, OnePercentGrid.GRID),
                        price,
                        _label("price ignores Y:", ticks[i], ms[j], ys[k])
                    );
                    assertEq(
                        Ticks._calcTickAtPrice(price, ms[j], ys[k], true, OnePercentGrid.GRID),
                        ticks[i],
                        _label("rounded-up tick of the rounded-down price:", ticks[i], ms[j], ys[k])
                    );
                }
            }
        }
    }

    function test_calcTickAtPrice_priceBetweenTwoGridTicksIgnoresTheYield() public pure {
        int24[3] memory ticks = _ticks();
        uint256[2] memory ms = _multipliers();
        uint256[3] memory ys = _yields();
        for (uint256 i; i < ticks.length; ++i) {
            for (uint256 j; j < ms.length; ++j) {
                uint256 price = Ticks._calcPriceAtTick(ticks[i], ms[j], RAY, true, OnePercentGrid.GRID) + 1;
                assertLt(
                    price,
                    Ticks._calcPriceAtTick(ticks[i] + 1, ms[j], RAY, false, OnePercentGrid.GRID),
                    "the price sits strictly below the next tick's price"
                );
                for (uint256 k; k < ys.length; ++k) {
                    assertEq(
                        Ticks._calcTickAtPrice(price, ms[j], ys[k], false, OnePercentGrid.GRID),
                        ticks[i],
                        _label("rounding down lands on the tick below:", ticks[i], ms[j], ys[k])
                    );
                    assertEq(
                        Ticks._calcTickAtPrice(price, ms[j], ys[k], true, OnePercentGrid.GRID),
                        ticks[i] + 1,
                        _label("rounding up lands on the tick above:", ticks[i], ms[j], ys[k])
                    );
                }
            }
        }
    }
}
