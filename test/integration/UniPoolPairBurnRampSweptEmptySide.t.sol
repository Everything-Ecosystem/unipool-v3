// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";

contract UniPoolPairBurnRampSweptEmptySideTest is UniPoolPairFillFixture {
    address internal senior = address(0x5E7108);

    uint128 internal constant SENIOR_SUPPLY = 20_000_000e18;
    uint64 internal constant HIGH_GAMMA = 1e17;

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _view();
    }

    function _lendToken0Heavily() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _view(), isToken0: true });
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
    }

    function openToken0Loan(uint128 amount, int16 tickOffset) external {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        int24 currentTick = _view()
            .calcTickAtPrice(
                (r1 * WAD) / r0, _view().getInterestMultiplier0(), _view().previewYieldAccumulator(true), true
            );
        int24 liquidationTick = currentTick + _view().getTickBuffer() + tickOffset;
        token1.mint(borrower, 200_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function trySwapToken0Out(uint128 amountIn) external returns (bool ok_) {
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _rampGammaTo(uint64 gamma) internal {
        factory.rampAGamma(DefaultPairConfig.ANN, gamma, uint64(vm.getBlockTimestamp() + 2 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.updateState();
    }

    function _sweepEmptiesToken0() internal {
        _lendToken0Heavily();
        for (uint256 i; i < 51; ++i) {
            try this.openToken0Loan(60_000e18, int16(uint16(5 + i))) { } catch { }
        }
        uint256 lpReserve0 = pair.ledger0().pricingReserve;
        assertGt(pair.ledger0().totalBorrowed, lpReserve0, "the lenders fund more token0 loans than the LP reserve");
        for (uint256 i; i < 40; ++i) {
            if (!this.trySwapToken0Out(200_000e18)) break;
        }
        assertEq(_view().getCurveStatus(), 0, "the drained pool is priced");
        vm.warp(vm.getBlockTimestamp() + 3 days);
        pair.updateState();

        _rampGammaTo(HIGH_GAMMA);
        assertEq(_view().getCurveStatus(), 1, "the ramp leaves the committed curve out of ratio");
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertGt(res.liquidatedTicks0, 0, "the disarmed walk sweeps the drained side");

        Ledger memory l0 = pair.ledger0();
        assertEq(uint256(l0.pricingReserve), 0, "the sweep empties the token0 reserve");
        assertEq(uint256(l0.reserveShares), 0, "and burns the LPs' whole token0 claim");
        assertEq(uint256(l0.totalBorrowed), 0, "no token0 loan survives");
        assertGt(uint256(pair.ledger1().pricingReserve), 0, "token1 keeps the pool's value");
        (uint256 basis0,) = _view().getMintBasis();
        assertEq(basis0, 0, "the LPs' token0 basis is gone");
        assertEq(_view().getCurveStatus(), 1, "the emptied side reads out of ratio");
    }

    function _assertEveryBurnRefusedImpaired() internal {
        uint256 balance = lpOf(address(pair)).balanceOf(lp);
        assertGt(balance, 0, "the LP still holds shares");
        uint256[3] memory amounts = [uint256(1), balance / 2, balance];
        for (uint256 i; i < amounts.length; ++i) {
            vm.prank(lp);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairImpairedBurn.selector);
            pair.burn(amounts[i], lp);
        }
        assertEq(lpOf(address(pair)).balanceOf(lp), balance, "every refusal keeps the LP's position");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_refusedImpairedForEveryAmountOnceARampSweepEmptiesTheDrainedSide() public {
        _sweepEmptiesToken0();
        _assertEveryBurnRefusedImpaired();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_staysImpairedAfterTheRampBack_anEmptySideReadsOutOfRatioAtEveryGamma() public {
        _sweepEmptiesToken0();
        _rampGammaTo(DefaultPairConfig.GAMMA);
        (, uint64 gamma,,,,) = _view().getCurveParams();
        assertEq(gamma, DefaultPairConfig.GAMMA, "the ramp back reached the old gamma");
        assertEq(_view().getCurveStatus(), 1, "the emptied side still reads out of ratio");
        _assertEveryBurnRefusedImpaired();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlend_theEmptiedSidesLenderIsRefusedInsufficientLiquidity() public {
        _sweepEmptiesToken0();
        (, uint128 shares, uint256 value) = _view().getSupplyPosition(senior, true);
        assertGt(value, SENIOR_SUPPLY, "the lender's claim kept its interest");
        assertEq(_view().getMaxUnlendShares(senior, true), 0, "no share of the position can leave");
        assertEq(_view().getMaxUnlendAssets(senior, true), 0, "no asset of the position can leave");
        uint128[2] memory amounts = [uint128(1), shares];
        for (uint256 i; i < amounts.length; ++i) {
            vm.prank(senior);
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
            pair.unlendShares(true, amounts[i], senior);
        }
        vm.prank(senior);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.unlendAssets(true, 1e18, senior);
        assertLt(token0.balanceOf(address(pair)), value, "the pair holds less token0 than the lender is owed");
    }
}
