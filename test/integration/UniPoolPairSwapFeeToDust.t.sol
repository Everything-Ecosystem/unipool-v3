// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairDrainHarness, deployUniPoolPairDrainHarness } from "./UniPoolPairOutOfRatioTerminal.t.sol";
import { SwapCapture, UniPoolPairSwapFeeFixture } from "./UniPoolPairSwapFeeFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSwapFeeToDustTest is UniPoolPairSwapFeeFixture {
    uint128 internal constant AMOUNT_IN = 10e18 + 7;
    uint256 internal constant ODD_SUPPLY_INDEX = 1_300_123_456_789_012_345_678_901_234;

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deployUniPoolPairDrainHarness()));
        factory.setMakerFees(100_000, 900_000, _pairList());
    }

    function _matureInSideIndex(bool inIsToken0) internal {
        pair.forceSupplyIndex(inIsToken0, ODD_SUPPLY_INDEX);
        Ledger memory l = _ledger(inIsToken0);
        MockERC20 token = inIsToken0 ? token0 : token1;
        uint256 backing = uint256(l.reserveShares) * ODD_SUPPLY_INDEX / RAY + 1;
        uint256 held = token.balanceOf(address(pair));
        if (backing > held) token.mint(address(pair), backing - held);
    }

    function _harvestOverDrainedCurve(bool isToken0Out) internal {
        _placeWall(isToken0Out, 100_000e18, isToken0Out ? _spotTick() - 5 : _spotTick() + 5, false);
        UniPoolPairDrainHarness(address(pair)).drainPricingReserve(isToken0Out);
        _matureInSideIndex(!isToken0Out);

        Ledger memory inBefore = _ledger(!isToken0Out);
        Ledger memory outBefore = _ledger(isToken0Out);
        SwapCapture memory c = _swapCaptured(isToken0Out, AMOUNT_IN, taker);

        _assertPureHarvest(c, "drained harvest");
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        _assertExactFeeSplit(c, uint256(lpPips) + protocolPips, "drained harvest");
        assertGt(c.makerFee, 0, "the filled maker takes its share of the LP fee");
        assertGt(c.flow.lpFee, 0, "a retained LP fee is left for the LPs");
        assertGt((uint256(AMOUNT_IN) * protocolPips) % 1e6, 0, "the protocol-fee floor drops a remainder");

        _assertWithheldCreditLandsAsSharesAndDust(inBefore, _ledger(!isToken0Out), c);
        _assertReserveLedgerUnchanged(outBefore, _ledger(isToken0Out), "drained out side");
        assertEq(_ledger(isToken0Out).pricingReserve, 0, "the drained side stays drained");
    }

    function _assertWithheldCreditLandsAsSharesAndDust(
        Ledger memory inBefore,
        Ledger memory inAfter,
        SwapCapture memory c
    ) internal pure {
        assertEq(inAfter.pricingReserve, inBefore.pricingReserve, "the LP fee is withheld from the dead curve");
        assertEq(inAfter.supplyIndex, ODD_SUPPLY_INDEX, "the in-side index is the matured one");
        assertEq(
            _reserveValueRay(inAfter) - _reserveValueRay(inBefore),
            uint256(c.flow.lpFee) * RAY,
            "reserveShares*L + reserveDust*RAY + fraction grows by exactly lpFee*RAY"
        );
        uint256 minted = inAfter.reserveShares - inBefore.reserveShares;
        assertEq(
            minted,
            uint256(inAfter.totalSupplyShares) - inBefore.totalSupplyShares,
            "the credited shares join the supply"
        );
        assertLt(minted, c.flow.lpFee, "at L > RAY the fee buys fewer shares than units");
        assertTrue(
            inAfter.reserveDust != inBefore.reserveDust || inAfter.reserveDustFraction != inBefore.reserveDustFraction,
            "the sub-share remainder is banked as dust"
        );
        assertEq(
            uint256(inAfter.protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
            c.flow.protocolFee,
            "the floored protocol fee accrues to the in-side pot"
        );
    }

    function test_swap_token0InHarvestOverDrainedToken1_creditsTheLpFeeAsSharesAndDust() public {
        _harvestOverDrainedCurve(false);
    }

    function test_swap_token1InHarvestOverDrainedToken0_creditsTheLpFeeAsSharesAndDust() public {
        _harvestOverDrainedCurve(true);
    }
}
