// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairSweepNearBracketFixture } from "../integration/UniPoolPairSweepNearBracketFixture.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecSwapNearBracketTest is UniPoolPairSweepNearBracketFixture {
    function test_swap_orderPastTheCurveBracket_isFilledOnTheWay_andHidesNoOrderBehindIt_everyCurve() public {
        _everyCurve(_unanchoredCase, 2 * CURVES);
    }

    function test_swap_openBand_orderPastTheCurveBracket_fillsFirstAtItsTick_andHidesNoOrderBehindIt_everyCurve()
        public
    {
        _everyCurve(_anchoredCase, 2 * CURVES);
    }
}
