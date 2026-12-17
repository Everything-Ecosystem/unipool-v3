// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { Vm } from "forge-std/Vm.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import {
    BorrowParams,
    FillTickParams,
    LiquidityPosition,
    LoanId,
    LoanParams,
    PairCreationConfig,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { IMintableToken, SpotDriver, borrowRoom } from "../utils/MatrixReach.sol";
import {
    ceilingCurvePairCreationConfig,
    unguardedCeilingCurvePairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { UniPoolLiquidityPositionManagerFixture } from "./UniPoolLiquidityPositionManagerFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract LiquidityPositionManagerHandler is CommonBase, StdUtils, SpotDriver {
    UniPoolPairFillHarness public pair;
    UniPoolLiquidityPositionManager public manager;
    MockERC20 public token0;
    MockERC20 public token1;
    address public taker = address(0x7A4E);
    address public borrower = address(0xB0B0);
    int24 public baseTick;
    address[3] public actors = [address(0xA1), address(0xB2), address(0xC3)];
    uint256[] public tokenIds;
    uint256 public lastId;

    bool public closesPayTheirPreview = true;
    bool public closesBurnAtMostTheDebit = true;
    bool public closesRevertOnlyOnAZeroShareFraction = true;
    bool public unwrapsMoveExactShares = true;
    bool public wrapsCreditExactShares = true;
    uint256 public mints;
    uint256 public increases;
    uint256 public closes;
    uint256 public wraps;
    uint256 public unwraps;
    uint256 public moves;
    uint256 public burns;
    uint256 public donations;
    uint256 public dustCloses;
    uint256 public zeroShareCloses;
    uint256 public gatedCloses;
    uint256 public closesOverElapsedTime;
    uint256 public closesOverALiquidation;
    uint256 public borrows;
    int24 public lastLiqTick;

    constructor(
        UniPoolPairFillHarness pair_,
        UniPoolLiquidityPositionManager manager_,
        IAllowanceTransfer permit2,
        MockERC20 token0_,
        MockERC20 token1_
    ) {
        pair = pair_;
        manager = manager_;
        token0 = token0_;
        token1 = token1_;
        baseTick =
            TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
        for (uint256 i; i < 3; i++) {
            vm.startPrank(actors[i]);
            token0.approve(address(permit2), type(uint256).max);
            token1.approve(address(permit2), type(uint256).max);
            permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
            permit2.approve(address(token1), address(manager), type(uint160).max, type(uint48).max);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function tokenCount() external view returns (uint256 count_) {
        count_ = tokenIds.length;
    }

    function tick(uint8 sel) public view returns (int24 tick_) {
        tick_ = baseTick - 1 + int24(uint24(sel % 3));
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _live(address who, int24 at) internal view returns (uint256 shares_) {
        LiquidityPosition memory p = _views().getLiquidityPosition(who, at);
        if (p.generation == _views().getFlipCell(at).generation) shares_ = p.shares;
    }

    function _leg(uint256 tokenId, int24 at) internal view returns (uint256 shares_, bool live_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        for (uint256 i; i < legs.length; i++) {
            if (legs[i].tick == at) {
                shares_ = legs[i].shares;
                live_ = legs[i].generation == _views().getFlipCell(at).generation;
            }
        }
    }

    function _heldTick(uint256 tokenId, uint8 sel) internal view returns (bool held_, int24 tick_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        if (legs.length == 0) return (false, 0);
        (held_, tick_) = (true, legs[sel % legs.length].tick);
    }

    function _amounts(int24 at, uint128 a0, uint128 a1) internal view returns (uint128 b0_, uint128 b1_) {
        b0_ = uint128(bound(a0, 1e15, 60_000e18));
        b1_ = uint128(bound(a1, 1e15, 60_000e18));
        if (_views().getFlipCell(at).totalShares == 0) {
            if (b0_ % 2 == 0) b1_ = 0;
            else b0_ = 0;
        }
    }

    function _one(int24 at, uint128 a0, uint128 a1)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegDeposit[] memory d_)
    {
        d_ = new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        d_[0] = IUniPoolLiquidityPositionManager.LegDeposit({ tick: at, amount0Max: a0, amount1Max: a1, minShares: 0 });
    }

    function _requireDepositRefusal(bytes memory reason) internal pure {
        bytes4 sel = bytes4(reason);
        require(
            sel == IUniPoolPairCore.UniPoolPairOrderWouldCross.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderOutputZero.selector
                || sel == IUniPoolPairCore.UniPoolPairInvalidAmount.selector
                || sel == IUniPoolPairCore.UniPoolPairOrderTickExhausted.selector,
            "unexpected deposit revert"
        );
    }

    function _pick(uint256 sel) internal view returns (bool found_, uint256 tokenId_, address holder_) {
        if (tokenIds.length == 0) return (false, 0, address(0));
        tokenId_ = tokenIds[sel % tokenIds.length];
        holder_ = manager.ownerOf(tokenId_);
        found_ = true;
    }

    function mint(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) external {
        address actor = actors[who % 3];
        int24 at = tick(tickSel);
        (a0, a1) = _amounts(at, a0, a1);
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        vm.prank(actor);
        try manager.mint(address(pair), _one(at, a0, a1), actor, vm.getBlockTimestamp()) returns (
            uint256 id, uint256, uint256
        ) {
            tokenIds.push(id);
            lastId = id;
            mints++;
        } catch (bytes memory reason) {
            _requireDepositRefusal(reason);
        }
    }

    function increase(uint256 idSel, uint8 tickSel, uint128 a0, uint128 a1) external {
        (bool found, uint256 id, address holder) = _pick(idSel);
        if (!found) return;
        int24 at = tick(tickSel);
        (a0, a1) = _amounts(at, a0, a1);
        token0.mint(holder, a0);
        token1.mint(holder, a1);
        vm.prank(holder);
        try manager.increase(id, _one(at, a0, a1), vm.getBlockTimestamp()) {
            increases++;
        } catch (bytes memory reason) {
            _requireDepositRefusal(reason);
        }
    }

    function close(uint256 idSel, uint8 tickSel, uint256 fraction) external {
        _close(idSel, tickSel, fraction);
    }

    function closeOverADueLiquidation(uint256 idSel, uint8 tickSel, uint256 fraction, uint128 amt, uint32 dt) external {
        uint256 booked = borrows;
        _borrow(amt);
        if (borrows != booked) _crashPastTheLastLoan(4);
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1 days, 3 days));
        _close(idSel, tickSel, fraction);
    }

    function _close(uint256 idSel, uint8 tickSel, uint256 fraction) internal {
        (bool found, uint256 id, address holder) = _pick(idSel);
        if (!found) return;
        (bool held, int24 at) = _heldTick(id, tickSel);
        if (!held) return;
        fraction = fraction % 3 == 0 ? WAD : (fraction % 3 == 1 ? bound(fraction, 1, 16) : bound(fraction, 1, WAD));
        IUniPoolLiquidityPositionManager.LegClose[] memory legCloses =
            new IUniPoolLiquidityPositionManager.LegClose[](1);
        legCloses[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: at, fractionWad: fraction });
        bool elapsed = vm.getBlockTimestamp() > _views().getLastUpdateTimestamp();
        vm.recordLogs();
        bool landed = _closeAndCheck(id, holder, legCloses);
        uint256 liquidations = _liquidationsIn(vm.getRecordedLogs());
        if (!landed) return;
        if (elapsed) closesOverElapsedTime++;
        if (liquidations != 0) closesOverALiquidation++;
    }

    function _closeAndCheck(uint256 id, address holder, IUniPoolLiquidityPositionManager.LegClose[] memory legCloses)
        internal
        returns (bool landed_)
    {
        int24 at = legCloses[0].tick;
        (uint256 legBefore, bool live) = _leg(id, at);
        uint256[2] memory owed;
        (owed[0], owed[1]) = manager.previewClose(id, legCloses);
        uint256 heldBefore = _live(address(manager), at);
        uint256[2] memory before = [token0.balanceOf(holder), token1.balanceOf(holder)];
        vm.prank(holder);
        try manager.close(id, legCloses, holder, vm.getBlockTimestamp()) returns (uint256 paid0, uint256 paid1) {
            closes++;
            landed_ = true;
            if (paid0 != owed[0] || paid1 != owed[1]) closesPayTheirPreview = false;
            if (token0.balanceOf(holder) - before[0] != paid0 || token1.balanceOf(holder) - before[1] != paid1) {
                closesPayTheirPreview = false;
            }
            if (live) _checkBurn(id, at, heldBefore, legBefore, owed[0] + owed[1]);
        } catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolLiquidityPositionManager.PositionManagerInvalidAmount.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                "unexpected close revert"
            );
            if (sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector) {
                gatedCloses++;
                return false;
            }
            zeroShareCloses++;
            uint256 fraction = legCloses[0].fractionWad;
            if (!live || fraction == WAD || legBefore * fraction / WAD != 0 || owed[0] + owed[1] != 0) {
                closesRevertOnlyOnAZeroShareFraction = false;
            }
        }
    }

    function _checkBurn(uint256 id, int24 at, uint256 heldBefore, uint256 legBefore, uint256 owed) internal {
        (uint256 legAfter,) = _leg(id, at);
        uint256 burned = heldBefore - _live(address(manager), at);
        if (legAfter >= legBefore || burned > legBefore - legAfter) closesBurnAtMostTheDebit = false;
        if (burned == 0) {
            dustCloses++;
            if (owed != 0) closesPayTheirPreview = false;
        }
    }

    function _liquidationsIn(Vm.Log[] memory logs) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == IUniPoolPairCore.LiquidationCommitted.selector)
            {
                count_++;
            }
        }
    }

    function moveToken(uint256 idSel, uint8 to) external {
        (bool found, uint256 id, address holder) = _pick(idSel);
        if (!found) return;
        address recipient = actors[to % 3];
        if (recipient == holder) return;
        vm.prank(holder);
        manager.transferFrom(holder, recipient, id);
        moves++;
    }

    function wrap(uint8 who, uint8 tickSel, uint128 a0, uint256 amount, uint256 idSel, bool intoExisting) external {
        address actor = actors[who % 3];
        int24 at = tick(tickSel);
        if (_live(actor, at) == 0) {
            (uint128 b0, uint128 b1) = _amounts(at, a0, a0 / 3 + 1);
            token0.mint(actor, b0);
            token1.mint(actor, b1);
            vm.prank(actor);
            try pair.placeLiquidity(at, b0, b1, 0, actor) { }
            catch (bytes memory reason) {
                _requireDepositRefusal(reason);
                return;
            }
        }
        uint256 live = _live(actor, at);
        uint128 shares = uint128(amount % 4 == 0 ? live : bound(amount, 1, live));
        bytes memory data;
        uint256 target;
        if (intoExisting && tokenIds.length != 0) {
            uint256 start = idSel % tokenIds.length;
            for (uint256 i; i < tokenIds.length; i++) {
                uint256 id = tokenIds[(start + i) % tokenIds.length];
                if (manager.ownerOf(id) == actor) {
                    (data, target) = (abi.encode(id), id);
                    break;
                }
            }
        }
        (uint256 legBefore, bool legLive) = target == 0 ? (0, false) : _leg(target, at);
        vm.prank(actor);
        pair.transferLiquidity(at, shares, address(manager), data);
        wraps++;
        if (target == 0) {
            target = ++lastId;
            tokenIds.push(target);
        }
        (uint256 legAfter,) = _leg(target, at);
        if (legAfter != (legLive ? legBefore : 0) + shares) wrapsCreditExactShares = false;
    }

    function unwrap(uint256 idSel, uint8 tickSel, uint256 amount) external {
        (bool found, uint256 id, address holder) = _pick(idSel);
        if (!found) return;
        (bool held, int24 at) = _heldTick(id, tickSel);
        if (!held) return;
        (uint256 leg, bool live) = _leg(id, at);
        if (!live) return;
        uint128 shares = uint128(amount % 4 == 0 ? leg : bound(amount, 1, leg));
        uint256 heldBefore = _live(address(manager), at);
        uint256 holderBefore = _live(holder, at);
        IUniPoolLiquidityPositionManager.LegShares[] memory legMoves =
            new IUniPoolLiquidityPositionManager.LegShares[](1);
        legMoves[0] = IUniPoolLiquidityPositionManager.LegShares({ tick: at, shares: shares });
        vm.prank(holder);
        manager.unwrap(id, legMoves, holder);
        unwraps++;
        if (heldBefore - _live(address(manager), at) != shares || _live(holder, at) != holderBefore + shares) {
            unwrapsMoveExactShares = false;
        }
    }

    function burn(uint256 idSel) external {
        (bool found, uint256 id, address holder) = _pick(idSel);
        if (!found) return;
        vm.prank(holder);
        try manager.burn(id) {
            burns++;
            for (uint256 i; i < tokenIds.length; i++) {
                if (tokenIds[i] == id) {
                    tokenIds[i] = tokenIds[tokenIds.length - 1];
                    tokenIds.pop();
                    break;
                }
            }
        } catch (bytes memory reason) {
            require(
                bytes4(reason) == IUniPoolLiquidityPositionManager.PositionManagerNotEmpty.selector,
                "unexpected burn revert"
            );
        }
    }

    function donate(uint8 who, uint8 tickSel, uint128 a0, uint128 a1) external {
        address actor = actors[who % 3];
        int24 at = tick(tickSel);
        (a0, a1) = _amounts(at, a0, a1);
        token0.mint(actor, a0);
        token1.mint(actor, a1);
        vm.prank(actor);
        try pair.placeLiquidity(at, a0, a1, 0, address(manager)) {
            donations++;
        } catch (bytes memory reason) {
            _requireDepositRefusal(reason);
        }
    }

    function swap(bool isToken0Out, uint128 amt) external {
        _swap(isToken0Out, uint128(bound(amt, 1000e18, isToken0Out ? 300_000e18 : 600_000e18)));
    }

    function _swap(bool isToken0Out, uint128 amt) internal {
        (isToken0Out ? token1 : token0).mint(taker, amt);
        vm.prank(taker);
        try pair.swap(
            SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) { }
        catch (bytes memory reason) {
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || sel == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector
                    || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector,
                "unexpected swap revert"
            );
        }
    }

    function fill(bool isToken0Out, uint8 tickSel, uint128 amt) external {
        amt = uint128(bound(amt, 1, 50_000e18));
        (isToken0Out ? token1 : token0).mint(taker, amt);
        vm.prank(taker);
        try pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick(tickSel), amountIn: amt, amountOut: 0, to: taker })
        ) { }
        catch (bytes memory reason) {
            // a fill commits its fee to the curve under the spread guard ({UniPoolPairLimitOrder}): after a swap moved
            // the spot within the block, the guard refuses it, and the fill does not land
            bytes4 sel = bytes4(reason);
            require(
                sel == IUniPoolPairCore.UniPoolPairInsufficientOutput.selector
                    || sel == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                "unexpected fill"
            );
        }
    }

    function warp(uint32 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1 hours, 3 days));
        pair.updateState();
    }

    function warpOnly(uint32 dt) external {
        vm.warp(vm.getBlockTimestamp() + bound(uint256(dt), 1 hours, 3 days));
    }

    function borrow(uint128 amt) external {
        _borrow(amt);
    }

    function _borrow(uint128 amt) internal {
        amt = uint128(bound(amt, 500e18, 4000e18));
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        if (r0 == 0 || r1 == 0) return;
        int24 liqTick = _views()
            .calcTickAtPrice(
                (r0 * WAD) / r1, _views().getInterestMultiplier1(), _views().previewYieldAccumulator(false), true
            ) + _views().getTickBuffer() + 2;
        // a finer grid or a flatter curve holds less on a tick than the default pair: the loan takes what it holds
        uint256 room = borrowRoom(_views(), liqTick, false);
        if (amt > room) amt = uint128(room);
        token0.mint(borrower, 500_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        try pair.borrow(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amt, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            borrows++;
            lastLiqTick = liqTick;
        } catch { }
        vm.stopPrank();
    }

    /// @notice Drives the spot until the last loan is due ({SpotDriver}): a fixed crash carries the default curve past
    /// it and leaves a deeper curve, or the guard's band, short of it.
    /// @return crossed_ Whether the loan is due; false before any loan was booked.
    function crashPastTheLastLoan() public returns (bool crossed_) {
        crossed_ = _crashPastTheLastLoan(16);
    }

    /// @param maxBlocks The most blocks the drive may take: the walk's crash takes what it needs, the fuzzer's, past
    /// the loan it has just booked next to the spot, a few.
    function _crashPastTheLastLoan(uint256 maxBlocks) internal returns (bool crossed_) {
        if (borrows == 0) return false;
        crossed_ = _driveLoanTickPast(
            IUniPoolPair(address(pair)), IMintableToken(address(token0)), false, lastLiqTick, maxBlocks
        );
    }

    function liquidateNow() external {
        pair.liquidate();
    }
}

contract UniPoolLiquidityPositionManagerInvariantsTest is UniPoolLiquidityPositionManagerFixture {
    LiquidityPositionManagerHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new LiquidityPositionManagerHandler(pair, manager, permit2, token0, token1);
        for (uint8 i; i < 3; i++) {
            _track(handler.tick(i));
        }
        targetContract(address(handler));
        // the walk's crash: the fuzzer crashes through {closeOverADueLiquidation}, past the loan it has just booked.
        // Called from any state, this one may chase a last loan the fuzzer's swaps have carried far away, a block at a
        // time under the guard, on every call
        bytes4[] memory walkOnly = new bytes4[](1);
        walkOnly[0] = LiquidityPositionManagerHandler.crashPastTheLastLoan.selector;
        excludeSelector(FuzzSelector({ addr: address(handler), selectors: walkOnly }));
    }

    function _assertLegsWithinTheManager(string memory where) internal view {
        uint256 count = handler.tokenCount();
        for (uint256 t; t < cellTicks.length; t++) {
            int24 at = cellTicks[t];
            uint64 generation = _cell(at).generation;
            uint256 sum;
            uint256[2] memory claimed;
            for (uint256 i; i < count; i++) {
                uint256 id = handler.tokenIds(i);
                IUniPoolLiquidityPositionManager.LegView memory leg = _legOf(id, at);
                if (leg.shares == 0 || leg.generation != generation) continue;
                sum += leg.shares;
                (uint256 c0, uint256 c1) = manager.previewClose(id, _closes(at, WAD));
                claimed[0] += c0;
                claimed[1] += c1;
            }
            assertEq(sum, _tracked(at), string.concat("the live legs are not the tick sum @", where));
            assertLe(sum, _liveShares(address(manager), at), string.concat("the legs exceed the manager @", where));
            (uint256 whole0, uint256 whole1) = _views().previewLiquidityClose(address(manager), at, WAD);
            assertLe(claimed[0], whole0, string.concat("the tokens claim more token0 than the manager @", where));
            assertLe(claimed[1], whole1, string.concat("the tokens claim more token1 than the manager @", where));
        }
    }

    function _assertFlags() internal view {
        assertTrue(handler.closesPayTheirPreview(), "a close paid other than its preview");
        assertTrue(handler.closesBurnAtMostTheDebit(), "a close burned more core shares than it debited from its leg");
        assertTrue(
            handler.closesRevertOnlyOnAZeroShareFraction(),
            "a close reverted though its fraction took a share of a live leg, or previewed a payout"
        );
        assertTrue(handler.unwrapsMoveExactShares(), "an unwrap moved other than its shares");
        assertTrue(handler.wrapsCreditExactShares(), "a wrap credited other than its shares");
    }

    function test_managerHandler_everyDoorLandsAndKeepsTheBooks() public virtual {
        for (uint256 i; i < 16; i++) {
            handler.mint(uint8(i), uint8(i), uint128(5000e18 + i * 1e18), uint128(3000e18 + i * 1e18));
            if (i % 3 == 2) handler.fill(i % 2 == 0, uint8(i), uint128(1000e18 + i * 100e18));
            handler.wrap(uint8(i + 1), uint8(i + 2), uint128(4000e18 + i), i * 7 + 1, i, i % 2 == 0);
            if (i % 4 == 1) handler.donate(uint8(i), uint8(i), uint128(2000e18 + i), uint128(1000e18 + i));
            handler.increase(i, uint8(i + 1), uint128(2500e18 + i), uint128(1500e18 + i));
            handler.close(i * 3, uint8(i), i % 3 == 0 ? WAD : 0.4e18 + i);
            handler.unwrap(i * 5, uint8(i + 1), i * 11 + 1);
            handler.moveToken(i, uint8(i + 1));
            if (i % 5 == 4) handler.swap(i % 2 == 0, uint128(40_000e18 + i * 1e18));
            if (i % 6 == 5) handler.burn(i);
            _assertLegsWithinTheManager("sequence");
        }
        assertGt(handler.mints(), 0, "no mint landed");
        assertGt(handler.closes(), 0, "no close landed");
        assertGt(handler.wraps(), 0, "no wrap landed");
        assertGt(handler.unwraps(), 0, "no unwrap landed");
        assertGt(handler.increases(), 0, "no increase landed");
        _assertFlags();
        _okManager("sequence");
    }

    function test_managerHandler_closesPayTheirPreviewOverElapsedTimeAndTheirOwnLiquidation() public virtual {
        handler.mint(0, 0, 5000e18, 3000e18);
        handler.mint(1, 0, 4000e18, 3000e18);
        handler.mint(2, 2, 5001e18 + 1, 3000e18);
        handler.donate(1, 0, 2000e18, 1000e18);
        handler.borrow(3000e18);
        assertEq(handler.borrows(), 1, "the loan opened");
        _crashPastTheLoan();
        handler.warpOnly(1 days);
        handler.close(0, 0, 3);
        assertEq(handler.closes(), 1, "the close landed");
        assertEq(handler.closesOverElapsedTime(), 1, "the close ran its own accrual");
        assertEq(handler.closesOverALiquidation(), 1, "the close settled a due liquidation in its own preamble");
        handler.warpOnly(2 days);
        handler.close(1, 0, 0.4e18 + 1);
        handler.close(2, 0, 3);
        handler.close(1, 0, 1);
        assertEq(handler.closes(), 4, "every close landed");
        assertGt(handler.dustCloses(), 0, "a close that burns no core share landed");
        _assertLegsWithinTheManager("loans");
        _assertFlags();
        _okManager("loans");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_legsNeverHoldOrClaimMoreThanTheManager() public view {
        _assertLegsWithinTheManager("invariant");
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_closesPayTheirPreview_andMovesAreExact() public view {
        _assertFlags();
    }

    /// forge-config: default.invariant.runs = 64
    /// forge-config: default.invariant.depth = 64
    function invariant_poolNeverShort_andPositionsSumToTheSupply() public {
        _okManager("invariant");
    }

    function _crashPastTheLoan() internal {
        assertTrue(handler.crashPastTheLastLoan(), "the drive carries the spot past the loan's tick");
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolLiquidityPositionManagerInvariantsCeilingCurveTest is UniPoolLiquidityPositionManagerInvariantsTest {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_managerHandler_closesPayTheirPreviewOverElapsedTimeAndTheirOwnLiquidation() public override {
        handler.mint(0, 0, 5000e18, 3000e18);
        handler.borrow(3000e18);
        assertEq(handler.borrows(), 0, "the ceiling curve lends at no tick past the 1 % tick buffer");
        _okManager("refusal");
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
contract UniPoolLiquidityPositionManagerInvariantsCeilingCurveBasisPointTest is
    UniPoolLiquidityPositionManagerInvariantsTest
{
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}
