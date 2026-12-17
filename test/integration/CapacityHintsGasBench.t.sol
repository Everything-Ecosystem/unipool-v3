// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, LoanId, LoanParams } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import {
    CapacityHintActor,
    UniPoolPairCapacityHintsExactnessFixture
} from "./UniPoolPairCapacityHintsExactnessFixture.t.sol";

contract CapacityHintsGasBenchTest is UniPoolPairCapacityHintsExactnessFixture {
    bytes internal constant HINT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_CAPACITY_HINT)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint256 internal constant M_HALF = 0;
    uint256 internal constant M_MAX = 1;
    uint256 internal constant M_QUARTER = 2;
    uint256 internal constant M_CERTIFIED = 3;

    struct Op {
        uint8 kind;
        int24[] ticks;
        LoanId moved;
        bool router;
    }

    function _grid() internal pure virtual returns (string memory label_) {
        label_ = "1%";
    }

    function _line(string memory op, string memory variant, bool ok, uint256 gas) internal pure {
        console2.log(
            string.concat("GAS|", _grid(), "|", op, "|", variant, "|ok=", ok ? "1" : "0", "|", vm.toString(gas))
        );
    }

    function _receiptGas() internal view returns (uint256 gas_) {
        Vm.Gas memory g = vm.lastCallGas();
        uint256 refund = g.gasRefunded > 0 ? uint256(uint64(g.gasRefunded)) : 0;
        gas_ = g.gasTotalUsed - FixedPointMathLib.min(refund, g.gasTotalUsed / 5);
    }

    function _measure(uint256 snap, IUniPoolCapacityModelCurve.CapacityHint[] memory hints, bytes memory data)
        internal
        returns (bool ok_, uint256 gas_)
    {
        vm.revertToState(snap);
        bytes memory call = abi.encodeCall(CapacityHintActor.run, (model, address(pair), hints, data));
        (ok_,) = address(actor).call(call);
        gas_ = _receiptGas();
    }

    function _measureRouter(uint256 snap, bytes memory commands, bytes[] memory inputs)
        internal
        returns (bool ok_, uint256 gas_)
    {
        vm.revertToState(snap);
        bytes memory call = abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs);
        vm.prank(borrower);
        (ok_,) = address(router).call(call);
        gas_ = _receiptGas();
    }

    function _opPath(Op memory op) internal pure returns (Path memory path_) {
        path_ = Path({
            kind: op.kind == K_ORDER ? K_ORDER : K_BORROW,
            isToken0: true,
            ticks: op.ticks,
            moved: op.moved,
            pushToken0In: true,
            label: ""
        });
    }

    function _certifiedMaxBorrow(int24 tick) internal returns (uint128 max_) {
        max_ = _maxBorrow(tick, true);
        (bool found, ICapacityModel.BorrowCapacityContext memory ctx) = _borrowQuery(tick, true);
        if (!found) return max_;
        (uint256 tickCap, uint256 rangeCap) = model.curveBorrowCapacities(ctx);
        try model.curveBorrowCapacitiesHinted(ctx, model.curveBorrowHints(ctx)) returns (uint256 t, uint256 r) {
            max_ = uint128(FixedPointMathLib.zeroFloorSub(max_, FixedPointMathLib.max(tickCap - t, rangeCap - r)));
        } catch { }
    }

    function _sequentialCertifiedMaxes(int24[] memory ticks) internal returns (uint128[] memory maxes_) {
        uint256 snap = vm.snapshotState();
        maxes_ = new uint128[](ticks.length);
        for (uint256 i; i < ticks.length; ++i) {
            maxes_[i] = _certifiedMaxBorrow(ticks[i]);
            if (maxes_[i] == 0) continue;
            vm.prank(other);
            try pair.borrow(_borrowParams(other, true, maxes_[i], ticks[i])) returns (
                LoanId, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            } catch { }
        }
        vm.revertToState(snap);
    }

    function _amounts(Op memory op, uint256 mode) internal returns (uint128[] memory amounts_) {
        if (op.kind == K_MULTI) {
            if (mode == M_CERTIFIED) return _sequentialCertifiedMaxes(op.ticks);
            amounts_ = _sequentialMaxes(op.ticks, true);
            if (mode == M_QUARTER) amounts_ = _scaled(amounts_, 1, 4);
            return amounts_;
        }
        amounts_ = new uint128[](1);
        if (mode == M_CERTIFIED) {
            amounts_[0] = _certifiedMaxBorrow(op.ticks[0]);
            return amounts_;
        }
        uint128 max = op.kind == K_ORDER ? _maxOrder(op.ticks[0], true) : _maxBorrow(op.ticks[0], true);
        amounts_[0] = mode == M_MAX ? max : max / 2;
    }

    function _data(Op memory op, uint128[] memory amounts) internal view returns (bytes memory data_) {
        if (op.kind == K_BORROW) return _borrowData(true, amounts[0], op.ticks[0]);
        if (op.kind == K_MULTI) return _multiData(true, amounts, op.ticks);
        if (op.kind == K_MOVE) return _moveData(op.moved, op.ticks[0]);
        data_ = _orderData(true, op.ticks[0], amounts[0]);
    }

    function _leverage(Op memory op, uint128[] memory amounts, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        view
        returns (bytes memory commands_, bytes[] memory outer_)
    {
        LoanParams[] memory loans = new LoanParams[](op.ticks.length);
        uint128 total;
        for (uint256 i; i < op.ticks.length; ++i) {
            loans[i] =
                LoanParams({ amountOut: amounts[i], liquidationTick: op.ticks[i], maxCollateralIn: type(uint128).max });
            total += amounts[i];
        }
        BorrowMultipleParams memory params = BorrowMultipleParams({
            isToken0: true,
            loanParams: loans,
            owner: ActionConstants.MSG_SENDER,
            to: ActionConstants.ADDRESS_THIS,
            callbackData: ""
        });
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(token0), address(pair), address(token1));
        bytes memory borrow = abi.encode(address(pair), params, IUniPoolModule.PaymentType.Transfer);
        bytes memory swap =
            abi.encode(total, uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer);
        uint256 flash = 300_000 * _u(false);
        bytes memory topUp = abi.encode(address(token1), flash, uint160(300_000 * _u(false)));
        bytes memory subCommands = abi.encodePacked(BORROW, SWAP_IN, TOP_UP);
        bytes[] memory sub = new bytes[](3);
        (sub[0], sub[1], sub[2]) = (borrow, swap, topUp);
        if (hints.length != 0) {
            subCommands = abi.encodePacked(HINT, subCommands);
            sub = new bytes[](4);
            (sub[0], sub[1], sub[2], sub[3]) = (abi.encode(address(pair), hints), borrow, swap, topUp);
        }
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token1), flash, subCommands, sub);
        outer_[1] = abi.encode(address(token0), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        outer_[2] = abi.encode(address(token1), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _pair(
        Op memory op,
        string memory name,
        string memory variant,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        uint256 mode
    ) internal {
        uint128[] memory amounts = _amounts(op, mode);
        uint256 snap = vm.snapshotState();
        (bool okU, uint256 gasU) = _run(op, snap, amounts, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        if (okU) _check(string.concat(name, " ", variant, " unhinted"));
        (bool okH, uint256 gasH) = _run(op, snap, amounts, hints);
        if (okH) _check(string.concat(name, " ", variant));
        _line(name, string.concat(variant, " unhinted"), okU, gasU);
        _line(name, variant, okH, gasH);
        assertEq(okH, okU, string.concat(name, " ", variant, ": the hint changes no verdict"));
        vm.revertToState(snap);
    }

    function _run(
        Op memory op,
        uint256 snap,
        uint128[] memory amounts,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal returns (bool ok_, uint256 gas_) {
        if (op.router) {
            (bytes memory commands, bytes[] memory inputs) = _leverage(op, amounts, hints);
            (ok_, gas_) = _measureRouter(snap, commands, inputs);
        } else {
            (ok_, gas_) = _measure(snap, hints, _data(op, amounts));
        }
    }

    function _bench(Op memory op, string memory name) internal {
        uint256 base = vm.snapshotState();
        Path memory path = _opPath(op);
        uint256 small = op.kind == K_MULTI ? M_QUARTER : M_HALF;
        _pair(op, name, "fresh", _hints(path, F_FRESH), small);
        _pair(op, name, "garbage", _garbage(path), small);
        if (op.kind != K_MOVE) _pair(op, name, "fresh, Max request", _hints(path, F_FRESH), M_MAX);
        if (op.kind == K_BORROW || op.kind == K_MULTI) {
            _pair(op, name, "fresh, at the certified Max", _hints(path, F_FRESH), M_CERTIFIED);
        }
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale = _hints(path, F_FRESH);
        _warp(12);
        _pair(op, name, "stale +12 s", stale, small);
        vm.revertToState(base);
        stale = _hints(path, F_FRESH);
        _push(true, 10);
        _warp(12);
        _pair(op, name, "stale after a 1 % swap", stale, small);
        vm.revertToState(base);
        stale = _hints(path, F_FRESH);
        (uint64 ann, uint64 gamma,,,,) = _p().getCurveParams();
        factory.rampAGamma(ann * 2, gamma, uint64(vm.getBlockTimestamp() + 1 days), _one());
        _warp(1 hours);
        _pair(op, name, "rejected (A ramp)", stale, small);
        vm.revertToState(base);
    }

    function _op(uint8 kind, int24[] memory ticks) internal pure returns (Op memory op_) {
        op_ = Op({ kind: kind, ticks: ticks, moved: LoanId.wrap(0), router: false });
    }

    function test_gas_capacityHints_singleBorrow() public {
        _bench(_op(K_BORROW, _single(_liqTick(true, 20))), "borrow token0");
    }

    function test_gas_capacityHints_borrowMultipleNineLoans() public {
        _bench(_op(K_MULTI, _frontTicks(_liqTick(true, 20), 9)), "borrowMultiple x9");
    }

    function test_gas_capacityHints_routerLeverageOpenNineLoans() public {
        Op memory op = _op(K_MULTI, _frontTicks(_liqTick(true, 20), 9));
        op.router = true;
        _bench(op, "router leverage open x9");
    }

    function test_gas_capacityHints_lentOrder() public {
        _bench(_op(K_ORDER, _single(_spotTick() - 3 * _span())), "placeOrder lent token0-sell");
    }

    function test_gas_capacityHints_moveLoanTick() public {
        int24 to = _liqTick(true, 20);
        Op memory op = _op(K_MOVE, _single(to));
        uint128 amount = uint128(FixedPointMathLib.min(_maxBorrow(to, true), _maxBorrow(_liqTick(true, 30), true)) / 2);
        op.moved = _borrowAs(address(actor), true, amount, _liqTick(true, 30));
        _bench(op, "moveLoanTick down");
    }

    function test_gas_capacityHints_moveLoanTickUpToTheDestinationMax() public {
        int24 to = _liqTick(true, 30);
        Op memory op = _op(K_MOVE, _single(to));
        op.moved = _borrowAs(address(actor), true, _maxBorrow(to, true), _liqTick(true, 20));
        Path memory path = _opPath(op);
        _pair(op, "moveLoanTick up to the destination's max", "fresh, Max request", _hints(path, F_FRESH), M_HALF);
    }
}

contract CapacityHintsGasBenchFinestGridTest is CapacityHintsGasBenchTest {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 17;
    }

    function _span() internal pure override returns (int24 span_) {
        span_ = 50;
    }

    function _grid() internal pure override returns (string memory label_) {
        label_ = "finest";
    }
}
