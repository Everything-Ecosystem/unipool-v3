// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    OrderPlacement
} from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { CapacityHintForge as Forge } from "../../utils/CapacityHintForge.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { logsHash, netStorageWrites } from "../../utils/StateDiff.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairViews;
using LoanBook for UniPoolPair;

contract UniPoolRouterCapacityHintCommandExactnessTest is UniPoolRouterFixture {
    bytes internal constant HINT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_CAPACITY_HINT)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PLACE_ORDERS = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_PLACE_ORDERS)));
    bytes internal constant SPY_CODE = hex"366000600037366000fd";

    uint256 internal constant FLASH_AMOUNT = 300_000e18;
    uint256 internal constant MARGIN = 300_000e18;

    uint256 internal constant F_FRESH = 0;
    uint256 internal constant F_EDGE = 1;
    uint256 internal constant F_OUTER = 2;
    uint256 internal constant F_CENTRE = 3;
    uint256 internal constant F_GARBAGE = 4;
    uint256 internal constant F_MISASSIGNED = 5;
    uint256 internal constant FAMILIES = 6;

    struct Out {
        bool ok;
        bytes ret;
        bytes32 logs;
        uint256 nLogs;
        bytes32 writes;
        uint256 nWrites;
        bytes32 book;
        uint256 gas;
    }

    struct Count {
        uint256 identities;
        uint256 served;
    }

    address internal user;
    IUniPoolPair internal p;
    IUniPoolCapacityModelCurve internal model;

    function setUp() public override {
        super.setUp();
        p = IUniPoolPair(address(pair));
        model = IUniPoolCapacityModelCurve(address(p.getCapacityModel()));
        user = makeAddr("user");
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        address[2] memory who = [user, borrower];
        for (uint256 i; i < who.length; ++i) {
            token0.mint(who[i], 1_000_000e18);
            token1.mint(who[i], 1_000_000e18);
            vm.startPrank(who[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            token0.approve(address(router), type(uint256).max);
            token1.approve(address(router), type(uint256).max);
            token0.approve(address(permit2), type(uint256).max);
            token1.approve(address(permit2), type(uint256).max);
            vm.stopPrank();
        }
        BorrowParams memory debt0 = _buildToken0Borrow(borrower, 4000e18, 30);
        vm.prank(borrower);
        pair.borrowTracked(debt0);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        assertGt(p.getInterestMultiplier0(), 1e27, "the pool left genesis");
    }

    function _frontTicks(uint256 n) internal returns (int24[] memory ticks_) {
        int24 first = _buildToken0Borrow(user, 1, 40).loanParams.liquidationTick;
        ticks_ = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks_[i] = first + int24(int256((i / 3) * 10 + (i % 3)));
        }
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }

    function _capture(bytes memory viewCall) internal returns (bytes memory query_) {
        bytes memory code = address(model).code;
        vm.etch(address(model), SPY_CODE);
        (bool ok, bytes memory ret) = address(pair).staticcall(viewCall);
        vm.etch(address(model), code);
        assertFalse(ok, "the spy reverts the view");
        query_ = _tail(ret);
    }

    function _borrowLegs(int24 tick, uint256 family) internal returns (uint256 legs_) {
        ICapacityModel.BorrowCapacityContext memory ctx = abi.decode(
            _capture(abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (tick, true))),
            (ICapacityModel.BorrowCapacityContext)
        );
        legs_ = model.curveBorrowHints(ctx);
        if (family == F_EDGE) legs_ = Forge.forgedBorrowLegs(model, ctx, legs_);
        else if (family == F_OUTER) legs_ = Forge.borrowWindowLegs(ctx, Forge.OUTER_EDGE);
        else if (family == F_CENTRE) legs_ = Forge.borrowWindowLegs(ctx, Forge.CENTRE);
        else if (family == F_GARBAGE) legs_ = uint256(keccak256(abi.encode("garbage", tick)));
    }

    function _orderLegs(int24 tick, bool inputIsToken0, uint256 family) internal returns (uint256 legs_) {
        ICapacityModel.OrderCapacityContext memory ctx = abi.decode(
            _capture(abi.encodeCall(IUniPoolPairViews.getAvailableLentOrder, (tick, inputIsToken0))),
            (ICapacityModel.OrderCapacityContext)
        );
        legs_ = model.curveOrderHints(ctx);
        if (family == F_EDGE) legs_ = Forge.forgedOrderLegs(model, ctx, legs_);
        else if (family == F_OUTER) legs_ = Forge.orderWindowLegs(ctx, Forge.OUTER_EDGE);
        else if (family == F_CENTRE) legs_ = Forge.orderWindowLegs(ctx, Forge.CENTRE);
        else if (family == F_GARBAGE) legs_ = uint256(keccak256(abi.encode("garbage", tick)));
    }

    function _hints(int24[] memory ticks, bool isOrder, uint256 family)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            int24 source = family == F_MISASSIGNED ? ticks[i] + 1 : ticks[i];
            uint256 legs = isOrder ? _orderLegs(source, true, family) : _borrowLegs(source, family);
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: isOrder, isToken0: true, tick: ticks[i], legs: legs
            });
        }
    }

    function _maxBorrow(int24 tick) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = p.getAvailableBorrow(tick, true);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _sequentialMaxes(int24[] memory ticks) internal returns (uint128[] memory maxes_) {
        uint256 snap = vm.snapshotState();
        maxes_ = new uint128[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            maxes_[i] = _maxBorrow(ticks[i]);
            BorrowParams memory bp = _buildToken0Borrow(borrower, maxes_[i], 0);
            bp.loanParams.liquidationTick = ticks[i];
            vm.prank(borrower);
            pair.borrowTracked(bp);
        }
        vm.revertToState(snap);
    }

    function _scaled(uint128[] memory amounts, uint256 num, uint256 den) internal pure returns (uint128[] memory out_) {
        out_ = new uint128[](amounts.length);
        for (uint256 i; i < amounts.length; ++i) {
            out_[i] = uint128(uint256(amounts[i]) * num / den);
        }
    }

    function _loans(int24[] memory ticks, uint128[] memory amounts, address to)
        internal
        pure
        returns (BorrowMultipleParams memory params_)
    {
        LoanParams[] memory loans = new LoanParams[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            loans[i] =
                LoanParams({ amountOut: amounts[i], liquidationTick: ticks[i], maxCollateralIn: type(uint128).max });
        }
        params_ = BorrowMultipleParams({
            isToken0: true, loanParams: loans, owner: ActionConstants.MSG_SENDER, to: to, callbackData: ""
        });
    }

    function _total(uint128[] memory amounts) internal pure returns (uint128 total_) {
        for (uint256 i; i < amounts.length; ++i) {
            total_ += amounts[i];
        }
    }

    function _leverageOpen(
        int24[] memory ticks,
        uint128[] memory amounts,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal view returns (bytes memory commands_, bytes[] memory outer_) {
        bytes memory borrow = abi.encode(
            address(pair), _loans(ticks, amounts, ActionConstants.ADDRESS_THIS), IUniPoolModule.PaymentType.Transfer
        );
        bytes memory swap = abi.encode(
            _total(amounts),
            uint128(0),
            _path(address(token0), address(token1)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory topUp = abi.encode(address(token1), FLASH_AMOUNT, uint160(MARGIN));
        bytes memory subCommands;
        bytes[] memory sub;
        if (hints.length != 0) {
            subCommands = abi.encodePacked(HINT, BORROW, SWAP_IN, TOP_UP);
            sub = new bytes[](4);
            (sub[0], sub[1], sub[2], sub[3]) = (abi.encode(address(pair), hints), borrow, swap, topUp);
        } else {
            subCommands = abi.encodePacked(BORROW, SWAP_IN, TOP_UP);
            sub = new bytes[](3);
            (sub[0], sub[1], sub[2]) = (borrow, swap, topUp);
        }
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token1), FLASH_AMOUNT, subCommands, sub);
        outer_[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer_[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _borrowBatch(
        int24[] memory ticks,
        uint128[] memory amounts,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal view returns (bytes memory commands_, bytes[] memory inputs_) {
        bytes memory borrow = abi.encode(
            address(pair), _loans(ticks, amounts, ActionConstants.MSG_SENDER), IUniPoolModule.PaymentType.TransferFrom
        );
        if (hints.length == 0) {
            inputs_ = new bytes[](1);
            inputs_[0] = borrow;
            return (BORROW, inputs_);
        }
        inputs_ = new bytes[](2);
        (inputs_[0], inputs_[1]) = (abi.encode(address(pair), hints), borrow);
        commands_ = abi.encodePacked(HINT, BORROW);
    }

    function _orderBatch(int24[] memory ticks, uint128 amount, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        view
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        OrderPlacement[] memory orders = new OrderPlacement[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            orders[i] = OrderPlacement({
                isLiquidity: false,
                inputIsToken0: true,
                isLent: true,
                tick: ticks[i],
                inputAmount: amount,
                amount0Max: 0,
                amount1Max: 0,
                minShares: 0
            });
        }
        bytes memory place =
            abi.encode(address(pair), orders, ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom);
        if (hints.length == 0) {
            inputs_ = new bytes[](1);
            inputs_[0] = place;
            return (PLACE_ORDERS, inputs_);
        }
        inputs_ = new bytes[](2);
        (inputs_[0], inputs_[1]) = (abi.encode(address(pair), hints), place);
        commands_ = abi.encodePacked(HINT, PLACE_ORDERS);
    }

    function _loanRecords() internal view returns (bytes memory records_) {
        LoanId[] memory owned = OwnedLoans.ids(p, user);
        for (uint256 i; i < owned.length; ++i) {
            if (!p.getIsLoanActive(owned[i])) continue;
            LoanInfo memory info = p.getLoan(owned[i]);
            records_ = abi.encode(records_, info);
        }
    }

    function _side(bool isToken0) internal view returns (bytes memory side_) {
        (uint128 a, uint128 b, uint128 c, uint128 d, uint128 e, uint256 f) = p.getSideLedger(isToken0);
        side_ = abi.encode(a, b, c, d, e, f);
    }

    function _book() internal view returns (bytes32 book_) {
        (uint256 r0, uint256 r1) = p.getReserves();
        bytes memory s = abi.encode(_loanRecords(), r0, r1, _side(true), _side(false));
        s = abi.encode(s, token0.balanceOf(user), token1.balanceOf(user));
        s = abi.encode(s, token0.balanceOf(address(router)), token1.balanceOf(address(router)));
        book_ = keccak256(abi.encode(s, token0.balanceOf(address(pair)), token1.balanceOf(address(pair))));
    }

    function _run(uint256 snap, bytes memory commands, bytes[] memory inputs) internal returns (Out memory o_) {
        vm.revertToState(snap);
        bytes memory call = abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs);
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(user);
        uint256 g0 = gasleft();
        (o_.ok, o_.ret) = address(router).call(call);
        o_.gas = g0 - gasleft();
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        if (o_.ok) LoanBook.ingest(LoanBook.BOOK, address(p), logs);
        (o_.writes, o_.nWrites) = netStorageWrites(accesses);
        o_.logs = logsHash(logs);
        o_.nLogs = logs.length;
        o_.book = _book();
        if (o_.ok) {
            assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
            assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
            _assertPairNotShort(p, token0, true, "pair token0");
            _assertPairNotShort(p, token1, false, "pair token1");
        }
    }

    function _assertSame(Out memory u, Out memory h, string memory label, Count memory c) internal {
        assertEq(h.ok, u.ok, string.concat(label, ": verdict"));
        assertEq(h.ret, u.ret, string.concat(label, ": return or revert data"));
        assertEq(h.logs, u.logs, string.concat(label, ": every log"));
        assertEq(h.nLogs, u.nLogs, string.concat(label, ": log count"));
        assertEq(h.writes, u.writes, string.concat(label, ": net storage writes"));
        assertEq(h.nWrites, u.nWrites, string.concat(label, ": slots written"));
        assertEq(h.book, u.book, string.concat(label, ": book, loans and balances"));
        ++c.identities;
        bool isServed = h.gas + 40_000 < u.gas;
        if (isServed) ++c.served;
        console2.log(string.concat("VARIANT|", label, "|served=", isServed ? "1" : "0", "|ok=", u.ok ? "1" : "0"));
    }

    function _familyName(uint256 family) internal pure returns (string memory name_) {
        string[6] memory names =
            ["fresh", "forged at the verifier's edge", "outer edge of the window", "centre", "garbage", "misassigned"];
        name_ = names[family];
    }

    function _assertEveryFamilyOpens(
        int24[] memory ticks,
        uint128[] memory amounts,
        string memory label,
        Count memory c
    ) internal {
        uint256 snap = vm.snapshotState();
        (bytes memory commands, bytes[] memory inputs) =
            _leverageOpen(ticks, amounts, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        Out memory u = _run(snap, commands, inputs);
        for (uint256 family; family < FAMILIES; ++family) {
            vm.revertToState(snap);
            (commands, inputs) = _leverageOpen(ticks, amounts, _hints(ticks, false, family));
            _assertSame(u, _run(snap, commands, inputs), string.concat(label, " / ", _familyName(family)), c);
        }
        vm.revertToState(snap);
        assertTrue(u.ok, string.concat(label, ": the unhinted open lands"));
    }

    function test_routerHint_leverageOpenWithEveryLoanAtItsMax_everyHintBooksTheUnhintedOpen() public {
        int24[] memory ticks = _frontTicks(9);
        uint128[] memory maxes = _sequentialMaxes(ticks);
        assertGt(maxes[0], 0, "the first tick has capacity");
        Count memory c;
        _assertEveryFamilyOpens(ticks, maxes, "leverage open x9, every loan at its max", c);
        _assertEveryFamilyOpens(ticks, _scaled(maxes, 1, 4), "leverage open x9, every loan at a quarter of its max", c);
        assertGt(c.served, 0, "the fresh hints were served on the quarter open");
        console2.log("router identities", c.identities, "served", c.served);
    }

    function test_routerHint_leverageOpenAfterASwap_staleHintsBookTheUnhintedOpen() public {
        int24[] memory ticks = _frontTicks(9);
        uint128[] memory quoted = _sequentialMaxes(ticks);
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale = _hints(ticks, false, F_FRESH);
        (uint256 r0,) = p.getReserves();
        _swapOnPair(uint128(r0 / 100), false, trader);
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        uint128[] memory maxes = _sequentialMaxes(ticks);
        uint128[][3] memory sizes = [maxes, quoted, _scaled(quoted, 1, 4)];
        string[3] memory labels = ["max at execution", "max as quoted", "a quarter of the quoted max"];
        Count memory n;
        for (uint256 s; s < 3; ++s) {
            uint256 snap = vm.snapshotState();
            (bytes memory c, bytes[] memory i) =
                _leverageOpen(ticks, sizes[s], new IUniPoolCapacityModelCurve.CapacityHint[](0));
            Out memory u = _run(snap, c, i);
            (c, i) = _leverageOpen(ticks, sizes[s], stale);
            _assertSame(u, _run(snap, c, i), string.concat("leverage open after a 1 % swap, stale, ", labels[s]), n);
            vm.revertToState(snap);
        }
    }

    function test_routerHint_borrowMultiple_everyHintBooksTheUnhintedBatch() public {
        int24[] memory ticks = _frontTicks(6);
        uint128[] memory maxes = _sequentialMaxes(ticks);
        uint128[][3] memory sizes = [maxes, _scaled(maxes, 1001, 1000), _scaled(maxes, 1, 3)];
        string[3] memory labels = ["every loan at its max", "every loan 0.1 % over", "a third of each max"];
        Count memory n;
        for (uint256 s; s < 3; ++s) {
            uint256 snap = vm.snapshotState();
            (bytes memory c, bytes[] memory i) =
                _borrowBatch(ticks, sizes[s], new IUniPoolCapacityModelCurve.CapacityHint[](0));
            Out memory u = _run(snap, c, i);
            for (uint256 family; family < FAMILIES; ++family) {
                vm.revertToState(snap);
                (c, i) = _borrowBatch(ticks, sizes[s], _hints(ticks, false, family));
                _assertSame(
                    u,
                    _run(snap, c, i),
                    string.concat("router borrowMultiple x6, ", labels[s], " / ", _familyName(family)),
                    n
                );
            }
            vm.revertToState(snap);
        }
        assertGt(n.served, 0, "the fresh hints were served on the third");
    }

    function test_routerHint_placeOrders_everyHintPlacesTheUnhintedBatch() public {
        IUniPoolPair[] memory pairs = _pairs();
        factory.setMaxBorrowPerTickAndRange(2000, 5250, pairs);
        (uint256 r0, uint256 r1) = p.getReserves();
        int24 spot = TickMath._calcTickAtPrice(r0 * 1e18 / r1, TickMath.Rounding.Down, OnePercentGrid.GRID);
        int24[] memory ticks = new int24[](3);
        (ticks[0], ticks[1], ticks[2]) = (spot - 5, spot - 6, spot - 15);
        (uint256 onTick, uint256 inRange) = p.getAvailableLentOrder(ticks[0], true);
        uint128 amount = uint128(FixedPointMathLib.min(onTick, inRange) / 3);
        assertGt(amount, 0, "the ticks have lent capacity");
        uint128[2] memory sizes = [amount, amount * 3];
        Count memory n;
        for (uint256 s; s < 2; ++s) {
            uint256 snap = vm.snapshotState();
            (bytes memory c, bytes[] memory i) =
                _orderBatch(ticks, sizes[s], new IUniPoolCapacityModelCurve.CapacityHint[](0));
            Out memory u = _run(snap, c, i);
            for (uint256 family; family < FAMILIES; ++family) {
                vm.revertToState(snap);
                (c, i) = _orderBatch(ticks, sizes[s], _hints(ticks, true, family));
                _assertSame(u, _run(snap, c, i), string.concat("router placeOrders x3 / ", _familyName(family)), n);
            }
            vm.revertToState(snap);
        }
    }
}
