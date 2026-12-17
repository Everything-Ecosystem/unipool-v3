// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import {
    Action,
    BorrowParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    OrderValue,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import {
    UniPoolPairLentExitAfterDebtDoorFixture,
    defaultCurve,
    extremeCurve,
    flatCurve,
    veryConcentratedCurve
} from "./UniPoolPairLentExitAfterDebtFixture.t.sol";

enum Op {
    LEND,
    LEND_SHARES,
    PLACE_LENT,
    BORROW,
    BORROW_OTHER,
    MOVE,
    REPAY_DEBT,
    LIQUIDATE,
    UNLEND_SHARES,
    UNLEND_ASSETS,
    SATELLITE_HOP,
    EXECUTE_FOR_UNLEND,
    CANCEL,
    CANCEL_FOR_CASH,
    CANCEL_SLICE_FOR_CASH,
    CANCEL_SLICE,
    SWAP,
    SWAP_HINTED,
    FILL_TICK,
    LIQUIDITY_ROUND_TRIP,
    LENT_COLLATERAL_LOAN,
    UNLEND_COLLATERAL,
    REPAY_COLLATERAL_LOAN,
    BIG_SWAP
}

struct Plan {
    bool x;
    uint128 lend;
    uint128 order;
    int24 orderTick;
    uint128 borrow;
    int24 borrowTick;
    int24 moveTick;
    uint128 otherBorrow;
    int24 otherBorrowTick;
    uint128 swapIn;
    uint16 hint;
    uint128 liquidity;
    uint128 bigSwapIn;
}

struct Trace {
    Op op;
    bool ok;
    bool booked;
    bool viewQuotes;
    bool notShort;
    bool collateralLent;
    bool restingLent;
    bytes4 selector;
    uint256 quote;
    uint256 lentBefore;
    uint256 lentAfter;
    uint256 cashBefore;
    uint256 cashAfter;
    uint256 otherDebtBefore;
    uint256 otherDebtAfter;
}

struct RouterOrder {
    bool borrow;
    bool loanIsToken0;
    uint128 loanAmount;
    int24 loanTick;
    bool isToken0Out;
    bool exactIn;
    uint128 amount;
    uint8 command;
    bool freshHint;
    uint16 staleHint;
}

struct RouterTake {
    uint256 quotedIn;
    uint256 quotedOut;
    uint256 quoterIn;
    uint256 quoterOut;
    uint256 delivered;
    uint256 paid;
    uint256 lentOrderBefore;
    uint256 lentOrderAfter;
}

interface ILentExitProbe {
    function probeNotShort() external;
}

contract LentExitAccomplice {
    function redeemAll(IERC4626 satellite) external returns (uint256 assets_) {
        assets_ = satellite.redeem(satellite.balanceOf(address(this)), msg.sender, address(this));
    }
}

contract LentExitBypassAttacker is IUniPoolFlashBorrower {
    error LentExitBypassAttackerOnlySelf();
    error LentExitBypassAttackerFlashUnpaid(uint256 held, uint256 owed, uint256 fenced);

    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;
    IERC4626 internal immutable SUPPLY0;
    IERC4626 internal immutable SUPPLY1;
    ILentExitProbe internal immutable PROBE;
    address internal immutable SINK;
    LentExitAccomplice public immutable ACCOMPLICE;

    mapping(bool => Plan) internal _plans;
    Op[] internal _ops;
    Trace[] internal _traces;
    bool internal _x;
    bool internal _probing;
    address internal _to;
    uint256 internal _booked;

    mapping(bool => LoanId) internal _loan;
    mapping(bool => bytes) internal _loanBatch;
    mapping(bool => int24) internal _loanTick;
    mapping(bool => LoanId) internal _collateralLoan;
    mapping(bool => bytes) internal _collateralBatch;
    mapping(bool => uint256[]) internal _orderIds;
    mapping(bool => bytes[]) internal _orderBatches;

    constructor(IUniPoolPair pair, ILentExitProbe probe, address sink) {
        PAIR = pair;
        PROBE = probe;
        SINK = sink;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        (TOKEN0, TOKEN1) = (token0, token1);
        (address supply0, address supply1) = pair.getSupplyTokens();
        (SUPPLY0, SUPPLY1) = (IERC4626(supply0), IERC4626(supply1));
        ACCOMPLICE = new LentExitAccomplice();
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function configure(Plan calldata plan) external {
        _plans[plan.x] = plan;
    }

    function run(bool x, Op[] calldata ops, bool probing) external {
        _start(x, ops, probing, address(this));
        for (uint256 i; i < ops.length; ++i) {
            _exec(i);
        }
    }

    function runInFlash(bool x, Op[] calldata ops, uint256 amount) external {
        _start(x, ops, false, SINK);
        PAIR.flashLoan(address(x ? TOKEN0 : TOKEN1), amount, "");
    }

    function onUniPoolFlashLoan(address, uint256 amount, uint256, bytes calldata) external {
        for (uint256 i; i < _ops.length; ++i) {
            _exec(i);
        }
        uint256 held = (_x ? TOKEN0 : TOKEN1).balanceOf(address(this));
        uint256 fenced;
        for (uint256 i; i < _traces.length; ++i) {
            if (_traces[i].selector == IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector) ++fenced;
        }
        if (held < amount) revert LentExitBypassAttackerFlashUnpaid({ held: held, owed: amount, fenced: fenced });
    }

    function leave(bool x) external returns (bytes4[] memory refusals_) {
        refusals_ = new bytes4[](_orderIds[x].length + 2);
        uint256 n;
        (, uint128 shares,) = PAIR.getSupplyPosition(address(this), x);
        if (shares != 0) {
            try PAIR.unlendShares(x, shares, address(this)) { }
            catch (bytes memory reason) {
                refusals_[n++] = bytes4(reason);
            }
        }
        uint256[] memory ids = _orderIds[x];
        bytes[] memory batches = _orderBatches[x];
        delete _orderIds[x];
        delete _orderBatches[x];
        for (uint256 i; i < ids.length; ++i) {
            try PAIR.cancelOrder(ids[i], 0, true, address(this), batches[i]) { }
            catch (bytes memory reason) {
                refusals_[n++] = bytes4(reason);
                _orderIds[x].push(ids[i]);
                _orderBatches[x].push(batches[i]);
            }
        }
        if (_collateralBatch[x].length != 0) {
            try PAIR.unlendCollateral(_collateralLoan[x], _collateralBatch[x]) returns (bytes memory batch) {
                _collateralBatch[x] = batch;
            } catch (bytes memory reason) {
                refusals_[n++] = bytes4(reason);
            }
        }
    }

    function step(uint256 i) external {
        require(msg.sender == address(this), LentExitBypassAttackerOnlySelf());
        bool x = _x;
        Plan memory p = _plans[x];
        Op op = _ops[i];
        if (op == Op.LEND) {
            PAIR.lendAssets(x, p.lend, address(this));
        } else if (op == Op.LEND_SHARES) {
            PAIR.lendShares(x, p.lend / 2, address(this));
        } else if (op == Op.PLACE_LENT) {
            _placeLent(x, p);
        } else if (op == Op.BORROW) {
            (_loan[x],, _loanBatch[x]) = PAIR.borrow(_params(x, _room(x, p.borrow, p.borrowTick), p.borrowTick));
            _loanTick[x] = p.borrowTick;
        } else if (op == Op.BORROW_OTHER) {
            PAIR.borrow(_params(!x, _room(!x, p.otherBorrow, p.otherBorrowTick), p.otherBorrowTick));
        } else if (op == Op.MOVE) {
            int24 destination = _loanTick[x] == p.moveTick ? p.borrowTick : p.moveTick;
            (, _loanBatch[x]) = PAIR.moveLoanTick(
                MoveLoanTickParams({
                    loanId: _loan[x],
                    tick: destination,
                    maxCollateralIn: type(uint128).max,
                    to: address(this),
                    callbackData: ""
                }),
                _loanBatch[x]
            );
            _loanTick[x] = destination;
        } else if (op == Op.REPAY_DEBT) {
            _loanBatch[x] = _repay(_loan[x], _loanBatch[x]);
        } else if (op == Op.LIQUIDATE) {
            PAIR.liquidate();
        } else if (op <= Op.EXECUTE_FOR_UNLEND) {
            _unlend(x, op);
        } else if (op <= Op.CANCEL_SLICE) {
            _cancel(x, op);
        } else if (op <= Op.FILL_TICK) {
            _take(x, p, op);
        } else if (op == Op.LIQUIDITY_ROUND_TRIP) {
            PAIR.placeLiquidity(p.orderTick, x ? p.liquidity : 0, x ? 0 : p.liquidity, 0, address(this));
            PAIR.closeLiquidity(p.orderTick, 1e18, address(this));
        } else if (op == Op.BIG_SWAP) {
            PAIR.swap(
                SwapParams({ amountIn: p.bigSwapIn, amountOut: 0, isToken0Out: x, to: address(this), callBackData: "" })
            );
        } else {
            _collateral(x, p, op);
        }
    }

    function traces() external view returns (Trace[] memory traces_) {
        traces_ = _traces;
    }

    function orderCount(bool x) external view returns (uint256 count_) {
        count_ = _orderIds[x].length;
    }

    function _start(bool x, Op[] calldata ops, bool probing, address to) internal {
        (_x, _probing, _to, _booked) = (x, probing, to, 0);
        delete _ops;
        delete _traces;
        for (uint256 i; i < ops.length; ++i) {
            _ops.push(ops[i]);
        }
    }

    function _exec(uint256 i) internal {
        bool x = _x;
        Trace memory t;
        t.op = _ops[i];
        t.booked = _booked & _bit(x) != 0;
        if (t.op == Op.SWAP || t.op == Op.SWAP_HINTED || t.op == Op.BIG_SWAP) {
            try PAIR.stabilize() { } catch { }
            t.quote = _quote(x, t.op == Op.BIG_SWAP ? _plans[x].bigSwapIn : _plans[x].swapIn);
        }
        t.viewQuotes = _viewQuotes(x);
        t.collateralLent = _collateralLent(x);
        t.restingLent = _restingLent(x);
        (t.lentBefore, t.cashBefore, t.otherDebtBefore) = (_lent(x), _cash(x), _debt(!x));
        try this.step(i) {
            t.ok = true;
            if (t.op == Op.BORROW || t.op == Op.MOVE) _booked |= _bit(x);
            if (t.op == Op.BORROW_OTHER || t.op == Op.LENT_COLLATERAL_LOAN) _booked |= _bit(!x);
        } catch (bytes memory reason) {
            t.selector = bytes4(reason);
        }
        (t.lentAfter, t.cashAfter, t.otherDebtAfter) = (_lent(x), _cash(x), _debt(!x));
        t.notShort = true;
        if (_probing) {
            try PROBE.probeNotShort() { }
            catch {
                t.notShort = false;
            }
        }
        _traces.push(t);
    }

    function _placeLent(bool x, Plan memory p) internal {
        uint128 amount = p.order;
        try PAIR.getAvailableLentOrder(p.orderTick, x) returns (uint256 onTick, uint256 inRange) {
            uint256 room = FixedPointMathLib.min(onTick, inRange);
            if (room < amount) amount = uint128(room);
        } catch { }
        (uint256 orderId,, bytes memory batch) = PAIR.placeOrder(x, p.orderTick, amount, true, address(this));
        _orderIds[x].push(orderId);
        _orderBatches[x].push(batch);
    }

    function _unlend(bool x, Op op) internal {
        (, uint128 shares, uint256 value) = PAIR.getSupplyPosition(address(this), x);
        if (op == Op.UNLEND_SHARES) {
            PAIR.unlendShares(x, shares, address(this));
        } else if (op == Op.UNLEND_ASSETS) {
            PAIR.unlendAssets(x, uint128(value), address(this));
        } else if (op == Op.SATELLITE_HOP) {
            IERC4626 satellite = x ? SUPPLY0 : SUPPLY1;
            require(satellite.transfer(address(ACCOMPLICE), shares));
            ACCOMPLICE.redeemAll(satellite);
        } else {
            Action[] memory actions = new Action[](1);
            actions[0] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES), data: abi.encode(x, shares, address(this))
            });
            PAIR.executeFor(
                address(this),
                Delegation({
                    actions: actions, executor: address(0), nonce: 0, deadline: uint40(block.timestamp), reusable: false
                }),
                "",
                new bytes[](0)
            );
        }
    }

    function _cancel(bool x, Op op) internal {
        uint256 n = _orderIds[x].length;
        uint256 orderId = n == 0 ? 0 : _orderIds[x][n - 1];
        bytes memory batch = n == 0 ? bytes("") : _orderBatches[x][n - 1];
        bool slice = op == Op.CANCEL_SLICE || op == Op.CANCEL_SLICE_FOR_CASH;
        uint256 amountOut = slice ? PAIR.getOrderValue(batch, orderId).value / 2 : 0;
        (, bytes memory remaining) = PAIR.cancelOrder(
            orderId, amountOut, op == Op.CANCEL_FOR_CASH || op == Op.CANCEL_SLICE_FOR_CASH, address(this), batch
        );
        if (amountOut == 0) {
            _orderIds[x].pop();
            _orderBatches[x].pop();
        } else {
            _orderBatches[x][n - 1] = remaining;
        }
    }

    function _take(bool x, Plan memory p, Op op) internal {
        SwapParams memory params =
            SwapParams({ amountIn: p.swapIn, amountOut: 0, isToken0Out: x, to: address(this), callBackData: "" });
        if (op == Op.SWAP) {
            PAIR.swap(params);
        } else if (op == Op.SWAP_HINTED) {
            PAIR.swapWithHint(params, p.hint);
        } else {
            PAIR.fillTick(
                FillTickParams({
                    isToken0Out: x, tick: p.orderTick, amountIn: p.swapIn, amountOut: 0, to: address(this)
                })
            );
        }
    }

    function _collateral(bool x, Plan memory p, Op op) internal {
        if (op == Op.LENT_COLLATERAL_LOAN) {
            (LoanId loanId,, bytes memory batch) =
                PAIR.borrow(_params(!x, _room(!x, p.otherBorrow, p.otherBorrowTick), p.otherBorrowTick));
            _collateralBatch[x] = PAIR.lendCollateral(loanId, batch);
            _collateralLoan[x] = loanId;
        } else if (op == Op.UNLEND_COLLATERAL) {
            _collateralBatch[x] = PAIR.unlendCollateral(_collateralLoan[x], _collateralBatch[x]);
        } else {
            _collateralBatch[x] = _repay(_collateralLoan[x], _collateralBatch[x]);
        }
    }

    function _repay(LoanId loanId, bytes memory batch) internal returns (bytes memory batch_) {
        (,, batch_) = PAIR.repay(
            RepayParams({
                loanId: loanId,
                amount: PAIR.getLoan(batch, loanId).amount,
                to: address(this),
                deadline: uint40(block.timestamp),
                requireCash: false,
                callbackData: ""
            }),
            batch
        );
    }

    function _params(bool isToken0, uint128 amount, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: address(this),
            to: _to,
            callbackData: ""
        });
    }

    function _room(bool isToken0, uint128 wanted, int24 tick) internal view returns (uint128 amount_) {
        amount_ = wanted;
        try PAIR.getAvailableBorrow(tick, isToken0) returns (uint256 onTick, uint256 inRange) {
            uint256 room = FixedPointMathLib.min(onTick, inRange);
            if (room < amount_) amount_ = uint128(room);
        } catch { }
    }

    function _viewQuotes(bool x) internal view returns (bool quotes_) {
        try PAIR.getLentExitCapacity(x) returns (uint256 capacity) {
            if (capacity != 0) return true;
        } catch { }
        try PAIR.getMaxUnlendShares(address(this), x) returns (uint128 shares) {
            if (shares != 0) return true;
        } catch { }
        try PAIR.getMaxUnlendAssets(address(this), x) returns (uint128 assets) {
            if (assets != 0) return true;
        } catch { }
        IERC4626 satellite = x ? SUPPLY0 : SUPPLY1;
        quotes_ = satellite.maxRedeem(address(this)) != 0 || satellite.maxWithdraw(address(this)) != 0;
    }

    function _quote(bool x, uint128 amountIn) internal view returns (uint256 quote_) {
        try PAIR.quoteAmountOut(x, amountIn) returns (uint128 quote, uint256, uint256, uint256) {
            quote_ = quote;
        } catch { }
    }

    function _collateralLent(bool x) internal view returns (bool lent_) {
        if (_collateralBatch[x].length == 0) return false;
        try PAIR.getIsLoanActive(_collateralBatch[x], _collateralLoan[x]) returns (bool active) {
            if (!active) return false;
        } catch {
            return false;
        }
        try PAIR.getLoan(_collateralBatch[x], _collateralLoan[x]) returns (LoanInfo memory info) {
            lent_ = info.isLent;
        } catch { }
    }

    function _restingLent(bool x) internal view returns (bool resting_) {
        uint256 n = _orderIds[x].length;
        if (n == 0) return false;
        try PAIR.getOrderValue(_orderBatches[x][n - 1], _orderIds[x][n - 1]) returns (OrderValue memory value) {
            resting_ = !value.closed;
        } catch { }
    }

    function _lent(bool x) internal view returns (uint256 lent_) {
        (,, uint128 supply, uint128 lentOrder, uint128 lentCollat,) = PAIR.getSideLedger(x);
        lent_ = uint256(supply) + lentOrder + lentCollat;
    }

    function _cash(bool x) internal view returns (uint256 cash_) {
        IERC20 token = x ? TOKEN0 : TOKEN1;
        cash_ = token.balanceOf(address(this)) + token.balanceOf(address(ACCOMPLICE));
    }

    function _debt(bool isToken0) internal view returns (uint256 debt_) {
        debt_ = isToken0 ? PAIR.getTotalBorrowed0() : PAIR.getTotalBorrowed1();
    }

    function _bit(bool isToken0) internal pure returns (uint256 bit_) {
        bit_ = isToken0 ? 1 : 2;
    }
}

contract LentExitDelegateRelay {
    error LentExitDelegateRelayFailed(bytes reason);

    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolPair pair) {
        PAIR = pair;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function borrowThenRelay(BorrowParams calldata params, bytes calldata relayed) external {
        PAIR.borrow(params);
        (bool ok, bytes memory reason) = address(PAIR).call(relayed);
        require(ok, LentExitDelegateRelayFailed(reason));
    }
}

contract LentExitRouterTaker {
    IUniPoolPair internal immutable PAIR;
    IUniPoolRouter internal immutable ROUTER;
    UniPoolQuoter internal immutable QUOTER;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    constructor(IUniPoolPair pair, IUniPoolRouter router, UniPoolQuoter quoter) {
        (PAIR, ROUTER, QUOTER) = (pair, router, quoter);
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        (TOKEN0, TOKEN1) = (token0, token1);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }

    function take(RouterOrder calldata order) external returns (RouterTake memory take_) {
        if (order.borrow) {
            PAIR.borrow(
                BorrowParams({
                    isToken0: order.loanIsToken0,
                    loanParams: LoanParams({
                        amountOut: order.loanAmount, liquidationTick: order.loanTick, maxCollateralIn: type(uint128).max
                    }),
                    owner: address(this),
                    to: address(this),
                    callbackData: ""
                })
            );
        }
        (IERC20 tokenIn, IERC20 tokenOut) = order.isToken0Out ? (TOKEN1, TOKEN0) : (TOKEN0, TOKEN1);
        _quote(take_, order, address(tokenIn));
        (,,, uint128 lentOrder,,) = PAIR.getSideLedger(order.isToken0Out);
        take_.lentOrderBefore = lentOrder;
        uint256 outBefore = tokenOut.balanceOf(address(this));
        uint256 inBefore = tokenIn.balanceOf(address(this));
        ROUTER.execute(abi.encodePacked(order.command), _inputs(order, take_.quotedIn, tokenIn, tokenOut));
        take_.delivered = tokenOut.balanceOf(address(this)) - outBefore;
        take_.paid = inBefore - tokenIn.balanceOf(address(this));
        (,,, lentOrder,,) = PAIR.getSideLedger(order.isToken0Out);
        take_.lentOrderAfter = lentOrder;
    }

    function _quote(RouterTake memory quoted, RouterOrder calldata order, address tokenIn) internal view {
        if (order.exactIn) {
            (uint128 out,,,) = PAIR.quoteAmountOut(order.isToken0Out, order.amount);
            (uint128 quoterOut,,,) = QUOTER.quoteAmountOut(address(PAIR), tokenIn, order.amount);
            (quoted.quotedIn, quoted.quotedOut, quoted.quoterIn, quoted.quoterOut) =
            (order.amount, out, order.amount, quoterOut);
        } else {
            (uint128 amountIn, uint128 delivered) = PAIR.quoteAmountIn(order.isToken0Out, order.amount);
            (uint128 quoterIn, uint128 quoterOut) = QUOTER.quoteAmountIn(address(PAIR), tokenIn, order.amount);
            (quoted.quotedIn, quoted.quotedOut, quoted.quoterIn, quoted.quoterOut) =
            (amountIn, delivered, quoterIn, quoterOut);
        }
    }

    function _inputs(RouterOrder calldata order, uint256 amountIn, IERC20 tokenIn, IERC20 tokenOut)
        internal
        view
        returns (bytes[] memory inputs_)
    {
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(tokenIn), address(PAIR), address(tokenOut));
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            amountIn, order.exactIn ? 0 : order.amount, path, address(this), IUniPoolModule.PaymentType.TransferFrom
        );
        if (
            order.command == Commands.UNIPOOL_SWAP_EXACT_IN_HINTED
                || order.command == Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED
        ) {
            uint16 hint = order.freshHint ? PAIR.quoteSwapPlan(order.isToken0Out, uint128(amountIn)) : order.staleHint;
            inputs_[0] = bytes.concat(inputs_[0], bytes32(uint256(hint) + 1));
        }
    }
}

abstract contract LentExitBypassCheck is CommonBase {
    uint256 internal constant DUST = 1000;
    uint256 internal constant OP_COUNT = 24;
    uint256 internal constant MAX_OPS = 8;
    bytes4 internal constant FENCE = IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector;

    function _randomOps(uint256 seed, uint256 length) internal pure returns (Op[] memory ops_) {
        ops_ = new Op[](length);
        for (uint256 i; i < length; ++i) {
            ops_[i] = Op(uint256(keccak256(abi.encode(seed, i))) % OP_COUNT);
        }
    }

    function _inspect(Trace[] memory traces, uint16 bps)
        internal
        view
        returns (uint256 violations_, uint256 fenced_, string memory first_)
    {
        for (uint256 i; i < traces.length; ++i) {
            if (traces[i].booked && bps != 0) ++fenced_;
            string memory fault = _fault(traces[i], bps);
            if (bytes(fault).length == 0) continue;
            if (violations_ == 0) {
                first_ = string.concat(
                    "step ",
                    vm.toString(i),
                    " op ",
                    vm.toString(uint256(traces[i].op)),
                    " selector ",
                    vm.toString(abi.encodePacked(traces[i].selector)),
                    ": ",
                    fault
                );
            }
            ++violations_;
        }
    }

    function _fault(Trace memory t, uint16 bps) internal pure returns (string memory fault_) {
        if (!t.notShort) return "the pool is short";
        bool swap = t.op == Op.SWAP || t.op == Op.SWAP_HINTED || t.op == Op.BIG_SWAP;
        if (swap && t.ok && t.cashAfter != t.cashBefore + t.quote) return "the swap missed its same-transaction quote";
        if (!t.booked || bps == 0) {
            if (!t.ok && t.selector == FENCE) return "the fence refused an exit it does not cover";
            return "";
        }
        if (t.viewQuotes) return "a view quotes an exit";
        bool seized = t.otherDebtAfter < t.otherDebtBefore && t.op != Op.REPAY_COLLATERAL_LOAN;
        if (t.op != Op.LIQUIDATE && !seized && t.lentAfter + DUST < t.lentBefore) {
            return "lent principal left the lent ledgers";
        }
        bool plainCollateral = (t.op == Op.REPAY_COLLATERAL_LOAN || t.op == Op.UNLEND_COLLATERAL) && !t.collateralLent;
        if (_exits(t.op) && !plainCollateral && t.cashAfter > t.cashBefore) return "lent value left in cash";
        bool refusedFirst = t.op == Op.UNLEND_SHARES || t.op == Op.UNLEND_ASSETS || t.op == Op.SATELLITE_HOP
            || t.op == Op.EXECUTE_FOR_UNLEND;
        if (refusedFirst && (t.ok || t.selector != FENCE)) return "the fence is not the first refusal";
        bool cashOnly = ((t.op == Op.CANCEL_FOR_CASH || t.op == Op.CANCEL_SLICE_FOR_CASH) && t.restingLent)
            || t.op == Op.UNLEND_COLLATERAL;
        if (cashOnly && !plainCollateral && t.ok) return "a cash-only exit went through";
    }

    function _exits(Op op) internal pure returns (bool exits_) {
        exits_ = (op >= Op.UNLEND_SHARES && op <= Op.CANCEL_SLICE) || op == Op.UNLEND_COLLATERAL
            || op == Op.REPAY_COLLATERAL_LOAN;
    }

    function _fenceRefusals(bytes4[] memory refusals) internal pure returns (uint256 count_) {
        for (uint256 i; i < refusals.length; ++i) {
            if (refusals[i] == FENCE) ++count_;
        }
    }
}

interface ILentExitPlanner {
    function replan() external;
}

contract LentExitBypassHandler is CommonBase, StdUtils, LentExitBypassCheck {
    LentExitBypassAttacker internal immutable ATTACKER;
    ILentExitPlanner internal immutable PLANNER;
    IUniPoolPair internal immutable PAIR;
    IUniPoolFactory internal immutable FACTORY;
    address internal immutable OWNER;

    uint16 public bps = 9000;
    bool public lastX;
    uint256 public bundles;
    uint256 public fencedSteps;
    uint256 public violations;
    string public firstViolation;
    uint256 public laterChecks;
    uint256 public laterFenceRefusals;

    constructor(
        LentExitBypassAttacker attacker,
        ILentExitPlanner planner,
        IUniPoolPair pair,
        IUniPoolFactory factory,
        address owner
    ) {
        (ATTACKER, PLANNER, PAIR, FACTORY, OWNER) = (attacker, planner, pair, factory, owner);
    }

    function bundle(uint256 seed, uint256 length, bool x) external {
        PLANNER.replan();
        ATTACKER.run(x, _randomOps(seed, bound(length, 1, MAX_OPS)), true);
        (uint256 found, uint256 fenced, string memory first) = _inspect(ATTACKER.traces(), bps);
        ++bundles;
        fencedSteps += fenced;
        if (found != 0 && violations == 0) firstViolation = first;
        violations += found;
        lastX = x;
    }

    function borrowFirstBundle(uint256 seed, uint256 length, bool x) external {
        PLANNER.replan();
        Op[] memory ops = _randomOps(seed, bound(length, 2, MAX_OPS));
        ops[0] = Op.BORROW;
        ATTACKER.run(x, ops, true);
        (uint256 found, uint256 fenced, string memory first) = _inspect(ATTACKER.traces(), bps);
        ++bundles;
        fencedSteps += fenced;
        if (found != 0 && violations == 0) firstViolation = first;
        violations += found;
        lastX = x;
    }

    function laterTransaction() external {
        laterFenceRefusals += _fenceRefusals(ATTACKER.leave(lastX));
        ++laterChecks;
    }

    function setLendBorrowBps(uint256 seed) external {
        bps = [uint16(0), 5000, 9000, 10_000][seed % 4];
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = PAIR;
        vm.prank(OWNER);
        FACTORY.setLendBorrowBps(bps, pairs);
    }

    function warp(uint256 duration) external {
        vm.warp(vm.getBlockTimestamp() + bound(duration, 1, 3 days));
        vm.roll(vm.getBlockNumber() + 1);
    }
}

abstract contract LentExitBypassScenarios is
    BackingSurplusOracle,
    LentExitBypassCheck,
    ILentExitProbe,
    ILentExitPlanner
{
    address internal constant SINK = address(0x51F7);
    int24 internal constant LOAN_MARGIN = 40;
    int24 internal constant LOAN_MOVE = 4;
    uint256 internal constant WHOLE_FUNDS = 50_000_000;

    LentExitBypassAttacker internal attacker;

    function probeNotShort() external {
        _check("in-transaction step");
    }

    function replan() public {
        attacker.configure(_plan(true));
        attacker.configure(_plan(false));
    }

    function _venue() internal view virtual returns (IUniPoolPair venue_);

    function _mintTo(bool isToken0, address to, uint256 amount) internal virtual;

    function _unit(bool isToken0) internal view virtual returns (uint256 unit_);

    function _orderTick(bool isToken0) internal view virtual returns (int24 tick_);

    function _restingLentOrder(bool isToken0) internal view virtual returns (uint256 principal_);

    function _setVenueLendBorrowBps(uint16 bps) internal virtual;

    function _skipsFlashRoutes() internal view virtual returns (bool skips_);

    function _deployAttacker() internal {
        attacker = new LentExitBypassAttacker(_venue(), ILentExitProbe(address(this)), SINK);
        _mintTo(true, address(attacker), _amount(true, WHOLE_FUNDS));
        _mintTo(false, address(attacker), _amount(false, WHOLE_FUNDS));
    }

    function _amount(bool isToken0, uint256 whole) internal view returns (uint128 amount_) {
        amount_ = uint128(whole * _unit(isToken0));
    }

    function _plan(bool x) internal view returns (Plan memory plan_) {
        int24 loanTick = _loanTickAt(x, LOAN_MARGIN);
        plan_ = Plan({
            x: x,
            lend: _amount(x, x ? 20_000 : 10_000),
            order: _amount(x, x ? 2000 : 1000),
            orderTick: _orderTick(x),
            borrow: _amount(x, x ? 1000 : 500),
            borrowTick: loanTick,
            moveTick: loanTick + LOAN_MOVE,
            otherBorrow: _amount(!x, x ? 500 : 1000),
            otherBorrowTick: _loanTickAt(!x, LOAN_MARGIN),
            swapIn: 0,
            hint: 0,
            liquidity: _amount(x, x ? 1000 : 500),
            bigSwapIn: 0
        });
        (uint256 reserve0, uint256 reserve1) = _venue().getReserves();
        plan_.bigSwapIn = uint128((x ? reserve1 : reserve0) / 4);
        plan_.swapIn = _swapInPast(x, 2 * plan_.order + _restingLentOrder(x));
        try _venue().quoteSwapPlan(x, plan_.swapIn) returns (uint16 hint) {
            plan_.hint = hint;
        } catch { }
    }

    function _swapInPast(bool x, uint256 target) internal view returns (uint128 amountIn_) {
        amountIn_ = uint128(target * _unit(!x) / _unit(x));
        for (uint256 i; i < 24; ++i) {
            try _venue().quoteAmountOut(x, amountIn_) returns (uint128 out, uint256, uint256, uint256) {
                if (out >= target) return amountIn_;
            } catch {
                return amountIn_ / 2;
            }
            amountIn_ *= 2;
        }
    }

    function _loanTickAt(bool isToken0, int24 margin) internal view returns (int24 tick_) {
        IUniPoolPair venue = _venue();
        (uint256 priceBuy, uint256 priceSell) = venue.getPriceBand();
        uint256 price = isToken0 ? 1e36 / priceSell : priceBuy;
        uint256 multiplier = isToken0 ? venue.getInterestMultiplier0() : venue.getInterestMultiplier1();
        tick_ = venue.calcTickAtPrice(price, multiplier, venue.previewYieldAccumulator(isToken0), true)
            + venue.getTickBuffer() + margin;
    }

    function _ops(Op a, Op b, Op c) internal pure returns (Op[] memory ops_) {
        ops_ = new Op[](3);
        (ops_[0], ops_[1], ops_[2]) = (a, b, c);
    }

    function _ops(Op a, Op b, Op c, Op d) internal pure returns (Op[] memory ops_) {
        ops_ = new Op[](4);
        (ops_[0], ops_[1], ops_[2], ops_[3]) = (a, b, c, d);
    }

    function _flashAttacker(bool x) internal returns (LentExitBypassAttacker flasher_) {
        flasher_ = new LentExitBypassAttacker(_venue(), ILentExitProbe(address(this)), SINK);
        _mintTo(x, address(flasher_), _unit(x));
        _mintTo(!x, address(flasher_), _amount(!x, WHOLE_FUNDS));
        flasher_.configure(_plan(true));
        flasher_.configure(_plan(false));
    }

    function _flash(bool x, Op[] memory ops) internal returns (bool repaid_, bytes4 selector_, uint256 fenced_) {
        LentExitBypassAttacker flasher = _flashAttacker(x);
        try flasher.runInFlash(x, ops, _amount(x, x ? 20_000 : 10_000)) {
            repaid_ = true;
            assertTrue(flasher.traces()[0].ok, "setup: the route deploys lent capital");
        } catch (bytes memory reason) {
            selector_ = bytes4(reason);
            if (selector_ == LentExitBypassAttacker.LentExitBypassAttackerFlashUnpaid.selector) {
                bytes memory args = new bytes(reason.length - 4);
                for (uint256 i; i < args.length; ++i) {
                    args[i] = reason[i + 4];
                }
                (,, fenced_) = abi.decode(args, (uint256, uint256, uint256));
            }
        }
    }

    function _signedCashCancel() internal returns (address victim_, bytes memory relayed_) {
        uint256 key;
        (victim_, key) = makeAddrAndKey("victim");
        _mintTo(true, victim_, _amount(true, 10_000));
        vm.startPrank(victim_);
        (IERC20 token0,) = _venue().getTokens();
        token0.approve(address(_venue()), type(uint256).max);
        (uint256 orderId,, bytes memory batch) =
            _venue().placeOrder(true, _orderTick(true), _amount(true, 1000), true, victim_);
        vm.stopPrank();
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER), data: abi.encode(orderId, uint256(0), false, victim_)
        });
        Delegation memory delegation = Delegation({
            actions: actions,
            executor: address(0),
            nonce: 7,
            deadline: uint40(block.timestamp + 1 days),
            reusable: false
        });
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, _venue().hashDelegation(victim_, delegation));
        bytes[] memory batches = new bytes[](1);
        batches[0] = batch;
        relayed_ =
            abi.encodeCall(IUniPoolPairCore.executeFor, (victim_, delegation, abi.encodePacked(r, s, v), batches));
    }

    function _routes() internal pure returns (Op[][] memory routes_, bool[] memory refused_, bool[] memory cash_) {
        routes_ = new Op[][](18);
        refused_ = new bool[](18);
        cash_ = new bool[](18);
        (routes_[0], refused_[0], cash_[0]) = (_ops(Op.LEND, Op.BORROW, Op.UNLEND_SHARES), true, true);
        (routes_[1], refused_[1], cash_[1]) = (_ops(Op.LEND, Op.BORROW, Op.UNLEND_ASSETS), true, true);
        (routes_[2], refused_[2], cash_[2]) = (_ops(Op.LEND, Op.BORROW, Op.SATELLITE_HOP), true, true);
        (routes_[3], refused_[3], cash_[3]) = (_ops(Op.LEND, Op.BORROW, Op.EXECUTE_FOR_UNLEND), true, true);
        (routes_[4], refused_[4], cash_[4]) = (_ops(Op.LEND_SHARES, Op.BORROW, Op.UNLEND_SHARES), true, true);
        (routes_[5], refused_[5], cash_[5]) = (_ops(Op.LEND, Op.BORROW, Op.REPAY_DEBT, Op.UNLEND_SHARES), true, false);
        (routes_[6], refused_[6], cash_[6]) = (_ops(Op.LEND, Op.BORROW, Op.LIQUIDATE, Op.UNLEND_SHARES), true, true);
        (routes_[7], refused_[7], cash_[7]) = (_ops(Op.LEND, Op.BORROW, Op.MOVE, Op.UNLEND_ASSETS), true, true);
        (routes_[8], refused_[8], cash_[8]) = (_ops(Op.PLACE_LENT, Op.BORROW, Op.CANCEL), false, true);
        (routes_[9], refused_[9], cash_[9]) = (_ops(Op.PLACE_LENT, Op.BORROW, Op.CANCEL_SLICE, Op.CANCEL), false, true);
        (routes_[10], refused_[10], cash_[10]) = (_ops(Op.PLACE_LENT, Op.BORROW, Op.CANCEL_FOR_CASH), true, true);
        (routes_[11], refused_[11], cash_[11]) =
        (_ops(Op.PLACE_LENT, Op.BORROW, Op.CANCEL_SLICE_FOR_CASH, Op.CANCEL_FOR_CASH), true, true);
        (routes_[12], refused_[12], cash_[12]) = (_ops(Op.PLACE_LENT, Op.BORROW, Op.FILL_TICK), false, true);
        (routes_[13], refused_[13], cash_[13]) =
        (_ops(Op.LENT_COLLATERAL_LOAN, Op.BORROW, Op.UNLEND_COLLATERAL, Op.REPAY_COLLATERAL_LOAN), true, true);
        (routes_[14], refused_[14], cash_[14]) =
        (_ops(Op.LENT_COLLATERAL_LOAN, Op.BORROW, Op.REPAY_COLLATERAL_LOAN), false, true);
        (routes_[15], refused_[15], cash_[15]) =
        (_ops(Op.LEND, Op.BORROW, Op.LIQUIDITY_ROUND_TRIP, Op.UNLEND_SHARES), true, true);
        (routes_[16], refused_[16], cash_[16]) =
        (_ops(Op.LEND, Op.BORROW_OTHER, Op.BORROW, Op.SATELLITE_HOP), true, false);
        (routes_[17], refused_[17], cash_[17]) =
        (_ops(Op.LEND, Op.BORROW, Op.BORROW, Op.EXECUTE_FOR_UNLEND), true, true);
    }
}

abstract contract LentExitBypassScenarioTests is LentExitBypassScenarios {
    function test_flashAttack_everyLentExitAfterABorrowOfItsTokenLeavesThePairsFlashUnpaid() public {
        vm.skip(_skipsFlashRoutes());
        _setVenueLendBorrowBps(9000);
        (Op[][] memory routes, bool[] memory refused,) = _routes();
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            for (uint256 r; r < routes.length; ++r) {
                uint256 snapshot = vm.snapshotState();
                (bool repaid, bytes4 selector, uint256 fenced) = _flash(x, routes[r]);
                string memory route = string.concat(x ? "token0" : "token1", " route ", vm.toString(r));
                assertFalse(repaid, string.concat(route, " repaid the flash from lent capital"));
                assertEq(
                    selector,
                    LentExitBypassAttacker.LentExitBypassAttackerFlashUnpaid.selector,
                    string.concat(route, " failed for another reason")
                );
                if (refused[r]) assertGt(fenced, 0, string.concat(route, " was not refused by the fence"));
                _check(route);
                vm.revertToState(snapshot);
            }
        }
    }

    function test_flashAttack_atZeroLendBorrowBps_everyCashRouteRepaysThePairsFlash() public {
        vm.skip(_skipsFlashRoutes());
        _setVenueLendBorrowBps(0);
        (Op[][] memory routes,, bool[] memory cash) = _routes();
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            for (uint256 r; r < routes.length; ++r) {
                if (!cash[r]) continue;
                uint256 snapshot = vm.snapshotState();
                (bool repaid, bytes4 selector, uint256 fenced) = _flash(x, routes[r]);
                string memory route = string.concat(x ? "token0" : "token1", " route ", vm.toString(r));
                assertTrue(
                    repaid, string.concat(route, " is a real exit when open: ", vm.toString(abi.encodePacked(selector)))
                );
                assertEq(fenced, 0, route);
                vm.revertToState(snapshot);
            }
        }
    }

    function test_flashAttack_withoutTheBorrow_repaysThePairsFlash() public {
        vm.skip(_skipsFlashRoutes());
        _setVenueLendBorrowBps(9000);
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            Op[] memory ops = new Op[](2);
            (ops[0], ops[1]) = (Op.LEND, Op.UNLEND_SHARES);
            (bool repaid, bytes4 selector,) = _flash(x, ops);
            assertTrue(
                repaid,
                string.concat("the plain lend round trip is a real exit: ", vm.toString(abi.encodePacked(selector)))
            );
        }
        _check("after the control");
    }

    function test_executeFor_aThirdPartysBorrowTurnsAVictimsSignedCashCancelIntoARehomeItRedeemsNextTransaction()
        public
    {
        vm.skip(_skipsFlashRoutes());
        (IERC20 token0,) = _venue().getTokens();
        (address victim, bytes memory relayed) = _signedCashCancel();
        uint256 heldBefore = token0.balanceOf(victim);
        uint256 snapshot = vm.snapshotState();
        (bool ok,) = address(_venue()).call(relayed);
        assertTrue(ok, "without a borrow the signed cancel runs");
        uint256 cashPaid = token0.balanceOf(victim) - heldBefore;
        assertGt(cashPaid, 0, "without a borrow the signed cancel pays cash");
        vm.revertToState(snapshot);

        LentExitDelegateRelay relay = new LentExitDelegateRelay(_venue());
        _mintTo(false, address(relay), _amount(false, WHOLE_FUNDS));
        relay.borrowThenRelay(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: _amount(true, 1),
                    liquidationTick: _loanTickAt(true, LOAN_MARGIN),
                    maxCollateralIn: type(uint128).max
                }),
                owner: address(relay),
                to: address(relay),
                callbackData: ""
            }),
            relayed
        );

        assertEq(token0.balanceOf(victim), heldBefore, "the victim's signed cancel paid no cash");
        (, uint128 shares,) = _venue().getSupplyPosition(victim, true);
        assertGt(shares, 0, "the victim's order was re-homed onto its supply position");
        _check("after the relayed cancel");

        vm.prank(victim);
        _venue().unlendShares(true, shares, victim);
        assertGe(token0.balanceOf(victim) - heldBefore, cashPaid, "the re-homed position pays at least the cash cancel");
        _check("after the victim's next-transaction unlend");
    }

    function testFuzz_bundle_noLentValueOfABorrowedTokenLeavesAndNoLaterExitIsFenced(
        uint256 seed,
        uint256 length,
        uint256 bpsSeed,
        bool x
    ) public {
        uint16 bps = [uint16(0), 5000, 9000, 10_000][bpsSeed % 4];
        _setVenueLendBorrowBps(bps);
        attacker.run(x, _randomOps(seed, bound(length, 2, MAX_OPS)), true);
        (uint256 violations,, string memory first) = _inspect(attacker.traces(), bps);
        assertEq(violations, 0, first);
        _check("after the bundle");
        assertEq(_fenceRefusals(attacker.leave(x)), 0, "the fence refused an exit in a later transaction");
        _check("after the later exits");
    }

    function testFuzz_bundle_afterLendingEveryWayAndABorrow_nothingLentLeaves(
        uint256 seed,
        uint256 length,
        uint256 warpSeconds,
        bool x
    ) public {
        _setVenueLendBorrowBps(9000);
        vm.warp(vm.getBlockTimestamp() + bound(warpSeconds, 0, 30 days));
        vm.roll(vm.getBlockNumber() + 1);
        replan();
        uint256 n = bound(length, 1, MAX_OPS);
        Op[] memory random = _randomOps(seed, n);
        Op[] memory ops = new Op[](n + 4);
        (ops[0], ops[1], ops[2], ops[3]) = (Op.LEND, Op.PLACE_LENT, Op.LENT_COLLATERAL_LOAN, Op.BORROW);
        for (uint256 i; i < n; ++i) {
            ops[i + 4] = random[i];
        }
        attacker.run(x, ops, true);
        Trace[] memory traces = attacker.traces();
        assertTrue(traces[3].ok, "the borrow is booked");
        (uint256 violations, uint256 fenced, string memory first) = _inspect(traces, 9000);
        assertEq(violations, 0, first);
        assertEq(fenced, n, "every later step ran fenced");
        _check("after the bundle");
        assertEq(_fenceRefusals(attacker.leave(x)), 0, "the fence refused an exit in a later transaction");
        _check("after the later exits");
    }

    function testFuzz_bundle_aBorrowOfTheOtherTokenFencesNothing(uint256 seed, uint256 length, bool x) public {
        _setVenueLendBorrowBps(9000);
        uint256 n = bound(length, 1, MAX_OPS);
        Op[] memory random = _randomOps(seed, n);
        Op[] memory ops = new Op[](n + 4);
        (ops[0], ops[1], ops[2], ops[3]) = (Op.LEND, Op.PLACE_LENT, Op.LENT_COLLATERAL_LOAN, Op.BORROW_OTHER);
        for (uint256 i; i < n; ++i) {
            ops[i + 4] = random[i] == Op.BORROW || random[i] == Op.MOVE ? Op.SWAP : random[i];
        }
        attacker.run(x, ops, true);
        (uint256 violations, uint256 fenced, string memory first) = _inspect(attacker.traces(), 9000);
        assertEq(violations, 0, first);
        assertEq(fenced, 0, "no step ran fenced");
        _check("after the bundle");
    }
}

abstract contract UniPoolPairLentExitAfterDebtBypassFixture is
    UniPoolPairLentExitAfterDebtDoorFixture,
    LentExitBypassScenarios
{
    function setUp() public virtual override {
        super.setUp();
        replan();
    }

    function _holdBeforeAnyLoan() internal virtual override {
        _deployAttacker();
        _shareTheBundlersSupply(true);
        _shareTheBundlersSupply(false);
    }

    function _shareTheBundlersSupply(bool isToken0) internal {
        (address supply0, address supply1) = _p().getSupplyTokens();
        IERC4626 satellite = IERC4626(isToken0 ? supply0 : supply1);
        uint256 half = satellite.balanceOf(address(bundler)) / 2;
        vm.prank(address(bundler));
        assertTrue(satellite.transfer(address(attacker), half), "setup: the attacker holds lent supply");
    }

    function _venue() internal view override returns (IUniPoolPair venue_) {
        venue_ = _p();
    }

    function _mintTo(bool isToken0, address to, uint256 amount) internal override {
        (isToken0 ? token0 : token1).mint(to, amount);
    }

    function _unit(bool) internal pure override returns (uint256 unit_) {
        unit_ = 1e18;
    }

    function _orderTick(bool isToken0) internal view override returns (int24 tick_) {
        tick_ = isToken0 ? _tickBelowTheSpot(1) : _tickAboveTheSpot(1);
    }

    function _restingLentOrder(bool isToken0) internal view override returns (uint256 principal_) {
        principal_ = orderValue[isToken0].principal;
    }

    function _setVenueLendBorrowBps(uint16 bps) internal override {
        _setLendBorrowBps(bps);
    }

    function _skipsFlashRoutes() internal pure override returns (bool skips_) {
        skips_ = _pastBudget();
    }
}

abstract contract UniPoolPairLentExitAfterDebtBypassTest is
    UniPoolPairLentExitAfterDebtBypassFixture,
    LentExitBypassScenarioTests
{
    uint256 internal constant ROUTER_VARIANTS = 6;

    function test_routerSwap_afterABorrowOfTheTokenItBuys_paysItsInTransactionQuoteAndLeavesItsLentOrdersResting()
        public
    {
        _setLendBorrowBps(9000);
        _routerTakes(true, true, false);
    }

    function test_routerSwap_afterABorrowOfTheOtherToken_fillsTheLentOrdersAtItsInTransactionQuote() public {
        _setLendBorrowBps(9000);
        _routerTakes(true, false, true);
    }

    function test_routerSwap_afterABorrowAtZeroLendBorrowBps_fillsTheLentOrdersAtItsInTransactionQuote() public {
        _setLendBorrowBps(0);
        _routerTakes(true, true, true);
    }

    function test_routerSwap_withoutABorrow_fillsTheLentOrdersAtItsInTransactionQuote() public {
        _setLendBorrowBps(9000);
        _routerTakes(false, true, true);
    }

    function _routerTakes(bool borrow, bool sameToken, bool fills) internal {
        LentExitRouterTaker routerTaker = new LentExitRouterTaker(_p(), router, quoter);
        _mintTo(true, address(routerTaker), FUNDS);
        _mintTo(false, address(routerTaker), FUNDS);
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            for (uint256 variant; variant < ROUTER_VARIANTS; ++variant) {
                uint256 snapshot = vm.snapshotState();
                RouterOrder memory order = _routerOrder(x, borrow, sameToken ? x : !x, variant);
                RouterTake memory t = routerTaker.take(order);
                string memory at = string.concat(x ? "token0 out" : "token1 out", " variant ", vm.toString(variant));
                assertEq(t.quoterIn, t.quotedIn, string.concat(at, ": the quoter's input is the pair's"));
                assertEq(t.quoterOut, t.quotedOut, string.concat(at, ": the quoter's output is the pair's"));
                assertEq(t.paid, t.quotedIn, string.concat(at, ": the router pulls the quoted input"));
                assertEq(t.delivered, t.quotedOut, string.concat(at, ": the swap pays its in-transaction quote"));
                if (!order.exactIn) assertGe(t.delivered, order.amount, string.concat(at, ": exact-out is paid"));
                if (fills) {
                    assertLt(
                        t.lentOrderAfter, t.lentOrderBefore, string.concat(at, ": the lent orders it crosses fill")
                    );
                } else {
                    assertEq(t.lentOrderAfter, t.lentOrderBefore, string.concat(at, ": the lent orders stay resting"));
                }
                _check(at);
                vm.revertToState(snapshot);
            }
        }
    }

    function _routerOrder(bool x, bool borrow, bool loanIsToken0, uint256 variant)
        internal
        view
        returns (RouterOrder memory order_)
    {
        uint128 swapIn = bundler.exitBook(x).swapIn;
        (uint128 wallOut,,,) = _p().quoteAmountOut(x, swapIn);
        bool exactIn = variant >= 3;
        uint8[ROUTER_VARIANTS] memory commands = [
            uint8(Commands.UNIPOOL_SWAP_EXACT_OUT),
            uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED),
            uint8(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED),
            uint8(Commands.UNIPOOL_SWAP_EXACT_IN),
            uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED),
            uint8(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED)
        ];
        order_ = RouterOrder({
            borrow: borrow,
            loanIsToken0: loanIsToken0,
            loanAmount: _amount(loanIsToken0, loanIsToken0 ? 100 : 50),
            loanTick: _loanTickAt(loanIsToken0, LOAN_MARGIN),
            isToken0Out: x,
            exactIn: exactIn,
            amount: exactIn ? swapIn : wallOut,
            command: commands[variant],
            freshHint: variant == 1 || variant == 4,
            staleHint: _p().quoteSwapPlan(x, swapIn)
        });
    }
}

abstract contract UniPoolPairLentExitAfterDebtBypassInvariantTest is UniPoolPairLentExitAfterDebtBypassFixture {
    LentExitBypassHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new LentExitBypassHandler(
            attacker, ILentExitPlanner(address(this)), _p(), IUniPoolFactory(address(factory)), owner
        );
        _setLendBorrowBps(9000);
        bytes4[] memory selectors = new bytes4[](5);
        selectors[0] = LentExitBypassHandler.bundle.selector;
        selectors[1] = LentExitBypassHandler.borrowFirstBundle.selector;
        selectors[2] = LentExitBypassHandler.laterTransaction.selector;
        selectors[3] = LentExitBypassHandler.setLendBorrowBps.selector;
        selectors[4] = LentExitBypassHandler.warp.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_noLentValueOfABorrowedTokenLeavesInItsTransaction() public view {
        assertEq(handler.violations(), 0, handler.firstViolation());
    }

    function invariant_noExitIsFencedInALaterTransaction() public view {
        assertEq(handler.laterFenceRefusals(), 0, "the fence refused an exit in a later transaction");
    }

    function invariant_poolIsNeverShort() public {
        _check("invariant");
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassFlatCurveCurveModelTest is UniPoolPairLentExitAfterDebtBypassTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = flatCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassDefaultCurveCurveModelTest is UniPoolPairLentExitAfterDebtBypassTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassExtremeCurveCurveModelTest is UniPoolPairLentExitAfterDebtBypassTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassVeryConcentratedCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBypassTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = veryConcentratedCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassPastBudgetDefaultCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBypassTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }

    function _pastBudget() internal pure override returns (bool pastBudget_) {
        pastBudget_ = true;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 15
/// forge-config: default.invariant.shrink_run_limit = 64
/// forge-config: ci.invariant.shrink_run_limit = 64
contract UniPoolPairLentExitAfterDebtBypassInvariantDefaultCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBypassInvariantTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 15
/// forge-config: default.invariant.shrink_run_limit = 64
/// forge-config: ci.invariant.shrink_run_limit = 64
contract UniPoolPairLentExitAfterDebtBypassInvariantExtremeCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBypassInvariantTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 15
/// forge-config: default.invariant.shrink_run_limit = 64
/// forge-config: ci.invariant.shrink_run_limit = 64
contract UniPoolPairLentExitAfterDebtBypassInvariantFlatCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBypassInvariantTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = flatCurve();
    }
}
