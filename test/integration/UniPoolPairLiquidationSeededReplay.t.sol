// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";

contract UniPoolPairLiquidationSeededReplayTest is UniPoolPairFillFixture {
    struct Tally {
        uint256 settledTicks;
        uint256 ramps;
        uint256 loansOpened;
    }

    uint256 internal constant STEPS = 24;
    uint256 internal constant OPENING_STEPS = 6;

    UniPoolPairInvariantHandler internal handler;

    function setUp() public override {
        super.setUp();
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        vm.prank(address(factory));
        pair.setLendBorrowBps(10_000);
        handler = new UniPoolPairInvariantHandler(pair, token0, token1);
        uint256 lpSeed = lpOf(address(pair)).balanceOf(lp) / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpSeed);
        vm.stopPrank();
    }

    function _word(uint256 seed, uint256 step, uint256 lane) internal pure returns (uint256 word_) {
        word_ = uint256(keccak256(abi.encode(seed, step, lane)));
    }

    function _open(uint256 seed, uint256 step) internal {
        uint256 r = _word(seed, step, 0);
        uint256 a = _word(seed, step, 1);
        uint256 kind = r % 4;
        if (kind == 0) handler.openLoan(true, a, r >> 8);
        else if (kind == 1) handler.openLoan(false, a, r >> 8);
        else if (kind == 2) handler.openLoanBatch((r >> 8) % 2 == 0, a, r >> 16, uint8(r >> 24));
        else handler.supplyLend((r >> 8) % 2 == 0, a);
    }

    function _act(uint256 seed, uint256 step, Tally memory t) internal {
        uint256 r = _word(seed, step, 0);
        uint256 a = _word(seed, step, 1);
        bool side = (r >> 8) % 2 == 0;
        uint256 kind = r % 15;
        if (kind < 2) handler.crashPastTheLowestLoan(side);
        else if (kind < 4) handler.warpAndAccrue(a);
        else if (kind == 4) handler.swapExactIn(side, a);
        else if (kind == 5) handler.openLoan(side, a, r >> 16);
        else if (kind == 6) handler.openLoanBatch(side, a, r >> 16, uint8(r >> 24));
        else if (kind == 7) handler.repayLoan(a, r >> 16);
        else if (kind == 8) handler.toggleCollateralLend(a);
        else if (kind == 9) handler.supplyLend(side, a);
        else if (kind == 10) handler.supplyUnlend(side, a);
        else if (kind == 11) handler.liquidateSome(a);
        else if (kind == 12) side ? handler.mintLiquidity(a) : handler.burnLiquidity(a);
        else if (kind == 13) t.ramps += _ramp(a) ? 1 : 0;
        else _drain(side);
    }

    function _drain(bool isToken0Out) internal {
        for (uint256 k; k < 3; ++k) {
            handler.swapExactIn(isToken0Out, type(uint256).max - k);
        }
    }

    function _ramp(uint256 seed) internal returns (bool ramped_) {
        (uint64 ann, uint64 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        uint64 futureAnn = seed % 2 == 0 ? ann * 2 : ann / 2;
        uint64 futureTime = uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME + (seed >> 8) % MIN_RAMP_TIME);
        vm.prank(address(factory));
        try pair.rampAGamma(futureAnn, gamma, futureTime) {
            ramped_ = true;
        } catch { }
    }

    function _probe(string memory where, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        IUniPoolPair(address(pair)).distributeProtocolFees();
        vm.revertToState(snap);
        LiquidationResult memory first = IUniPoolPair(address(pair)).liquidate(type(uint256).max);
        LiquidationResult memory second = IUniPoolPair(address(pair)).liquidate(type(uint256).max);
        t.settledTicks += first.liquidatedTicks0 + first.liquidatedTicks1;
        if (!first.parked0 && !first.parked1) {
            assertEq(
                second.liquidatedTicks0 + second.liquidatedTicks1,
                0,
                string.concat(where, ": a full pass that parked nothing left a tick for the next pass")
            );
            assertFalse(second.parked0 || second.parked1, string.concat(where, ": the next pass parked a side"));
            (uint256 preview0, uint256 preview1) = IUniPoolPair(address(pair)).previewReserves();
            (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
            assertEq(preview0, reserve0, string.concat(where, ": a token0 liquidation is still pending"));
            assertEq(preview1, reserve1, string.concat(where, ": a token1 liquidation is still pending"));
        } else {
            LiquidationResult memory third = IUniPoolPair(address(pair)).liquidate(type(uint256).max);
            assertEq(
                third.liquidatedTicks0 + third.liquidatedTicks1,
                0,
                string.concat(where, ": a third full pass still found ticks")
            );
        }
        vm.revertToState(snap);
    }

    function _replay(uint256 seed, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        for (uint256 step; step < STEPS; ++step) {
            if (step < OPENING_STEPS) _open(seed, step);
            else _act(seed, step, t);
            _probe(string.concat("seed ", vm.toString(seed), " step ", vm.toString(step)), t);
        }
        t.loansOpened += handler.loansOpened();
        vm.revertToState(snap);
    }

    function test_liquidate_seededHandlerStreamsNeverRevertAndAFullPassLeavesNothing() public {
        Tally memory t;
        for (uint256 seed = 1; seed <= 12; ++seed) {
            _replay(seed, t);
        }
        assertGt(t.loansOpened, 0, "the replays opened no loan");
        assertGt(t.settledTicks, 0, "the replays never left a due tick for the probe");
        assertGt(t.ramps, 0, "the replays never ramped the curve");
    }
}
