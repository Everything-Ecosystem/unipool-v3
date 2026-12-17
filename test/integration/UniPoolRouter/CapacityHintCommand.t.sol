// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, BorrowParams, LoanId, LoanInfo, LoanParams } from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolPairTicks as Ticks } from "../../../src/libraries/UniPoolPairTicks.sol";
import { CapacityContextSpy } from "../../utils/CapacityContextSpy.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

contract DoorlessCapacityModel is ICapacityModel {
    function grossBorrowCapacity(BorrowCapacityContext calldata) external pure returns (uint256, uint256) {
        return (type(uint128).max, type(uint128).max);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256, uint256)
    {
        return (type(uint128).max, type(uint128).max);
    }

    function grossOrderCapacity(OrderCapacityContext calldata) external pure returns (uint256, uint256) {
        return (type(uint128).max, type(uint128).max);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256, uint256)
    {
        return (type(uint128).max, type(uint128).max);
    }
}

contract UniPoolRouterCapacityHintCommandTest is UniPoolRouterFixture {
    using FixedPointMathLib for uint256;

    bytes internal constant HINT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_CAPACITY_HINT)));
    bytes internal constant HINT_TOLERANT =
        abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_CAPACITY_HINT)) | Commands.FLAG_ALLOW_REVERT);
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant DEBT = 1000e18;
    uint256 internal constant COLLATERAL_FLASH = 10_000e18;
    uint256 internal constant MARGIN = 20_000e18;

    address internal user;
    uint256 internal userKey;
    IUniPoolPair internal p;
    IUniPoolCapacityModelCurve internal model;

    function setUp() public override {
        super.setUp();
        p = IUniPoolPair(address(pair));
        model = IUniPoolCapacityModelCurve(address(p.getCapacityModel()));
        (user, userKey) = makeAddrAndKey("user");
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
        BorrowParams memory debt1 = _buildToken1Borrow(borrower, 2000e18, 30);
        vm.prank(borrower);
        pair.borrowTracked(debt1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 7200);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function test_capacityHint_hintedBorrowMultipleBooksWhatTheUnhintedOneBooks() public {
        int24[] memory ticks = _frontTicks(3);
        BorrowMultipleParams memory params = _loans(ticks, DEBT);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(ticks[0]), ticks);
        uint256 snap = vm.snapshotState();

        _execute(BORROW, _borrowInputs(params));
        bytes memory unhinted = _book();
        bytes memory unhintedLoans = _loanRecords();

        vm.revertToState(snap);
        _execute(abi.encodePacked(HINT, BORROW), _hintThen(hints, _borrowInput(params)));
        bytes memory hinted = _book();
        bytes memory hintedLoans = _loanRecords();

        vm.revertToState(snap);
        vm.prank(user);
        model.setCapacityHints(address(pair), hints);
        params.owner = user;
        params.to = user;
        vm.prank(user);
        pair.borrowTracked(params);

        assertEq(hinted, unhinted, "the hinted routed borrow books the unhinted book");
        assertEq(hintedLoans, unhintedLoans, "the hinted routed loans are the unhinted loans");
        assertEq(_loanRecords(), unhintedLoans, "the direct door books the same loans");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
    }

    function test_capacityHint_thePreviewMaxBorrowsHintedThroughTheRouter_oneMoreReverts() public {
        int24[] memory ticks = _frontTicks(1);
        uint128 max = _maxBorrow(ticks[0]);
        assertGt(max, 0, "the tick has capacity");
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(ticks[0]), ticks);
        uint256 snap = vm.snapshotState();

        _execute(abi.encodePacked(HINT, BORROW), _hintThen(hints, _borrowInput(_loans(ticks, max))));
        assertEq(OwnedLoans.countActive(p, user), 1, "the hinted MAX borrows");

        vm.revertToState(snap);
        bytes[] memory inputs = _hintThen(hints, _borrowInput(_loans(ticks, max + 1)));
        vm.prank(user);
        vm.expectRevert();
        LoanBook.routerExecute(router, abi.encodePacked(HINT, BORROW), inputs);

        vm.revertToState(snap);
        bytes[] memory unhintedInputs = _borrowInputs(_loans(ticks, max + 1));
        vm.prank(user);
        vm.expectRevert();
        LoanBook.routerExecute(router, BORROW, unhintedInputs);
    }

    function test_capacityHint_insideAFlashSubBatch_booksTheSameLeverageLoans() public {
        int24[] memory ticks = _frontTicks(3);
        (bytes memory unhintedCommands, bytes[] memory unhintedOuter) = _leverageOpen(ticks, false, _noHints());
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _borrowHints(_captureInBatch(unhintedCommands, unhintedOuter, ticks[0]), ticks);
        (bytes memory hintedCommands, bytes[] memory hintedOuter) = _leverageOpen(ticks, true, hints);
        uint256 snap = vm.snapshotState();

        _execute(unhintedCommands, unhintedOuter);
        bytes memory unhinted = _book();
        uint256 unhintedMargin = 1_000_000e18 - token1.balanceOf(user);

        vm.revertToState(snap);
        _execute(hintedCommands, hintedOuter);

        assertEq(_book(), unhinted, "the hinted leverage open books the unhinted book");
        assertEq(1_000_000e18 - token1.balanceOf(user), unhintedMargin, "the wallet paid the same margin");
        assertEq(OwnedLoans.countActive(p, user), ticks.length, "every loan is open");
        assertEq(token0.balanceOf(address(router)), 0, "the router ends empty on token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router ends empty on token1");
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    /// @dev A client's producer: the model's code replaced by a spy that reverts with its calldata, the pair's own
    /// `getAvailableBorrow` hands the query back, the real model's `curveBorrowHints` turns it into the hint. Hints
    /// so produced on the state before the batch serve every loan of a leverage open through the router.
    function test_capacityHint_hintsProducedByTheViewRecipeBookTheSameLeverageLoans() public {
        int24[] memory ticks = _frontTicks(6);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = new IUniPoolCapacityModelCurve.CapacityHint[](6);
        for (uint256 i; i < 6; ++i) {
            hints[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: false, isToken0: true, tick: ticks[i], legs: model.curveBorrowHints(_viewQuery(ticks[i]))
            });
        }
        (bytes memory unhintedCommands, bytes[] memory unhintedOuter) = _leverageOpen(ticks, false, _noHints());
        (bytes memory hintedCommands, bytes[] memory hintedOuter) = _leverageOpen(ticks, true, hints);
        uint256 snap = vm.snapshotState();

        _execute(unhintedCommands, unhintedOuter);
        bytes memory unhinted = _book();
        bytes memory unhintedLoans = _loanRecords();

        vm.revertToState(snap);
        uint256 gasBefore = gasleft();
        _execute(hintedCommands, hintedOuter);
        uint256 hintedGas = gasBefore - gasleft();

        assertEq(_book(), unhinted, "the view-produced hints book the unhinted book");
        assertEq(_loanRecords(), unhintedLoans, "and the unhinted loans");
        vm.revertToState(snap);
        gasBefore = gasleft();
        _execute(unhintedCommands, unhintedOuter);
        assertLt(hintedGas + 300_000, gasBefore - gasleft(), "every loan was priced at its hint");
    }

    /// @dev The query the pair's borrow view builds for `tick`, read through the spy override.
    function _viewQuery(int24 tick) internal returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        assertEq(address(p.getCapacityModel()), address(model), "the pair names the model");
        bytes memory code = address(model).code;
        vm.etch(address(model), hex"366000600037366000fd");
        (bool ok, bytes memory ret) = address(pair).staticcall(abi.encodeCall(p.getAvailableBorrow, (tick, true)));
        vm.etch(address(model), code);
        assertFalse(ok, "the spy reverts the view");
        assertEq(bytes4(ret), ICapacityModel.grossBorrowCapacity.selector, "with the borrow query");
        ctx_ = abi.decode(_tail(ret), (ICapacityModel.BorrowCapacityContext));
    }

    function test_capacityHint_aStaleHintLeavesTheSearch_andTheUnhintedMaxStillBorrows() public {
        int24[] memory ticks = _frontTicks(1);
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale = _borrowHints(_borrowCtx(ticks[0]), ticks);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.roll(vm.getBlockNumber() + 216_000);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 12);
        vm.roll(vm.getBlockNumber() + 1);
        assertFalse(_certifies(_borrowCtx(ticks[0]), stale[0].legs), "a month of interest rejects the hint");
        uint128 max = _maxBorrow(ticks[0]);
        assertGt(max, 0, "the tick still has capacity");
        uint256 snap = vm.snapshotState();

        _execute(BORROW, _borrowInputs(_loans(ticks, max)));
        bytes memory unhinted = _book();

        vm.revertToState(snap);
        _execute(abi.encodePacked(HINT, BORROW), _hintThen(stale, _borrowInput(_loans(ticks, max))));

        assertEq(_book(), unhinted, "the stale hint books the unhinted MAX");
    }

    function test_capacityHint_garbageWordsLeaveTheSearch() public {
        int24[] memory ticks = _frontTicks(3);
        IUniPoolCapacityModelCurve.CapacityHint[] memory garbage = _borrowHints(_borrowCtx(ticks[0]), ticks);
        for (uint256 i; i < garbage.length; ++i) {
            garbage[i].legs = uint256(keccak256(abi.encode("garbage", i)));
        }
        uint256 snap = vm.snapshotState();

        _execute(BORROW, _borrowInputs(_loans(ticks, DEBT)));
        bytes memory unhinted = _book();

        vm.revertToState(snap);
        _execute(abi.encodePacked(HINT, BORROW), _hintThen(garbage, _borrowInput(_loans(ticks, DEBT))));

        assertEq(_book(), unhinted, "garbage words book the unhinted book");
    }

    function test_capacityHint_revertWhen_thePairIsNotTheFactorys() public {
        int24[] memory ticks = _frontTicks(1);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(ticks[0]), ticks);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(0xBEEF), hints);

        vm.prank(user);
        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        LoanBook.routerExecute(router, HINT, inputs);
    }

    function test_capacityHint_aModelWithoutTheDoorFailsTheCommand_andTolerantTheBorrowRunsUnhinted() public {
        int24[] memory ticks = _frontTicks(1);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(_borrowCtx(ticks[0]), ticks);
        factory.setCapacityModel(address(new DoorlessCapacityModel()), _pairs());
        uint256 snap = vm.snapshotState();

        bytes[] memory inputs = _hintThen(hints, _borrowInput(_loans(ticks, DEBT)));
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.RouterExecutionFailed.selector, 0, bytes("")));
        LoanBook.routerExecute(router, abi.encodePacked(HINT, BORROW), inputs);

        _execute(BORROW, _borrowInputs(_loans(ticks, DEBT)));
        bytes memory unhinted = _book();

        vm.revertToState(snap);
        _execute(abi.encodePacked(HINT_TOLERANT, BORROW), _hintThen(hints, _borrowInput(_loans(ticks, DEBT))));

        assertEq(_book(), unhinted, "the tolerant batch borrows unhinted on the doorless model");
    }

    function _execute(bytes memory commands, bytes[] memory inputs) internal {
        vm.prank(user);
        LoanBook.routerExecute(router, commands, inputs);
    }

    function _frontTicks(uint256 n) internal returns (int24[] memory ticks_) {
        int24 first = _buildToken0Borrow(user, 1, 40).loanParams.liquidationTick;
        ticks_ = new int24[](n);
        for (uint256 i; i < n; ++i) {
            ticks_[i] = first + int24(int256((i / 3) * 10 + (i % 3)));
        }
    }

    function _loans(int24[] memory ticks, uint128 amount) internal pure returns (BorrowMultipleParams memory params_) {
        LoanParams[] memory loans = new LoanParams[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            loans[i] = LoanParams({ amountOut: amount, liquidationTick: ticks[i], maxCollateralIn: type(uint128).max });
        }
        params_ = BorrowMultipleParams({
            isToken0: true,
            loanParams: loans,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.MSG_SENDER,
            callbackData: ""
        });
    }

    function _borrowInput(BorrowMultipleParams memory params) internal view returns (bytes memory input_) {
        input_ = abi.encode(address(pair), params, IUniPoolModule.PaymentType.TransferFrom);
    }

    function _borrowInputs(BorrowMultipleParams memory params) internal view returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = _borrowInput(params);
    }

    function _hintThen(IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory next)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        inputs_ = new bytes[](2);
        inputs_[0] = abi.encode(address(pair), hints);
        inputs_[1] = next;
    }

    function _noHints() internal pure returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_) {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](0);
    }

    function _leverageOpen(int24[] memory ticks, bool hinted, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        view
        returns (bytes memory commands_, bytes[] memory outer_)
    {
        BorrowMultipleParams memory params = _loans(ticks, DEBT);
        params.to = ActionConstants.ADDRESS_THIS;
        uint128 debt = uint128(DEBT * ticks.length);
        bytes memory borrow = abi.encode(address(pair), params, IUniPoolModule.PaymentType.Transfer);
        bytes memory swap = abi.encode(
            debt,
            uint128(0),
            _path(address(token0), address(token1)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory topUp = abi.encode(address(token1), COLLATERAL_FLASH, uint160(MARGIN));
        bytes memory subCommands;
        bytes[] memory sub;
        if (hinted) {
            subCommands = abi.encodePacked(HINT, BORROW, SWAP_IN, TOP_UP);
            sub = new bytes[](4);
            (sub[0], sub[1], sub[2], sub[3]) = (abi.encode(address(pair), hints), borrow, swap, topUp);
        } else {
            subCommands = abi.encodePacked(BORROW, SWAP_IN, TOP_UP);
            sub = new bytes[](3);
            (sub[0], sub[1], sub[2]) = (borrow, swap, topUp);
        }
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token1), COLLATERAL_FLASH, subCommands, sub);
        outer_[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer_[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _buildToken1Borrow(address asOwner, uint128 amount, int16 margin)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        int24 liqTick = p.calcTickAtPrice(
            (r0 * 1e18) / r1, p.getInterestMultiplier1(), p.previewYieldAccumulator(false), true
        ) + p.getTickBuffer() + margin;
        bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: asOwner,
            to: asOwner,
            callbackData: ""
        });
    }

    function _certifies(ICapacityModel.BorrowCapacityContext memory ctx, uint256 legs)
        internal
        view
        returns (bool certifies_)
    {
        try model.curveBorrowCapacitiesHinted(ctx, legs) returns (uint256, uint256) {
            certifies_ = true;
        } catch {
            certifies_ = false;
        }
    }

    function _maxBorrow(int24 tick) internal view returns (uint128 max_) {
        (uint256 onTick, uint256 inRange) = p.getAvailableBorrow(tick, true);
        max_ = uint128(FixedPointMathLib.min(onTick, inRange));
    }

    function _spyOn(int24 captureTick) internal {
        factory.setCapacityModel(address(new CapacityContextSpy(captureTick)), _pairs());
    }

    function _borrowCtx(int24 tick) internal returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        uint256 snap = vm.snapshotState();
        _spyOn(tick);
        BorrowParams memory bp = _buildToken0Borrow(borrower, 1e18, 0);
        bp.loanParams.liquidationTick = tick;
        vm.prank(borrower);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory lbBatch1) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            revert("the spy did not capture the borrow");
        } catch (bytes memory ret) {
            ctx_ = _decodeCapture(ret);
        }
        vm.revertToState(snap);
    }

    function _captureInBatch(bytes memory commands, bytes[] memory outer, int24 tick)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        uint256 snap = vm.snapshotState();
        _spyOn(tick);
        vm.prank(user);
        (bool ok, bytes memory ret) =
            address(router).call(abi.encodeWithSignature("execute(bytes,bytes[])", commands, outer));
        assertFalse(ok, "the spy did not capture the batch's borrow");
        ctx_ = _decodeCapture(ret);
        vm.revertToState(snap);
    }

    function _decodeCapture(bytes memory ret) internal pure returns (ICapacityModel.BorrowCapacityContext memory ctx_) {
        while (bytes4(ret) == IUniPoolRouter.RouterExecutionFailed.selector) {
            (, ret) = abi.decode(_tail(ret), (uint256, bytes));
        }
        assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "spy capture");
        ctx_ = abi.decode(_tail(ret), (ICapacityModel.BorrowCapacityContext));
    }

    function _tail(bytes memory ret) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(ret.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = ret[i + 4];
        }
    }

    function _borrowHints(ICapacityModel.BorrowCapacityContext memory ctx, int24[] memory ticks)
        internal
        view
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        hints_ = new IUniPoolCapacityModelCurve.CapacityHint[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            (int24 lower, int24 upper) = Ticks._calcTickRangeBounds(ticks[i], ctx.grid);
            if (ctx.currentTick + 1 > lower) lower = ctx.currentTick + 1;
            (ctx.tick, ctx.rangeLower, ctx.rangeUpper) = (ticks[i], lower, upper);
            hints_[i] = IUniPoolCapacityModelCurve.CapacityHint({
                isOrder: false, isToken0: true, tick: ticks[i], legs: model.curveBorrowHints(ctx)
            });
        }
    }

    function _loanRecords() internal view returns (bytes memory records_) {
        LoanId[] memory owned = OwnedLoans.ids(p, user);
        for (uint256 i; i < owned.length; ++i) {
            if (!p.getIsLoanActive(owned[i])) continue;
            LoanInfo memory info = p.getLoan(owned[i]);
            records_ = abi.encodePacked(records_, info.tick, info.amount, info.collateral, info.scaledDebt);
        }
    }

    function _book() internal view returns (bytes memory book_) {
        (uint256 r0, uint256 r1) = p.getReserves();
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,,) = p.getSideLedger(false);
        book_ = abi.encode(_loanRecords(), r0, r1, orderBalance, collateralBalance, supplyBalance);
    }
}
