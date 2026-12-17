// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { BorrowMultipleParams, BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairBorrowMultipleFixture } from "./UniPoolPairBorrowMultipleFixture.t.sol";
import { MockCapacityModelUnlimited } from "./UniPoolPairCapacityModel.t.sol";

contract UniPoolPairBorrowReserveRefusalTest is UniPoolPairBorrowMultipleFixture {
    uint128 internal constant HEAD_LOAN = 1000e18;

    function test_borrow_token1LoanOfThePricingReserveRevertsInvalidAmount() public {
        _assertSingleLoanAtTheReserveRevertsInvalidAmount(false);
    }

    function test_borrow_token0LoanOfThePricingReserveRevertsInvalidAmount() public {
        _assertSingleLoanAtTheReserveRevertsInvalidAmount(true);
    }

    function test_borrowMultiple_token1SecondLoanOfThePricingReserveRevertsInvalidAmountLikeTheSequence() public {
        _assertSecondLoanRefusedLikeTheSequence(false, false, 0);
    }

    function test_borrowMultiple_token0SecondLoanOfThePricingReserveRevertsInvalidAmountLikeTheSequence() public {
        _assertSecondLoanRefusedLikeTheSequence(true, false, 0);
    }

    function test_borrowMultiple_token1SecondLoanOneUnderTheReserveRevertsTheSolverInputGateLikeTheSequence() public {
        _assertSecondLoanRefusedLikeTheSequence(false, false, 1);
    }

    function test_borrowMultiple_token0SecondLoanOneUnderTheReserveRevertsTheSolverInputGateLikeTheSequence() public {
        _assertSecondLoanRefusedLikeTheSequence(true, false, 1);
    }

    function test_borrowMultiple_token1LoanPastTheDisplacedExecutionBasisRevertsInvalidSolveLikeTheSequence() public {
        _assertInvalidSolveFromTheBasisBalance(false);
    }

    function test_borrowMultiple_token0LoanPastTheDisplacedExecutionBasisRevertsInvalidSolveLikeTheSequence() public {
        _assertInvalidSolveFromTheBasisBalance(true);
    }

    function _assertSingleLoanAtTheReserveRevertsInvalidAmount(bool isToken0) internal {
        (int24 tick, uint256 reserve) = _arrange(isToken0, false);

        assertEq(
            _single(isToken0, uint128(reserve), tick),
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairInvalidAmount.selector),
            "a loan of the whole pricing reserve is not refused on the reserve check"
        );
        assertEq(_single(isToken0, uint128(reserve / 2), tick), "", "half the reserve is refused");
    }

    function _assertSecondLoanRefusedLikeTheSequence(bool isToken0, bool displaced, uint256 under) internal {
        (int24 tick, uint256 reserve) = _arrange(isToken0, displaced);
        uint128 amount = uint128(reserve - under);
        bytes memory expected = under == 0
            ? abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairInvalidAmount.selector)
            : abi.encodeWithSelector(CryptoSwapMath.CryptoSwapInvalidInput.selector);

        assertEq(_batch(isToken0, amount, tick), expected, "the batch's second loan is refused on another error");
        assertEq(_sequence(isToken0, amount, tick), expected, "the sequence's second loan is refused on another error");
    }

    function _assertInvalidSolveFromTheBasisBalance(bool isToken0) internal {
        (int24 tick, uint256 reserve) = _arrange(isToken0, true);
        bytes memory invalidSolve = abi.encodeWithSelector(CryptoSwapMath.CryptoSwapInvalidSolve.selector);
        uint256 lo = reserve / 2;
        uint256 hi = reserve - 1;
        assertEq(_single(isToken0, uint128(hi), tick), invalidSolve, "arrangement: the basis is not displaced");
        while (hi - lo > 1) {
            uint256 mid = (lo + hi) / 2;
            if (keccak256(_single(isToken0, uint128(mid), tick)) == keccak256(invalidSolve)) hi = mid;
            else lo = mid;
        }
        assertLt(hi, reserve - reserve / 100, "arrangement: the basis balance sits at the pricing reserve");
        bytes memory under = abi.encodeWithSelector(CryptoSwapMath.CryptoSwapInvalidInput.selector);

        assertEq(_single(isToken0, uint128(hi - 1), tick), under, "one under the basis balance is not the input gate");
        assertEq(_batch(isToken0, uint128(hi), tick), invalidSolve, "the batch's second loan past the basis differs");
        assertEq(_sequence(isToken0, uint128(hi), tick), invalidSolve, "the sequence's second loan past the basis");
        assertEq(_batch(isToken0, uint128(hi - 1), tick), under, "the batch's second loan under the basis differs");
        assertEq(_sequence(isToken0, uint128(hi - 1), tick), under, "the sequence's second loan under the basis");
        assertEq(
            _batch(isToken0, uint128(reserve), tick),
            abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairInvalidAmount.selector),
            "the reserve check does not precede the basis on a displaced basis"
        );
    }

    function _arrange(bool isToken0, bool displaced) internal returns (int24 tick_, uint256 reserve_) {
        _fundAlice();
        _prepare(
            Knobs({
                isToken0: isToken0,
                n: 1,
                feePips: 100,
                lend: isToken0 ? 1_400_000e18 : 700_000e18,
                defaultCaps: false,
                warpDays: 0,
                sameTick: false,
                seed: 0
            })
        );
        factory.setCapacityModel(address(new MockCapacityModelUnlimited()), _only());
        pair.updateState();
        if (displaced) {
            if (isToken0) _crashToken0In(400_000e18);
            else _swapToken0Out(200_000e18);
        }
        (uint256 r0, uint256 r1) = _v().getReserves();
        reserve_ = isToken0 ? r0 : r1;
        tick_ = _entryTick(isToken0) + 130;
        (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick_, isToken0);
        assertGe(onTick, reserve_ + HEAD_LOAN, "arrangement: the side cap binds before the reserve");
        assertGe(inRange, reserve_ + HEAD_LOAN, "arrangement: the range cap binds before the reserve");
    }

    function _single(bool isToken0, uint128 amount, int24 tick) internal returns (bytes memory err_) {
        uint256 snap = vm.snapshotState();
        err_ = _borrowOne(isToken0, amount, tick);
        vm.revertToState(snap);
    }

    function _sequence(bool isToken0, uint128 amount, int24 tick) internal returns (bytes memory err_) {
        uint256 snap = vm.snapshotState();
        assertEq(_borrowOne(isToken0, HEAD_LOAN, tick), "", "the sequence's first loan is refused");
        err_ = _borrowOne(isToken0, amount, tick + 1);
        vm.revertToState(snap);
    }

    function _batch(bool isToken0, uint128 amount, int24 tick) internal returns (bytes memory err_) {
        LoanParams[] memory lps = new LoanParams[](2);
        lps[0] = LoanParams({ amountOut: HEAD_LOAN, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        lps[1] = LoanParams({ amountOut: amount, liquidationTick: tick + 1, maxCollateralIn: type(uint128).max });
        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        try pair.borrow(
            BorrowMultipleParams({ isToken0: isToken0, loanParams: lps, owner: alice, to: alice, callbackData: "" })
        ) { }
        catch (bytes memory err) {
            err_ = err;
        }
        vm.revertToState(snap);
    }

    function _borrowOne(bool isToken0, uint128 amount, int24 tick) internal returns (bytes memory err_) {
        vm.prank(alice);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: alice,
                to: alice,
                callbackData: ""
            })
        ) { }
        catch (bytes memory err) {
            err_ = err;
        }
    }
}
