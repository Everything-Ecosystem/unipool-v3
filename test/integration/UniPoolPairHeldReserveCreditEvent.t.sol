// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { BorrowParams, InterestParams, LiquidationResult, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for UniPoolPairFillHarness;

contract UniPoolPairHeldReserveCreditEventTest is UniPoolPairFillFixture {
    struct Unwound {
        bool isToken0;
        uint128 unwound;
        int128 frontedYieldAfter;
        bool isLoss;
    }

    address internal senior = address(0x5E7108);
    address internal survivor = address(0xDEEB);

    uint128 internal constant SENIOR_SUPPLY = 1_000_000e18;
    uint128 internal constant DEAD_LOAN = 50_000e18;
    uint256 internal constant DEAD_LOANS = 4;
    uint128 internal constant SURVIVOR_LOAN = 100_000e18;

    function test_liquidate_heldReserveEmitsOneFrontingUnwoundThatIsNotALoss() public {
        _seedSeniorBookDue();
        int256 frontBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        uint256 reserveBefore = pair.ledger0().pricingReserve;

        vm.recordLogs();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        Unwound[] memory unwinds = _unwinds(vm.getRecordedLogs());

        assertGt(res.liquidatedTicks0, 0, "the group defaults");
        assertFalse(res.parked0, "the pass settles the whole group");
        assertEq(pair.ledger0().totalBorrowed, SURVIVOR_LOAN, "the survivor stays open");
        uint256 reserveAfter = pair.ledger0().pricingReserve;
        uint256 held = reserveBefore - res.totalAmount0 - reserveAfter - res.frontLoss0;
        assertGt(held, 0, "the pass keeps reserve for the seniors");
        int256 frontAfter = IUniPoolPair(address(pair)).getFrontedYield(true);

        uint256 credits;
        uint256 losses;
        for (uint256 i; i < unwinds.length; ++i) {
            assertTrue(unwinds[i].isToken0, "the borrowed side unwinds");
            if (unwinds[i].isLoss) {
                ++losses;
                assertEq(unwinds[i].unwound, res.frontLoss0, "the loss unwind is the front write-off");
                continue;
            }
            ++credits;
            assertEq(unwinds[i].unwound, held, "the credit is the reserve kept past the front loss");
            assertEq(unwinds[i].frontedYieldAfter, frontAfter, "the credit's post value is the ledger after the pass");
        }
        assertEq(credits, 1, "exactly one held-reserve credit");
        assertEq(losses, res.frontLoss0 == 0 ? 0 : 1, "a loss unwind only for a front write-off");
        assertEq(frontAfter, frontBefore - int256(uint256(res.frontLoss0)) - int256(held), "the ledger moves by both");
        assertLt(frontAfter, 0, "the seniors' reserve is a prepaid credit");
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _seedSeniorBookDue() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 2000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        factory.setLendFactor(1_000_000, tokens);
        token0.mint(senior, SENIOR_SUPPLY);
        vm.startPrank(senior);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, SENIOR_SUPPLY, address(0));
        vm.stopPrank();
        for (uint256 i; i < DEAD_LOANS; ++i) {
            _openToken0Loan(borrower, DEAD_LOAN, 4);
        }
        _openToken0Loan(survivor, SURVIVOR_LOAN, 16);
        for (uint256 i; i < 365; ++i) {
            (uint256 previewed,) = IUniPoolPair(address(pair)).previewReserves();
            if (previewed != pair.ledger0().pricingReserve) return;
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        }
        fail();
    }

    function _openToken0Loan(address who, uint128 amount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token1.mint(who, 10_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _unwinds(Vm.Log[] memory logs) internal view returns (Unwound[] memory found_) {
        uint256 n;
        found_ = new Unwound[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.FrontingUnwound.selector) {
                continue;
            }
            found_[n++] = abi.decode(logs[i].data, (Unwound));
        }
        assembly ("memory-safe") {
            mstore(found_, n)
        }
    }
}
