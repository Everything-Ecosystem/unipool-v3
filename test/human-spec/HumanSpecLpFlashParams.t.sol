// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { console2 } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { HumanSpecLendFixture, HumanSpecResult, IHumanSpecSingleLoanDoor } from "./HumanSpecLend.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

library FlashMode {
    uint8 internal constant IDLE = 0;
    uint8 internal constant SINK = 1;
    uint8 internal constant PUSH = 2;
    uint8 internal constant MINT_BURN = 3;
    uint8 internal constant LEND_UNLEND = 4;
    uint8 internal constant SWAP_BACK = 5;
    uint8 internal constant ORDER = 6;
    uint8 internal constant BORROW_REPAY = 7;
    uint8 internal constant MINT_BORROW_BURN = 8;
    uint8 internal constant LEND_BORROW_UNLEND = 9;
}

contract HumanSpecFlashActor is IUniPoolFlashBorrower {
    error HumanSpecLentExitRefused(bytes4 selector, uint256 loaned, uint256 quotedShares);

    IUniPoolPair internal pair;
    IERC20 internal token0;
    IERC20 internal token1;
    LoanId public loan;
    bytes public loanBatch;
    uint256 public borrowed;
    uint128 public lentShares;
    uint256 public callbacks;
    uint256 public feesAsked;

    function arm(IUniPoolPair pair_) external {
        pair = pair_;
        (token0, token1) = pair_.getTokens();
        token0.approve(address(pair_), type(uint256).max);
        token1.approve(address(pair_), type(uint256).max);
    }

    function flash(bool isToken0, uint256 amount, uint8 mode, bytes calldata args) external {
        pair.flashLoan(address(isToken0 ? token0 : token1), amount, abi.encode(mode, args));
    }

    function mint(uint128 amount0, uint128 amount1) external returns (uint256 minted_) {
        minted_ = pair.mint(amount0, amount1, address(this), "");
    }

    function burn(uint256 lpAmount) external returns (uint128 amount0_, uint128 amount1_) {
        (amount0_, amount1_) = pair.burn(lpAmount, address(this));
    }

    function borrow(BorrowParams calldata params) external {
        _borrow(params);
    }

    function borrowThenBurn(BorrowParams calldata params, uint256 lpAmount) external {
        _borrow(params);
        pair.burn(lpAmount, address(this));
    }

    function lendThenBorrow(bytes calldata args) external {
        (uint128 assets, BorrowParams memory wide, BorrowParams memory narrow) =
            abi.decode(args, (uint128, BorrowParams, BorrowParams));
        lentShares = _lendThenBorrow(assets, wide, narrow);
    }

    function unlendShares(bool isToken0, uint128 shares) external {
        pair.unlendShares(isToken0, shares, address(this));
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata data) external {
        ++callbacks;
        feesAsked += fee;
        (uint8 mode, bytes memory args) = abi.decode(data, (uint8, bytes));
        if (mode == FlashMode.SINK) {
            IERC20(token).transfer(address(0x51), abi.decode(args, (uint256)));
        } else if (mode == FlashMode.PUSH) {
            IERC20(token).transfer(msg.sender, amount);
        } else if (mode == FlashMode.MINT_BURN) {
            (uint128 amount0, uint128 amount1) = abi.decode(args, (uint128, uint128));
            pair.burn(pair.mint(amount0, amount1, address(this), ""), address(this));
        } else if (mode == FlashMode.LEND_UNLEND) {
            (bool isToken0, uint128 assets) = abi.decode(args, (bool, uint128));
            (uint128 shares,) = pair.lendAssets(isToken0, assets, address(this));
            pair.unlendShares(isToken0, shares, address(this));
        } else if (mode == FlashMode.SWAP_BACK) {
            _swapBack(args);
        } else if (mode == FlashMode.ORDER) {
            (bool inputIsToken0, int24 tick, uint128 size, bool lent) = abi.decode(args, (bool, int24, uint128, bool));
            (uint256 id,, bytes memory batch) = pair.placeOrder(inputIsToken0, tick, size, lent, address(this));
            pair.cancelOrder(id, 0, true, address(this), batch);
        } else if (mode == FlashMode.BORROW_REPAY) {
            _borrowRepay(abi.decode(args, (BorrowParams)));
        } else if (mode == FlashMode.MINT_BORROW_BURN) {
            (uint128 amount0, uint128 amount1, BorrowParams memory params) =
                abi.decode(args, (uint128, uint128, BorrowParams));
            uint256 minted = pair.mint(amount0, amount1, address(this), "");
            pair.borrow(params);
            pair.burn(minted, address(this));
        } else if (mode == FlashMode.LEND_BORROW_UNLEND) {
            _lendBorrowUnlend(args);
        }
    }

    function _borrow(BorrowParams memory params) internal {
        (LoanId id,, bytes memory batch) = pair.borrow(params);
        loan = id;
        loanBatch = batch;
        borrowed = params.loanParams.amountOut;
    }

    function _swapBack(bytes memory args) internal {
        (bool isToken0Out, uint128 amountIn) = abi.decode(args, (bool, uint128));
        IERC20 out = isToken0Out ? token0 : token1;
        uint256 before = out.balanceOf(address(this));
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        uint128 received = uint128(out.balanceOf(address(this)) - before);
        pair.swap(
            SwapParams({
                amountIn: received, amountOut: 0, isToken0Out: !isToken0Out, to: address(this), callBackData: ""
            })
        );
    }

    function _borrowRepay(BorrowParams memory params) internal {
        (LoanId id,, bytes memory batch) = pair.borrow(params);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: params.loanParams.amountOut,
                to: address(this),
                deadline: uint40(block.timestamp),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
    }

    function _lendThenBorrow(uint128 assets, BorrowParams memory wide, BorrowParams memory narrow)
        internal
        returns (uint128 shares_)
    {
        (shares_,) = pair.lendAssets(wide.isToken0, assets, address(this));
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(wide.loanParams.liquidationTick, wide.isToken0);
        wide.loanParams.amountOut = uint128(onTick < inRange ? onTick : inRange);
        try pair.borrow(wide) returns (LoanId id, uint128, bytes memory batch) {
            loan = id;
            loanBatch = batch;
            borrowed = wide.loanParams.amountOut;
        } catch {
            _borrow(narrow);
        }
    }

    function _lendBorrowUnlend(bytes memory args) internal {
        (uint128 assets, BorrowParams memory wide, BorrowParams memory narrow) =
            abi.decode(args, (uint128, BorrowParams, BorrowParams));
        uint128 shares = _lendThenBorrow(assets, wide, narrow);
        try pair.unlendShares(wide.isToken0, shares, address(this)) { }
        catch (bytes memory reason) {
            revert HumanSpecLentExitRefused({
                selector: bytes4(reason),
                loaned: borrowed,
                quotedShares: pair.getMaxUnlendShares(address(this), wide.isToken0)
            });
        }
    }
}

abstract contract HumanSpecLpFlashParamsFixture is HumanSpecLendFixture {
    struct Whale {
        int24 tick;
        uint256 honest;
        uint256 widened;
        uint256 cap;
        uint256 debt;
        uint256 minted;
        uint256 in0;
        uint256 in1;
    }

    struct FlashLend {
        int24 tick;
        uint256 honest;
        uint256 flashed;
        bytes args;
    }

    struct Trip {
        bool ok;
        uint256 minted;
        uint256 supplyMid;
        uint256 in0;
        uint256 in1;
        uint256 out0;
        uint256 out1;
        uint256 basisBefore0;
        uint256 basisBefore1;
        uint256 basisMid0;
        uint256 basisMid1;
        uint256 basisAfter0;
        uint256 basisAfter1;
    }

    struct ExitResult {
        bool ok;
        bool refused;
        bytes data;
        uint256 actor0;
        uint256 actor1;
        uint256 pool0;
        uint256 pool1;
        uint256 lent0;
        uint256 borrowed0;
        uint256 borrowed1;
    }

    struct Entries {
        uint256 minted;
        uint256 lent;
        bool swapped;
        uint256 swapOut;
    }

    uint8 internal constant EXIT_BURN = 0;
    uint8 internal constant EXIT_UNLEND_ASSETS = 1;
    uint8 internal constant EXIT_UNLEND_SHARES = 2;
    uint8 internal constant EXIT_SUPPLY_TOKEN = 3;
    uint8 internal constant EXIT_CANCEL = 4;
    uint8 internal constant EXIT_COLLECT = 5;
    uint8 internal constant EXIT_CLOSE_LIQUIDITY = 6;
    uint8 internal constant EXIT_REPAY = 7;
    uint8 internal constant EXIT_UNLEND_COLLATERAL = 8;
    uint8 internal constant EXITS = 9;

    address internal dina = address(0xD17A);
    address internal felix = address(0xFE11C5);
    address internal hugo = address(0x4060);
    address internal stranger = address(0x57A6E);

    HumanSpecFlashActor internal actor;
    HumanSpecFlashActor internal poor;
    uint256[9] internal exitOrders;
    int24[9] internal exitTicks;
    LoanId internal exitLoan;

    function _newActor(bool funded) internal returns (HumanSpecFlashActor actor_) {
        actor_ = new HumanSpecFlashActor();
        actor_.arm(_p());
        if (funded) {
            token0.mint(address(actor_), 1e12 * _unit(true));
            token1.mint(address(actor_), 1e12 * _unit(false));
        }
    }

    function _lpOf(address who) internal view returns (uint256 held_) {
        held_ = lpOf(address(pair)).balanceOf(who);
    }

    function _pause(uint64 flags) internal {
        factory.pause(flags, _pairList());
    }

    function _unpause(uint64 flags) internal {
        factory.unpause(flags, _pairList());
    }

    function _setBurnFee(uint24 fee) internal {
        (uint24 lpFee, uint24 protocolFee,) = _p().getFeesPips();
        factory.setFees(lpFee, protocolFee, fee, 0, 0, 0, 0, _pairList());
    }

    function _mintShare(address who, uint256 numerator, uint256 denominator)
        internal
        returns (uint256 minted_, uint128 amount0_, uint128 amount1_)
    {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        amount0_ = uint128(basis0 * numerator / denominator);
        amount1_ = uint128(basis1 * numerator / denominator);
        token0.mint(who, amount0_);
        token1.mint(who, amount1_);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        try pair.mint(amount0_, amount1_, who, "") returns (uint256 minted) {
            minted_ = minted;
        } catch { }
        vm.stopPrank();
    }

    function _burn(address who, uint256 lpAmount)
        internal
        returns (bool ok_, uint256 out0_, uint256 out1_, bytes4 err_)
    {
        vm.startPrank(who);
        try pair.burn(lpAmount, who) returns (uint128 out0, uint128 out1) {
            (ok_, out0_, out1_) = (true, out0, out1);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _probeBurn(address who, uint256 lpAmount)
        internal
        returns (bool ok_, uint256 out0_, uint256 out1_, bytes4 err_)
    {
        uint256 snap = vm.snapshotState();
        (ok_, out0_, out1_, err_) = _burn(who, lpAmount);
        vm.revertToStateAndDelete(snap);
    }

    function _maxBurn(address who) internal returns (uint256 best_, bytes4 errAbove_) {
        uint256 hi = _lpOf(who);
        (bool whole,,, bytes4 err) = _probeBurn(who, hi);
        if (whole) return (hi, bytes4(0));
        errAbove_ = err;
        uint256 step = (hi >> 34) + 1;
        while (hi - best_ > step) {
            uint256 mid = best_ + (hi - best_) / 2;
            (bool ok,,, bytes4 midErr) = _probeBurn(who, mid);
            if (ok) best_ = mid;
            else (hi, errAbove_) = (mid, midErr);
        }
    }

    function _repayLoan(address who, LoanId id) internal returns (bool ok_, uint256 repaid_, bytes4 err_) {
        LoanInfo memory info = _p().getLoan(id);
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(who);
        try pair.repay(
            RepayParams({
                loanId: id,
                amount: info.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            }),
            batch
        ) returns (
            bool success, uint256, bytes memory kept
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ok_ = success;
            if (success) repaid_ = info.amount;
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
    }

    function _repaySome(uint256 wanted) internal returns (uint256 repaid_) {
        for (uint256 i; i < theBorrowerLoans.length && repaid_ < wanted; ++i) {
            (, uint256 repaid,) = _repayLoan(theBorrower, theBorrowerLoans[i]);
            repaid_ += repaid;
        }
    }

    function _actorLoan(bool isToken0, uint256 amount, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: address(actor),
            to: address(actor),
            callbackData: ""
        });
    }

    function _actorBorrow(bool isToken0, uint256 wanted) internal returns (bool found_, BorrowParams memory params_) {
        int24 base = _borrowBase(isToken0);
        uint256 minAmount = _minAmount(isToken0);
        for (uint256 j = 1; j < 60 && !found_; ++j) {
            int24 tick = base + int24(int256(j)) * rung;
            uint256 room = _availableBorrow(tick, isToken0);
            if (room < 2 * minAmount) continue;
            params_ =
                _actorLoan(isToken0, FixedPointMathLib.max(minAmount, FixedPointMathLib.min(wanted, room / 2)), tick);
            found_ = true;
        }
    }

    function _ruleState(Shape memory s) internal returns (bool ok_) {
        _openFresh(s, 1000, 500);
        _widen();
        _setLendFactor(true, 20_000);
        uint256 unit = _unit(true);
        (bool whole,,,) = _probeBurn(lp, _lpOf(lp));
        assertTrue(whole, "with nothing borrowed Alice withdraws her whole liquidity");
        if (_lend(theLender, true, 1000 * unit) != 1000 * unit) {
            why = "the simple lend of 1000 did not land";
            return false;
        }
        _borrowUpTo(true, 1200 * unit);
        if (_borrowed(true) < 950 * unit) {
            why = "950 could not be borrowed";
            return false;
        }
        _check("rule state");
        ok_ = true;
    }

    function _burnRuleScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_ruleState(s)) return false;
        uint256 margin = _cap(true) - _debt(true);
        uint256 aliceLp = _lpOf(lp);
        (bool whole,,, bytes4 err) = _probeBurn(lp, aliceLp);
        if (whole) {
            why = "the debt fits the lent bucket alone";
            return false;
        }
        assertEq(
            err,
            IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector,
            "the whole burn is refused by borrowed <= borrowable"
        );
        (uint256 best, bytes4 errAbove) = _maxBurn(lp);
        assertGt(best, 0, "a part of the liquidity can leave");
        assertLt(best, aliceLp, "not the whole");
        assertEq(
            errAbove, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "past it the same rule refuses"
        );
        uint256 snap = vm.snapshotState();
        uint256 reserveBefore = _reserve(true);
        (bool ok,,,) = _burn(lp, best);
        assertTrue(ok, "the largest burn lands");
        assertGe(_cap(true), _debt(true), "after the burn: borrowed <= borrowable");
        assertLe(_cap(true) - _debt(true), margin / 1e6 + 2, "the burn stops on the limit");
        uint256 burnTook = reserveBefore - _reserve(true);
        uint256 lendRoomLeft = _p().getMaxLendAssets(true);
        _check("burn rule, after the largest burn");
        vm.revertToStateAndDelete(snap);
        exercised_ = _unlendMeetsTheSameLimit(margin, burnTook, lendRoomLeft);
    }

    function _unlendMeetsTheSameLimit(uint256 margin, uint256 burnTook, uint256 lendRoomLeft)
        internal
        returns (bool exercised_)
    {
        uint256 quoted = _p().getMaxUnlendAssets(theLender, true);
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        if (quoted >= value) {
            why = "the lender is not held in the same state";
            return false;
        }
        (bool over, bytes4 err) = _unlendAssets(theLender, true, quoted + 1);
        assertFalse(over, "one wei past the quote is refused to the lender");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector, "by the same rule");
        uint256 snap = vm.snapshotState();
        (bool ok,) = _unlendAssets(theLender, true, quoted);
        assertTrue(ok, "the quoted unlend lands");
        assertGe(_cap(true), _debt(true), "after the unlend: borrowed <= borrowable");
        assertLe(_cap(true) - _debt(true), 2, "the unlend stops on the limit");
        _check("burn rule, after the largest unlend");
        vm.revertToStateAndDelete(snap);
        uint256 reserveLeg = burnTook * _p().getBorrowLimitBps();
        uint256 lendLeg = quoted * _p().getLendBorrowBps();
        if (lendRoomLeft != 0) {
            assertApproxEqRel(
                reserveLeg,
                lendLeg,
                1e13,
                "inside the lend budget: reserve out times its ratio equals lend out times its ratio"
            );
        } else {
            assertLe(
                reserveLeg,
                lendLeg + lendLeg / 1e5,
                "past the lend budget: a reserve token leaving never costs less margin than its own ratio"
            );
        }
        console2.log("BURN-RULE|margin, lender can take out, LP can take out of the reserve", margin, quoted, burnTook);
        console2.log("BURN-RULE|lend room left after the largest burn", lendRoomLeft);
        exercised_ = true;
    }

    function _burnRuleSeasonedScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _widen();
        _setLendFactor(true, 30_000);
        if (_lend(theLender, true, _reserve(true)) == 0) {
            why = "the simple lend did not land";
            return false;
        }
        _borrowUpTo(true, _cap(true) * 70 / 100);
        _nextBlock(20 days);
        pair.updateState();
        uint256 aliceLp = _lpOf(lp);
        (bool whole,,,) = _probeBurn(lp, aliceLp);
        if (whole) {
            why = "the whole burn passes: the rule holds nobody";
            return false;
        }
        (uint256 best, bytes4 errAbove) = _maxBurn(lp);
        console2.log("BURN-RULE-SEASONED|held by selector", uint256(uint32(errAbove)));
        console2.log("BURN-RULE-SEASONED|LP held, LP that can leave", aliceLp, best);
        assertTrue(_isBurnRefusal(errAbove), "a held burn is held by a known limit");
        if (best != 0) {
            (bool ok,,,) = _burn(lp, best);
            assertTrue(ok, "the largest burn lands");
            assertGe(_cap(true), _debt(true), "after any burn: borrowed <= borrowable");
            console2.log("BURN-RULE-SEASONED|borrowable, borrowed plus advanced after it", _cap(true), _debt(true));
            _check("burn rule, seasoned");
        }
        exercised_ = errAbove == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector
            || errAbove == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
        if (!exercised_) why = "the burn was held by another limit than the exit rule and its interest cash";
    }

    function _isBurnRefusal(bytes4 err) internal pure returns (bool known_) {
        known_ = err == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector
            || err == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector
            || err == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector
            || err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
            || err == IUniPoolPairCore.UniPoolPairImpairedBurn.selector
            || err == IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector;
    }

    function _trip(address who, uint256 numerator, uint256 denominator) internal returns (Trip memory t_) {
        uint256 snap = vm.snapshotState();
        (t_.basisBefore0, t_.basisBefore1) = _p().previewMintBasis();
        uint128 amount0;
        uint128 amount1;
        (t_.minted, amount0, amount1) = _mintShare(who, numerator, denominator);
        (t_.in0, t_.in1) = (amount0, amount1);
        (t_.basisMid0, t_.basisMid1) = _p().previewMintBasis();
        t_.supplyMid = _p().getLPSupply();
        if (t_.minted != 0) {
            (t_.ok, t_.out0, t_.out1,) = _burn(who, t_.minted);
            (t_.basisAfter0, t_.basisAfter1) = _p().previewMintBasis();
            if (t_.ok) _check("mint then burn");
        }
        vm.revertToStateAndDelete(snap);
    }

    function _feeScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        (,, uint24 fee) = _p().getFeesPips();
        (uint256 stored0, uint256 stored1) = _p().getMintBasis();
        (uint256 preview0, uint256 preview1) = _p().previewMintBasis();
        assertEq(stored0, preview0, "nothing pending: the stored basis is the previewed one (token0)");
        assertEq(stored1, preview1, "nothing pending: the stored basis is the previewed one (token1)");
        Trip memory paid = _trip(dina, 1, 10);
        if (!paid.ok) {
            why = "the mint then burn did not land";
            return false;
        }
        _assertMintFollowsItsViews(paid);
        _assertFeeStaysInThePool(paid, fee);
        _setBurnFee(0);
        Trip memory free = _trip(dina, 1, 10);
        assertTrue(free.ok, "fee at 0: the mint then burn lands");
        assertLe(free.in0 - free.out0, free.in0 / 1e9 + 4, "fee at 0: the round trip costs dust (token0)");
        assertLe(free.in1 - free.out1, free.in1 / 1e9 + 4, "fee at 0: the round trip costs dust (token1)");
        _setBurnFee(fee);
        console2.log(
            "FEE|in0, cost at the default fee, cost at 0", paid.in0, paid.in0 - paid.out0, free.in0 - free.out0
        );
        _assertWholeAgainstParts();
        _assertRouterEqualsDirect();
        exercised_ = true;
    }

    function _assertMintFollowsItsViews(Trip memory t) internal {
        assertApproxEqAbs(t.basisMid0 - t.basisBefore0, t.in0, 2, "the mint adds its deposit to the basis (token0)");
        assertApproxEqAbs(t.basisMid1 - t.basisBefore1, t.in1, 2, "the mint adds its deposit to the basis (token1)");
        assertApproxEqRel(
            t.minted * t.basisMid0, t.supplyMid * t.in0, 1e9, "the LP share minted is the share of the basis deposited"
        );
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        uint128 amount0 = uint128(basis0 / 10);
        uint128 amount1 = uint128(basis1 / 10 + basis1 / 1000);
        vm.prank(dina);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMintNotProportional.selector);
        pair.mint(amount0, amount1, dina, "");
    }

    function _assertFeeStaysInThePool(Trip memory t, uint24 fee) internal pure {
        uint256 cost0 = t.in0 - t.out0;
        uint256 cost1 = t.in1 - t.out1;
        assertApproxEqAbs(cost0 * 1e6 / t.in0, fee, 1, "mint then burn costs the burn fee (token0)");
        assertApproxEqAbs(cost1 * 1e6 / t.in1, fee, 1, "mint then burn costs the burn fee (token1)");
        assertApproxEqAbs(t.basisAfter0 - t.basisBefore0, cost0, 4, "the fee stays with the LPs who remain (token0)");
        assertApproxEqAbs(t.basisAfter1 - t.basisBefore1, cost1, 4, "the fee stays with the LPs who remain (token1)");
    }

    function _assertWholeAgainstParts() internal {
        uint256 snap = vm.snapshotState();
        (uint256 minted, uint128 in0,) = _mintShare(dina, 1, 10);
        uint256 afterMint = vm.snapshotState();
        (bool ok, uint256 whole0, uint256 whole1,) = _burn(dina, minted);
        assertTrue(ok, "the whole burn lands");
        vm.revertToStateAndDelete(afterMint);
        uint256 parts0;
        uint256 parts1;
        uint256 left = minted;
        for (uint256 i; i < 4; ++i) {
            uint256 part = i == 3 ? left : minted / 4;
            (bool partOk, uint256 out0, uint256 out1,) = _burn(dina, part);
            assertTrue(partOk, "each part lands");
            parts0 += out0;
            parts1 += out1;
            left -= part;
        }
        _check("burn in parts");
        assertGe(parts0 + 4, whole0, "burning in parts never pays less than burning whole (token0)");
        assertGe(parts1 + 4, whole1, "burning in parts never pays less than burning whole (token1)");
        assertLe(parts0, in0, "and never more than the deposit");
        console2.log("FEE|whole, in four parts, fee paid on the whole", whole0, parts0, in0 - whole0);
        vm.revertToStateAndDelete(snap);
    }

    function _assertRouterEqualsDirect() internal {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        (uint128 amount0, uint128 amount1) = (uint128(basis0), uint128(basis1));
        uint256 snap = vm.snapshotState();
        vm.prank(dina);
        uint256 direct = pair.mint(amount0, amount1, dina, "");
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        (, uint256 direct0, uint256 direct1,) = _burn(dina, direct);
        vm.revertToState(snap);
        vm.startPrank(dina);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        lpOf(address(pair)).approve(address(router), type(uint256).max);
        vm.stopPrank();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: amount0,
                amountBDesired: amount1,
                amountAMin: amount0,
                amountBMin: amount1,
                vrAMaxDelta: type(uint128).max,
                vrBMaxDelta: type(uint128).max,
                to: ActionConstants.MSG_SENDER
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        uint256 held = _lpOf(dina);
        vm.prank(dina);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))), inputs);
        assertEq(_lpOf(dina) - held, direct, "mint by the Router = mint by the pair: the same LP");
        (uint256 routed0, uint256 routed1) = _p().getReserves();
        assertEq(routed0, reserve0, "the same reserve (token0)");
        assertEq(routed1, reserve1, "the same reserve (token1)");
        inputs[0] = abi.encode(
            IUniPoolModule.RemoveLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                liquidity: direct,
                amountAMin: 0,
                amountBMin: 0,
                to: ActionConstants.MSG_SENDER
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
        (uint256 before0, uint256 before1) = (token0.balanceOf(dina), token1.balanceOf(dina));
        vm.prank(dina);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_REMOVE_LIQUIDITY))), inputs);
        assertEq(token0.balanceOf(dina) - before0, direct0, "burn by the Router = burn by the pair (token0)");
        assertEq(token1.balanceOf(dina) - before1, direct1, "burn by the Router = burn by the pair (token1)");
        _check("router mint and burn");
        vm.revertToStateAndDelete(snap);
    }

    function _lastLpScenario(Shape memory s) internal returns (bool exercised_) {
        _openFresh(s, 1000, 500);
        (uint24 lpFee, uint24 protocolFee, uint24 fee) = _p().getFeesPips();
        uint256 all = _lpOf(lp);
        uint256 locked = _p().getLockedLiquidity();
        assertGt(locked, 0, "a part of the genesis liquidity is locked");
        assertEq(lpOf(address(pair)).balanceOf(address(0xdead)), locked, "held by nobody");
        assertEq(_p().getLPSupply(), all + locked, "Alice holds everything else");
        (bool ok, uint256 whole0, uint256 whole1,) = _probeBurn(lp, all);
        assertTrue(ok, "the last LP withdraws everything");
        (, uint256 short0,,) = _probeBurn(lp, all - 1);
        _setBurnFee(0);
        (, uint256 free0, uint256 free1,) = _probeBurn(lp, all);
        assertEq(free0, whole0, "the last LP pays no burn fee (token0)");
        assertEq(free1, whole1, "the last LP pays no burn fee (token1)");
        (, uint256 freeShort0,,) = _probeBurn(lp, all - 1);
        assertApproxEqAbs(
            (freeShort0 - short0) * 1e6 / freeShort0, fee, 1, "one wei short of everything, the fee applies"
        );
        factory.setFees(lpFee, protocolFee, 200_000, 0, 0, 0, 0, _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setFees(lpFee, protocolFee, 200_001, 0, 0, 0, 0, _pairList());
        _setBurnFee(fee);
        (ok,,,) = _burn(lp, all);
        assertTrue(ok, "the last LP leaves");
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        assertGt(reserve0, 0, "the locked liquidity stays in the pool (token0)");
        assertGt(reserve1, 0, "the locked liquidity stays in the pool (token1)");
        assertEq(_p().getLPSupply(), locked, "only the lock is left");
        _check("last LP");
        exercised_ = true;
    }

    function _takerRoundTrip(bool startWithToken0) internal returns (bool ok_) {
        MockERC20Flex out = startWithToken0 ? token1 : token0;
        uint256 before = out.balanceOf(arb);
        if (!_otherSwap(uint128(_reserve(startWithToken0) / 100), !startWithToken0)) return false;
        ok_ = _otherSwap(uint128(out.balanceOf(arb) - before), startWithToken0);
    }

    function _jit(uint24 fee) internal returns (bool ok_, uint256 in0_, uint256 out0_, uint256 in1_, uint256 out1_) {
        uint256 snap = vm.snapshotState();
        _setBurnFee(fee);
        (uint256 minted, uint128 amount0, uint128 amount1) = _mintShare(dina, 10, 1);
        (in0_, in1_) = (amount0, amount1);
        if (minted != 0 && _takerRoundTrip(true) && _takerRoundTrip(false)) {
            (ok_, out0_, out1_,) = _burn(dina, minted);
            if (ok_) _check("liquidity that came for two swaps");
        }
        vm.revertToStateAndDelete(snap);
    }

    function _jitScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        (bool ok, uint256 in0, uint256 free0, uint256 in1, uint256 free1) = _jit(0);
        if (!ok) {
            why = "the mint, the swaps or the burn did not land";
            return false;
        }
        (bool paidOk,, uint256 paid0,, uint256 paid1) = _jit(1000);
        assertTrue(paidOk, "the same sequence lands at the default fee");
        assertGt(free0, in0, "fee at 0: liquidity that came for two swaps leaves with more token0 than it brought");
        assertGt(free1, in1, "fee at 0: liquidity that came for two swaps leaves with more token1 than it brought");
        assertApproxEqAbs((free0 - paid0) * 1e6 / free0, 1000, 1, "the burn fee takes 0.1 % of what leaves (token0)");
        assertApproxEqAbs((free1 - paid1) * 1e6 / free1, 1000, 1, "the burn fee takes 0.1 % of what leaves (token1)");
        console2.log("JIT|deposit0, back at fee 0, back at the default fee", in0, free0, paid0);
        console2.log("JIT|deposit1, back at fee 0, back at the default fee", in1, free1, paid1);
        exercised_ = true;
    }

    function _whaleSetup(Shape memory s, uint24 fee, bool tickAttack) internal returns (bool ok_, Whale memory w_) {
        _openSeasoned(s);
        if (tickAttack) factory.setMaxBorrowPerTickAndRange(20_000, 5250, _pairList());
        _setBurnFee(fee);
        if (tickAttack) {
            bool found;
            (found, w_.tick) = _boundTick();
            if (!found) {
                why = "no tick is bound by its own ceiling";
                return (false, w_);
            }
            w_.honest = _availableBorrow(w_.tick, true);
        }
        w_.cap = _cap(true);
        w_.debt = _debt(true);
        uint128 in0;
        uint128 in1;
        (w_.minted, in0, in1) = _mintShare(theBorrower, 10, 1);
        (w_.in0, w_.in1) = (in0, in1);
        if (w_.minted == 0) {
            why = "the whale mint did not land";
            return (false, w_);
        }
        if (tickAttack) w_.widened = _availableBorrow(w_.tick, true);
        ok_ = true;
    }

    function _whaleLoan(Whale memory w) internal returns (uint256 amount_) {
        amount_ = FixedPointMathLib.min(w.widened, (w.cap - w.debt) * 9 / 10);
        if (amount_ <= w.honest) {
            why = "the mint did not widen the tick past its own ceiling";
            return 0;
        }
        if (_loanLands(w.tick, amount_)) return amount_;
        amount_ = FixedPointMathLib.min(amount_, 2 * w.honest);
        if (amount_ <= w.honest || !_loanLands(w.tick, amount_)) {
            why = "the loan on the widened tick did not land";
            amount_ = 0;
        }
    }

    function _whaleTick(Shape memory s, uint24 fee) internal returns (bool exercised_) {
        (bool ok, Whale memory w) = _whaleSetup(s, fee, true);
        if (!ok) return false;
        uint256 amount = _whaleLoan(w);
        if (amount == 0) return false;
        _queuePair(
            theBorrower,
            abi.encodeCall(IHumanSpecSingleLoanDoor.borrow, (_loanParams(theBorrower, true, amount, w.tick)))
        );
        _queuePair(theBorrower, abi.encodeCall(IUniPoolPairCore.burn, (w.minted, theBorrower)));
        HumanSpecResult[] memory r = _runQueued();
        if (!r[0].ok) {
            why = "the loan on the widened tick did not land";
            return false;
        }
        _keepLoan(r[0]);
        assertEq(
            _refusal(r[1]),
            IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector,
            "in the loan's transaction the whale liquidity cannot leave"
        );
        _whaleLeaves(w, amount, fee);
        exercised_ = true;
    }

    function _whaleLeaves(Whale memory w, uint256 amount, uint24 fee) internal {
        (bool left, uint256 out0, uint256 out1,) = _burn(theBorrower, w.minted);
        assertTrue(left, "main: the whole whale liquidity leaves in the transaction after the loan");
        assertGe(_cap(true), _debt(true), "the common exit rule holds");
        assertEq(_availableBorrow(w.tick, true), 0, "the tick is past its own ceiling once the whale is gone");
        uint256 cost0 = w.in0 - out0;
        uint256 cost1 = w.in1 - out1;
        if (fee == 0) {
            assertLe(cost0, w.in0 / 1e9 + 4, "fee at 0: the whale leaves at no cost (token0)");
            assertLe(cost1, w.in1 / 1e9 + 4, "fee at 0: the whale leaves at no cost (token1)");
        } else {
            assertApproxEqAbs(cost0 * 1e6 / w.in0, fee, 1, "the whale pays the burn fee on its deposit (token0)");
            assertApproxEqAbs(cost1 * 1e6 / w.in1, fee, 1, "the whale pays the burn fee on its deposit (token1)");
        }
        console2.log("WHALE-TICK|tick ceiling before, borrowed on it", w.honest, amount);
        console2.log("WHALE-TICK|deposit0, cost0, burn fee in pips", w.in0, cost0, uint256(fee));
        _check("whale, tick ceiling");
    }

    function _whaleTickDefaultFee(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _whaleTick(s, 1000);
    }

    function _whaleTickZeroFee(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _whaleTick(s, 0);
    }

    function _whaleGlobal(Shape memory s, uint24 fee) internal returns (bool exercised_) {
        (bool ok, Whale memory w) = _whaleSetup(s, fee, false);
        if (!ok) return false;
        _borrowUpTo(true, w.cap * 12 / 10);
        if (_debt(true) <= w.cap) {
            why = "the whale could not borrow past the honest pool's global ceiling";
            return false;
        }
        (bool whole,,, bytes4 err) = _probeBurn(theBorrower, w.minted);
        if (whole) {
            assertGt(
                fee, 0, "the whale takes its whole liquidity back only when the burn fee it leaves covers its debt"
            );
        } else {
            assertEq(
                err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "held by borrowed <= borrowable"
            );
        }
        (uint256 best,) = _maxBurn(theBorrower);
        if (best != 0) {
            (ok,,,) = _burn(theBorrower, best);
            assertTrue(ok, "the part the rule allows leaves");
        }
        assertGe(_cap(true), _debt(true), "after the largest burn: borrowed <= borrowable");
        uint256 stuck = w.minted - best;
        if (!whole) assertGt(stuck, 0, "a part of the whale liquidity stays behind its debt");
        console2.log(
            "WHALE-GLOBAL|honest ceiling, debt, stuck share of the deposit (pips)",
            w.cap,
            _debt(true),
            stuck * 1e6 / w.minted
        );
        _check("whale, global ceiling");
        exercised_ = true;
    }

    function _whaleGlobalDefaultFee(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _whaleGlobal(s, 1000);
    }

    function _whaleGlobalZeroFee(Shape memory s) internal returns (bool exercised_) {
        exercised_ = _whaleGlobal(s, 0);
    }

    function _burnAfterDebtScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        actor = _newActor(true);
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        uint256 minted = actor.mint(uint128(basis0 / 10), uint128(basis1 / 10));
        (bool found, BorrowParams memory params) = _actorBorrow(true, _reserve(true) / 1000);
        if (!found) {
            why = "no tick admits the loan";
            return false;
        }
        try actor.borrowThenBurn(params, minted) {
            fail("a burn passed in the transaction that booked a debt");
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector,
                "no burn after a debt in the same transaction"
            );
        }
        assertEq(_lpOf(address(actor)), minted, "nothing was burned");
        try actor.borrow(params) { }
        catch {
            why = "the loan alone did not land";
            return false;
        }
        (uint128 out0,) = actor.burn(minted);
        assertGt(out0, 0, "the same burn passes in the next transaction");
        assertGe(_cap(true), _debt(true), "and leaves borrowed <= borrowable");
        _check("same transaction");
        exercised_ = true;
    }

    function _flashIsFreeAndAtomic(bool isToken0) internal {
        MockERC20Flex token = isToken0 ? token0 : token1;
        uint256 held = token.balanceOf(address(pair));
        assertEq(_p().maxFlashLoan(address(token)), held, "the whole balance can be flashed");
        assertEq(_p().flashFee(address(token), held), 0, "the flash fee is zero on the whole balance");
        assertEq(_p().flashFee(address(token), 1), 0, "the flash fee is zero on one wei");
        poor.flash(isToken0, held, FlashMode.IDLE, "");
        assertEq(token.balanceOf(address(pair)), held, "a repaid flash leaves the pool's balance as it was");
        assertEq(token.balanceOf(address(poor)), 0, "the borrower paid no fee");
        _assertAFlashOfTheWholeBalanceCostsNothing(token, isToken0, held);
        try poor.flash(isToken0, held, FlashMode.SINK, abi.encode(uint256(1))) {
            fail("a flash repaid one wei short landed");
        } catch { }
        try poor.flash(isToken0, held, FlashMode.PUSH, "") {
            fail("a flash repaid by a plain transfer landed");
        } catch { }
        assertEq(token.balanceOf(address(pair)), held, "a flash that is not repaid moves nothing");
        assertEq(_p().maxFlashLoan(address(token)), held, "and leaves no trace");
        _check("flash, repaid or reverted");
    }

    function _assertAFlashOfTheWholeBalanceCostsNothing(MockERC20Flex token, bool isToken0, uint256 held) internal {
        uint256 funds = token.balanceOf(address(actor));
        uint256 callbacks = actor.callbacks();
        assertGt(funds, 0, "this borrower holds tokens the pair may pull: it could pay a fee");
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.FlashLoan(address(actor), address(token), held, 0);
        actor.flash(isToken0, held, FlashMode.IDLE, "");
        assertEq(actor.callbacks(), callbacks + 1, "the pair called its borrower back once");
        assertEq(actor.feesAsked(), 0, "and asked it for a fee of exactly 0");
        assertEq(token.balanceOf(address(actor)), funds, "a flash of the pair's whole balance costs exactly 0");
        assertEq(token.balanceOf(address(pair)), held, "and brings the pool exactly 0");
    }

    function _routerFlashEqualsDirect() internal {
        uint256 held = token0.balanceOf(address(pair));
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(pair), address(token0), held, bytes(""), new bytes[](0));
        vm.prank(theBorrower);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH))), inputs);
        assertEq(token0.balanceOf(address(pair)), held, "a flash by the Router leaves the pool's balance as it was");
        assertEq(token0.balanceOf(address(router)), 0, "the Router keeps nothing");
        (uint256 after0, uint256 after1) = _p().previewMintBasis();
        assertEq(after0, basis0, "and the LP basis as it was (token0)");
        assertEq(after1, basis1, "and the LP basis as it was (token1)");
        _check("flash by the Router");
    }

    function _compose(uint8 mode, bool isToken0, uint256 amount, bytes memory args, string memory what)
        internal
        returns (bool landed_, bytes4 err_)
    {
        if (amount == 0) return (false, bytes4(0));
        uint256 snap = vm.snapshotState();
        uint256 held0 = token0.balanceOf(address(actor));
        uint256 held1 = token1.balanceOf(address(actor));
        (,, uint256 theLenderValue) = _p().getSupplyPosition(theLender, true);
        try actor.flash(isToken0, amount, mode, args) {
            landed_ = true;
        } catch (bytes memory reason) {
            (bytes4 outer, bytes4 inner,,) = this.decodeLentExitRefused(reason);
            err_ = outer == HumanSpecFlashActor.HumanSpecLentExitRefused.selector ? inner : outer;
        }
        if (landed_) {
            uint256 now0 = token0.balanceOf(address(actor));
            uint256 now1 = token1.balanceOf(address(actor));
            assertLe(now0, held0, string.concat(what, ": the borrower ends with no more token0"));
            assertLe(now1, held1, string.concat(what, ": the borrower ends with no more token1"));
            (,, uint256 theLenderNow) = _p().getSupplyPosition(theLender, true);
            assertGe(theLenderNow, theLenderValue, string.concat(what, ": the lender's claim did not fall"));
            assertEq(
                _p().maxFlashLoan(address(token0)),
                token0.balanceOf(address(pair)),
                string.concat(what, ": no flash is left outstanding")
            );
            _check(what);
            console2.log(string.concat("FLASH|", what, "|borrower lost token0, token1"), held0 - now0, held1 - now1);
        }
        vm.revertToStateAndDelete(snap);
    }

    function _flashScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _setLendFactor(true, 100_000);
        _lend(theLender, true, _reserve(true) / 100);
        actor = _newActor(true);
        poor = _newActor(false);
        _flashIsFreeAndAtomic(true);
        _flashIsFreeAndAtomic(false);
        _routerFlashEqualsDirect();
        (uint256 landed, bool lendLeft) = _flashRoundTrips();
        (bool found, BorrowParams memory params) = _actorBorrow(true, _reserve(true) / 1000);
        if (found) {
            (bool repaid,) = _compose(
                FlashMode.BORROW_REPAY, false, _reserve(false) / 10, abi.encode(params), "flash, borrow then repay"
            );
            if (repaid) ++landed;
            _flashFundedExitsAreRefused(params, repaid && lendLeft);
        }
        console2.log("FLASH|compositions that landed", landed);
        exercised_ = landed >= 3;
        if (!exercised_) why = "fewer than three compositions landed";
    }

    function _flashFundedExitsAreRefused(BorrowParams memory params, bool lendReachesItsExit) internal {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        (bool left, bytes4 err) = _compose(
            FlashMode.MINT_BORROW_BURN,
            true,
            basis0 / 2,
            abi.encode(uint128(basis0 / 2), uint128(basis1 / 2), params),
            "flash, mint then borrow then burn"
        );
        assertFalse(left, "a flash-funded mint cannot leave after it sized a loan");
        assertEq(err, IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector, "refused by the burn after a debt");
        if (!lendReachesItsExit) return;
        uint256 lendable = FixedPointMathLib.min(_p().maxFlashLoan(address(token0)), _p().getMaxLendAssets(true));
        (left, err) = _compose(
            FlashMode.LEND_BORROW_UNLEND,
            true,
            lendable,
            abi.encode(uint128(lendable), params, params),
            "flash, lend then borrow then unlend"
        );
        assertFalse(left, "a flash-funded lend cannot leave after it sized a loan");
        assertEq(err, IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector, "refused by the lent exit after a debt");
    }

    function _flashRoundTrips() internal returns (uint256 landed_, bool lendLeft_) {
        (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
        (bool ok,) = _compose(
            FlashMode.MINT_BURN,
            true,
            basis0 / 10,
            abi.encode(uint128(basis0 / 10), uint128(basis1 / 10)),
            "flash, mint then burn"
        );
        if (ok) ++landed_;
        uint256 lendable = FixedPointMathLib.min(_p().maxFlashLoan(address(token0)), _p().getMaxLendAssets(true));
        (lendLeft_,) = _compose(
            FlashMode.LEND_UNLEND, true, lendable, abi.encode(true, uint128(lendable)), "flash, lend then unlend"
        );
        if (lendLeft_) ++landed_;
        uint256 swapped = _reserve(false) / 100;
        (ok,) =
            _compose(FlashMode.SWAP_BACK, false, swapped, abi.encode(true, uint128(swapped)), "flash, swap and back");
        if (ok) ++landed_;
        int24 tick = _orderTick(true, 5);
        uint256 size = 100 * _minAmount(true);
        (ok,) = _compose(
            FlashMode.ORDER,
            true,
            size,
            abi.encode(true, tick, uint128(size), false),
            "flash, order placed then cancelled"
        );
        if (ok) ++landed_;
        uint256 lentSize = FixedPointMathLib.min(size, _availableLentOrder(tick, true) / 2);
        if (lentSize >= _minAmount(true)) {
            (ok,) = _compose(
                FlashMode.ORDER,
                true,
                lentSize,
                abi.encode(true, tick, uint128(lentSize), true),
                "flash, lent order placed then cancelled"
            );
            if (ok) ++landed_;
        }
    }

    function decodeLentExitRefused(bytes calldata reason)
        external
        pure
        returns (bytes4 outer_, bytes4 inner_, uint256 loaned_, uint256 quotedShares_)
    {
        if (reason.length < 4) return (bytes4(0), bytes4(0), 0, 0);
        outer_ = bytes4(reason[:4]);
        if (outer_ != HumanSpecFlashActor.HumanSpecLentExitRefused.selector || reason.length != 100) {
            return (outer_, bytes4(0), 0, 0);
        }
        (inner_, loaned_, quotedShares_) = abi.decode(reason[4:], (bytes4, uint256, uint256));
    }

    function _flashLendSetup(Shape memory s) internal returns (bool ok_, FlashLend memory f_) {
        _openSeasoned(s);
        factory.setMaxBorrowPerTickAndRange(20_000, 5250, _pairList());
        _setLendFactor(true, 100_000);
        actor = _newActor(false);
        token1.mint(address(actor), 1e12 * _unit(false));
        bool found;
        (found, f_.tick) = _boundTick();
        if (!found) {
            why = "no tick is bound by its own ceiling";
            return (false, f_);
        }
        f_.honest = _availableBorrow(f_.tick, true);
        f_.flashed = FixedPointMathLib.min(_p().maxFlashLoan(address(token0)) / 2, _p().getMaxLendAssets(true));
        if (f_.flashed == 0 || f_.honest == 0) {
            why = "nothing to flash or to lend";
            return (false, f_);
        }
        f_.args = abi.encode(
            uint128(f_.flashed), _actorLoan(true, f_.honest, f_.tick), _actorLoan(true, f_.honest * 5 / 4, f_.tick)
        );
        ok_ = true;
    }

    function _flashFundedLendScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, FlashLend memory f) = _flashLendSetup(s);
        if (!ok) return false;
        Levels memory before = _levels(f.tick);
        uint256 borrowed = _borrowed(true);
        uint256 lent = _lent(true);
        try actor.flash(true, f.flashed, FlashMode.LEND_BORROW_UNLEND, f.args) {
            fail("a flash-funded lend sized a loan and left in the same transaction");
        } catch (bytes memory reason) {
            if (!_refusedAtTheExit(f, reason)) return false;
        }
        Levels memory left = _levels(f.tick);
        assertEq(left.onTick, before.onTick, "after the refused attempt the tick admits what it admitted");
        assertEq(left.inRange, before.inRange, "and so does its group of ticks");
        assertEq(left.cap, before.cap, "the borrowable is what it was");
        assertEq(_borrowed(true), borrowed, "nothing more is borrowed");
        assertEq(_lent(true), lent, "nothing stays lent");
        assertEq(actor.borrowed(), 0, "the borrower holds no loan");
        assertEq(token0.balanceOf(address(actor)), 0, "and no token0");
        _check("flash-funded lend refused its exit");
        exercised_ = true;
    }

    function _refusedAtTheExit(FlashLend memory f, bytes memory reason) internal returns (bool reached_) {
        (bytes4 outer, bytes4 inner, uint256 loaned, uint256 quotedShares) = this.decodeLentExitRefused(reason);
        if (outer != HumanSpecFlashActor.HumanSpecLentExitRefused.selector) {
            why = string.concat(
                "the lend or the loan did not land inside the flash, selector ", vm.toString(uint256(uint32(outer)))
            );
            return false;
        }
        assertEq(
            inner,
            IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector,
            "the flash-funded lend is refused its exit in the transaction that borrowed against it"
        );
        assertEq(quotedShares, 0, "inside that transaction its largest exit reads 0");
        assertGt(
            loaned, f.honest, "inside that transaction the loan was larger than the tick admitted without the lend"
        );
        console2.log(
            "FLASH-LEND|tick ceiling before, loan sized inside the refused transaction, flashed",
            f.honest,
            loaned,
            f.flashed
        );
        reached_ = true;
    }

    function _ownCapitalLendScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, FlashLend memory f) = _flashLendSetup(s);
        if (!ok) return false;
        token0.mint(address(actor), f.flashed);
        try actor.lendThenBorrow(f.args) { }
        catch {
            why = "the lend or the loan did not land";
            return false;
        }
        uint256 loaned = actor.borrowed();
        assertGt(loaned, f.honest, "main: the loan is larger than the tick admitted without the lend");
        uint128 shares = actor.lentShares();
        if (_p().getMaxUnlendShares(address(actor), true) != shares) {
            why = "the lend cannot leave whole in the next transaction";
            return false;
        }
        actor.unlendShares(true, shares);
        assertApproxEqAbs(
            token0.balanceOf(address(actor)),
            f.flashed + loaned,
            2,
            "main: in the next transaction the lender has its capital back, and keeps the loan"
        );
        assertGe(_cap(true), _debt(true), "the common exit rule holds");
        assertEq(_availableBorrow(f.tick, true), 0, "main: the tick is past its own ceiling once the lend is gone");
        console2.log(
            "TWO-TX-LEND|tick ceiling before, borrowed on it, own capital lent for one transaction",
            f.honest,
            loaned,
            f.flashed
        );
        _check("lend of own capital, out in the next transaction");
        exercised_ = true;
    }

    function _queueState(Shape memory s) internal returns (bool ok_, uint256 x_) {
        _openSeasoned(s);
        _fund(felix);
        _fund(hugo);
        _fund(dina);
        _setLendFactor(true, 60_000);
        uint256 reserve = _reserve(true);
        x_ = reserve / 200;
        if (_lend(theLender, true, x_) == 0 || _lend(felix, true, x_) == 0) {
            why = "the two simple lends did not land";
            return (false, 0);
        }
        if (!_placeOneLent(bob, x_) || bobOrders.length != 1) {
            why = "one lent order of the same size could not be placed";
            return (false, 0);
        }
        (uint256 basis0,) = _p().previewMintBasis();
        (uint256 minted,,) = _mintShare(dina, x_, basis0);
        if (minted == 0 || _lend(hugo, true, 2 * reserve) == 0) {
            why = "the second LP or the large lender did not land";
            return (false, 0);
        }
        _borrowUpTo(true, reserve * 13 / 10);
        (,, uint256 hugoValue) = _p().getSupplyPosition(hugo, true);
        uint256 hugoRoom = _p().getMaxUnlendAssets(hugo, true);
        if (hugoRoom >= hugoValue || hugoRoom <= x_ / 4) {
            why = "the debt could not be laid past the reserve bucket";
            return (false, 0);
        }
        (bool left,) = _unlendAssets(hugo, true, hugoRoom - x_ / 4);
        uint256 room = _p().getMaxUnlendAssets(theLender, true);
        if (!left || room == 0 || room >= x_) {
            why = "the exit margin could not be made small against the positions";
            return (false, 0);
        }
        _check("first come, margin laid");
        console2.log("FCFS|position size, tokens the margin lets a lender take", x_, room);
        ok_ = true;
    }

    function _firstComeScenario(Shape memory s) internal returns (bool exercised_) {
        (bool ok, uint256 x) = _queueState(s);
        if (!ok) return false;
        _lendersCompete(x);
        _lenderAndOrderCompete(x);
        _lenderAndLpCompete(x);
        exercised_ = true;
    }

    function _lenderThenLender(address first, address second, uint256 x) internal returns (uint256 out_) {
        (,, uint256 secondValue) = _p().getSupplyPosition(second, true);
        uint256 room = _p().getMaxUnlendAssets(first, true);
        uint256 wanted = _p().getMaxUnlendAssets(second, true);
        uint256 before = token0.balanceOf(first);
        (bool ok,) = _unlendAssets(first, true, room);
        assertTrue(ok, "lend / lend: the first lender leaves with what the margin allows");
        out_ = token0.balanceOf(first) - before;
        assertEq(out_, room, "lend / lend: paid in tokens");
        _check("first come, first lender out");
        (bool late, bytes4 err) = _unlendAssets(second, true, wanted);
        assertFalse(late, "lend / lend: the second lender finds the margin taken");
        assertTrue(_isExitRefusal(err), "lend / lend: by the common rule");
        uint256 left = _p().getMaxUnlendAssets(second, true);
        assertLt(left * 1000, room + 1000, "lend / lend: nothing is kept aside for the second");
        out_ += left;
        _check("first come, second lender held");
        assertGe(_repaySome(2 * x), 2 * x, "a borrower repays");
        (,, uint256 valueNow) = _p().getSupplyPosition(second, true);
        assertGe(valueNow, secondValue, "lend / lend: waiting cost the second nothing");
        before = token0.balanceOf(second);
        (ok,) = _unlendAssets(second, true, valueNow);
        assertTrue(ok, "lend / lend: once money is back the second leaves whole");
        assertEq(token0.balanceOf(second) - before, valueNow, "lend / lend: in tokens");
        _check("first come, second lender out after the repay");
    }

    function _lendersCompete(uint256 x) internal {
        uint256 snap = vm.snapshotState();
        uint256 theLenderFirst = _lenderThenLender(theLender, felix, x);
        vm.revertToState(snap);
        uint256 felixFirst = _lenderThenLender(felix, theLender, x);
        vm.revertToStateAndDelete(snap);
        assertApproxEqAbs(theLenderFirst, felixFirst, 4, "lend / lend: the same tokens leave whoever comes first");
        console2.log("FCFS|lend-lend|tokens out, one order then the other", theLenderFirst, felixFirst);
    }

    function _lenderThenOrder(uint256 id, uint256 orderValue, uint256 x) internal returns (uint256 out_) {
        out_ = _p().getMaxUnlendAssets(theLender, true);
        (bool ok,) = _unlendAssets(theLender, true, out_);
        assertTrue(ok, "lend / order: the lender who comes first leaves with what the margin allows");
        _check("first come, lender out before the order");
        (bool cash,, bytes4 err) = _cancel(bob, id, 0, true);
        assertFalse(cash, "lend / order: the order that comes second gets no tokens");
        assertTrue(_isExitRefusal(err), "lend / order: by the common rule");
        uint256 held = vm.snapshotState();
        (bool rehomed, uint256 paid,) = _cancel(bob, id, 0, false);
        assertTrue(rehomed, "lend / order: cancelled without the cash flag, it lands");
        assertEq(paid, 0, "lend / order: in shares, not in tokens");
        (,, uint256 shareValue) = _p().getSupplyPosition(bob, true);
        assertApproxEqAbs(shareValue, orderValue, 2, "lend / order: shares of the same value");
        _check("first come, order re-homed in shares");
        vm.revertToStateAndDelete(held);
        assertGe(_repaySome(2 * x), 2 * x, "a borrower repays");
        uint256 before = token0.balanceOf(bob);
        (cash,,) = _cancel(bob, id, 0, true);
        assertTrue(cash, "lend / order: once money is back the order leaves whole in tokens");
        assertGe(token0.balanceOf(bob) - before, orderValue, "lend / order: waiting cost it nothing");
        _check("first come, order out after the repay");
    }

    function _orderThenLender(uint256 id, uint256 room, uint256 x) internal returns (bool reached_, uint256 out_) {
        (,, uint256 theLenderValue) = _p().getSupplyPosition(theLender, true);
        uint256 before = token0.balanceOf(bob);
        (bool cash, uint256 paid,) = _cancel(bob, id, room, true);
        if (!cash) (cash, paid,) = _cancel(bob, id, room * 9 / 10, true);
        if (!cash) return (false, 0);
        assertEq(token0.balanceOf(bob) - before, paid, "lend / order: the order that comes first is paid in tokens");
        _check("first come, order tranche out before the lender");
        (bool late, bytes4 err) = _unlendAssets(theLender, true, room);
        assertFalse(late, "lend / order: the lender who comes second finds the margin taken");
        assertTrue(_isExitRefusal(err), "lend / order: by the common rule");
        out_ = paid + _p().getMaxUnlendAssets(theLender, true);
        assertGe(_repaySome(2 * x), 2 * x, "a borrower repays");
        (,, uint256 valueNow) = _p().getSupplyPosition(theLender, true);
        assertGe(valueNow, theLenderValue, "lend / order: waiting cost the lender nothing");
        (bool ok,) = _unlendAssets(theLender, true, valueNow);
        assertTrue(ok, "lend / order: once money is back the lender leaves whole");
        _check("first come, lender out after the repay");
        reached_ = true;
    }

    function _lenderAndOrderCompete(uint256 x) internal {
        uint256 id = bobOrders[0];
        uint256 orderValue = _p().getOrderValue(id).value;
        uint256 room = _p().getMaxUnlendAssets(theLender, true);
        uint256 snap = vm.snapshotState();
        uint256 lenderFirst = _lenderThenOrder(id, orderValue, x);
        vm.revertToState(snap);
        (bool reached, uint256 orderFirst) = _orderThenLender(id, room, x);
        vm.revertToStateAndDelete(snap);
        if (!reached) {
            console2.log("FCFS|lend-order|not reached: the order could not take the margin as a tranche");
            return;
        }
        assertApproxEqAbs(
            lenderFirst, orderFirst, room / 1e6 + 4, "lend / order: the same tokens leave whoever comes first"
        );
        console2.log("FCFS|lend-order|tokens out, lender first then order first", lenderFirst, orderFirst);
    }

    function _lenderThenLp(uint256 room, uint256 dinaLp, uint256 x, uint24 fee) internal returns (uint256 out_) {
        (bool ok,) = _unlendAssets(theLender, true, room);
        assertTrue(ok, "lend / LP: the lender who comes first leaves with what the margin allows");
        _check("first come, lender out before the LP");
        (bool whole,,, bytes4 err) = _probeBurn(dina, dinaLp);
        assertFalse(whole, "lend / LP: the LP who comes second cannot withdraw");
        assertEq(err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "lend / LP: by the common rule");
        (uint256 best,) = _maxBurn(dina);
        uint256 crumbs;
        if (best != 0) (, crumbs,,) = _probeBurn(dina, best);
        assertLt(crumbs * 1000, room + 1000, "lend / LP: nothing is kept aside for the LP");
        out_ = room + crumbs;
        assertGe(_repaySome(2 * x), 2 * x, "a borrower repays");
        (bool left, uint256 out0,,) = _burn(dina, dinaLp);
        assertTrue(left, "lend / LP: once money is back the LP withdraws everything");
        assertApproxEqRel(out0 * 1e6, x * (1e6 - fee), 1e12, "lend / LP: its deposit less the burn fee");
        _check("first come, LP out after the repay");
    }

    function _lpThenLender(uint256 room, uint256 x) internal returns (uint256 out_, uint256 out1_, bool roomLeft_) {
        (,, uint256 theLenderValue) = _p().getSupplyPosition(theLender, true);
        (uint256 best,) = _maxBurn(dina);
        assertGt(best, 0, "lend / LP: the LP who comes first withdraws what the margin allows");
        bool ok;
        (ok, out_, out1_,) = _burn(dina, best);
        assertTrue(ok, "lend / LP: the largest burn lands");
        roomLeft_ = _p().getMaxLendAssets(true) != 0;
        _check("first come, LP out before the lender");
        (bool late, bytes4 err) = _unlendAssets(theLender, true, room);
        assertFalse(late, "lend / LP: the lender who comes second finds the margin taken");
        assertTrue(_isExitRefusal(err), "lend / LP: by the common rule");
        uint256 left = _p().getMaxUnlendAssets(theLender, true);
        assertLt(left * 1000, room + 1000, "lend / LP: nothing is kept aside for the lender");
        out_ += left;
        assertGe(_repaySome(2 * x), 2 * x, "a borrower repays");
        (,, uint256 valueNow) = _p().getSupplyPosition(theLender, true);
        assertGe(valueNow, theLenderValue, "lend / LP: waiting cost the lender nothing");
        (ok,) = _unlendAssets(theLender, true, valueNow);
        assertTrue(ok, "lend / LP: once money is back the lender leaves whole");
        _check("first come, lender out after the LP and the repay");
    }

    function _lenderAndLpCompete(uint256 x) internal {
        uint256 dinaLp = _lpOf(dina);
        uint256 room = _p().getMaxUnlendAssets(theLender, true);
        (,, uint24 fee) = _p().getFeesPips();
        (bool whole,,, bytes4 err) = _probeBurn(dina, dinaLp);
        if (whole) {
            console2.log("FCFS|lend-lp|not reached: the LP is not held by the margin");
            return;
        }
        assertEq(err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "lend / LP: one rule for both");
        uint256 snap = vm.snapshotState();
        uint256 lenderFirst = _lenderThenLp(room, dinaLp, x, fee);
        vm.revertToState(snap);
        (uint256 lpFirst, uint256 lpFirst1, bool roomLeft) = _lpThenLender(room, x);
        vm.revertToStateAndDelete(snap);
        uint256 reserveLeg = lpFirst * _p().getBorrowLimitBps();
        uint256 lendLeg = lenderFirst * _p().getLendBorrowBps();
        if (roomLeft) {
            assertApproxEqRel(
                reserveLeg, lendLeg, 1e16, "lend / LP: a reserve token uses its ratio of margin, a lent token its own"
            );
            if (_p().getBorrowLimitBps() + 200 < _p().getLendBorrowBps()) {
                assertGt(
                    lpFirst, lenderFirst, "lend / LP: reserve ratio under lend ratio, the LP takes out more token0"
                );
            }
            if (_p().getBorrowLimitBps() > _p().getLendBorrowBps() + 200) {
                assertLt(
                    lpFirst, lenderFirst, "lend / LP: reserve ratio above lend ratio, the LP takes out less token0"
                );
            }
        } else {
            assertLe(
                reserveLeg,
                lendLeg + lendLeg / 100,
                "lend / LP: past the lend ceiling a reserve token leaving never costs less margin than its ratio"
            );
        }
        console2.log(
            "FCFS|lend-lp|token0 out lender first, token0 out LP first, token1 the LP also took",
            lenderFirst,
            lpFirst,
            lpFirst1
        );
    }

    function _flagOf(uint8 kind) internal pure returns (uint64 flag_) {
        if (kind == EXIT_BURN) return PairConstants.PAUSE_BURN;
        if (kind == EXIT_UNLEND_ASSETS || kind == EXIT_SUPPLY_TOKEN) return PairConstants.PAUSE_UNLEND_ASSETS;
        if (kind == EXIT_UNLEND_SHARES) return PairConstants.PAUSE_UNLEND_SHARES;
        if (kind == EXIT_CANCEL) return PairConstants.PAUSE_CANCEL_ORDER;
        if (kind == EXIT_COLLECT) return PairConstants.PAUSE_COLLECT_ORDER;
        if (kind == EXIT_CLOSE_LIQUIDITY) return PairConstants.PAUSE_CLOSE_LIQUIDITY;
        if (kind == EXIT_REPAY) return PairConstants.PAUSE_REPAY;
        flag_ = PairConstants.PAUSE_UNLEND_COLLATERAL;
    }

    function _exitName(uint8 kind) internal pure returns (string memory name_) {
        if (kind == EXIT_BURN) return "burn";
        if (kind == EXIT_UNLEND_ASSETS) return "unlend by assets";
        if (kind == EXIT_UNLEND_SHARES) return "unlend by shares";
        if (kind == EXIT_SUPPLY_TOKEN) return "withdraw by the supply token";
        if (kind == EXIT_CANCEL) return "cancel an order";
        if (kind == EXIT_COLLECT) return "collect a filled order";
        if (kind == EXIT_CLOSE_LIQUIDITY) return "close a liquidity order";
        if (kind == EXIT_REPAY) return "repay";
        name_ = "unlend a collateral";
    }

    function _buildExit(uint8 kind) internal returns (bool built_) {
        uint256 unit = _unit(true);
        if (kind == EXIT_BURN) return _lpOf(lp) != 0;
        if (kind == EXIT_UNLEND_ASSETS || kind == EXIT_UNLEND_SHARES || kind == EXIT_SUPPLY_TOKEN) {
            _setLendFactor(true, 30_000);
            return _lend(theLender, true, _reserve(true) / 100) != 0;
        }
        if (kind == EXIT_CANCEL || kind == EXIT_COLLECT) {
            exitTicks[kind] = _orderTick(true, kind == EXIT_CANCEL ? 6 : 2);
            (uint256 escrowed,) = _placeAt(bob, true, 1000 * unit, exitTicks[kind], false);
            if (escrowed == 0) return false;
            exitOrders[kind] = bobOrders[bobOrders.length - 1];
            if (kind == EXIT_CANCEL) return true;
            if (!_fillWall(true, exitTicks[kind], uint128(5000 * _unit(false)))) return false;
            return _p().getOrderValue(exitOrders[kind]).fixedOutput != 0;
        }
        if (kind == EXIT_CLOSE_LIQUIDITY) {
            exitTicks[kind] = _orderTick(true, 9);
            vm.startPrank(carol);
            try pair.placeLiquidity(exitTicks[kind], uint128(1000 * unit), 0, 0, address(0)) returns (
                uint128 shares, uint128, uint128
            ) {
                built_ = shares != 0;
            } catch { }
            vm.stopPrank();
            return built_;
        }
        if (kind == EXIT_REPAY) {
            (built_, exitLoan) = _borrowExact(theBorrower, true, _reserve(true) / 1000);
            return built_;
        }
        _setLendFactor(true, 30_000);
        if (!_carolBorrows(false, _reserve(false) / 1000)) return false;
        (built_,) = _toggleCollateral(carol, carolLoan, true);
    }

    function _exitActor(uint8 kind) internal view returns (address who_) {
        if (kind == EXIT_BURN) return lp;
        if (kind == EXIT_CANCEL || kind == EXIT_COLLECT) return bob;
        if (kind == EXIT_REPAY) return theBorrower;
        if (kind == EXIT_CLOSE_LIQUIDITY || kind == EXIT_UNLEND_COLLATERAL) return carol;
        who_ = theLender;
    }

    function _exitCall(uint8 kind) internal view returns (address target_, bytes memory data_) {
        target_ = address(pair);
        if (kind == EXIT_BURN) return (target_, abi.encodeCall(IUniPoolPairCore.burn, (_lpOf(lp) / 10, lp)));
        if (kind == EXIT_CANCEL) return (target_, _cancelCall(exitOrders[kind], true));
        if (kind == EXIT_COLLECT) {
            bytes memory batch = OrderBook.batchOf(address(pair), exitOrders[kind]);
            return (target_, abi.encodeCall(IUniPoolPairCore.collectOrder, (exitOrders[kind], address(0), batch)));
        }
        if (kind == EXIT_CLOSE_LIQUIDITY) {
            return (target_, abi.encodeCall(IUniPoolPairCore.closeLiquidity, (exitTicks[kind], 1e18, address(0))));
        }
        if (kind == EXIT_REPAY) return (target_, _repayCall(exitLoan, false));
        if (kind == EXIT_UNLEND_COLLATERAL) {
            bytes memory batch = LoanBook.batchOf(address(pair), carolLoan);
            return (target_, abi.encodeCall(IUniPoolPairCore.unlendCollateral, (carolLoan, batch)));
        }
        (, uint128 shares, uint256 value) = _p().getSupplyPosition(theLender, true);
        if (kind == EXIT_UNLEND_ASSETS) {
            return (target_, abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, uint128(value / 2), address(0))));
        }
        if (kind == EXIT_UNLEND_SHARES) {
            return (target_, abi.encodeCall(IUniPoolPairCore.unlendShares, (true, shares / 2, address(0))));
        }
        (target_,) = _p().getSupplyTokens();
        data_ = abi.encodeCall(IERC4626.withdraw, (value / 2, theLender, theLender));
    }

    function _exitRaw(uint8 kind) internal returns (bool returned_, bytes memory data_) {
        (address target, bytes memory payload) = _exitCall(kind);
        vm.prank(_exitActor(kind));
        (returned_, data_) = target.call(payload);
        if (!returned_) return (false, data_);
        if (kind == EXIT_CANCEL || kind == EXIT_COLLECT) OrderBook.keepReturned(address(pair), payload, data_);
        if (kind == EXIT_REPAY) {
            (,, bytes memory kept) = abi.decode(data_, (bool, uint256, bytes));
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
        }
        if (kind == EXIT_UNLEND_COLLATERAL) LoanBook.keep(LoanBook.BOOK, address(pair), abi.decode(data_, (bytes)));
    }

    function _exitResult(uint8 kind) internal returns (ExitResult memory r_) {
        address who = _exitActor(kind);
        uint256 held0 = token0.balanceOf(who);
        uint256 held1 = token1.balanceOf(who);
        bool returned;
        (returned, r_.data) = _exitRaw(kind);
        r_.refused = !returned;
        (r_.actor0, r_.actor1) = (token0.balanceOf(who), token1.balanceOf(who));
        (r_.pool0, r_.pool1) = (token0.balanceOf(address(pair)), token1.balanceOf(address(pair)));
        (r_.lent0, r_.borrowed0, r_.borrowed1) = (_lent(true), _borrowed(true), _borrowed(false));
        if (!returned) return r_;
        if (kind == EXIT_COLLECT) r_.ok = r_.actor1 > held1;
        else if (kind == EXIT_CLOSE_LIQUIDITY) r_.ok = r_.actor0 + r_.actor1 > held0 + held1;
        else if (kind == EXIT_REPAY) (r_.ok,,) = abi.decode(r_.data, (bool, uint256, bytes));
        else r_.ok = true;
    }

    function _exit(uint8 kind) internal returns (bool ok_, bytes4 err_) {
        ExitResult memory r = _exitResult(kind);
        ok_ = r.ok;
        if (r.refused) err_ = bytes4(r.data);
    }

    function _assertSameResult(ExitResult memory a, ExitResult memory b, string memory what) internal pure {
        assertEq(b.ok, a.ok, string.concat(what, ": it passes exactly when it does with no pause"));
        assertEq(b.refused, a.refused, string.concat(what, ": it is refused exactly when it is with no pause"));
        assertEq(b.data, a.data, string.concat(what, ": it returns what it returns with no pause"));
        assertEq(b.actor0, a.actor0, string.concat(what, ": the same token0 for its owner"));
        assertEq(b.actor1, a.actor1, string.concat(what, ": the same token1 for its owner"));
        assertEq(b.pool0, a.pool0, string.concat(what, ": the same token0 left in the pool"));
        assertEq(b.pool1, a.pool1, string.concat(what, ": the same token1 left in the pool"));
        assertEq(b.lent0, a.lent0, string.concat(what, ": the same lent total"));
        assertEq(b.borrowed0, a.borrowed0, string.concat(what, ": the same token0 borrowed"));
        assertEq(b.borrowed1, a.borrowed1, string.concat(what, ": the same token1 borrowed"));
    }

    function _exitsWithNoPause(bool[9] memory built) internal returns (ExitResult[9] memory free_) {
        for (uint8 kind; kind < EXITS; ++kind) {
            if (!built[kind]) continue;
            uint256 snap = vm.snapshotState();
            free_[kind] = _exitResult(kind);
            _check(string.concat("no pause, ", _exitName(kind)));
            vm.revertToStateAndDelete(snap);
        }
    }

    function _entries() internal returns (Entries memory e_) {
        uint256 snap = vm.snapshotState();
        (e_.minted,,) = _mintShare(dina, 1, 100);
        e_.lent = _lend(theLender, true, 10 * _minAmount(true));
        uint256 held = token1.balanceOf(arb);
        e_.swapped = _otherSwap(uint128(_reserve(true) / 1000), false);
        e_.swapOut = token1.balanceOf(arb) - held;
        _check("mint, lend and swap");
        vm.revertToStateAndDelete(snap);
    }

    function _assertEntriesUntouched(Entries memory free, string memory paused) internal returns (uint256 open_) {
        Entries memory e = _entries();
        assertEq(e.minted, free.minted, string.concat(paused, " paused: a mint gives the LP it gives with no pause"));
        assertEq(e.lent, free.lent, string.concat(paused, " paused: a lend books what it books with no pause"));
        assertEq(e.swapped, free.swapped, string.concat(paused, " paused: a swap passes as with no pause"));
        assertEq(e.swapOut, free.swapOut, string.concat(paused, " paused: a swap pays what it pays with no pause"));
        open_ = (e.minted != 0 ? 1 : 0) + (e.lent != 0 ? 1 : 0) + (e.swapped ? 1 : 0);
    }

    function _assertOnlyItsOwnDoorIsClosed(uint8 kind, bool[9] memory built, ExitResult[9] memory free)
        internal
        returns (uint256 open_)
    {
        uint64 flag = _flagOf(kind);
        bytes memory refusal = abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag);
        for (uint8 other; other < EXITS; ++other) {
            if (!built[other]) continue;
            string memory what = string.concat(_exitName(kind), " paused, ", _exitName(other));
            uint256 snap = vm.snapshotState();
            ExitResult memory r = _exitResult(other);
            if (_flagOf(other) == flag) {
                assertTrue(r.refused, string.concat(what, ": refused"));
                assertEq(r.data, refusal, string.concat(what, ": by the pause of this action, named in the error"));
            } else {
                _assertSameResult(free[other], r, what);
                _check(what);
                if (r.ok) ++open_;
            }
            vm.revertToStateAndDelete(snap);
        }
    }

    function _ownPauseScenario(Shape memory s, uint8 kind) internal returns (bool exercised_, uint256 open_) {
        _openSeasoned(s);
        _fund(dina);
        bool[9] memory built;
        for (uint8 each; each < EXITS; ++each) {
            built[each] = _buildExit(each);
        }
        if (!built[kind]) {
            why = "the position could not be built";
            return (false, 0);
        }
        ExitResult[9] memory free = _exitsWithNoPause(built);
        if (!free[kind].ok) {
            why = "the action does not pass before the pause";
            return (false, 0);
        }
        Entries memory entries = _entries();
        _pause(_flagOf(kind));
        assertEq(_p().getPausedMask(), _flagOf(kind), "the pause of this action is set, and no other");
        open_ = _assertOnlyItsOwnDoorIsClosed(kind, built, free);
        open_ += _assertEntriesUntouched(entries, _exitName(kind));
        _unpause(_flagOf(kind));
        assertEq(_p().getPausedMask(), 0, "the pause is lifted");
        _assertSameResult(free[kind], _exitResult(kind), string.concat(_exitName(kind), ", once its pause is lifted"));
        _check(string.concat("pause lifted, ", _exitName(kind)));
        exercised_ = true;
    }

    function _ownPauseCensus(uint8 kind) internal returns (uint256 reached_, uint256 open_) {
        string memory name = string.concat("own pause, ", _exitName(kind));
        for (uint256 i; i < CURVES + 6; ++i) {
            Shape memory s = _censusShape(name, i);
            why = "";
            uint256 snap = vm.snapshotState();
            (bool ok, uint256 open) = _ownPauseScenario(s, kind);
            string memory reason = ok ? "" : string.concat("|", why);
            vm.revertToStateAndDelete(snap);
            console2.log(
                string.concat(ok ? "EXERCISED|" : "SKIPPED|", name, "|", _shapeName(s), reason, "|others open"), open
            );
            if (ok) (reached_, open_) = (reached_ + 1, open_ + open);
        }
        console2.log(
            string.concat("CENSUS|", name, "|shapes reached, other actions open under the pause"), reached_, open_
        );
    }

    function _entryPauseScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        uint256 built;
        bool[9] memory has;
        for (uint8 kind; kind < EXITS; ++kind) {
            has[kind] = _buildExit(kind);
            if (has[kind]) ++built;
        }
        _pause(PairConstants.PAUSE_ENTRY);
        _assertEntriesAreClosed();
        for (uint8 kind; kind < EXITS; ++kind) {
            if (!has[kind]) continue;
            (bool ok,) = _exit(kind);
            assertTrue(ok, string.concat("entries paused: still open, ", _exitName(kind)));
            _check(string.concat("entries paused, ", _exitName(kind)));
        }
        _unpause(PairConstants.PAUSE_ENTRY);
        assertEq(_p().getPausedMask(), 0, "the pause is lifted");
        assertGt(_lend(theLender, true, 10 * _minAmount(true)), 0, "entries reopen at once");
        console2.log("PAUSE|kinds of exit built", built);
        exercised_ = built >= 6;
        if (!exercised_) why = "fewer than six kinds of exit could be built";
    }

    function _pausedBorrowerScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        (bool ok, LoanId id) = _borrowExact(theBorrower, true, _reserve(true) / 1000);
        if (!ok) {
            why = "no tick admits the loan";
            return false;
        }
        _pause(PairConstants.PAUSE_REPAY | PairConstants.PAUSE_MOVE_LOAN_UP);
        (bool repaid,, bytes4 err) = _repayLoan(theBorrower, id);
        assertFalse(repaid, "main: the repay is closed by its pause");
        assertEq(err, IUniPoolPairCore.UniPoolPairPaused.selector, "by the pause and nothing else");
        if (!_otherSwap(uint128(_reserve(false) / 4), true)) {
            why = "the swap that moves the price did not land";
            return false;
        }
        _nextBlock(1 hours);
        pair.liquidate();
        if (_p().getIsLoanActive(id)) {
            why = "the price did not reach the loan";
            return false;
        }
        assertEq(
            _p().getPausedMask() & PairConstants.PAUSE_REPAY, PairConstants.PAUSE_REPAY, "the repay was still paused"
        );
        _check("borrower liquidated under a repay pause");
        exercised_ = true;
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _assertEntriesAreClosed() internal {
        uint128 some = uint128(10 * _minAmount(true));
        int24 tick = _orderTick(true, 12);
        vm.startPrank(dina);
        _expectPaused(PairConstants.PAUSE_MINT);
        pair.mint(some, some, dina, "");
        _expectPaused(PairConstants.PAUSE_LEND_ASSETS);
        pair.lendAssets(true, some, dina);
        _expectPaused(PairConstants.PAUSE_PLACE_ORDER);
        pair.placeOrder(true, tick, some, false, dina);
        _expectPaused(PairConstants.PAUSE_SWAP);
        pair.swap(SwapParams({ amountIn: some, amountOut: 0, isToken0Out: false, to: dina, callBackData: "" }));
        _expectPaused(PairConstants.PAUSE_BORROW);
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({ amountOut: some, liquidationTick: 0, maxCollateralIn: type(uint128).max }),
                owner: dina,
                to: dina,
                callbackData: ""
            })
        );
        _expectPaused(PairConstants.PAUSE_FLASH_LOAN);
        pair.flashLoan(address(token0), some, "");
        vm.stopPrank();
        assertEq(_p().maxFlashLoan(address(token0)), 0, "a paused flash announces nothing to lend");
    }

    function _oneDoorScenario(Shape memory s) internal returns (bool exercised_) {
        _openSeasoned(s);
        _fund(dina);
        address pauser = address(0x9A05E);
        address unpauser = address(0x7A05E);
        factory.grantRole(factory.PAUSER_ROLE(), pauser);
        factory.grantRole(factory.UNPAUSER_ROLE(), unpauser);
        vm.prank(stranger);
        vm.expectRevert();
        factory.pause(PairConstants.PAUSE_SWAP, _pairList());
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setPaused(PairConstants.PAUSE_SWAP, true);
        vm.prank(pauser);
        factory.pause(PairConstants.PAUSE_SWAP, _pairList());
        assertEq(_p().getPausedMask(), PairConstants.PAUSE_SWAP, "one door is closed, and only that one");
        assertFalse(_otherSwap(uint128(_reserve(true) / 1000), false), "the swap is refused at once");
        assertGt(_lend(theLender, true, _reserve(true) / 1000), 0, "lending stays open");
        (uint256 minted,,) = _mintShare(dina, 1, 100);
        assertGt(minted, 0, "minting stays open");
        vm.prank(pauser);
        vm.expectRevert();
        factory.unpause(PairConstants.PAUSE_SWAP, _pairList());
        vm.prank(unpauser);
        vm.expectRevert();
        factory.pause(PairConstants.PAUSE_MINT, _pairList());
        vm.prank(unpauser);
        factory.unpause(PairConstants.PAUSE_SWAP, _pairList());
        assertEq(_p().getPausedMask(), 0, "the pause is lifted by the other role");
        assertTrue(_otherSwap(uint128(_reserve(true) / 1000), false), "the swap reopens at once");
        _check("one door paused");
        exercised_ = true;
    }

    function _customConfig(Shape memory s, bool custom) internal view returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
        (config_.curve.ann, config_.curve.gamma) = _matrixCurve(s.curve);
        if (!custom) return config_;
        config_.fees.lpSwapFeePips = 3000;
        config_.fees.protocolSwapFeePips = 500;
        config_.fees.burnFeePips = 2500;
        config_.fees.lpSwapOutFeePips = 9000;
        config_.fees.swapFeeGamma = 23e14;
        config_.fees.makerFeeLentPips = 100_000;
        config_.fees.makerFeeNonLentPips = 900_000;
        config_.fees.utilizationFeeMaxPips = 20_000;
        config_.fees.utilizationKinkBps = 11_000;
        config_.fees.protocolLoanFeePips = 500;
        config_.fees.protocolFeeThresholdDigit0 = 5;
        config_.fees.protocolFeeThresholdExponent0 = 3;
        config_.fees.protocolFeeThresholdDigit1 = 7;
        config_.fees.protocolFeeThresholdExponent1 = 2;
        config_.interest.protocolInterestFeePips = 200_000;
        config_.interest.optimalPointBps = 8000;
        config_.interest.interestRateBaseBps = 100;
        config_.interest.interestRateOptimalBps = 1000;
        config_.interest.interestRateAddBps = 20_000;
        config_.interest.lendFactorBps = 25_000;
        config_.borrowRisk.borrowLimitBps = 7000;
        config_.borrowRisk.lendBorrowBps = 8000;
        config_.borrowRisk.liquidationPenaltyBps = 2000;
        config_.borrowRisk.maxBorrowPerTickBps = 15_000;
        config_.borrowRisk.maxBorrowPerTickRangeBps = 4000;
        config_.borrowRisk.tickRangeSize = 12;
        config_.curve.swapPriceToleranceBps = 1500;
        config_.curve.allowedExtraProfit = 3e12;
        config_.curve.adjustmentStep = 3e15;
        config_.curve.maTime = 1200;
        config_.curve.priceDecay = 300;
        config_.orders.minTokenAmountValue = 5e15;
        config_.orders.maxFillTicks = 16;
    }

    function _createPaused(Shape memory s, PairCreationConfig memory config) internal returns (IUniPoolPair pair_) {
        (MockERC20Flex tokenA, MockERC20Flex tokenB) = _orderedTokens(s.decimals0, s.decimals1);
        uint128 genesis0 = uint128(2_000_000 * 10 ** uint256(s.decimals0));
        uint128 genesis1 = uint128(1_000_000 * 10 ** uint256(s.decimals1));
        tokenA.mint(owner, genesis0);
        tokenB.mint(owner, genesis1);
        tokenA.approve(address(factory), type(uint256).max);
        tokenB.approve(address(factory), type(uint256).max);
        (pair_,) =
            factory.createPairWithConfig(address(tokenA), address(tokenB), s.tier, genesis0, genesis1, lp, config);
    }

    function _list(IUniPoolPair target) internal pure returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = target;
    }

    function _sides(IUniPoolPair target) internal pure returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](2);
        tokens_[0] = PairToken({ pair: target, isToken0: true });
        tokens_[1] = PairToken({ pair: target, isToken0: false });
    }

    function _applyBySetters(IUniPoolPair target, PairCreationConfig memory c, Shape memory s) internal {
        IUniPoolPair[] memory list = _list(target);
        PairToken[] memory sides = _sides(target);
        factory.setTickBuffer(c.borrowRisk.tickBuffer, list);
        factory.setLiquidationPenaltyBps(c.borrowRisk.liquidationPenaltyBps, list);
        factory.setFees(
            c.fees.lpSwapFeePips,
            c.fees.protocolSwapFeePips,
            c.fees.burnFeePips,
            c.fees.protocolFeeThresholdDigit0,
            c.fees.protocolFeeThresholdExponent0,
            c.fees.protocolFeeThresholdDigit1,
            c.fees.protocolFeeThresholdExponent1,
            list
        );
        factory.setDynamicFee(c.fees.lpSwapOutFeePips, c.fees.swapFeeGamma, list);
        factory.setUtilizationFee(c.fees.utilizationFeeMaxPips, c.fees.utilizationKinkBps, list);
        factory.setMakerFees(c.fees.makerFeeLentPips, c.fees.makerFeeNonLentPips, list);
        factory.setProtocolLoanFeePips(c.fees.protocolLoanFeePips, sides);
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: c.interest.protocolInterestFeePips,
                optimalPointBps: c.interest.optimalPointBps,
                interestRateBaseBps: c.interest.interestRateBaseBps,
                interestRateOptimalBps: c.interest.interestRateOptimalBps,
                interestRateAddBps: c.interest.interestRateAddBps
            }),
            sides
        );
        factory.setLendFactor(c.interest.lendFactorBps, sides);
        factory.setBorrowLimitBps(c.borrowRisk.borrowLimitBps, list);
        factory.setLendBorrowBps(c.borrowRisk.lendBorrowBps, list);
        factory.setMaxBorrowPerTickAndRange(
            c.borrowRisk.maxBorrowPerTickBps, c.borrowRisk.maxBorrowPerTickRangeBps, list
        );
        factory.setTickRangeSize(c.borrowRisk.tickRangeSize, list);
        factory.setRepegParams(c.curve.allowedExtraProfit, c.curve.adjustmentStep, c.curve.maTime, list);
        factory.setPriceDecay(c.curve.priceDecay, list);
        factory.setSwapPriceToleranceBps(c.curve.swapPriceToleranceBps, list);
        factory.setMinTokenAmount(true, uint128(c.orders.minTokenAmountValue / 10 ** (18 - uint256(s.decimals0))), list);
        factory.setMinTokenAmount(
            false, uint128(c.orders.minTokenAmountValue / 10 ** (18 - uint256(s.decimals1))), list
        );
        factory.setFillTicks(0, c.orders.maxFillTicks, list);
    }

    function _feeSettings(IUniPoolPair target) internal view returns (bytes memory settings_) {
        (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = target.getFeesPips();
        (uint256 threshold0, uint256 threshold1) = target.getProtocolFeeThresholds();
        (uint24 outFee, uint64 feeGamma) = target.getDynamicFeeParams();
        (uint24 makerLent, uint24 makerNonLent) = target.getMakerFeesPips();
        (uint24 utilizationMax, uint16 utilizationKink) = target.getUtilizationFee();
        (uint24 loanFee0, uint24 loanFee1) = target.getProtocolLoanFeesPips();
        settings_ = abi.encode(
            lpFee,
            protocolFee,
            burnFee,
            threshold0,
            threshold1,
            outFee,
            feeGamma,
            makerLent,
            makerNonLent,
            utilizationMax,
            utilizationKink,
            loanFee0,
            loanFee1
        );
    }

    function _riskSettings(IUniPoolPair target) internal view returns (bytes memory settings_) {
        (InterestParams memory interest0, InterestParams memory interest1) = target.getInterestParams();
        (uint32 perTick, uint32 perRange) = target.getMaxBorrowPerTickAndRange();
        (,,, uint16 rangeSize) = target.getTickGrid();
        settings_ = abi.encode(
            interest0,
            interest1,
            target.getLendFactor(true),
            target.getLendFactor(false),
            target.getBorrowLimitBps(),
            target.getLendBorrowBps(),
            target.getLiquidationPenaltyBps(),
            perTick,
            perRange,
            target.getTickBuffer(),
            rangeSize
        );
    }

    function _marketSettings(IUniPoolPair target) internal view returns (bytes memory settings_) {
        settings_ = bytes.concat(_curveSettings(target), _orderSettings(target));
    }

    function _curveSettings(IUniPoolPair target) internal view returns (bytes memory settings_) {
        (uint64 extraProfit, uint64 step, uint64 maTime) = target.getRepegParams();
        (uint64 ann, uint64 gamma,,,,) = target.getCurveParams();
        settings_ = abi.encode(
            target.getSwapPriceToleranceBps(), extraProfit, step, maTime, target.getPriceDecay(), ann, gamma
        );
    }

    function _orderSettings(IUniPoolPair target) internal view returns (bytes memory settings_) {
        (uint128 min0, uint128 min1) = target.getMinTokenAmounts();
        (uint16 minFill, uint16 maxFill) = target.getFillTicks();
        settings_ = abi.encode(
            min0,
            min1,
            minFill,
            maxFill,
            target.getLentOrderFactor(),
            address(target.getCapacityModel()),
            target.getFeeCollector(),
            target.getPausedMask()
        );
    }

    function _creationScenario(Shape memory s) internal returns (bool exercised_) {
        PairCreationConfig memory plain = _customConfig(s, false);
        PairCreationConfig memory custom = _customConfig(s, true);
        uint256 buffer =
            FixedPointMathLib.max(factory.minTickBuffer(s.tier, plain), factory.minTickBuffer(s.tier, custom)) + 3;
        if (buffer > uint256(uint16(type(int16).max)) - 2) {
            why = "the tick buffer does not fit";
            return false;
        }
        custom.borrowRisk.tickBuffer = int16(uint16(buffer));
        plain.borrowRisk.tickBuffer = int16(uint16(buffer + 2));
        IUniPoolPair born = _createPaused(s, custom);
        IUniPoolPair tuned = _createPaused(s, plain);
        assertTrue(
            keccak256(_feeSettings(born)) != keccak256(_feeSettings(tuned)), "the two pairs start with different fees"
        );
        _applyBySetters(tuned, custom, s);
        assertEq(_feeSettings(tuned), _feeSettings(born), "fees: set afterwards = set at creation");
        assertEq(_riskSettings(tuned), _riskSettings(born), "interest and borrow risk: set afterwards = at creation");
        assertEq(
            _marketSettings(tuned), _marketSettings(born), "curve, orders, addresses: set afterwards = at creation"
        );
        assertEq(born.getPausedMask(), type(uint64).max, "a new pair is born fully paused");
        exercised_ = true;
    }

    function _immediateScenario(Shape memory s) internal returns (bool exercised_) {
        if (!_ruleState(s)) return false;
        _feeRaiseReachesTheLp();
        _ratioCutClosesEveryExit();
        _rateRaiseReachesTheBorrower();
        _bufferRaiseReachesNewLoansOnly();
        _collectorChangeTakesThePendingFees();
        _rampIsTheOneGradualChange();
        exercised_ = true;
    }

    function _feeRaiseReachesTheLp() internal {
        uint256 part = _lpOf(lp) / 10;
        (,, uint24 fee) = _p().getFeesPips();
        (bool ok, uint256 before0,,) = _probeBurn(lp, part);
        assertTrue(ok, "Alice can burn a tenth");
        _setBurnFee(200_000);
        uint256 after0;
        (ok, after0,,) = _probeBurn(lp, part);
        assertTrue(ok, "the same burn still lands");
        assertApproxEqRel(
            after0 * (1e6 - fee), before0 * 800_000, 1e12, "the LP already in the pool pays the new 20 % fee at once"
        );
        console2.log("PARAM|burn of a tenth before, after the fee went to 20 %", before0, after0);
        _setBurnFee(fee);
    }

    function _ratioCutClosesEveryExit() internal {
        uint256 part = _lpOf(lp) / 10;
        uint16 lendBefore = _p().getLendBorrowBps();
        uint16 reserveBefore = _p().getBorrowLimitBps();
        uint256 lenderRoom = _p().getMaxUnlendAssets(theLender, true);
        assertGt(lenderRoom, 0, "before: the lender can leave a part");
        factory.setLendBorrowBps(0, _pairList());
        assertLt(_cap(true), _debt(true), "the cut puts borrowed above borrowable at once");
        assertEq(_p().getMaxUnlendAssets(theLender, true), 0, "the lender can no longer leave anything");
        (bool ok, bytes4 err) = _unlendAssets(theLender, true, _unit(true));
        assertFalse(ok, "an unlend of one token is refused");
        assertTrue(_isExitRefusal(err), "by the exit rule");
        (ok,,, err) = _probeBurn(lp, part);
        assertFalse(ok, "the LP can no longer burn either");
        assertEq(err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "by the same rule");
        uint256 snap = vm.snapshotState();
        (bool repaid,,) = _repayLoan(theBorrower, theBorrowerLoans[0]);
        assertTrue(repaid, "a borrower can still repay");
        vm.revertToStateAndDelete(snap);
        factory.setLendBorrowBps(lendBefore, _pairList());
        assertEq(_p().getMaxUnlendAssets(theLender, true), lenderRoom, "restoring the ratio reopens the exits at once");
        factory.setBorrowLimitBps(1, _pairList());
        (ok,,, err) = _probeBurn(lp, part);
        assertFalse(ok, "cutting the reserve ratio closes the LP's exit the same way");
        assertEq(err, IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector, "by the same rule");
        assertEq(_p().getMaxUnlendAssets(theLender, true), 0, "and the lender's");
        factory.setBorrowLimitBps(reserveBefore, _pairList());
        (ok,,,) = _probeBurn(lp, part);
        assertTrue(ok, "restoring it reopens the burn");
        _check("ratio cut and restored");
    }

    function _rateRaiseReachesTheBorrower() internal {
        uint256 snap = vm.snapshotState();
        uint256 rateBefore = _p().calcVariableInterestRate0();
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 90_000,
                interestRateOptimalBps: 5000,
                interestRateAddBps: 5000
            }),
            _sides(_p())
        );
        uint256 rateAfter = _p().calcVariableInterestRate0();
        assertGt(rateAfter, rateBefore, "the new rate curve prices the open loans in the same block");
        uint256 owedBefore = _p().getInterestMultiplier0();
        _nextBlock(1 days);
        pair.updateState();
        assertGt(
            _p().getInterestMultiplier0() * 100, owedBefore * 102, "one day later the open debt grew by more than 2 %"
        );
        console2.log("PARAM|rate before, rate after the change", rateBefore, rateAfter);
        vm.revertToStateAndDelete(snap);
    }

    function _bufferRaiseReachesNewLoansOnly() internal {
        uint256 snap = vm.snapshotState();
        int24 base = _borrowBase(true);
        int24 tick;
        uint256 room;
        for (uint256 j = 1; j < 60 && room == 0; ++j) {
            tick = base + int24(int256(j)) * rung;
            room = _availableBorrow(tick, true);
        }
        if (room != 0) {
            factory.setTickBuffer(_p().getTickBuffer() + 2000, _pairList());
            assertEq(_availableBorrow(tick, true), 0, "a wider tick buffer closes the tick to new loans at once");
            (bool repaid,,) = _repayLoan(theBorrower, theBorrowerLoans[0]);
            assertTrue(repaid, "a loan opened under the old buffer still repays");
        }
        vm.revertToStateAndDelete(snap);
    }

    function _collectorChangeTakesThePendingFees() internal {
        uint256 pending0 = _p().getRealizedFeeReserve(true);
        uint256 pending1 = _p().getRealizedFeeReserve(false);
        if (pending0 + pending1 == 0) return;
        uint256 snap = vm.snapshotState();
        address next = address(0xC011EC7);
        uint256 old0 = token0.balanceOf(feeCollector);
        uint256 old1 = token1.balanceOf(feeCollector);
        factory.setFeeCollector(next, _pairList());
        pair.distributeProtocolFees();
        assertEq(token0.balanceOf(next), pending0, "fees earned before the change go to the new collector (token0)");
        assertEq(token1.balanceOf(next), pending1, "fees earned before the change go to the new collector (token1)");
        assertEq(token0.balanceOf(feeCollector), old0, "the old collector gets nothing more (token0)");
        assertEq(token1.balanceOf(feeCollector), old1, "the old collector gets nothing more (token1)");
        vm.revertToStateAndDelete(snap);
    }

    function _rampIsTheOneGradualChange() internal {
        uint256 snap = vm.snapshotState();
        _nextBlock(1 days + 1);
        (uint64 ann, uint64 gamma,,,,) = _p().getCurveParams();
        uint64 target = uint256(ann) * 2 <= MAX_A ? ann * 2 : ann / 2;
        factory.rampAGamma(target, gamma, uint64(vm.getBlockTimestamp() + 1 days), _pairList());
        (uint64 annNow,,,,,) = _p().getCurveParams();
        assertEq(annNow, ann, "a curve change does not apply at once: nothing moved in the block of the change");
        _nextBlock(12 hours);
        (uint64 annMid,,,,,) = _p().getCurveParams();
        assertTrue(annMid != ann && annMid != target, "half way, the curve is half way");
        _nextBlock(12 hours);
        (uint64 annEnd,,,,,) = _p().getCurveParams();
        assertEq(annEnd, target, "one day later the change is complete");
        vm.revertToStateAndDelete(snap);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsTest is HumanSpecLpFlashParamsFixture {
    function test_burn_followsTheCommonExitRule_tenCurves() public {
        assertGt(_census(_burnRuleScenario, "burn, common exit rule", 6), 0, "no shape reached the limit");
    }

    function testFuzz_burn_followsTheCommonExitRule(uint256 seed) public {
        _burnRuleScenario(_seededShape(seed));
    }

    function test_burn_seasonedPool_anyBurnLeavesBorrowedWithinBorrowable_tenCurves() public {
        assertGt(_census(_burnRuleSeasonedScenario, "burn, seasoned pool", 0), 0, "no shape held a burn");
    }

    function testFuzz_burn_seasonedPool_anyBurnLeavesBorrowedWithinBorrowable(uint256 seed) public {
        _burnRuleSeasonedScenario(_seededShape(seed));
    }

    function test_burn_seasonedPool_recordedShape_heldByAKnownLimit() public {
        _burnRuleSeasonedScenario(
            _seededShape(6_739_986_666_812_179_876_584_148_184_052_365_922_217_615_492_337_103_455_865_932_911_788)
        );
        console2.log(string.concat("BURN-RULE-SEASONED|recorded shape|", why));
    }

    function test_burn_refusedInTheTransactionThatBookedADebt_passesInTheNext_tenCurves() public {
        assertGt(_census(_burnAfterDebtScenario, "burn after a debt", 0), 0, "no shape reached the burn");
    }

    function testFuzz_burn_refusedInTheTransactionThatBookedADebt_passesInTheNext(uint256 seed) public {
        _burnAfterDebtScenario(_seededShape(seed));
    }

    function test_burnFee_staysInThePool_mintViews_wholeAgainstParts_routerAgainstPair_tenCurves() public {
        assertGt(_census(_feeScenario, "burn fee", 6), 0, "no shape ran the fee scenario");
    }

    function testFuzz_burnFee_staysInThePool_mintViews_wholeAgainstParts_routerAgainstPair(uint256 seed) public {
        _feeScenario(_seededShape(seed));
    }

    function test_burnFee_lastLpPaysNone_lockStays_feeBounds_tenCurves() public {
        assertEq(_census(_lastLpScenario, "last LP", 6), CURVES + 6, "every shape runs the last LP scenario");
    }

    function testFuzz_burnFee_lastLpPaysNone_lockStays_feeBounds(uint256 seed) public {
        _lastLpScenario(_seededShape(seed));
    }

    function test_main_whaleMintWidensATick_leavesNextTransaction_costsTheBurnFee_tenCurves() public {
        assertGt(_census(_whaleTickDefaultFee, "whale, tick, default fee", 0), 0, "no shape reached the tick attack");
    }

    function test_main_whaleMintWidensATick_leavesNextTransaction_costsNothingAtZeroFee_tenCurves() public {
        assertGt(_census(_whaleTickZeroFee, "whale, tick, zero fee", 0), 0, "no shape reached the tick attack");
    }

    function testFuzz_main_whaleMintWidensATick_leavesNextTransaction(uint256 seed) public {
        _whaleTick(_seededShape(seed), seed % 2 == 0 ? 1000 : 0);
    }

    function test_main_liquidityThatComesForTwoSwaps_gainsAtZeroFee_paysTheBurnFeeOtherwise_tenCurves() public {
        assertGt(_census(_jitScenario, "liquidity for two swaps", 0), 0, "no shape ran the sequence");
    }

    function testFuzz_main_liquidityThatComesForTwoSwaps_gainsAtZeroFee_paysTheBurnFeeOtherwise(uint256 seed) public {
        _jitScenario(_seededShape(seed));
    }

    function test_whaleMint_cannotLeaveAfterBorrowingPastTheGlobalCeiling_tenCurves() public {
        assertGt(_census(_whaleGlobalDefaultFee, "whale, global, default fee", 0), 0, "no shape reached the ceiling");
        assertGt(_census(_whaleGlobalZeroFee, "whale, global, zero fee", 0), 0, "no shape reached the ceiling");
    }

    function testFuzz_whaleMint_cannotLeaveAfterBorrowingPastTheGlobalCeiling(uint256 seed) public {
        _whaleGlobal(_seededShape(seed), seed % 2 == 0 ? 1000 : 0);
    }

    function test_flash_freeRepaidInTheTransaction_neverPaysTheBorrower_tenCurves() public {
        assertGt(_census(_flashScenario, "flash", 6), 0, "no shape ran the flash compositions");
    }

    function testFuzz_flash_freeRepaidInTheTransaction_neverPaysTheBorrower(uint256 seed) public {
        _flashScenario(_seededShape(seed));
    }

    function test_flashFundedLend_cannotLeaveInTheTransactionThatBorrowedAgainstIt_tenCurves() public {
        assertGt(_census(_flashFundedLendScenario, "flash-funded lend", 0), 0, "no shape reached the widened tick");
    }

    function testFuzz_flashFundedLend_cannotLeaveInTheTransactionThatBorrowedAgainstIt(uint256 seed) public {
        _flashFundedLendScenario(_seededShape(seed));
    }

    function test_main_lendOfOwnCapitalWidensATick_leavesNextTransaction_tenCurves() public {
        assertGt(_census(_ownCapitalLendScenario, "lend of own capital", 0), 0, "no shape reached the widened tick");
    }

    function testFuzz_main_lendOfOwnCapitalWidensATick_leavesNextTransaction(uint256 seed) public {
        _ownCapitalLendScenario(_seededShape(seed));
    }

    function test_exit_firstComeFirstServed_lenders_order_lp_tenCurves() public {
        assertGt(_census(_firstComeScenario, "first come first served", 6), 0, "no shape reached a small margin");
    }

    function testFuzz_exit_firstComeFirstServed_lenders_order_lp(uint256 seed) public {
        _firstComeScenario(_seededShape(seed));
    }

    function test_pause_entriesPaused_everyExitStaysOpen_tenCurves() public {
        assertGt(_census(_entryPauseScenario, "entries paused", 0), 0, "no shape built the exits");
    }

    function testFuzz_pause_entriesPaused_everyExitStaysOpen(uint256 seed) public {
        _entryPauseScenario(_seededShape(seed));
    }

    function _assertClosedByItsOwnPauseOnly(uint8 kind, uint256 shapes, uint256 othersOpen) internal {
        (uint256 reached, uint256 open) = _ownPauseCensus(kind);
        assertEq(
            reached, shapes, string.concat("shapes where the action could be paused and lifted: ", _exitName(kind))
        );
        assertEq(open, othersOpen, string.concat("other actions that passed under the pause of: ", _exitName(kind)));
    }

    function test_pause_repay_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_REPAY, 15, 164);
    }

    function test_pause_cancelOrder_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_CANCEL, CURVES + 6, 172);
    }

    function test_pause_collectOrder_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_COLLECT, CURVES + 6, 172);
    }

    function test_pause_closeLiquidityOrder_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_CLOSE_LIQUIDITY, CURVES + 6, 174);
    }

    function test_pause_unlendAssets_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_UNLEND_ASSETS, CURVES + 6, 158);
    }

    function test_pause_unlendShares_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_UNLEND_SHARES, CURVES + 6, 172);
    }

    function test_pause_supplyTokenWithdraw_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_SUPPLY_TOKEN, CURVES + 6, 155);
    }

    function test_pause_unlendCollateral_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_UNLEND_COLLATERAL, 15, 165);
    }

    function test_pause_burn_closedByItsOwnPauseOnly_sameResultOnceLifted_tenCurves() public {
        _assertClosedByItsOwnPauseOnly(EXIT_BURN, CURVES + 6, 174);
    }

    function testFuzz_pause_everyExit_closedByItsOwnPauseOnly_sameResultOnceLifted(uint256 seed) public {
        _ownPauseScenario(_seededShape(seed), uint8((seed >> 200) % EXITS));
    }

    function test_main_repayPaused_borrowerIsLiquidatedWithoutBeingAbleToRepay_tenCurves() public {
        _census(_pausedBorrowerScenario, "borrower under a repay pause", 0);
    }

    function testFuzz_main_repayPaused_borrowerIsLiquidatedWithoutBeingAbleToRepay(uint256 seed) public {
        _pausedBorrowerScenario(_seededShape(seed));
    }

    function test_pause_oneDoorAtATime_pauserPauses_unpauserLifts_tenCurves() public {
        assertEq(_census(_oneDoorScenario, "one door paused", 0), CURVES, "every curve runs the one door scenario");
    }

    function testFuzz_pause_oneDoorAtATime_pauserPauses_unpauserLifts(uint256 seed) public {
        _oneDoorScenario(_seededShape(seed));
    }

    function test_param_setAfterwardsEqualsSetAtCreation_tenCurves() public {
        assertEq(_census(_creationScenario, "creation against setters", 6), CURVES + 6, "every shape compares");
    }

    function testFuzz_param_setAfterwardsEqualsSetAtCreation(uint256 seed) public {
        _creationScenario(_seededShape(seed));
    }

    function test_param_changeReachesOpenPositionsAtOnce_curveRampIsGradual_tenCurves() public {
        assertGt(_census(_immediateScenario, "parameter change at once", 6), 0, "no shape reached the state");
    }

    function testFuzz_param_changeReachesOpenPositionsAtOnce_curveRampIsGradual(uint256 seed) public {
        _immediateScenario(_seededShape(seed));
    }
}

contract HumanSpecLpFlashParamsHandler {
    HumanSpecLpFlashParamsInvariantBase internal immutable suite;

    constructor(HumanSpecLpFlashParamsInvariantBase suite_) {
        suite = suite_;
    }

    function flash(uint256 seed) external {
        _run(abi.encodeCall(suite.actFlash, (seed)));
    }

    function mint(uint256 seed) external {
        _run(abi.encodeCall(suite.actMint, (seed)));
    }

    function burn(uint256 seed) external {
        _run(abi.encodeCall(suite.actBurn, (seed)));
    }

    function lend(uint256 seed) external {
        _run(abi.encodeCall(suite.actLend, (seed)));
    }

    function unlend(uint256 seed) external {
        _run(abi.encodeCall(suite.actUnlend, (seed)));
    }

    function borrow(uint256 seed) external {
        _run(abi.encodeCall(suite.actBorrow, (seed)));
    }

    function repay(uint256 seed) external {
        _run(abi.encodeCall(suite.actRepay, (seed)));
    }

    function swap(uint256 seed) external {
        _run(abi.encodeCall(suite.actSwap, (seed)));
    }

    function wait(uint256 seed) external {
        _run(abi.encodeCall(suite.actWait, (seed)));
    }

    function _run(bytes memory data) internal {
        (bool ok, bytes memory err) = address(suite).call(data);
        if (!ok && err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract HumanSpecLpFlashParamsInvariantBase is HumanSpecLpFlashParamsFixture {
    HumanSpecLpFlashParamsHandler internal handler;
    uint256 public flashes;
    uint256 public flashesLanded;
    uint256 public burns;
    uint256 public burnsRefused;
    uint256 internal repaidUpTo;
    bool public flashPaidTheBorrower;
    bool public flashLeftATrace;
    bool public burnLeftBorrowedAboveBorrowable;

    function _invariantShape() internal pure virtual returns (Shape memory s_);

    function setUp() public virtual override {
        super.setUp();
        _openSeasoned(_invariantShape());
        _fund(dina);
        _setLendFactor(true, 30_000);
        _lend(theLender, true, _reserve(true) / 20);
        _borrowUpTo(true, _cap(true) / 2);
        _mintShare(dina, 1, 10);
        actor = _newActor(true);
        handler = new HumanSpecLpFlashParamsHandler(this);
        targetContract(address(handler));
    }

    function _flashArgs(uint256 seed)
        internal
        returns (uint8 mode_, bool isToken0_, uint256 amount_, bytes memory args_)
    {
        mode_ = uint8(FlashMode.MINT_BURN + seed % 5);
        isToken0_ = true;
        if (mode_ == FlashMode.MINT_BURN) {
            (uint256 basis0, uint256 basis1) = _p().previewMintBasis();
            uint256 share = bound(seed >> 8, 1, 400);
            amount_ = basis0 * share / 100;
            args_ = abi.encode(uint128(amount_), uint128(basis1 * share / 100));
        } else if (mode_ == FlashMode.LEND_UNLEND) {
            amount_ = bound(
                seed >> 8, 0, FixedPointMathLib.min(_p().maxFlashLoan(address(token0)), _p().getMaxLendAssets(true))
            );
            args_ = abi.encode(true, uint128(amount_));
        } else if (mode_ == FlashMode.SWAP_BACK) {
            bool isToken0Out = (seed >> 8) % 2 == 0;
            isToken0_ = !isToken0Out;
            amount_ = bound(seed >> 16, 1, _reserveIn(isToken0Out) / 20 + 1);
            args_ = abi.encode(isToken0Out, uint128(amount_));
        } else if (mode_ == FlashMode.ORDER) {
            int24 tick = _orderTick(true, bound(seed >> 8, 1, 30));
            bool lent = (seed >> 16) % 2 == 0;
            amount_ = bound(seed >> 24, _minAmount(true), 1000 * _unit(true));
            if (lent) amount_ = FixedPointMathLib.min(amount_, _availableLentOrder(tick, true));
            args_ = abi.encode(true, tick, uint128(amount_), lent);
        } else {
            (bool found, BorrowParams memory params) = _actorBorrow(true, bound(seed >> 8, 1, _reserve(true) / 50));
            isToken0_ = false;
            amount_ = found ? _reserve(false) / 10 : 0;
            args_ = abi.encode(params);
        }
    }

    function actFlash(uint256 seed) external {
        pair.updateState();
        (uint8 mode, bool isToken0, uint256 amount, bytes memory args) = _flashArgs(seed);
        if (amount == 0) return;
        uint256 held0 = token0.balanceOf(address(actor));
        uint256 held1 = token1.balanceOf(address(actor));
        ++flashes;
        try actor.flash(isToken0, amount, mode, args) {
            ++flashesLanded;
            if (token0.balanceOf(address(actor)) > held0 || token1.balanceOf(address(actor)) > held1) {
                flashPaidTheBorrower = true;
            }
        } catch { }
        if (
            _p().maxFlashLoan(address(token0)) != token0.balanceOf(address(pair))
                || _p().maxFlashLoan(address(token1)) != token1.balanceOf(address(pair))
        ) flashLeftATrace = true;
    }

    function actMint(uint256 seed) external {
        _mintShare(dina, bound(seed, 1, 30), 100);
        _burnSome(seed >> 32);
    }

    function actBurn(uint256 seed) external {
        _burnSome(seed);
    }

    function _burnSome(uint256 seed) internal {
        address who = seed % 3 == 0 ? lp : dina;
        uint256 held = _lpOf(who);
        if (held == 0) return;
        (bool ok, uint256 out0, uint256 out1,) = _burn(who, bound(seed >> 8, 1, held));
        if (!ok) {
            ++burnsRefused;
            return;
        }
        ++burns;
        if ((out0 != 0 && _cap(true) < _debt(true)) || (out1 != 0 && _cap(false) < _debt(false))) {
            burnLeftBorrowedAboveBorrowable = true;
        }
    }

    function actLend(uint256 seed) external {
        _lend(theLender, true, bound(seed, 1, _reserve(true) / 5));
        _burnSome(seed >> 32);
    }

    function actUnlend(uint256 seed) external {
        (,, uint256 value) = _p().getSupplyPosition(theLender, true);
        if (value == 0) return;
        _unlendAssets(theLender, true, bound(seed, 1, value));
    }

    function actBorrow(uint256 seed) external {
        pair.updateState();
        uint256 headroom = _cap(true) > _debt(true) ? _cap(true) - _debt(true) : 0;
        if (headroom < _minAmount(true)) return;
        _borrowUpTo(true, _borrowed(true) + bound(seed, _minAmount(true), headroom));
    }

    function actRepay(uint256) external {
        if (repaidUpTo >= theBorrowerLoans.length) return;
        _repayLoan(theBorrower, theBorrowerLoans[repaidUpTo++]);
    }

    function actSwap(uint256 seed) external {
        bool isToken0Out = seed % 2 == 0;
        _otherSwap(uint128(bound(seed >> 8, 1, _reserveIn(isToken0Out) / 40 + 1)), isToken0Out);
        _burnSome(seed >> 32);
    }

    function actWait(uint256 seed) external {
        _nextBlock(bound(seed, 1, 3 days));
        _burnSome(seed >> 32);
    }

    function afterInvariant() public view virtual {
        console2.log("INVARIANT|flashes tried, flashes landed", flashes, flashesLanded);
        console2.log("INVARIANT|burns landed, burns refused", burns, burnsRefused);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_flashNeverPaysTheBorrower_andLeavesNoTrace() public view {
        assertFalse(flashPaidTheBorrower, "a flash round trip left the borrower with more of a token");
        assertFalse(flashLeftATrace, "a flash left an amount outstanding");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_afterAnyBurn_borrowedStaysWithinBorrowable() public view {
        assertFalse(burnLeftBorrowedAboveBorrowable, "a burn left borrowed above borrowable");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 24
    function invariant_neverShortOfBacking() public {
        _check("invariant");
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsInvariantFlattestCurveModel is HumanSpecLpFlashParamsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 0, fee: STATIC_FEE, decimals0: 18, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsInvariantDefaultCurveModel is HumanSpecLpFlashParamsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 3000, curve: 4, fee: UTILIZATION_FEE, decimals0: 6, decimals1: 18 });
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 24
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecLpFlashParamsInvariantSteepestCurveModel is HumanSpecLpFlashParamsInvariantBase {
    function _invariantShape() internal pure override returns (Shape memory s_) {
        s_ = Shape({ tier: 10_000, curve: 9, fee: DYNAMIC_FEE, decimals0: 18, decimals1: 6 });
    }
}
