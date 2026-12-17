// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { SwapCapture, UniPoolPairSwapFeeFixture } from "./UniPoolPairSwapFeeFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairSwapFeeHarvestLedgersTest is UniPoolPairSwapFeeFixture {
    uint128 internal constant HARVEST_IN = 20_000e18 + 3;

    function _zeroFeeHarvest(bool isToken0Out, bool lent) internal {
        _strandStaleWall(isToken0Out, lent);
        vm.prank(address(factory));
        IUniPoolPair(address(pair)).setFees(0, 0, 0, 0);

        Ledger memory inBefore = _ledger(!isToken0Out);
        Ledger memory outBefore = _ledger(isToken0Out);
        SwapCapture memory c = _swapCaptured(isToken0Out, HARVEST_IN, taker);
        Ledger memory outAfter = _ledger(isToken0Out);

        _assertPureHarvest(c, "zero-fee harvest");
        assertEq(c.flow.totalSwapFeePips, 0, "lab fee is zero");
        assertEq(c.flow.lpFee, 0, "no LP fee");
        assertEq(c.flow.protocolFee, 0, "no protocol fee");
        assertEq(c.flow.makerFee, 0, "no maker fee");
        _assertReserveLedgerUnchanged(inBefore, _ledger(!isToken0Out), "zero-fee harvest, in side");
        _assertReserveLedgerUnchanged(outBefore, outAfter, "zero-fee harvest, out side");
        assertEq(
            _ledger(!isToken0Out).totalSupplyShares, inBefore.totalSupplyShares, "in side: no supply shares minted"
        );
        _assertMakerInputLedgerMoved(outBefore, outAfter, c, lent);
    }

    function _assertMakerInputLedgerMoved(
        Ledger memory outBefore,
        Ledger memory outAfter,
        SwapCapture memory c,
        bool lent
    ) internal pure {
        if (lent) {
            assertLt(outAfter.totalSupplyShares, outBefore.totalSupplyShares, "lent fill consumes the maker's shares");
            assertLt(outAfter.lentOrderTotal, outBefore.lentOrderTotal, "lent fill draws the lent order total");
        } else {
            assertEq(
                uint256(outBefore.orderBalance) - outAfter.orderBalance,
                c.filledInput,
                "non-lent fill draws exactly the filled input from the order escrow"
            );
            assertEq(outAfter.totalSupplyShares, outBefore.totalSupplyShares, "non-lent fill burns no supply shares");
        }
    }

    function _feeHarvest(bool isToken0Out, bool lent) internal {
        _strandStaleWall(isToken0Out, lent);
        factory.setMakerFees(100_000, 900_000, _pairList());

        Ledger memory inBefore = _ledger(!isToken0Out);
        Ledger memory outBefore = _ledger(isToken0Out);
        SwapCapture memory c = _swapCaptured(isToken0Out, HARVEST_IN, taker);
        Ledger memory inAfter = _ledger(!isToken0Out);

        _assertPureHarvest(c, "fee-bearing harvest");
        (uint24 lpPips, uint24 protocolPips,) = IUniPoolPair(address(pair)).getFeesPips();
        _assertExactFeeSplit(c, uint256(lpPips) + protocolPips, "fee-bearing harvest");
        assertGt(c.makerFee, 0, "the maker share leaves the reserve credit");
        _assertReserveLedgerUnchanged(outBefore, _ledger(isToken0Out), "fee-bearing harvest, out side");
        assertEq(
            uint256(inAfter.pricingReserve) - inBefore.pricingReserve,
            c.flow.lpFee,
            "in side: the curve grows by exactly the retained LP fee"
        );
        assertEq(
            _reserveValueRay(inAfter) - _reserveValueRay(inBefore),
            uint256(c.flow.lpFee) * RAY,
            "in side: the share mirror credits exactly the retained LP fee"
        );
        assertEq(
            uint256(inAfter.reserveShares) - inBefore.reserveShares,
            uint256(inAfter.totalSupplyShares) - inBefore.totalSupplyShares,
            "in side: the only shares minted are the fee credit's"
        );
        assertEq(
            uint256(inAfter.protocolFeesAccumulated) - inBefore.protocolFeesAccumulated,
            c.flow.protocolFee,
            "in side: the protocol fee goes to its pot, not the reserve"
        );
    }

    function _bothWallKinds(function(bool, bool) internal harvest, bool isToken0Out) internal {
        uint256 root = vm.snapshotState();
        harvest(isToken0Out, false);
        vm.revertToState(root);
        harvest(isToken0Out, true);
        vm.revertToStateAndDelete(root);
    }

    function test_swap_zeroFeeStaleHarvestToken0Out_leavesBothReserveLedgersUntouched() public {
        _bothWallKinds(_zeroFeeHarvest, true);
    }

    function test_swap_zeroFeeStaleHarvestToken1Out_leavesBothReserveLedgersUntouched() public {
        _bothWallKinds(_zeroFeeHarvest, false);
    }

    function test_swap_staleHarvestToken0Out_movesOnlyTheInSideByTheLpFee() public {
        _bothWallKinds(_feeHarvest, true);
    }

    function test_swap_staleHarvestToken1Out_movesOnlyTheInSideByTheLpFee() public {
        _bothWallKinds(_feeHarvest, false);
    }
}
