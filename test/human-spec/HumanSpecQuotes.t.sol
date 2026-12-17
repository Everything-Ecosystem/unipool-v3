// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    Order,
    OrderValue,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairWallSwapMatrixFixture } from "../integration/UniPoolPairWallSwapMatrixFixture.t.sol";
import { FrameMemory } from "../utils/FrameMemory.sol";
import { deployLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OrderBook } from "../utils/OrderBook.sol";

contract HumanSpecQuoteThenSwapActor {
    function quoteThenSwap(
        UniPoolQuoter quoter,
        address pair,
        address tokenIn,
        address tokenOut,
        bool isToken0Out,
        uint128 amountIn
    ) external returns (uint128 quoted_, uint256 delivered_) {
        (quoted_,,,) = quoter.simulateAmountOut(pair, tokenIn, amountIn);
        IERC20(tokenIn).approve(pair, amountIn);
        uint256 before = IERC20(tokenOut).balanceOf(address(this));
        IUniPoolPairCore(pair)
            .swap(
                SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
            );
        delivered_ = IERC20(tokenOut).balanceOf(address(this)) - before;
    }

    function quoteInThenSwap(
        UniPoolQuoter quoter,
        address pair,
        address tokenIn,
        address tokenOut,
        bool isToken0Out,
        uint128 target
    ) external returns (uint128 promised_, uint256 delivered_) {
        uint128 needIn;
        (needIn, promised_) = quoter.simulateAmountIn(pair, tokenIn, target);
        IERC20(tokenIn).approve(pair, needIn);
        uint256 before = IERC20(tokenOut).balanceOf(address(this));
        IUniPoolPairCore(pair)
            .swap(
                SwapParams({
                amountIn: needIn, amountOut: target, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
            );
        delivered_ = IERC20(tokenOut).balanceOf(address(this)) - before;
    }
}

abstract contract HumanSpecQuotesFixture is UniPoolPairWallSwapMatrixFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant BOOK_UNITS = 1500;
    uint256 internal constant GROWTH_WAIT = 45 days;
    uint256 internal constant GATE_RATIO_WAD = 3e13;
    uint256 internal constant BACKLOG_PAST_THE_BUDGET = PairConstants.PREAMBLE_LIQUIDATION_ITER + 16;
    uint256 internal constant BACKLOG_INSIDE_THE_BUDGET = PairConstants.PREAMBLE_LIQUIDATION_ITER / 2;

    struct Act {
        bool ok;
        bytes4 err;
        uint256 out;
        uint256 spent;
        uint256 returnedOut;
        uint256 returnedIn;
    }

    struct Legs {
        bool ok;
        uint256 amount0;
        uint256 amount1;
    }

    struct Tally {
        uint256 compared;
        uint256 refusedQuotes;
        uint256 lentWalls;
        uint256 grownLentWalls;
        uint256 floorsAbove;
        uint256 widestFloor;
        uint256 otherGates;
        uint256 promised;
        uint256 promisedExample;
        uint256 deliveredExample;
        uint256 boundByThePark;
        uint256 donations;
        uint256 nextTrades;
        uint256 bothTokens;
        uint256 openSwaps;
        uint256 spotMoves;
    }

    struct RepegQuote {
        bool available;
        uint256 scale;
        uint256 virtualPrice;
        bool gatePassed;
        uint256 valueLost;
        uint256 donation0;
        uint256 donation1;
    }

    address internal theLender = address(0xF4ED);
    address internal bob = address(0xB0B50);
    address internal carol = address(0xCA170);
    address internal dave = address(0xDA7E50);
    address internal donor = address(0xD0D050);

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;
    string internal why;
    int24[] internal bookTicks;
    bool[] internal bookSides;
    uint256 internal genesisScale;

    function setUp() public virtual override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(owner, address(factory), address(permit2));
    }

    function _genesis() internal view override returns (uint128 amount0_, uint128 amount1_) {
        if (genesisScale == 0) return super._genesis();
        amount0_ = uint128(10_000 * 10 ** token0.decimals());
        amount1_ = uint128(
            uint256(amount0_) * 10 ** (18 - token0.decimals()) * WAD / (genesisScale * 10 ** (18 - token1.decimals()))
        );
    }

    function _quoteShape(uint256 i) internal pure returns (Shape memory s_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 c = i % CURVES;
        uint256 pass = i / CURVES;
        uint256 pick = (c + 2 * pass) % 5;
        s_ = Shape({
            tier: _matrixTier(c + 3 * pass),
            curve: c,
            fee: uint8((c + pass) % 4),
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1]
        });
    }

    function _parkShape(uint256 i) internal pure returns (Shape memory s_) {
        uint256 c = i % CURVES;
        uint256 pass = i / CURVES;
        s_ = Shape({ tier: 10_000, curve: c, fee: uint8((c + pass) % 4), decimals0: 18, decimals1: 18 });
    }

    function _named(Shape memory s, bool isToken0) internal view returns (string memory name_) {
        name_ = string.concat(_shapeName(s), isToken0 ? ", token0" : ", token1");
    }

    function _everyShape(
        function(Shape memory, bool, uint256, Tally memory) internal returns (bool) scenario,
        string memory rule,
        bool parkShapes
    ) internal returns (Tally memory t_, uint256 ran_) {
        for (uint256 i; i < 2 * CURVES; ++i) {
            uint256 freePointer = FrameMemory.mark();
            uint256 root = vm.snapshotState();
            Shape memory s = parkShapes ? _parkShape(i) : _quoteShape(i);
            bool isToken0 = i < CURVES;
            why = "";
            bool ok = scenario(s, isToken0, uint256(keccak256(abi.encode(rule, i))), t_);
            string memory reason = why;
            console2.log(
                string.concat(
                    ok ? "RAN|" : "SKIPPED|", rule, "|", _named(s, isToken0), ok ? "" : string.concat("|", reason)
                )
            );
            if (ok) ++ran_;
            vm.revertToStateAndDelete(root);
            FrameMemory.release(freePointer);
        }
        _logTally(rule, t_, ran_);
    }

    function _fuzzShape(
        function(Shape memory, bool, uint256, Tally memory) internal returns (bool) scenario,
        string memory rule,
        uint256 seed,
        bool parkShapes
    ) internal returns (Tally memory t_, bool ran_) {
        Shape memory s = parkShapes ? _parkShape(seed % (2 * CURVES)) : _seededShape(seed);
        bool isToken0 = (seed >> 250) & 1 == 1;
        why = "";
        ran_ = scenario(s, isToken0, seed, t_);
        string memory reason = why;
        console2.log(
            string.concat(
                ran_ ? "RAN|" : "SKIPPED|", rule, "|", _named(s, isToken0), ran_ ? "" : string.concat("|", reason)
            )
        );
        _logTally(rule, t_, ran_ ? 1 : 0);
    }

    function _logTally(string memory rule, Tally memory t, uint256 ran) internal pure {
        console2.log(string.concat("CENSUS|", rule, "|shapes run, quote and action pairs compared"), ran, t.compared);
        console2.log(
            string.concat("CENSUS|", rule, "|quotes refused, lent orders, lent orders grown"),
            t.refusedQuotes,
            t.lentWalls,
            t.grownLentWalls
        );
        console2.log(
            string.concat("CENSUS|", rule, "|actions above a floor quote, widest margin, other gates"),
            t.floorsAbove,
            t.widestFloor,
            t.otherGates
        );
        console2.log(
            string.concat("CENSUS|", rule, "|promises not kept, worst promised, its delivery"),
            t.promised,
            t.promisedExample,
            t.deliveredExample
        );
        console2.log(
            string.concat("CENSUS|", rule, "|fills bound by the skipped liquidation, repeg donations, next trades"),
            t.boundByThePark,
            t.donations,
            t.nextTrades
        );
        console2.log(
            string.concat("CENSUS|", rule, "|deposits of both tokens compared, open swaps simulated"),
            t.bothTokens,
            t.openSwaps
        );
        console2.log(string.concat("CENSUS|", rule, "|settles that moved the spot by a tick"), t.spotMoves);
    }

    function _reserveOf(bool isToken0) internal view returns (uint256 reserve_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        reserve_ = isToken0 ? r0 : r1;
    }

    function _borrowedOf(bool isToken0) internal view returns (uint256 borrowed_) {
        borrowed_ = isToken0 ? _p().getTotalBorrowed0() : _p().getTotalBorrowed1();
    }

    function _minOf(bool isToken0) internal view returns (uint256 min_) {
        (uint128 m0, uint128 m1) = _p().getMinTokenAmounts();
        min_ = isToken0 ? m0 : m1;
    }

    function _restTick(bool inputIsToken0, uint256 away) internal view returns (int24 tick_) {
        int24 st = _spotTick();
        tick_ = inputIsToken0 ? st - int24(int256(away)) : st + 1 + int24(int256(away));
    }

    function _path(bool isToken0Out) internal view returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) =
        (address(_tokenIn(isToken0Out)), address(pair), address(_tokenOut(isToken0Out)));
    }

    function _supplyToken(bool isToken0) internal view returns (IERC4626 token_) {
        (address s0, address s1) = _p().getSupplyTokens();
        token_ = IERC4626(isToken0 ? s0 : s1);
    }

    function _priceScale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = _p().getCurveParams();
    }

    function _room(int24 tick, bool isToken0) internal view returns (uint256 room_) {
        try _p().getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _lentRoom(int24 tick, bool inputIsToken0) internal view returns (uint256 room_) {
        try _p().getAvailableLentOrder(tick, inputIsToken0) returns (uint256 onTick, uint256 inRange) {
            room_ = FixedPointMathLib.min(onTick, inRange);
        } catch { }
    }

    function _dueTicks() internal returns (uint256 due_) {
        uint256 snap = vm.snapshotState();
        LiquidationResult memory r = pair.liquidate(1000);
        due_ = r.liquidatedTicks0 + r.liquidatedTicks1;
        vm.revertToStateAndDelete(snap);
    }

    function _tallyFloor(Tally memory t, uint256 floor, uint256 delivered) internal pure {
        ++t.compared;
        if (delivered <= floor) return;
        ++t.floorsAbove;
        uint256 margin = (delivered - floor) * 1e6 / delivered;
        if (margin > t.widestFloor) t.widestFloor = margin;
    }

    function _tallyPromise(Tally memory t, uint256 promised, uint256 delivered) internal pure {
        ++t.compared;
        if (promised <= delivered) return;
        ++t.promised;
        if (promised - delivered > t.promisedExample - t.deliveredExample) {
            (t.promisedExample, t.deliveredExample) = (promised, delivered);
        }
    }

    function _placeKind(address who, bool inputIsToken0, uint128 amount, int24 tick, uint256 kind)
        internal
        returns (bool placed_)
    {
        MockERC20Flex tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, amount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        if (kind == 1) {
            try pair.placeLiquidity(
                tick, inputIsToken0 ? amount : 0, inputIsToken0 ? 0 : amount, 0, address(0)
            ) returns (
                uint128 shares, uint128, uint128
            ) {
                placed_ = shares != 0;
            } catch { }
        } else {
            try pair.placeOrder(inputIsToken0, tick, amount, kind == 2, address(0)) returns (
                uint256 id, uint128, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
                orderIds.push(id);
                placed_ = true;
            } catch { }
        }
        vm.stopPrank();
    }

    function _borrowSide(bool isToken0, uint256 divisor, uint256 relWad) internal returns (bool ok_) {
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, _reserveOf(!isToken0) * 100);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        BorrowParams memory bp = _borrowParams(isToken0, 0, _ticksFor(relWad));
        uint256 amount =
            FixedPointMathLib.min(_reserveOf(isToken0) / divisor, _room(bp.loanParams.liquidationTick, isToken0));
        if (amount < 2 * _minOf(isToken0)) return false;
        bp.loanParams.amountOut = uint128(amount);
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            ok_ = true;
        } catch { }
    }

    function _countLent(Tally memory t) internal view {
        for (uint256 i; i < orderIds.length; ++i) {
            if (orderIds[i] == 0 || !OrderBook.getOrder(_p(), orderIds[i]).isLent) continue;
            ++t.lentWalls;
            OrderValue memory v = OrderBook.getOrderValue(_p(), orderIds[i]);
            if (v.value > v.principal) ++t.grownLentWalls;
        }
    }

    function _hotRates(bool isToken0, uint32 baseBps) internal {
        PairToken[] memory one = new PairToken[](1);
        one[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            one
        );
    }

    function _grow(bool isToken0, uint256 wait, Tally memory t) internal {
        _hotRates(isToken0, 10_000);
        if (!_borrowSide(isToken0, 8, 1.5e18)) _borrowSide(isToken0, 8, 0.6e18);
        _nextBlock(wait);
        pair.updateState();
        _countLent(t);
        _check("the book after its lent orders grew");
    }

    function _swapAct(bool isToken0Out, uint128 amountIn, uint128 minOut, uint8 mode, uint16 k)
        internal
        returns (Act memory a_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(pair), type(uint256).max);
        uint256 in0 = tin.balanceOf(taker);
        uint256 out0 = tout.balanceOf(taker);
        SwapParams memory p = SwapParams({
            amountIn: amountIn, amountOut: minOut, isToken0Out: isToken0Out, to: taker, callBackData: ""
        });
        vm.prank(taker);
        if (mode == 0) {
            try pair.swap(p) {
                a_.ok = true;
            } catch (bytes memory reason) {
                a_.err = bytes4(reason);
            }
        } else if (mode == 1) {
            try pair.swap(p, k) {
                a_.ok = true;
            } catch (bytes memory reason) {
                a_.err = bytes4(reason);
            }
        } else {
            try _p().swapWithHint(p, k) returns (uint128 out) {
                (a_.ok, a_.returnedOut) = (true, out);
            } catch (bytes memory reason) {
                a_.err = bytes4(reason);
            }
        }
        a_.out = tout.balanceOf(taker) - out0;
        a_.spent = in0 - tin.balanceOf(taker);
    }

    function _swapChecked(bool isToken0Out, uint128 amountIn, uint128 minOut, uint8 mode, uint16 k, string memory what)
        internal
        returns (Act memory a_)
    {
        uint256 snap = vm.snapshotState();
        a_ = _swapAct(isToken0Out, amountIn, minOut, mode, k);
        if (a_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _routeAct(bool isToken0Out, uint128 amountIn, uint128 amountOut, bool exactOut)
        internal
        returns (Act memory a_)
    {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(taker, amountIn);
        vm.prank(taker);
        tin.approve(address(router), type(uint256).max);
        (bytes memory commands, bytes[] memory inputs) =
            _routerCall(isToken0Out, amountIn, amountOut, exactOut, 0, false);
        uint256 in0 = tin.balanceOf(taker);
        uint256 out0 = tout.balanceOf(taker);
        vm.prank(taker);
        try router.execute(commands, inputs) {
            a_.ok = true;
        } catch (bytes memory reason) {
            a_.err = bytes4(reason);
        }
        a_.out = tout.balanceOf(taker) - out0;
        a_.spent = in0 - tin.balanceOf(taker);
    }

    function _routeChecked(bool isToken0Out, uint128 amountIn, uint128 amountOut, bool exactOut, string memory what)
        internal
        returns (Act memory a_)
    {
        uint256 snap = vm.snapshotState();
        a_ = _routeAct(isToken0Out, amountIn, amountOut, exactOut);
        if (a_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _fillAct(bool isToken0Out, int24 tick, uint128 amountIn, uint128 minOut) internal returns (Act memory a_) {
        MockERC20Flex tin = _tokenIn(isToken0Out);
        MockERC20Flex tout = _tokenOut(isToken0Out);
        tin.mint(arb, amountIn);
        vm.prank(arb);
        tin.approve(address(pair), type(uint256).max);
        uint256 in0 = tin.balanceOf(arb);
        uint256 out0 = tout.balanceOf(arb);
        vm.prank(arb);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: minOut, to: arb })
        ) returns (
            uint128 out, uint128 used
        ) {
            (a_.ok, a_.returnedOut, a_.returnedIn) = (true, out, used);
        } catch (bytes memory reason) {
            a_.err = bytes4(reason);
        }
        a_.out = tout.balanceOf(arb) - out0;
        a_.spent = in0 - tin.balanceOf(arb);
    }

    function _fillChecked(bool isToken0Out, int24 tick, uint128 amountIn, uint128 minOut, string memory what)
        internal
        returns (Act memory a_)
    {
        uint256 snap = vm.snapshotState();
        a_ = _fillAct(isToken0Out, tick, amountIn, minOut);
        if (a_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _quotedFill(bool isToken0Out, int24 tick, uint128 amountIn)
        internal
        view
        returns (bool ok_, uint128 out_, uint128 used_)
    {
        try _p().quoteFillTick(isToken0Out, tick, amountIn) returns (uint128 out, uint128 used) {
            (ok_, out_, used_) = (true, out, used);
        } catch { }
    }

    function _quotedOutCapped(bool isToken0Out, uint128 amountIn, uint16 cap)
        internal
        view
        returns (bool ok_, uint128 out_)
    {
        try _p().quoteAmountOut(isToken0Out, amountIn, cap) returns (uint128 a, uint256, uint256, uint256) {
            (ok_, out_) = (true, a);
        } catch { }
    }

    function _quotedIn(bool isToken0Out, uint128 target, uint16 cap, bool capped)
        internal
        view
        returns (bool ok_, uint128 in_, uint128 delivered_)
    {
        if (capped) {
            try _p().quoteAmountIn(isToken0Out, target, cap) returns (uint128 a, uint128 d) {
                (ok_, in_, delivered_) = (true, a, d);
            } catch { }
        } else {
            try _p().quoteAmountIn(isToken0Out, target) returns (uint128 a, uint128 d) {
                (ok_, in_, delivered_) = (true, a, d);
            } catch { }
        }
    }

    function _simulatedOut(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, uint128 out_) {
        uint256 snap = vm.snapshotState();
        try quoter.simulateAmountOut(address(pair), address(_tokenIn(isToken0Out)), amountIn) returns (
            uint128 a, uint256, uint256, uint256
        ) {
            (ok_, out_) = (true, a);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _simulatedIn(bool isToken0Out, uint128 target) internal returns (bool ok_, uint128 in_, uint128 out_) {
        uint256 snap = vm.snapshotState();
        try quoter.simulateAmountIn(address(pair), address(_tokenIn(isToken0Out)), target) returns (
            uint128 a, uint128 d
        ) {
            (ok_, in_, out_) = (true, a, d);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _previewedPlan(bool isToken0Out, uint128 amountIn) internal returns (bool ok_, uint16 plan_) {
        uint256 snap = vm.snapshotState();
        try quoter.previewSwapPlan(address(pair), address(_tokenIn(isToken0Out)), amountIn) returns (uint16 k) {
            (ok_, plan_) = (true, k);
        } catch { }
        vm.revertToStateAndDelete(snap);
    }

    function _pathOut(bool isToken0Out, uint128 amountIn) internal view returns (bool ok_, uint128 out_) {
        try quoter.getAmountsOut(amountIn, _path(isToken0Out)) returns (uint128[] memory outs) {
            (ok_, out_) = (true, outs[1]);
        } catch { }
    }

    function _pathIn(bool isToken0Out, uint128 target) internal view returns (bool ok_, uint128 in_) {
        try quoter.getAmountsIn(target, _path(isToken0Out)) returns (uint128[] memory ins) {
            (ok_, in_) = (true, ins[0]);
        } catch { }
    }

    function _assertExactInKept(
        bool isToken0Out,
        uint128 amountIn,
        uint128 quoted,
        uint8 mode,
        uint16 k,
        string memory what,
        Tally memory t
    ) internal {
        Act memory a = _swapChecked(isToken0Out, amountIn, quoted, mode, k, what);
        assertTrue(a.ok, string.concat(what, ": the swap with the quote as its floor lands"));
        assertGe(a.out, quoted, string.concat(what, ": the swap delivers at least the quote"));
        assertEq(a.out, quoted, string.concat(what, ": in the block of the quote, the swap delivers exactly the quote"));
        assertEq(a.spent, amountIn, string.concat(what, ": the swap takes the quoted input, no more"));
        if (mode == 2) {
            assertEq(a.returnedOut, a.out, string.concat(what, ": the hinted swap returns what it delivers"));
        }
        ++t.compared;
    }

    function _assertExactOutKept(
        bool isToken0Out,
        uint128 target,
        uint128 needIn,
        uint128 delivered,
        uint16 cap,
        string memory what,
        Tally memory t
    ) internal {
        assertGe(delivered, target, string.concat(what, ": the exact-out quote names an output of at least the target"));
        Act memory a = _swapChecked(isToken0Out, needIn, target, cap == 0 ? 0 : 1, cap, what);
        assertTrue(a.ok, string.concat(what, ": the swap of the quoted input with the target as its floor lands"));
        assertGe(a.out, target, string.concat(what, ": with the quoted input, the swap delivers at least the target"));
        assertEq(a.out, delivered, string.concat(what, ": the swap delivers exactly the output the quote names"));
        ++t.compared;
    }

    function _swapBook(bool isToken0Out) internal {
        _walls(4, BOOK_UNITS, isToken0Out, true);
        _liquidityWalls(3, BOOK_UNITS, isToken0Out);
    }

    function _swapAmounts(bool isToken0Out, uint256 seed) internal view returns (uint128[5] memory a_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        a_[0] = uint128(reserveIn / 100_000 + 7);
        (bool one,, uint256 hiOne) = _planReaching(isToken0Out, 1);
        if (one) a_[1] = uint128(hiOne);
        (bool three, uint256 loThree,) = _planReaching(isToken0Out, 3);
        if (three) a_[2] = uint128(loThree);
        a_[3] = uint128(reserveIn / 20 + 13);
        a_[4] = _amount(seed, isToken0Out, 4);
    }

    function _assertSwapQuotes(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        (bool quoted, uint128 q) = _quotedOut(isToken0Out, amountIn);
        if (!quoted) {
            ++t.refusedQuotes;
            return false;
        }
        _assertExactInKept(isToken0Out, amountIn, q, 0, 0, string.concat(what, ", the pool's quote"), t);
        _assertCappedQuotes(isToken0Out, amountIn, what, t);
        _assertQuoterExactIn(isToken0Out, amountIn, q, what, t);
        _assertPathQuotes(isToken0Out, amountIn, q, what, t);
        _assertExactOutQuotes(isToken0Out, q, what, t);
        if (q > 2) _assertExactOutQuotes(isToken0Out, q / 3 + 1, what, t);
        ran_ = true;
    }

    function _assertCappedQuotes(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t) internal {
        uint16[3] memory caps = [uint16(1), 2, 64];
        for (uint256 i; i < caps.length; ++i) {
            _assertOneCap(isToken0Out, amountIn, caps[i], what, t);
        }
    }

    function _assertOneCap(bool isToken0Out, uint128 amountIn, uint16 cap, string memory what, Tally memory t)
        internal
    {
        string memory label = string.concat(what, ", the pool's quote capped at ", vm.toString(uint256(cap)));
        (bool ok, uint128 q) = _quotedOutCapped(isToken0Out, amountIn, cap);
        if (!ok) return;
        _assertExactInKept(isToken0Out, amountIn, q, 1, cap, label, t);
        (bool okIn, uint128 needIn, uint128 delivered) = _quotedIn(isToken0Out, q / 2 + 1, cap, true);
        if (!okIn) return;
        _assertExactOutKept(isToken0Out, q / 2 + 1, needIn, delivered, cap, string.concat(label, ", exact-out"), t);
    }

    function _assertQuoterExactIn(bool isToken0Out, uint128 amountIn, uint128 q, string memory what, Tally memory t)
        internal
    {
        (uint128 viaQuoter,,,) = quoter.quoteAmountOut(address(pair), address(_tokenIn(isToken0Out)), amountIn);
        assertEq(viaQuoter, q, string.concat(what, ": the Quoter's quote is the pool's"));
        (bool simulated, uint128 qs) = _simulatedOut(isToken0Out, amountIn);
        assertTrue(simulated, string.concat(what, ": the simulation quotes what the pool quotes"));
        assertEq(qs, q, string.concat(what, ": on a settled pool, the simulation is the pool's quote"));
        _assertExactInKept(isToken0Out, amountIn, qs, 0, 0, string.concat(what, ", the Quoter's simulation"), t);
        (bool planned, uint16 plan) = _quotedPlan(isToken0Out, amountIn);
        assertTrue(planned, string.concat(what, ": the pool plans a swap it quotes"));
        _assertExactInKept(isToken0Out, amountIn, q, 2, plan, string.concat(what, ", hinted by the pool's plan"), t);
        (bool previewed, uint16 plan2) = _previewedPlan(isToken0Out, amountIn);
        assertTrue(previewed, string.concat(what, ": the Quoter plans a swap it quotes"));
        _assertExactInKept(isToken0Out, amountIn, qs, 2, plan2, string.concat(what, ", hinted by the Quoter's plan"), t);
    }

    function _assertPathQuotes(bool isToken0Out, uint128 amountIn, uint128 q, string memory what, Tally memory t)
        internal
    {
        (bool ok, uint128 floor) = _pathOut(isToken0Out, amountIn);
        if (ok && floor != 0) {
            Act memory a = _routeChecked(isToken0Out, amountIn, floor, false, string.concat(what, ", routed"));
            assertTrue(a.ok, string.concat(what, ": the routed swap with the Quoter's path quote as its floor lands"));
            assertGe(a.out, floor, string.concat(what, ": the routed swap delivers at least the Quoter's path quote"));
            assertEq(a.out, q, string.concat(what, ": the routed swap delivers the pool's quote"));
            _tallyFloor(t, floor, a.out);
        }
        uint128 target = q / 2 + 1;
        (bool okIn, uint128 needIn) = _pathIn(isToken0Out, target);
        if (!okIn || needIn == 0) return;
        Act memory b = _routeChecked(isToken0Out, needIn, target, true, string.concat(what, ", routed exact-out"));
        assertTrue(b.ok, string.concat(what, ": the routed exact-out swap of the Quoter's path input lands"));
        assertGe(b.out, target, string.concat(what, ": with the Quoter's path input, the router delivers the target"));
        assertEq(b.spent, needIn, string.concat(what, ": the routed exact-out swap takes the quoted input"));
        _tallyFloor(t, target, b.out);
    }

    function _assertExactOutQuotes(bool isToken0Out, uint128 target, string memory what, Tally memory t) internal {
        string memory label = string.concat(what, ", exact-out of ", vm.toString(uint256(target)));
        (bool ok, uint128 needIn, uint128 delivered) = _quotedIn(isToken0Out, target, 0, false);
        if (!ok) {
            ++t.refusedQuotes;
            return;
        }
        _assertExactOutKept(isToken0Out, target, needIn, delivered, 0, string.concat(label, ", the pool's quote"), t);
        (uint128 viaIn, uint128 viaDelivered) =
            quoter.quoteAmountIn(address(pair), address(_tokenIn(isToken0Out)), target);
        assertEq(viaIn, needIn, string.concat(label, ": the Quoter's input is the pool's"));
        assertEq(viaDelivered, delivered, string.concat(label, ": the Quoter's output is the pool's"));
        _assertSimulatedExactOut(isToken0Out, target, label, t);
    }

    function _assertSimulatedExactOut(bool isToken0Out, uint128 target, string memory label, Tally memory t) internal {
        (bool simulated, uint128 simIn, uint128 simOut) = _simulatedIn(isToken0Out, target);
        assertTrue(simulated, string.concat(label, ": the simulation quotes what the pool quotes"));
        _assertExactOutKept(isToken0Out, target, simIn, simOut, 0, string.concat(label, ", the simulation"), t);
    }

    function _swapQuotesScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = _named(s, isToken0Out);
        _openShape(s);
        _swapBook(isToken0Out);
        _grow(isToken0Out, GROWTH_WAIT, t);
        uint128[5] memory amounts = _swapAmounts(isToken0Out, seed);
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] == 0) continue;
            string memory label = string.concat(what, " out, ", vm.toString(uint256(amounts[i])), " in");
            if (_assertSwapQuotes(isToken0Out, amounts[i], label, t)) ran_ = true;
        }
        if (!ran_) why = "no amount was quoted";
    }

    function _lowPriceScaleExactOutScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        uint256[4] memory scales = [PairConstants.MIN_PRICE_SCALE, 1e5, 1e6, 1e7];
        genesisScale = scales[seed % 4];
        _openShape(s);
        string memory what = string.concat(_named(s, isToken0Out), " out, price scale ", vm.toString(genesisScale));
        uint256 reserveOut = _reserveIn(!isToken0Out);
        uint256[4] memory targets = [3, reserveOut / 1e6 + 77, reserveOut / 1e3 + 777, reserveOut / 50 + 7777];
        for (uint256 k; k < targets.length; ++k) {
            uint128 target = uint128(targets[k]);
            string memory label = string.concat(what, ", exact-out of ", vm.toString(target));
            (bool ok, uint128 needIn,) = _quotedIn(isToken0Out, target, 0, false);
            assertTrue(ok, string.concat(label, ": the exact-out quote answers what the swap delivers"));
            _assertExactOutQuotes(isToken0Out, target, what, t);
            if (s.fee != STATIC_FEE && s.fee != MAKER_FEE) continue;
            (bool lessQuoted, uint128 less) = _quotedOut(isToken0Out, needIn - 1);
            assertTrue(!lessQuoted || less < target, string.concat(label, ": one raw unit less falls short"));
        }
        ran_ = true;
    }

    function _swapQuotesFuzzScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = _named(s, isToken0Out);
        _openShape(s);
        uint256 n = _randomBook(seed, isToken0Out);
        _grow(isToken0Out, bound(seed >> 64, 1 hours, 120 days), t);
        // a long wait can leave loans due: settle them first, the quotes behind due liquidations are the gap tests'
        pair.stabilize();
        if (_walkParks(isToken0Out)) {
            why = "a liquidation stays parked on the side the swap takes out";
            return false;
        }
        uint128 amountIn = _amount(seed >> 3, isToken0Out, n);
        ran_ = _assertSwapQuotes(isToken0Out, amountIn, string.concat(what, " out"), t);
        if (!ran_) why = "the amount drawn was not quoted";
    }

    function _assertStaleSwap(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        (bool quoted, uint128 q) = _quotedOut(isToken0Out, amountIn);
        if (!quoted) return false;
        Act memory a = _swapChecked(isToken0Out, amountIn, 0, 0, 0, what);
        console2.log(string.concat("LATER|", what, "|the pool's quote, the swap's delivery"), uint256(q), a.out);
        assertTrue(a.ok, string.concat(what, ": a block later, a quoted swap lands"));
        _tallyPromise(t, q, a.out);
        (bool simulated, uint128 qs) = _simulatedOut(isToken0Out, amountIn);
        assertTrue(simulated, string.concat(what, ": a block later, the simulation quotes"));
        assertEq(a.out, qs, string.concat(what, ": a block later, the simulation is the swap to the wei"));
        _assertStaleExactOut(isToken0Out, q / 2 + 1, what, t);
        ran_ = true;
    }

    function _assertStaleExactOut(bool isToken0Out, uint128 target, string memory what, Tally memory t) internal {
        (bool okIn, uint128 needIn, uint128 delivered) = _quotedIn(isToken0Out, target, 0, false);
        if (!okIn) return;
        Act memory b = _swapChecked(isToken0Out, needIn, 0, 0, 0, what);
        assertTrue(b.ok, string.concat(what, ": a block later, the exact-out input swaps"));
        _tallyPromise(t, target, b.out);
        console2.log(
            string.concat("LATER|", what, "|exact-out target, quoted output, delivered"),
            uint256(target),
            uint256(delivered),
            b.out
        );
    }

    function _assertStaleFill(bool isToken0Out, int24 tick, string memory what, Tally memory t) internal {
        uint128 offered = uint128(_reserveIn(isToken0Out));
        (bool quoted, uint128 qOut, uint128 qUsed) = _quotedFill(isToken0Out, tick, offered);
        if (!quoted) return;
        Act memory a = _fillChecked(isToken0Out, tick, offered, 0, what);
        console2.log(
            string.concat("LATER|", what, "|fill quoted output and input"), uint256(qOut), uint256(qUsed), offered
        );
        console2.log(string.concat("LATER|", what, "|fill delivered output and input"), a.out, a.spent);
        assertTrue(a.ok, string.concat(what, ": a block later, a quoted fill lands"));
        assertLe(a.spent, offered, string.concat(what, ": the fill takes no more than the input offered"));
        _tallyPromise(t, qOut, a.out);
        Act memory b = _fillChecked(isToken0Out, tick, qUsed, 0, what);
        console2.log(string.concat("LATER|", what, "|fill of the quoted input, output and input"), b.out, b.spent);
        assertTrue(b.ok, string.concat(what, ": a block later, the fill of the quoted input lands"));
        assertLe(b.spent, qUsed, string.concat(what, ": the fill of the quoted input takes no more than it"));
        _tallyPromise(t, qOut, b.out);
    }

    function _staleBlockScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isToken0Out), " out, a block later");
        _openShape(s);
        _swapBook(isToken0Out);
        _grow(isToken0Out, GROWTH_WAIT, t);
        _nextBlock(600 + seed % 30 days);
        uint128[3] memory amounts =
            [uint128(_reserveIn(isToken0Out) / 100_000 + 3), uint128(_reserveIn(isToken0Out) / 50), uint128(0)];
        (bool found,, uint256 hi) = _planReaching(isToken0Out, 2);
        if (found) amounts[2] = uint128(hi);
        for (uint256 i; i < amounts.length; ++i) {
            if (amounts[i] == 0) continue;
            if (_assertStaleSwap(isToken0Out, amounts[i], string.concat(what, ", ", vm.toString(amounts[i])), t)) {
                ran_ = true;
            }
        }
        for (uint256 i; i < wallTicks.length; ++i) {
            _assertStaleFill(isToken0Out, wallTicks[i], string.concat(what, ", fill"), t);
        }
        if (!ran_) why = "no amount was quoted";
    }

    function _promiseFill(
        bool isToken0Out,
        int24 tick,
        uint128 amountIn,
        uint128 qOut,
        uint128 qUsed,
        string memory what,
        Tally memory t
    ) internal {
        Act memory a = _fillChecked(isToken0Out, tick, amountIn, qOut, what);
        assertTrue(a.ok, string.concat(what, ": the fill with the quoted output as its floor lands"));
        assertGe(a.out, qOut, string.concat(what, ": the fill delivers at least its quote"));
        assertLe(a.spent, qUsed, string.concat(what, ": the fill takes no more than the quoted input"));
        assertEq(a.out, qOut, string.concat(what, ": the fill delivers exactly its quote"));
        assertEq(a.spent, qUsed, string.concat(what, ": the fill takes exactly the quoted input"));
        assertEq(a.returnedOut, a.out, string.concat(what, ": the fill returns what it delivers"));
        assertEq(a.returnedIn, a.spent, string.concat(what, ": the fill returns what it takes"));
        ++t.compared;
        if (qUsed != amountIn) _assertQuotedInputFill(isToken0Out, tick, qOut, qUsed, what, t);
    }

    function _assertQuotedInputFill(
        bool isToken0Out,
        int24 tick,
        uint128 qOut,
        uint128 qUsed,
        string memory what,
        Tally memory t
    ) internal {
        Act memory b = _fillChecked(isToken0Out, tick, qUsed, 0, string.concat(what, ", the quoted input"));
        assertTrue(b.ok, string.concat(what, ": the fill of the quoted input lands"));
        assertLe(b.spent, qUsed, string.concat(what, ": the fill of the quoted input takes no more than it"));
        if (b.out < qOut) {
            console2.log(string.concat("QUOTED-INPUT|", what, "|quoted output, delivered"), uint256(qOut), b.out);
        }
        _tallyPromise(t, qOut, b.out);
    }

    function _assertFillQuotes(bool isToken0Out, int24 tick, uint256 seed, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        uint128 whole = uint128(_reserveIn(isToken0Out));
        (bool quoted, uint128 qOut, uint128 qUsed) = _quotedFill(isToken0Out, tick, whole);
        if (!quoted) {
            ++t.refusedQuotes;
            Act memory refused = _fillChecked(isToken0Out, tick, whole, 0, what);
            assertFalse(refused.ok, string.concat(what, ": a fill the quote refuses is refused too"));
            assertTrue(
                refused.err != IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                string.concat(what, ": a fill is not refused by a skipped liquidation")
            );
            return false;
        }
        _promiseFill(isToken0Out, tick, whole, qOut, qUsed, string.concat(what, ", the whole tick"), t);
        uint128 part = uint128(uint256(qUsed) * (15 + seed % 70) / 100 + 1);
        (quoted, qOut, qUsed) = _quotedFill(isToken0Out, tick, part);
        if (quoted) _promiseFill(isToken0Out, tick, part, qOut, qUsed, string.concat(what, ", part of the tick"), t);
        else ++t.refusedQuotes;
        uint128 tiny = uint128(_minOf(!isToken0Out) + seed % 1000 + 1);
        (quoted, qOut, qUsed) = _quotedFill(isToken0Out, tick, tiny);
        if (quoted) _promiseFill(isToken0Out, tick, tiny, qOut, qUsed, string.concat(what, ", a small fill"), t);
        else ++t.refusedQuotes;
        ran_ = true;
    }

    function _fillBook(bool inputIsToken0, uint256 seed) internal {
        delete orderIds;
        delete bookTicks;
        delete bookSides;
        uint128 size = uint128(BOOK_UNITS * _unit(inputIsToken0) + seed % 99_991);
        uint256 away = 1 + seed % 3;
        if (_placeKind(bob, inputIsToken0, size, _restTick(inputIsToken0, away), 0)) _keepTick(inputIsToken0, away);
        if (_placeKind(carol, inputIsToken0, size, _restTick(inputIsToken0, away + 1), 2)) {
            _keepTick(inputIsToken0, away + 1);
        }
        if (_placeKind(dave, inputIsToken0, size, _restTick(inputIsToken0, away + 2), 1)) {
            _keepTick(inputIsToken0, away + 2);
        }
        int24 shared = _restTick(inputIsToken0, away + 3);
        bool simple = _placeKind(bob, inputIsToken0, size / 3, shared, 0);
        bool lent = _placeKind(carol, inputIsToken0, size / 2, shared, 2);
        bool cell = _placeKind(dave, inputIsToken0, size / 4, shared, 1);
        if (simple || lent || cell) _keepTick(inputIsToken0, away + 3);
    }

    function _keepTick(bool inputIsToken0, uint256 away) internal {
        bookTicks.push(_restTick(inputIsToken0, away));
        bookSides.push(inputIsToken0);
    }

    function _fillQuotesScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = _named(s, isToken0Out);
        _openShape(s);
        _fillBook(isToken0Out, seed);
        _grow(isToken0Out, GROWTH_WAIT + seed % 60 days, t);
        for (uint256 i; i < bookTicks.length; ++i) {
            string memory label = string.concat(what, " out, tick ", vm.toString(int256(bookTicks[i])));
            if (_assertFillQuotes(isToken0Out, bookTicks[i], seed >> 8, label, t)) ran_ = true;
        }
        if (!ran_) why = "no tick was quoted";
    }

    function _oneTickLoan(bool isX0) internal returns (bool opened_) {
        MockERC20Flex collateral = isX0 ? token1 : token0;
        collateral.mint(borrower, _reserveOf(!isX0) * 100);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        uint256 before = _borrowedOf(isX0);
        for (int24 m = 1; m < 24 && !opened_; ++m) {
            BorrowParams memory bp = _borrowParams(isX0, 0, m);
            uint256 amount =
                FixedPointMathLib.min(_reserveOf(isX0) * 3 / 10, _room(bp.loanParams.liquidationTick, isX0));
            if (amount < _unit(isX0)) continue;
            bp.loanParams.amountOut = uint128(amount);
            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            } catch { }
            opened_ = _borrowedOf(isX0) > before;
        }
    }

    function _postWalkRatioWad(bool isX0, uint256 loan) internal view returns (uint256 ratio_) {
        (,, uint256 priceScale,, uint64 p0, uint64 p1) = _p().getCurveParams();
        uint256 r0 = pair.ledger0().pricingReserve;
        uint256 r1 = pair.ledger1().pricingReserve;
        if (isX0) r0 = r0.zeroFloorSub(loan);
        else r1 = r1.zeroFloorSub(loan);
        uint256 v0 = r0 * p0;
        uint256 v1 = (r1 * p1).fullMulDiv(priceScale, 1e18);
        if (v0 == 0 || v1 == 0) return 0;
        ratio_ = isX0 ? v0.fullMulDiv(1e18, v1) : v1.fullMulDiv(1e18, v0);
    }

    function _drainToRatio(bool isX0, uint256 loan) internal returns (bool drained_) {
        uint256 lo;
        uint256 hi = FixedPointMathLib.min(_reserveOf(!isX0) * 2000, type(uint128).max);
        for (uint256 i; i < 96 && hi - lo > 1; ++i) {
            uint256 mid = lo + (hi - lo) / 2;
            uint256 snap = vm.snapshotState();
            bool ok = _otherSwap(uint128(mid), isX0);
            uint256 ratio = ok ? _postWalkRatioWad(isX0, loan) : 0;
            vm.revertToStateAndDelete(snap);
            if (ok && ratio >= GATE_RATIO_WAD) lo = mid;
            else hi = mid;
        }
        drained_ = lo != 0 && _otherSwap(uint128(lo), isX0);
    }

    function _walkParks(bool isX0) internal returns (bool parks_) {
        uint256 snap = vm.snapshotState();
        (uint256 r0, uint256 r1) = _p().getReserves();
        uint256 b0 = _p().getTotalBorrowed0();
        uint256 b1 = _p().getTotalBorrowed1();
        pair.stabilize();
        (uint256 a0, uint256 a1) = _p().getReserves();
        bool settledNothing = a0 == r0 && a1 == r1 && _p().getTotalBorrowed0() == b0 && _p().getTotalBorrowed1() == b1;
        Act memory a = _swapAct(isX0, uint128(_reserveIn(isX0) / 1_000_000 + 1), 0, 0, 0);
        parks_ = settledNothing && !a.ok && a.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        vm.revertToStateAndDelete(snap);
    }

    function _parkedWall(bool inputIsToken0, uint256 away, uint256 size, uint256 kind) internal {
        int24 tick = _restTick(inputIsToken0, away);
        if (kind == 2) {
            size = FixedPointMathLib.min(size, _lentRoom(tick, inputIsToken0));
            if (size < 2 * _minOf(inputIsToken0)) return;
        }
        if (_placeKind(maker, inputIsToken0, uint128(size), tick, kind)) _keepTick(inputIsToken0, away);
    }

    function _parkedBook(bool isX0, uint256 seed) internal {
        delete orderIds;
        delete bookTicks;
        delete bookSides;
        uint256 unit = _unit(isX0);
        _parkedWall(isX0, 2, 5 * unit + seed % 997, 2);
        _parkedWall(isX0, 3, 40 * unit + (seed >> 10) % 997, 2);
        _parkedWall(isX0, 4, 30 * unit, 0);
        _parkedWall(isX0, 5, 150 * unit + (seed >> 20) % 997, 2);
        _parkedWall(isX0, 6, 30 * unit, 1);
        unit = _unit(!isX0);
        _parkedWall(!isX0, 2, 20 * unit, 2);
        _parkedWall(!isX0, 3, 20 * unit, 0);
        _parkedWall(!isX0, 4, 20 * unit, 1);
    }

    function _parkByDrain(Shape memory s, bool isX0, uint256 seed) internal returns (bool parked_) {
        _openShape(s);
        uint256 before = _borrowedOf(isX0);
        if (!_oneTickLoan(isX0)) {
            why = "no loan opened next to the frontier";
            return false;
        }
        if (!_drainToRatio(isX0, _borrowedOf(isX0) - before)) {
            why = "the drain did not swap";
            return false;
        }
        factory.setBorrowLimitBps(9999, _pairList());
        _parkedBook(isX0, seed);
        _nextBlock(7 days);
        pair.updateState();
        _check("skipped liquidation in place");
        parked_ = _walkParks(isX0);
        if (!parked_) why = "the liquidation is not skipped";
    }

    function _countBoundByThePark(bool isX0, string memory what, Tally memory t) internal view {
        for (uint256 i; i < orderIds.length; ++i) {
            Order memory o = OrderBook.getOrder(_p(), orderIds[i]);
            if (!o.isLent || o.inputIsToken0 != isX0) continue;
            OrderValue memory v = OrderBook.getOrderValue(_p(), orderIds[i]);
            (bool ok, uint128 qOut,) = _quotedFill(isX0, o.tick, uint128(_reserveIn(isX0)));
            console2.log(
                string.concat("PARK-BOUND|", what, "|lent order principal, value, quoted fill of its tick"),
                v.principal,
                v.value,
                ok ? uint256(qOut) : 0
            );
            if (!ok || qOut < v.value) ++t.boundByThePark;
        }
    }

    function _parkedQuotesScenario(Shape memory s, bool isX0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isX0), " pending");
        if (!_parkByDrain(s, isX0, seed)) return false;
        _countLent(t);
        _countBoundByThePark(isX0, what, t);
        for (uint256 i; i < bookTicks.length; ++i) {
            string memory label = string.concat(
                what,
                bookSides[i] == isX0 ? ", a fill takes it out, tick " : ", a fill brings it, tick ",
                vm.toString(int256(bookTicks[i]))
            );
            if (_assertFillQuotes(bookSides[i], bookTicks[i], seed >> 4, label, t)) ran_ = true;
        }
        uint128 amountIn = uint128(_reserveIn(!isX0) / 1000 + seed % 997);
        if (_assertSwapQuotes(!isX0, amountIn, string.concat(what, ", the swap that brings it"), t)) ran_ = true;
        if (!ran_) why = "nothing was quoted";
    }

    function _seedBacklog(uint256 n) internal returns (uint256 opened_) {
        PairToken[] memory side = new PairToken[](1);
        side[0] = PairToken({ pair: _p(), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            side
        );
        BorrowParams memory bp = _borrowParams(false, 0, 0);
        int24 base = bp.loanParams.liquidationTick;
        bp.loanParams.amountOut = uint128(FixedPointMathLib.max(2 * _minOf(false), _reserveOf(false) / 1_000_000));
        token0.mint(borrower, _reserveOf(true) * 10);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
        for (uint256 i; i < n; ++i) {
            bp.loanParams.liquidationTick = base + int24(int256(i + 1));
            vm.prank(borrower);
            try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
                ++opened_;
            } catch { }
        }
        _nextBlock(7300 days);
        pair.updateState();
    }

    function _backlog(uint256 n, bool pastTheBudget) internal returns (bool ok_) {
        if (_seedBacklog(n) < n) {
            why = "the loans of the backlog did not all open";
            return false;
        }
        uint256 due = _dueTicks();
        ok_ = pastTheBudget
            ? due > PairConstants.PREAMBLE_LIQUIDATION_ITER
            : due != 0 && due <= PairConstants.PREAMBLE_LIQUIDATION_ITER;
        if (!ok_) why = string.concat("due ticks ", vm.toString(due));
        else _check("due liquidations in place");
    }

    function _dueBacklogScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isToken0Out), " out, behind due liquidations");
        _openShape(s);
        if (!_backlog(BACKLOG_INSIDE_THE_BUDGET, false)) return false;
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / (200 + seed % 800));
        Act memory a = _swapChecked(isToken0Out, amountIn, 0, 0, 0, what);
        assertTrue(a.ok, string.concat(what, ": the swap lands once its preamble settles the due ticks"));
        (bool simulated, uint128 qs) = _simulatedOut(isToken0Out, amountIn);
        assertTrue(simulated, string.concat(what, ": the simulation quotes"));
        _assertExactInKept(isToken0Out, amountIn, qs, 0, 0, string.concat(what, ", the simulation"), t);
        (bool pathed, uint128 floor) = _pathOut(isToken0Out, amountIn);
        if (pathed && floor != 0) {
            Act memory r = _routeChecked(isToken0Out, amountIn, floor, false, string.concat(what, ", routed"));
            assertTrue(r.ok, string.concat(what, ": the routed swap with the path quote as its floor lands"));
            assertGe(r.out, floor, string.concat(what, ": the routed swap delivers at least the path quote"));
            _tallyFloor(t, floor, r.out);
        }
        _assertDueBacklogExactOut(isToken0Out, uint128(a.out / 2 + 1), what, t);
        ran_ = true;
    }

    function _assertDueBacklogExactOut(bool isToken0Out, uint128 target, string memory what, Tally memory t) internal {
        (bool okIn, uint128 needIn, uint128 delivered) = _simulatedIn(isToken0Out, target);
        if (okIn) {
            _assertExactOutKept(isToken0Out, target, needIn, delivered, 0, string.concat(what, ", exact-out"), t);
        }
        (bool okPath, uint128 pathIn) = _pathIn(isToken0Out, target);
        if (!okPath || pathIn == 0) return;
        Act memory b = _routeChecked(isToken0Out, pathIn, target, true, string.concat(what, ", routed exact-out"));
        assertTrue(b.ok, string.concat(what, ": the routed exact-out swap of the path input lands"));
        assertGe(b.out, target, string.concat(what, ": with the path input, the router delivers the target"));
        _tallyFloor(t, target, b.out);
    }

    function _poolQuoteBehindDueBacklog(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isToken0Out), " out, behind due liquidations");
        _openShape(s);
        if (!_backlog(BACKLOG_INSIDE_THE_BUDGET, false)) return false;
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / (200 + seed % 800));
        (bool quoted, uint128 q) = _quotedOut(isToken0Out, amountIn);
        if (!quoted) {
            why = "the pool does not quote";
            return false;
        }
        Act memory a = _swapChecked(isToken0Out, amountIn, 0, 0, 0, what);
        console2.log(string.concat("BEHIND-DUE|", what, "|the pool's quote, the swap's delivery"), uint256(q), a.out);
        assertTrue(a.ok, string.concat(what, ": the swap lands once its preamble settles the due ticks"));
        // the exact quote settles the due liquidations first, then quotes: the Quoter's simulation
        (bool simulated, uint128 qs) = _simulatedOut(isToken0Out, amountIn);
        assertTrue(simulated, string.concat(what, ": the simulation quotes"));
        assertEq(qs, a.out, string.concat(what, ": the simulation settles the due liquidations, then quotes the swap"));
        // the pool's quote prices the pool without them: once they are settled, it is the swap to the wei
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        (bool settledQuoted, uint128 qSettled) = _quotedOut(isToken0Out, amountIn);
        vm.revertToStateAndDelete(snap);
        assertTrue(settledQuoted, string.concat(what, ": the pool quotes once the due liquidations are settled"));
        assertEq(qSettled, a.out, string.concat(what, ": once they are settled, the pool's quote is the swap"));
        _tallyPromise(t, q, a.out);
        ran_ = true;
    }

    function _assertRefusedLikeTheSwap(address target, bytes memory data, string memory label, Tally memory t)
        internal
    {
        uint256 snap = vm.snapshotState();
        (bool ok, bytes memory reason) = target.call(data);
        vm.revertToStateAndDelete(snap);
        ++t.compared;
        if (ok) ++t.promised;
        else if (bytes4(reason) == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) ++t.refusedQuotes;
        assertFalse(ok, string.concat(label, ": announces no amount for a swap the parked fence refuses"));
        assertEq(
            bytes4(reason),
            IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
            string.concat(label, ": reverts with the swap's error")
        );
    }

    function _assertPairQuotesRefuse(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t) internal {
        address p = address(pair);
        uint128 target = uint128(_reserveOf(isToken0Out) / 1000 + 1);
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteAmountOut(bool,uint128)", isToken0Out, amountIn),
            string.concat(what, ", the pool's quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteAmountOut(bool,uint128,uint16)", isToken0Out, amountIn, uint16(1)),
            string.concat(what, ", the pool's quote capped at 1"),
            t
        );
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteAmountOut(bool,uint128,uint16)", isToken0Out, amountIn, uint16(64)),
            string.concat(what, ", the pool's quote capped at 64"),
            t
        );
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteSwapPlan(bool,uint128)", isToken0Out, amountIn),
            string.concat(what, ", the pool's plan"),
            t
        );
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteAmountIn(bool,uint128)", isToken0Out, target),
            string.concat(what, ", the pool's exact-out quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            p,
            abi.encodeWithSignature("quoteAmountIn(bool,uint128,uint16)", isToken0Out, target, uint16(64)),
            string.concat(what, ", the pool's exact-out quote capped at 64"),
            t
        );
    }

    function _assertQuoterQuotesRefuse(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t)
        internal
    {
        address p = address(pair);
        address tin = address(_tokenIn(isToken0Out));
        uint128 target = uint128(_reserveOf(isToken0Out) / 1000 + 1);
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.quoteAmountOut, (p, tin, amountIn)),
            string.concat(what, ", the Quoter's quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.quoteAmountOutBySalt, (tin, address(_tokenOut(isToken0Out)), 0, amountIn)),
            string.concat(what, ", the Quoter's quote by salt"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.quoteAmountIn, (p, tin, target)),
            string.concat(what, ", the Quoter's exact-out quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.simulateAmountOut, (p, tin, amountIn)),
            string.concat(what, ", the simulation"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.simulateAmountIn, (p, tin, target)),
            string.concat(what, ", the exact-out simulation"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.previewSwapPlan, (p, tin, amountIn)),
            string.concat(what, ", the Quoter's plan"),
            t
        );
        _assertCurveQuotesRefuse(isToken0Out, amountIn, target, what, t);
    }

    function _assertCurveQuotesRefuse(
        bool isToken0Out,
        uint128 amountIn,
        uint128 target,
        string memory what,
        Tally memory t
    ) internal {
        address tin = address(_tokenIn(isToken0Out));
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeWithSignature("getAmountOut(address,address,uint128)", address(pair), tin, amountIn),
            string.concat(what, ", the curve quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeWithSignature("getAmountIn(address,address,uint128)", address(pair), tin, target),
            string.concat(what, ", the curve exact-out quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.getAmountsOut, (amountIn, _path(isToken0Out))),
            string.concat(what, ", the path quote"),
            t
        );
        _assertRefusedLikeTheSwap(
            address(quoter),
            abi.encodeCall(quoter.getAmountsIn, (target, _path(isToken0Out))),
            string.concat(what, ", the path exact-out quote"),
            t
        );
    }

    function _assertTheViewIsTheSwapsFence(bool isToken0Out, string memory what) internal {
        Act memory a = _swapChecked(isToken0Out, uint128(_reserveIn(isToken0Out) / 1000 + 1), 0, 0, 0, what);
        bool refused = !a.ok && a.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector;
        assertEq(
            _p().previewSwapFenced(isToken0Out), refused, string.concat(what, ": the pair's view is the swap's fence")
        );
    }

    function _assertRefusedSwapIsNotQuoted(bool isToken0Out, uint128 amountIn, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        Act memory a = _swapChecked(isToken0Out, amountIn, 0, 0, 0, what);
        if (a.ok || a.err != IUniPoolPairCore.UniPoolPairLiquidationParked.selector) {
            why = "the swap out of the pending side is not refused by the skipped liquidation";
            return false;
        }
        assertTrue(_p().previewSwapFenced(isToken0Out), string.concat(what, ": the pair's view names the fence"));
        _assertPairQuotesRefuse(isToken0Out, amountIn, what, t);
        _assertQuoterQuotesRefuse(isToken0Out, amountIn, what, t);
        _assertTheViewIsTheSwapsFence(!isToken0Out, string.concat(what, ", the other way"));
        _check(what);
        ran_ = true;
    }

    function _parkedSwapQuoteScenario(Shape memory s, bool isX0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        if (!_parkByDrain(s, isX0, seed)) return false;
        uint128 amountIn = uint128(_reserveIn(isX0) / 1000 + seed % 997);
        ran_ = _assertRefusedSwapIsNotQuoted(isX0, amountIn, string.concat(_named(s, isX0), " pending, taken out"), t);
    }

    function _assertTheOpenWayIsSimulated(uint128 amountIn, string memory what, Tally memory t) internal {
        Act memory a = _swapChecked(true, amountIn, 0, 0, 0, what);
        if (!a.ok) return;
        (bool simulated, uint128 qs) = _simulatedOut(true, amountIn);
        assertTrue(simulated, string.concat(what, ": the swap the budget stop leaves open is simulated"));
        assertEq(qs, a.out, string.concat(what, ": the simulation is the swap it leaves open"));
        ++t.openSwaps;
    }

    function _budgetStopSwapQuoteScenario(Shape memory s, bool, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        _openShape(s);
        if (!_backlog(BACKLOG_PAST_THE_BUDGET, true)) return false;
        string memory what = string.concat(_named(s, false), " pending past the tick budget");
        uint128 amountIn = uint128(_reserveIn(false) / 1000 + seed % 997);
        ran_ = _assertRefusedSwapIsNotQuoted(false, amountIn, string.concat(what, ", taken out"), t);
        if (ran_) _assertTheOpenWayIsSimulated(uint128(_reserveIn(true) / 1000 + seed % 997), what, t);
    }

    function _assertOneTransactionRefused(
        HumanSpecQuoteThenSwapActor actor,
        bool isToken0Out,
        uint128 amountIn,
        string memory what,
        Tally memory t
    ) internal {
        address tin = address(_tokenIn(isToken0Out));
        address tout = address(_tokenOut(isToken0Out));
        uint256 snap = vm.snapshotState();
        try actor.quoteThenSwap(quoter, address(pair), tin, tout, isToken0Out, amountIn) {
            assertTrue(false, string.concat(what, ": the quote then swap of a refused swap goes through"));
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                string.concat(what, ": the simulation refuses as the swap does")
            );
        }
        try actor.quoteInThenSwap(
            quoter, address(pair), tin, tout, isToken0Out, uint128(_reserveOf(isToken0Out) / 1000)
        ) {
            assertTrue(false, string.concat(what, ": the exact-out quote then swap of a refused swap goes through"));
        } catch (bytes memory reason) {
            assertEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                string.concat(what, ": the exact-out simulation refuses as the swap does")
            );
        }
        vm.revertToStateAndDelete(snap);
        t.refusedQuotes += 2;
    }

    function _assertOneTransactionExact(
        HumanSpecQuoteThenSwapActor actor,
        bool isToken0Out,
        uint128 amountIn,
        uint256 alone,
        string memory what,
        Tally memory t
    ) internal {
        _assertOneTransactionExactIn(actor, isToken0Out, amountIn, alone, what, t);
        _assertOneTransactionExactOut(actor, isToken0Out, uint128(alone / 2 + 1), string.concat(what, ", exact-out"), t);
    }

    function _assertOneTransactionExactIn(
        HumanSpecQuoteThenSwapActor actor,
        bool isToken0Out,
        uint128 amountIn,
        uint256 alone,
        string memory what,
        Tally memory t
    ) internal {
        uint256 snap = vm.snapshotState();
        (uint128 quoted, uint256 delivered) = actor.quoteThenSwap(
            quoter,
            address(pair),
            address(_tokenIn(isToken0Out)),
            address(_tokenOut(isToken0Out)),
            isToken0Out,
            amountIn
        );
        console2.log(string.concat("ONE-TX|", what, "|quoted, delivered"), uint256(quoted), delivered);
        assertEq(delivered, quoted, string.concat(what, ": the swap delivers exactly the simulated quote"));
        assertEq(delivered, alone, string.concat(what, ": the quote and swap deliver what the swap alone does"));
        _tallyPromise(t, quoted, delivered);
        _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _assertOneTransactionExactOut(
        HumanSpecQuoteThenSwapActor actor,
        bool isToken0Out,
        uint128 target,
        string memory what,
        Tally memory t
    ) internal {
        uint256 snap = vm.snapshotState();
        (uint128 promised, uint256 delivered) = actor.quoteInThenSwap(
            quoter, address(pair), address(_tokenIn(isToken0Out)), address(_tokenOut(isToken0Out)), isToken0Out, target
        );
        assertEq(delivered, promised, string.concat(what, ": the swap delivers exactly the simulated output"));
        assertGe(delivered, target, string.concat(what, ": the swap delivers at least the target"));
        _tallyPromise(t, promised, delivered);
        _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _sameTransactionScenario(Shape memory s, bool isToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isToken0Out), " out, quote and swap in one transaction");
        _openShape(s);
        if (!_backlog(BACKLOG_PAST_THE_BUDGET, true)) return false;
        HumanSpecQuoteThenSwapActor actor = new HumanSpecQuoteThenSwapActor();
        uint128 amountIn = uint128(_reserveIn(isToken0Out) / (100 + seed % 900));
        _tokenIn(isToken0Out).mint(address(actor), _reserveIn(isToken0Out));
        Act memory alone = _swapChecked(isToken0Out, amountIn, 0, 0, 0, what);
        if (!alone.ok && alone.err == IUniPoolPairCore.UniPoolPairLiquidationParked.selector) {
            _assertOneTransactionRefused(actor, isToken0Out, amountIn, what, t);
            ran_ = true;
        } else if (alone.ok) {
            _assertOneTransactionExact(actor, isToken0Out, amountIn, alone.out, what, t);
            ran_ = true;
        } else {
            why = "the swap is refused for another reason than the skipped liquidation";
        }
    }

    function _lendAct(address who, bool isToken0, uint256 assets) internal returns (Act memory a_) {
        MockERC20Flex tin = isToken0 ? token0 : token1;
        tin.mint(who, assets);
        vm.prank(who);
        tin.approve(address(pair), type(uint256).max);
        uint256 before = tin.balanceOf(who);
        vm.prank(who);
        try pair.lendAssets(isToken0, uint128(assets), address(0)) returns (uint128 shares, uint128 booked) {
            (a_.ok, a_.returnedOut, a_.returnedIn) = (true, shares, booked);
        } catch (bytes memory reason) {
            a_.err = bytes4(reason);
        }
        a_.spent = before - tin.balanceOf(who);
    }

    function _lendChecked(address who, bool isToken0, uint256 assets, string memory what)
        internal
        returns (Act memory a_)
    {
        uint256 snap = vm.snapshotState();
        a_ = _lendAct(who, isToken0, assets);
        if (a_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _lendHistory(bool side, uint256 seed) internal {
        _lendAct(theLender, side, _p().getMaxLendAssets(side) / 3);
        _placeKind(bob, side, uint128(BOOK_UNITS * _unit(side) + seed % 997), _restTick(side, 2), 2);
        if ((seed >> 4) % 2 == 0) _hotRates(side, 30_000);
        if (!_borrowSide(side, 8, 2.5e18)) _borrowSide(side, 8, 1.5e18);
        _nextBlock(30 days + (seed >> 8) % 170 days);
        pair.updateState();
        _check("the lend history");
    }

    function _largestLendAccepted(bool side, uint256 shown, uint256 share, string memory what)
        internal
        returns (uint256 lo_)
    {
        lo_ = shown;
        uint256 hi = shown + 2 * share + 1;
        Act memory top = _lendChecked(dave, side, hi, what);
        assertFalse(top.ok, string.concat(what, ": two share prices past the maximum shown, the lend is refused"));
        assertEq(
            top.err,
            IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector,
            string.concat(what, ": the lend past the maximum is refused by the lend budget")
        );
        while (hi - lo_ > 1) {
            uint256 mid = lo_ + (hi - lo_) / 2;
            if (_lendChecked(dave, side, mid, what).ok) lo_ = mid;
            else hi = mid;
        }
    }

    function _assertTheLendMaximumIsAccepted(bool side, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        uint256 shown = _p().getMaxLendAssets(side);
        if (shown == 0) {
            why = "nothing can be lent";
            return false;
        }
        uint256 share = _supplyToken(side).previewMint(1);
        Act memory a = _lendChecked(dave, side, shown, string.concat(what, ", the maximum shown"));
        assertTrue(a.ok, string.concat(what, ": the lend maximum shown is accepted"));
        assertEq(a.spent, shown, string.concat(what, ": the lend of the maximum takes the maximum"));
        uint256 accepted = _largestLendAccepted(side, shown, share, what);
        console2.log(
            string.concat("LEND-MAX|", what, "|shown, largest accepted, price of one share"), shown, accepted, share
        );
        console2.log(
            string.concat("LEND-MAX|", what, "|value of 1e27 shares"), _supplyToken(side).convertToAssets(1e27)
        );
        assertLe(
            accepted - shown, share, string.concat(what, ": the view shows at most one share price less than accepted")
        );
        ++t.compared;
        if (accepted > shown) ++t.floorsAbove;
        if (accepted - shown > t.widestFloor) t.widestFloor = accepted - shown;
        ran_ = true;
    }

    function _depositAct(IERC4626 vault, bool side, uint256 assets) internal returns (bool ok_, uint256 minted_) {
        MockERC20Flex tin = side ? token0 : token1;
        tin.mint(dave, assets);
        vm.prank(dave);
        tin.approve(address(vault), type(uint256).max);
        vm.prank(dave);
        try vault.deposit(assets, dave) returns (uint256 shares) {
            (ok_, minted_) = (true, shares);
        } catch { }
    }

    function _mintAct(IERC4626 vault, bool side, uint256 shares, uint256 budget)
        internal
        returns (bool ok_, uint256 paid_)
    {
        MockERC20Flex tin = side ? token0 : token1;
        tin.mint(dave, budget);
        vm.prank(dave);
        tin.approve(address(vault), type(uint256).max);
        uint256 before = tin.balanceOf(dave);
        vm.prank(dave);
        try vault.mint(shares, dave) returns (uint256) {
            ok_ = true;
        } catch { }
        paid_ = before - tin.balanceOf(dave);
    }

    function _assertDepositPreviewKept(IERC4626 vault, bool side, string memory what, Tally memory t) internal {
        uint256 assets = vault.maxDeposit(dave);
        if (assets == 0) return;
        uint256 promised = vault.previewDeposit(assets);
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 minted) = _depositAct(vault, side, assets);
        uint256 held = vault.balanceOf(dave);
        if (ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(ok, string.concat(what, ": a deposit of the maximum the supply token shows is accepted"));
        assertGe(minted, promised, string.concat(what, ": the deposit mints at least the shares its preview shows"));
        assertEq(held, minted, string.concat(what, ": the deposit's shares are held"));
        ++t.compared;
    }

    function _assertMintPreviewKept(IERC4626 vault, bool side, string memory what, Tally memory t) internal {
        uint256 shares = vault.maxMint(dave);
        if (shares == 0) return;
        uint256 promised = vault.previewMint(shares);
        uint256 snap = vm.snapshotState();
        (bool ok, uint256 paid) = _mintAct(vault, side, shares, promised * 2 + 10);
        uint256 held = vault.balanceOf(dave);
        if (ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(ok, string.concat(what, ": a mint of the maximum the supply token shows is accepted"));
        assertLe(paid, promised, string.concat(what, ": the mint takes no more than its preview shows"));
        assertEq(held, shares, string.concat(what, ": the mint gives the shares asked"));
        ++t.compared;
    }

    function _assertRedeemPreviewKept(IERC4626 vault, bool side, string memory what, Tally memory t) internal {
        uint256 shares = FixedPointMathLib.min(vault.maxRedeem(theLender), vault.balanceOf(theLender) / 2 + 1);
        if (shares == 0) return;
        uint256 promised = vault.previewRedeem(shares);
        MockERC20Flex tout = side ? token0 : token1;
        uint256 snap = vm.snapshotState();
        uint256 before = tout.balanceOf(theLender);
        vm.prank(theLender);
        bool ok;
        try vault.redeem(shares, theLender, theLender) returns (uint256) {
            ok = true;
        } catch { }
        uint256 paid = tout.balanceOf(theLender) - before;
        if (ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(ok, string.concat(what, ": a redeem the supply token admits is accepted"));
        assertGe(paid, promised, string.concat(what, ": the redeem pays at least its preview"));
        ++t.compared;
    }

    function _assertWithdrawPreviewKept(IERC4626 vault, string memory what, Tally memory t) internal {
        uint256 assets = vault.maxWithdraw(theLender) / 2;
        if (assets == 0) return;
        uint256 promised = vault.previewWithdraw(assets);
        uint256 snap = vm.snapshotState();
        uint256 before = vault.balanceOf(theLender);
        vm.prank(theLender);
        bool ok;
        try vault.withdraw(assets, theLender, theLender) returns (uint256) {
            ok = true;
        } catch { }
        uint256 burned = before - vault.balanceOf(theLender);
        if (ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(ok, string.concat(what, ": a withdrawal the supply token admits is accepted"));
        assertLe(burned, promised, string.concat(what, ": the withdrawal burns no more than its preview"));
        ++t.compared;
    }

    function _lendQuotesScenario(Shape memory s, bool side, uint256 seed, Tally memory t) internal returns (bool ran_) {
        string memory what = string.concat(_named(s, side), " lent");
        _openShape(s);
        _lendHistory(side, seed);
        IERC4626 vault = _supplyToken(side);
        assertEq(vault.maxDeposit(dave), _p().getMaxLendAssets(side), string.concat(what, ": the vault shows the pool"));
        _assertDepositPreviewKept(vault, side, string.concat(what, ", the vault's deposit"), t);
        _assertMintPreviewKept(vault, side, string.concat(what, ", the vault's mint"), t);
        _assertRedeemPreviewKept(vault, side, string.concat(what, ", the vault's redeem"), t);
        _assertWithdrawPreviewKept(vault, string.concat(what, ", the vault's withdrawal"), t);
        ran_ = _assertTheLendMaximumIsAccepted(side, what, t);
    }

    function _borrowAct(bool isToken0, int24 tick, uint256 amount)
        internal
        returns (Act memory a_, bytes memory reason_)
    {
        BorrowParams memory bp = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({
                amountOut: uint128(amount), liquidationTick: tick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        MockERC20Flex debt = isToken0 ? token0 : token1;
        uint256 before = debt.balanceOf(borrower);
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            a_.ok = true;
        } catch (bytes memory reason) {
            (a_.err, reason_) = (bytes4(reason), reason);
        }
        a_.out = debt.balanceOf(borrower) - before;
    }

    function _unmodelledGate(bytes4 err) internal pure returns (bool unmodelled_) {
        unmodelled_ = err == IUniPoolPairCore.UniPoolPairBorrowCostBelowSwap.selector
            || err == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
            || err == IUniPoolPairCore.UniPoolPairCollateralReserveOverflow.selector
            || err == IUniPoolPairCore.UniPoolPairCollateralOverflow.selector
            || err == IUniPoolPairCore.UniPoolPairCollateralBelowMinimum.selector
            || err == IUniPoolPairCore.UniPoolPairBorrowBelowMinimum.selector;
    }

    function _args(bytes memory reason) internal pure returns (bytes memory args_) {
        args_ = new bytes(reason.length - 4);
        for (uint256 i; i < args_.length; ++i) {
            args_[i] = reason[i + 4];
        }
    }

    function _assertCapacityRefusal(bytes memory reason, uint256 room, string memory what) internal pure {
        assertGe(reason.length, 4, string.concat(what, ": the unit past the room is refused with a reason"));
        bytes4 err = bytes4(reason);
        if (err == IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector) {
            (,,, uint256 available) = abi.decode(_args(reason), (bool, int24, uint256, uint256));
            assertEq(available, room, string.concat(what, ": the refusal names the room the view showed"));
            return;
        }
        assertTrue(
            err == IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector
                || err == IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector,
            string.concat(what, ": the unit past the room is refused by a capacity gate")
        );
    }

    function _assertRoomIsAvailable(bool isToken0, int24 tick, uint256 room, string memory what, Tally memory t)
        internal
        returns (bool lands_)
    {
        uint256 snap = vm.snapshotState();
        (Act memory a,) = _borrowAct(isToken0, tick, room);
        if (a.ok) _check(what);
        vm.revertToStateAndDelete(snap);
        if (!a.ok) {
            console2.log(string.concat("ROOM-OTHER-GATE|", what, "|room, error"), room, uint256(uint32(a.err)));
            assertTrue(_unmodelledGate(a.err), string.concat(what, ": the room shown is refused by the capacity"));
            ++t.otherGates;
            return false;
        }
        assertEq(a.out, room, string.concat(what, ": the borrower receives the whole room shown"));
        snap = vm.snapshotState();
        (Act memory over, bytes memory reason) = _borrowAct(isToken0, tick, room + 1);
        vm.revertToStateAndDelete(snap);
        assertFalse(over.ok, string.concat(what, ": one unit past the room shown is refused"));
        _assertCapacityRefusal(reason, room, what);
        ++t.compared;
        lands_ = true;
    }

    function _lendersOn(bool isToken0, uint256 seed) internal {
        _lendAct(theLender, isToken0, _p().getMaxLendAssets(isToken0) / 2);
        _placeKind(carol, isToken0, uint128(BOOK_UNITS * _unit(isToken0) + seed % 991), _restTick(isToken0, 2), 2);
        _placeKind(carol, isToken0, uint128(BOOK_UNITS * _unit(isToken0) / 3), _restTick(isToken0, 4), 2);
        _check("lenders in place");
    }

    function _borrowRoom(Shape memory s, bool isToken0, uint256 seed, Tally memory t, bool withLends)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isToken0), withLends ? " borrowed, lenders in" : " borrowed");
        _openShape(s);
        if (withLends) _lendersOn(isToken0, seed);
        MockERC20Flex collateral = isToken0 ? token1 : token0;
        collateral.mint(borrower, _reserveOf(!isToken0) * 1000);
        vm.prank(borrower);
        collateral.approve(address(pair), type(uint256).max);
        int24 base = _borrowParams(isToken0, 0, 0).loanParams.liquidationTick;
        uint256 step = 1 + seed % 3;
        for (uint256 j = 1; j <= 36; j += step) {
            int24 tick = base + int24(int256(j));
            uint256 room = _room(tick, isToken0);
            if (room < 2 * _minOf(isToken0) || room >= type(uint128).max) continue;
            string memory label = string.concat(what, ", tick +", vm.toString(j));
            if (!_assertRoomIsAvailable(isToken0, tick, room, label, t)) continue;
            ran_ = true;
            if (room / 2 >= 2 * _minOf(isToken0)) {
                _borrowAct(isToken0, tick, room / 2);
                _check(label);
            }
        }
        if (!ran_) why = "no room was borrowable";
    }

    function _borrowRoomScenario(Shape memory s, bool isToken0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        ran_ = _borrowRoom(s, isToken0, seed, t, false);
    }

    function _borrowRoomWithLendsScenario(Shape memory s, bool isToken0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        ran_ = _borrowRoom(s, isToken0, seed, t, true);
    }

    function _allowManager(address who) internal {
        vm.startPrank(who);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(manager), type(uint160).max, type(uint48).max);
        vm.stopPrank();
    }

    function _mintPosition(address who, int24 tick, uint128 amount0, uint128 amount1)
        internal
        returns (uint256 tokenId_)
    {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits[0] = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0, amount1Max: amount1, minShares: 0
        });
        vm.prank(who);
        try manager.mint(address(pair), deposits, who, vm.getBlockTimestamp()) returns (uint256 id, uint256, uint256) {
            tokenId_ = id;
        } catch { }
    }

    function _legCloses(int24 tick, uint256 fractionWad)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegClose[] memory closes_)
    {
        closes_ = new IUniPoolLiquidityPositionManager.LegClose[](1);
        closes_[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: fractionWad });
    }

    function _previewDeposit(int24 tick, uint128 max0, uint128 max1)
        internal
        view
        returns (bool ok_, uint256 shares_, uint256 amount0_, uint256 amount1_)
    {
        try _p().previewLiquidityDeposit(tick, max0, max1) returns (uint256 shares, uint256 a0, uint256 a1) {
            (ok_, shares_, amount0_, amount1_) = (true, shares, a0, a1);
        } catch { }
    }

    function _depositLiquidity(address who, int24 tick, uint128 max0, uint128 max1, uint256 minShares)
        internal
        returns (Legs memory pulled_, uint256 minted_)
    {
        token0.mint(who, max0);
        token1.mint(who, max1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        try pair.placeLiquidity(tick, max0, max1, uint128(minShares), address(0)) returns (
            uint128 shares, uint128, uint128
        ) {
            (pulled_.ok, minted_) = (true, shares);
        } catch { }
        vm.stopPrank();
        pulled_.amount0 = b0 - token0.balanceOf(who);
        pulled_.amount1 = b1 - token1.balanceOf(who);
    }

    function _assertDepositKept(address who, int24 tick, uint128 max0, uint128 max1, string memory what, Tally memory t)
        internal
        returns (bool landed_)
    {
        (bool previewed, uint256 shares, uint256 p0, uint256 p1) = _previewDeposit(tick, max0, max1);
        (Legs memory pulled, uint256 minted) = _depositLiquidity(who, tick, max0, max1, previewed ? shares : 0);
        landed_ = pulled.ok;
        if (landed_) _check(what);
        if (!previewed) {
            ++t.refusedQuotes;
            return landed_;
        }
        if (p0 != 0 && p1 != 0) ++t.bothTokens;
        assertTrue(pulled.ok, string.concat(what, ": a previewed deposit lands with the previewed shares as its floor"));
        assertGe(minted, shares, string.concat(what, ": the deposit mints at least the previewed shares"));
        assertLe(pulled.amount0, p0, string.concat(what, ": the deposit pulls no more token0 than previewed"));
        assertLe(pulled.amount1, p1, string.concat(what, ": the deposit pulls no more token1 than previewed"));
        assertEq(minted, shares, string.concat(what, ": the deposit mints exactly the previewed shares"));
        assertEq(pulled.amount0, p0, string.concat(what, ": the deposit pulls exactly the previewed token0"));
        assertEq(pulled.amount1, p1, string.concat(what, ": the deposit pulls exactly the previewed token1"));
        ++t.compared;
    }

    function _closeChecked(address who, int24 tick, uint256 fractionWad, string memory what)
        internal
        returns (Legs memory l_)
    {
        uint256 snap = vm.snapshotState();
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256, uint256) {
            l_.ok = true;
        } catch { }
        l_.amount0 = token0.balanceOf(who) - b0;
        l_.amount1 = token1.balanceOf(who) - b1;
        if (l_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _managerCloseChecked(uint256 tokenId, int24 tick, uint256 fractionWad, string memory what)
        internal
        returns (Legs memory l_)
    {
        uint256 snap = vm.snapshotState();
        uint256 b0 = token0.balanceOf(dave);
        uint256 b1 = token1.balanceOf(dave);
        vm.prank(dave);
        try manager.close(tokenId, _legCloses(tick, fractionWad), dave, vm.getBlockTimestamp()) returns (
            uint256, uint256
        ) {
            l_.ok = true;
        } catch { }
        l_.amount0 = token0.balanceOf(dave) - b0;
        l_.amount1 = token1.balanceOf(dave) - b1;
        if (l_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _assertCloseLegs(Legs memory l, uint256 p0, uint256 p1, string memory what, Tally memory t) internal pure {
        assertTrue(l.ok, string.concat(what, ": a previewed close lands"));
        assertGe(l.amount0, p0, string.concat(what, ": the close pays at least the previewed token0"));
        assertGe(l.amount1, p1, string.concat(what, ": the close pays at least the previewed token1"));
        assertEq(l.amount0, p0, string.concat(what, ": the close pays exactly the previewed token0"));
        assertEq(l.amount1, p1, string.concat(what, ": the close pays exactly the previewed token1"));
        ++t.compared;
    }

    function _assertCloseKept(address who, int24 tick, uint256 fractionWad, string memory what, Tally memory t)
        internal
    {
        (uint256 p0, uint256 p1) = _p().previewLiquidityClose(who, tick, fractionWad);
        if (p0 + p1 == 0) return;
        _assertCloseLegs(_closeChecked(who, tick, fractionWad, what), p0, p1, what, t);
    }

    function _assertManagerCloseKept(
        uint256 tokenId,
        int24 tick,
        uint256 fractionWad,
        string memory what,
        Tally memory t
    ) internal {
        (uint256 p0, uint256 p1) = manager.previewClose(tokenId, _legCloses(tick, fractionWad));
        if (p0 + p1 == 0) return;
        _assertCloseLegs(_managerCloseChecked(tokenId, tick, fractionWad, what), p0, p1, what, t);
    }

    function _assertEveryClose(int24 tick, uint256 tokenId, string memory what, Tally memory t) internal {
        uint256[3] memory fractions = [uint256(1e18), 0.5e18, 0.37e18 + 12_345];
        for (uint256 i; i < fractions.length; ++i) {
            string memory share = string.concat(" closes ", vm.toString(fractions[i]));
            _assertCloseKept(bob, tick, fractions[i], string.concat(what, ", Bob", share), t);
            _assertCloseKept(carol, tick, fractions[i], string.concat(what, ", Carol", share), t);
            if (tokenId != 0) {
                _assertManagerCloseKept(tokenId, tick, fractions[i], string.concat(what, ", Dave's position", share), t);
            }
        }
    }

    function _fillShare(bool isToken0Out, int24 tick, uint256 percent) internal returns (bool filled_) {
        (bool quoted,, uint128 used) = _quotedFill(isToken0Out, tick, uint128(_reserveIn(isToken0Out)));
        if (!quoted) return false;
        uint128 amountIn =
            percent >= 100 ? uint128(_reserveIn(isToken0Out)) : uint128(uint256(used) * percent / 100 + 1);
        filled_ = _fillAct(isToken0Out, tick, amountIn, 0).ok;
        if (filled_) _check("a fill of the liquidity order");
    }

    function _liquidityQuotesScenario(Shape memory s, bool inputIsToken0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, inputIsToken0), " liquidity order");
        _openShape(s);
        _allowManager(dave);
        int24 tick = _restTick(inputIsToken0, seed % 3);
        uint128 size = uint128(BOOK_UNITS * _unit(inputIsToken0) + seed % 9973);
        uint128 more = size / 3 + 17;
        if (!_assertDepositKept(
                bob, tick, inputIsToken0 ? size : 0, inputIsToken0 ? 0 : size, string.concat(what, ", Bob's deposit"), t
            )) {
            why = "the first deposit did not land";
            return false;
        }
        _assertDepositKept(
            carol, tick, inputIsToken0 ? more : 0, inputIsToken0 ? 0 : more, string.concat(what, ", Carol's deposit"), t
        );
        uint256 tokenId = _mintPosition(dave, tick, inputIsToken0 ? more : 0, inputIsToken0 ? 0 : more);
        _assertEveryClose(tick, tokenId, string.concat(what, ", resting"), t);
        if (_fillShare(inputIsToken0, tick, 20 + seed % 60)) {
            _assertEveryClose(tick, tokenId, string.concat(what, ", partly filled"), t);
            _assertDepositKept(
                theLender, tick, size, size, string.concat(what, ", the lender's deposit of both tokens"), t
            );
        }
        if (_fillShare(inputIsToken0, tick, 100)) _assertEveryClose(tick, tokenId, string.concat(what, ", filled"), t);
        _nextBlock(1 hours + seed % 1 days);
        _assertEveryClose(tick, tokenId, string.concat(what, ", later"), t);
        ran_ = true;
    }

    function _settledSpotTick() internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        tick_ = _spotTick();
        vm.revertToStateAndDelete(snap);
    }

    function _previewDepositVerdict(int24 tick, uint128 max0, uint128 max1)
        internal
        view
        returns (Legs memory legs_, bytes4 err_, uint256 shares_)
    {
        try _p().previewLiquidityDeposit(tick, max0, max1) returns (uint256 shares, uint256 a0, uint256 a1) {
            (legs_.ok, legs_.amount0, legs_.amount1, shares_) = (true, a0, a1, shares);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
    }

    function _depositVerdict(address who, int24 tick, uint128 max0, uint128 max1, string memory what)
        internal
        returns (Legs memory legs_, bytes4 err_, uint256 shares_)
    {
        uint256 snap = vm.snapshotState();
        token0.mint(who, max0);
        token1.mint(who, max1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        try pair.placeLiquidity(tick, max0, max1, 0, address(0)) returns (uint128 shares, uint128, uint128) {
            (legs_.ok, shares_) = (true, shares);
        } catch (bytes memory reason) {
            err_ = bytes4(reason);
        }
        vm.stopPrank();
        (legs_.amount0, legs_.amount1) = (b0 - token0.balanceOf(who), b1 - token1.balanceOf(who));
        if (legs_.ok) _check(what);
        vm.revertToStateAndDelete(snap);
    }

    function _assertDepositVerdictKept(int24 tick, uint128 max0, uint128 max1, string memory what, Tally memory t)
        internal
    {
        (Legs memory p, bytes4 previewErr, uint256 previewed) = _previewDepositVerdict(tick, max0, max1);
        (Legs memory d, bytes4 depositErr, uint256 minted) = _depositVerdict(theLender, tick, max0, max1, what);
        assertEq(p.ok, d.ok, string.concat(what, ": the preview admits exactly the deposits that land"));
        assertEq(previewErr, depositErr, string.concat(what, ": the preview refuses with the deposit's error"));
        assertEq(previewed, minted, string.concat(what, ": the deposit mints exactly the previewed shares"));
        assertEq(p.amount0, d.amount0, string.concat(what, ": the deposit pulls exactly the previewed token0"));
        assertEq(p.amount1, d.amount1, string.concat(what, ": the deposit pulls exactly the previewed token1"));
        if (!d.ok) ++t.refusedQuotes;
        else ++t.compared;
        if (d.ok && d.amount0 != 0 && d.amount1 != 0) ++t.bothTokens;
    }

    function _scanTicks(int24 live, int24 settled) internal pure returns (int24[] memory ticks_) {
        int24 low = live < settled ? live : settled;
        int24 high = live < settled ? settled : live;
        int24[7] memory picks = [low - 1, low, low + 1, low + (high - low) / 2, high - 1, high, high + 1];
        bool[7] memory repeated;
        uint256 n;
        for (uint256 i; i < picks.length; ++i) {
            for (uint256 j; j < i; ++j) {
                if (picks[j] == picks[i]) repeated[i] = true;
            }
            if (!repeated[i]) ++n;
        }
        ticks_ = new int24[](n);
        n = 0;
        for (uint256 i; i < picks.length; ++i) {
            if (!repeated[i]) ticks_[n++] = picks[i];
        }
    }

    function _assertDepositsAroundTheSettle(int24 cell0, int24 cell1, string memory what, Tally memory t) internal {
        int24 live = _spotTick();
        int24 settled = _settledSpotTick();
        console2.log(string.concat("SETTLE-FIRST|", what, "|live spot tick"), int256(live));
        console2.log(string.concat("SETTLE-FIRST|", what, "|settled spot tick"), int256(settled));
        if (live != settled) ++t.spotMoves;
        uint128 size0 = uint128(BOOK_UNITS * _unit(true) + 7919);
        uint128 size1 = uint128(BOOK_UNITS * _unit(false) + 7907);
        int24[] memory ticks = _scanTicks(live, settled);
        for (uint256 i; i < ticks.length; ++i) {
            string memory at = string.concat(what, ", tick ", vm.toString(int256(ticks[i])));
            _assertDepositVerdictKept(ticks[i], size0, 0, string.concat(at, ", token0"), t);
            _assertDepositVerdictKept(ticks[i], 0, size1, string.concat(at, ", token1"), t);
        }
        _assertDepositVerdictKept(cell0, size0, size1, string.concat(what, ", a join of the token0 cell"), t);
        _assertDepositVerdictKept(cell1, size0, size1, string.concat(what, ", a join of the token1 cell"), t);
    }

    function _liquidityCellsAroundTheSpot(uint256 seed) internal returns (int24 cell0_, int24 cell1_, uint256 id_) {
        _allowManager(dave);
        cell0_ = _restTick(true, 0);
        cell1_ = _restTick(false, 0);
        uint128 size0 = uint128(BOOK_UNITS * _unit(true) + seed % 9973);
        uint128 size1 = uint128(BOOK_UNITS * _unit(false) + seed % 9967);
        _depositLiquidity(bob, cell0_, size0, 0, 0);
        _depositLiquidity(carol, cell0_, size0 / 3 + 17, 0, 0);
        id_ = _mintPosition(dave, cell0_, size0 / 3 + 17, 0);
        _depositLiquidity(theLender, cell1_, 0, size1, 0);
        _fillShare(true, cell0_, 20 + seed % 60);
        _fillShare(false, cell1_, 20 + (seed >> 8) % 60);
    }

    function _assertClosesAroundTheSettle(int24 cell0, int24 cell1, uint256 id, string memory what, Tally memory t)
        internal
    {
        _assertEveryClose(cell0, id, string.concat(what, ", the token0 cell"), t);
        _assertCloseKept(theLender, cell1, 1e18, string.concat(what, ", the token1 cell, the lender closes all"), t);
        _assertCloseKept(
            theLender, cell1, 0.37e18 + 12_345, string.concat(what, ", the token1 cell, the lender closes a part"), t
        );
    }

    function _liquidityQuotesBehindDueLiquidationsScenario(Shape memory s, bool isX0, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, isX0), " loan due, liquidity order previews");
        _openShape(s);
        (int24 cell0, int24 cell1, uint256 id) = _liquidityCellsAroundTheSpot(seed);
        _hotRates(isX0, 100_000);
        if (!_borrowSide(isX0, 20, 0.01e18) && !_borrowSide(isX0, 100, 0.01e18)) {
            why = "no loan opened next to the frontier";
            return false;
        }
        for (uint256 i; i < 24 && _dueTicks() == 0; ++i) {
            _nextBlock(7 days);
            pair.updateState();
        }
        if (_dueTicks() == 0) {
            why = "no liquidation came due that the walk settles";
            return false;
        }
        _check("due liquidations in place");
        _assertDepositsAroundTheSettle(cell0, cell1, what, t);
        _assertClosesAroundTheSettle(cell0, cell1, id, what, t);
        ran_ = true;
    }

    function _liquidityQuotesPastTheTickBudgetScenario(Shape memory s, bool, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_shapeName(s), ", past the tick budget, liquidity order previews");
        _openShape(s);
        (int24 cell0, int24 cell1, uint256 id) = _liquidityCellsAroundTheSpot(seed);
        if (!_backlog(BACKLOG_PAST_THE_BUDGET, true)) return false;
        _assertDepositsAroundTheSettle(cell0, cell1, what, t);
        _assertClosesAroundTheSettle(cell0, cell1, id, what, t);
        ran_ = true;
    }

    function _repegQuote() internal view returns (RepegQuote memory q_) {
        (q_.available, q_.scale, q_.virtualPrice, q_.gatePassed, q_.valueLost, q_.donation0, q_.donation1) =
            _p().previewRepeg();
    }

    function _forcedEvent(Vm.Log[] memory logs)
        internal
        view
        returns (bool found_, uint256 scale_, uint256 virtualPrice_, uint256 valueLost_)
    {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] != IUniPoolPairCore.RepegForced.selector) continue;
            (, scale_,,, virtualPrice_,, valueLost_) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256, uint256));
            found_ = true;
        }
    }

    function _assertForcedRepegKept(RepegQuote memory q, string memory what, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        vm.recordLogs();
        bool committed = factory.forceRepeg(_pairList())[0];
        (bool found, uint256 scale, uint256 virtualPrice, uint256 valueLost) = _forcedEvent(vm.getRecordedLogs());
        uint256 scaleAfter = _priceScale();
        if (committed) _check(what);
        vm.revertToStateAndDelete(snap);
        if (!q.available) {
            if (committed) ++t.otherGates;
            return;
        }
        assertTrue(committed, string.concat(what, ": a repeg the preview shows as possible commits"));
        assertTrue(found, string.concat(what, ": the forced repeg is announced"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": the forced repeg moves the scale to the preview's"));
        assertEq(scale, q.scale, string.concat(what, ": the event names the preview's scale"));
        assertEq(virtualPrice, q.virtualPrice, string.concat(what, ": the forced repeg lands on the preview's price"));
        assertEq(valueLost, q.valueLost, string.concat(what, ": the forced repeg costs the LPs what the preview says"));
        ++t.compared;
    }

    function _assertDonationKept(RepegQuote memory q, bool donateToken0, string memory what, Tally memory t) internal {
        uint256 amount = donateToken0 ? q.donation0 : q.donation1;
        if (amount == 0 || amount >= type(uint128).max) return;
        MockERC20Flex tok = donateToken0 ? token0 : token1;
        uint256 snap = vm.snapshotState();
        tok.mint(donor, amount);
        vm.prank(donor);
        tok.approve(address(pair), type(uint256).max);
        bool committed;
        vm.prank(donor);
        try _p().repegDonate(donateToken0 ? uint128(amount) : 0, donateToken0 ? 0 : uint128(amount)) returns (bool c) {
            committed = c;
        } catch { }
        uint256 scaleAfter = _priceScale();
        if (committed) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(committed, string.concat(what, ": the donation the preview names funds the repeg"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": the funded repeg moves the scale to the preview's"));
        ++t.compared;
        ++t.donations;
    }

    function _assertTheNextTradeRepegs(RepegQuote memory q, string memory what, Tally memory t) internal {
        uint256 snap = vm.snapshotState();
        Act memory a = _swapAct(true, uint128(_reserveIn(true) / 1_000_000 + 1), 0, 0, 0);
        uint256 scaleAfter = _priceScale();
        if (a.ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertTrue(a.ok, string.concat(what, ": the next trade lands"));
        assertEq(scaleAfter, q.scale, string.concat(what, ": a repeg already paid for commits with the next trade"));
        ++t.compared;
        ++t.nextTrades;
    }

    function _assertRepegQuoteKept(string memory what, Tally memory t) internal returns (bool available_) {
        RepegQuote memory q = _repegQuote();
        console2.log(
            string.concat("REPEG|", what, "|available, gate passed, donation0, donation1"),
            q.available ? 1 : 0,
            q.gatePassed ? 1 : 0,
            q.donation0
        );
        _assertForcedRepegKept(q, what, t);
        if (!q.available) return false;
        if (q.gatePassed) _assertTheNextTradeRepegs(q, string.concat(what, ", next trade"), t);
        _assertDonationKept(q, true, string.concat(what, ", token0 donation"), t);
        _assertDonationKept(q, false, string.concat(what, ", token1 donation"), t);
        available_ = true;
    }

    function _repegScenario(Shape memory s, bool pushToken0Out, uint256 seed, Tally memory t)
        internal
        returns (bool ran_)
    {
        string memory what = string.concat(_named(s, pushToken0Out), " pushed out");
        _openShape(s);
        (,, uint64 maTime) = _p().getRepegParams();
        if (!_otherSwap(uint128(_reserveIn(pushToken0Out) / (5 + seed % 20)), pushToken0Out)) {
            why = "the push did not swap";
            return false;
        }
        uint256[3] memory waits = [uint256(maTime) / 3 + 1, 2 * uint256(maTime), 6 * uint256(maTime) + seed % 3600];
        for (uint256 w; w < waits.length; ++w) {
            uint256 snap = vm.snapshotState();
            _nextBlock(waits[w]);
            if (_assertRepegQuoteKept(string.concat(what, ", ", vm.toString(waits[w]), " s later"), t)) ran_ = true;
            vm.revertToStateAndDelete(snap);
        }
        uint64 buffer = uint64(5e15 + seed % 5e16);
        uint256 snapBuffer = vm.snapshotState();
        if (_withAProfitBuffer(
                2 * uint256(maTime), buffer, string.concat(what, ", profit buffer ", vm.toString(buffer)), t
            )) {
            ran_ = true;
        }
        vm.revertToStateAndDelete(snapBuffer);
        if (_afterAForcedRepeg(2 * uint256(maTime), string.concat(what, ", after a forced repeg"), t)) ran_ = true;
        if (!ran_) why = "no repeg step was available";
    }

    function _withAProfitBuffer(uint256 wait, uint64 buffer, string memory what, Tally memory t)
        internal
        returns (bool ran_)
    {
        (, uint64 step, uint64 maTime) = _p().getRepegParams();
        factory.setRepegParams(buffer, step, maTime, _pairList());
        _nextBlock(wait);
        ran_ = _assertRepegQuoteKept(what, t);
    }

    function _afterAForcedRepeg(uint256 wait, string memory what, Tally memory t) internal returns (bool ran_) {
        _nextBlock(wait);
        if (!factory.forceRepeg(_pairList())[0]) return false;
        _check(what);
        for (uint256 k; k < 3; ++k) {
            _nextBlock(wait);
            if (_assertRepegQuoteKept(string.concat(what, ", step ", vm.toString(k)), t)) ran_ = true;
            if (!factory.forceRepeg(_pairList())[0]) break;
            _check(what);
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract HumanSpecQuotesTest is HumanSpecQuotesFixture {
    function test_swapQuote_neverPromisesMoreThanTheSwap_ordersSimpleLentAndLiquidityOnThePath_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(_swapQuotesScenario, "swap quotes", false);
        assertGe(ran, 2 * CURVES - 2, "the swap quotes are compared on the whole matrix");
        assertGt(t.grownLentWalls, 0, "lent orders that earned interest sit on the path");
        assertGt(t.compared, 0, "quotes are compared with their swaps");
    }

    function testFuzz_swapQuote_neverPromisesMoreThanTheSwap_anyMatrixPair(uint256 seed) public {
        _fuzzShape(_swapQuotesFuzzScenario, "swap quotes", seed, false);
    }

    function test_swapQuote_aBlockLater_theSwapDeliversAtLeastThePoolQuote_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(_staleBlockScenario, "swap quotes a block later", false);
        assertGt(ran, 0, "the quotes are compared a block later");
        assertEq(t.promised, 0, "a block later, no quote promises more than its action delivers");
    }

    function test_swapQuote_behindDueLiquidations_theSimulationIsExact_thePathQuoteIsAFloor_everyCurve() public {
        (, uint256 ran) = _everyShape(_dueBacklogScenario, "swap quotes behind due liquidations", true);
        assertGt(ran, 0, "the quotes are compared behind due liquidations");
    }

    function test_quotesWhileALiquidationIsSkipped_fillsAndSwapsIntoThePendingSideDeliverTheirQuotes_everyCurve()
        public
    {
        (Tally memory t, uint256 ran) =
            _everyShape(_parkedQuotesScenario, "quotes while a liquidation is skipped", true);
        assertGt(ran, 0, "a liquidation is skipped on some curve");
        assertGt(t.grownLentWalls, 0, "a lent order that earned interest rests while the liquidation is skipped");
        assertGt(t.boundByThePark, 0, "the skipped liquidation bounds the fill of a lent order that grew");
        assertEq(t.promised, 0, "a fill of the quoted input delivers at least the quoted output");
    }

    function testFuzz_quotesWhileALiquidationIsSkipped_fillsAndSwapsIntoThePendingSideDeliverTheirQuotes(uint256 seed)
        public
    {
        (Tally memory t,) = _fuzzShape(_parkedQuotesScenario, "quotes while a liquidation is skipped", seed, true);
        assertEq(t.promised, 0, "a fill of the quoted input delivers at least the quoted output");
    }

    function test_exactOutQuote_atTheLowestPriceScales_answersAndItsInputDeliversTheTarget_everyCurve() public {
        (Tally memory t, uint256 ran) =
            _everyShape(_lowPriceScaleExactOutScenario, "exact-out quote at a low price scale", false);
        assertEq(ran, 2 * CURVES, "the exact-out quote is compared on the whole matrix at the lowest price scales");
        assertEq(t.refusedQuotes, 0, "no exact-out quote is refused where the swap delivers");
        assertEq(t.compared, 2 * CURVES * 4 * 2, "the pool's quote and the simulation are swapped, four targets each");
    }

    function testFuzz_exactOutQuote_atTheLowestPriceScales_answersAndItsInputDeliversTheTarget_anyMatrixPair(uint256 seed)
        public
    {
        (Tally memory t, bool ran) =
            _fuzzShape(_lowPriceScaleExactOutScenario, "exact-out quote at a low price scale", seed, false);
        assertTrue(ran, "the exact-out quote is compared at a low price scale");
        assertEq(t.refusedQuotes, 0, "no exact-out quote is refused where the swap delivers");
    }

    function test_fillTickQuote_neverPromisesMoreThanTheFill_threeKindsOfOrders_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(_fillQuotesScenario, "fillTick quotes", false);
        assertGe(ran, 2 * CURVES - 2, "the fill quotes are compared on the whole matrix");
        assertGt(t.grownLentWalls, 0, "lent orders that earned interest are filled");
        assertEq(t.promised, 0, "a fill of the quoted input delivers at least the quoted output");
    }

    function testFuzz_fillTickQuote_neverPromisesMoreThanTheFill_anyMatrixPair(uint256 seed) public {
        (Tally memory t,) = _fuzzShape(_fillQuotesScenario, "fillTick quotes", seed, false);
        assertEq(t.promised, 0, "a fill of the quoted input delivers at least the quoted output");
    }

    function test_lendQuotes_maximumShownIsAccepted_supplyTokenPreviewsAreKept_everyCurve() public {
        (, uint256 ran) = _everyShape(_lendQuotesScenario, "lend maximum", false);
        assertGe(ran, CURVES, "the lend maximum is compared on the matrix");
    }

    function testFuzz_lendQuotes_maximumShownIsAccepted_supplyTokenPreviewsAreKept_anyMatrixPair(uint256 seed) public {
        _fuzzShape(_lendQuotesScenario, "lend maximum", seed, false);
    }

    function test_borrowRoom_shownOnATickIsBorrowable_oneUnitMoreIsRefused_everyCurve() public {
        (, uint256 ran) = _everyShape(_borrowRoomScenario, "borrow room", false);
        assertGe(ran, CURVES, "the borrow room is compared on the matrix");
    }

    function test_borrowRoom_shownOnATickIsBorrowable_oneUnitMoreIsRefused_withLenders_everyCurve() public {
        (, uint256 ran) = _everyShape(_borrowRoomWithLendsScenario, "borrow room with lenders", false);
        assertGe(ran, CURVES, "the borrow room is compared on the matrix");
    }

    function testFuzz_borrowRoom_shownOnATickIsBorrowable_oneUnitMoreIsRefused_anyMatrixPair(uint256 seed) public {
        if (seed % 2 == 0) _fuzzShape(_borrowRoomScenario, "borrow room", seed, false);
        else _fuzzShape(_borrowRoomWithLendsScenario, "borrow room with lenders", seed, false);
    }

    function test_liquidityOrderQuotes_depositAndCloseDeliverTheirPreview_beforeAndAfterFills_everyCurve() public {
        (, uint256 ran) = _everyShape(_liquidityQuotesScenario, "liquidity order previews", false);
        assertGe(ran, 2 * CURVES - 2, "the liquidity previews are compared on the whole matrix");
    }

    function testFuzz_liquidityOrderQuotes_depositAndCloseDeliverTheirPreview_anyMatrixPair(uint256 seed) public {
        _fuzzShape(_liquidityQuotesScenario, "liquidity order previews", seed, false);
    }

    function test_liquidityOrderQuotes_behindDueLiquidations_settleThemFirst_exactlyAsTheAction_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(
            _liquidityQuotesBehindDueLiquidationsScenario, "liquidity order previews behind due liquidations", false
        );
        assertGe(ran, CURVES, "the liquidity previews are compared behind due liquidations on the matrix");
        assertGt(t.spotMoves, 0, "the due liquidations move the spot by a tick on some curve");
        assertGt(t.refusedQuotes, 0, "some deposits are refused, by the preview as by the deposit");
        assertGt(t.bothTokens, 0, "some joins take both tokens");
    }

    function testFuzz_liquidityOrderQuotes_behindDueLiquidations_settleThemFirst_anyMatrixPair(uint256 seed) public {
        _fuzzShape(
            _liquidityQuotesBehindDueLiquidationsScenario,
            "liquidity order previews behind due liquidations",
            seed,
            false
        );
    }

    function test_liquidityOrderQuotes_pastTheTickBudget_settleWhatTheActionSettles_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(
            _liquidityQuotesPastTheTickBudgetScenario, "liquidity order previews past the tick budget", true
        );
        assertGe(ran, CURVES, "the liquidity previews are compared past the tick budget on the matrix");
        assertGt(t.compared, 0, "some previewed deposits land");
    }

    function test_repegQuote_aRepegShownAsPossibleCommitsAsShown_everyCurve() public {
        (Tally memory t, uint256 ran) = _everyShape(_repegScenario, "repeg preview", false);
        assertGt(ran, 0, "a repeg step is previewed on some curve");
        assertGt(t.donations, 0, "a donation the preview names funds the repeg on some curve");
        assertGt(t.nextTrades, 0, "a repeg the profit already pays commits with the next trade on some curve");
    }

    function testFuzz_repegQuote_aRepegShownAsPossibleCommitsAsShown_anyMatrixPair(uint256 seed) public {
        _fuzzShape(_repegScenario, "repeg preview", seed, false);
    }

    function test_poolQuote_leavesTheDueLiquidationsOut_theSimulationSettlesThemFirst_everyCurve() public {
        (Tally memory t, uint256 ran) =
            _everyShape(_poolQuoteBehindDueBacklog, "pool quote behind due liquidations", true);
        assertGt(ran, 0, "the pool quotes behind due liquidations");
        // the measured worst case: the due liquidations move the price under the swap, not under the pool's quote
        assertGt(t.promised, 0, "behind due liquidations, the pool's quote differs from the swap on some curve");
        assertEq(t.promisedExample, 1_469_455_475_642_140_568_136, "the pool's quote of the worst case");
        assertEq(t.deliveredExample, 1_469_280_496_931_908_129_991, "the swap's delivery in the worst case");
    }

    function test_swapQuote_whileALiquidationIsSkipped_promisesNothingForASwapThatIsRefused_everyCurve() public {
        (Tally memory t, uint256 ran) =
            _everyShape(_parkedSwapQuoteScenario, "swap quote while a liquidation is skipped", true);
        assertGe(ran, 12, "a liquidation is skipped on 12 shapes of the matrix");
        assertEq(t.promised, 0, "while a liquidation is skipped, no quote announces an amount for a refused swap");
        assertEq(t.refusedQuotes, t.compared, "every quote reverts with the swap's error");
    }

    function test_swapQuote_pastTheTickBudget_promisesNothingForASwapThatIsRefused_everyCurve() public {
        (Tally memory t, uint256 ran) =
            _everyShape(_budgetStopSwapQuoteScenario, "swap quote past the tick budget", true);
        assertGe(ran, 16, "the tick budget stops a liquidation on 16 shapes of the matrix");
        assertEq(t.promised, 0, "past the tick budget, no quote announces an amount for a refused swap");
        assertEq(t.refusedQuotes, t.compared, "every quote reverts with the swap's error");
        assertGt(t.openSwaps, 0, "the swap the budget stop leaves open is simulated to the wei");
    }

    function test_quoteThenSwapInOneTransaction_pastTheTickBudget_deliversExactlyTheQuote_everyCurve() public {
        (Tally memory t, uint256 ran) =
            _everyShape(_sameTransactionScenario, "quote then swap in one transaction", true);
        assertGe(ran, 16, "a quote and a swap run in one transaction past the tick budget on 16 shapes");
        assertEq(t.promised, 0, "a quote then a swap in one transaction delivers exactly the quote");
        assertGe(t.compared, 16, "both quotes of the side the budget stop leaves open match their swap on 8 shapes");
        assertGe(t.refusedQuotes, 16, "both quotes of the fenced side refuse as the swap does on 8 shapes");
    }
}
