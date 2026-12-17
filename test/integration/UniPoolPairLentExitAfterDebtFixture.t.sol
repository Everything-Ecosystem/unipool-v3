// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    OrderExit,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams,
    TickFill
} from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Adapter } from "../../src/interfaces/IMorphoVaultV2Adapter.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairBorrowCallback } from "../../src/interfaces/IUniPoolPairBorrowCallback.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { A_MULTIPLIER, MAX_GAMMA_SMALL, MIN_A } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { MockMorphoVaultV2 } from "../unit/UniPoolMorphoSupplyAdapter/MockMorphoVaultV2.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deployRouterProxy, deployUniPoolRouter } from "../utils/RouterProxy.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

enum Act {
    NONE,
    BORROW,
    BORROW_MULTIPLE,
    MOVE_DOWN,
    MOVE_UP,
    EXECUTE_FOR_MOVE,
    ROUTER_BORROW,
    CALLBACK_BORROW,
    FLASH_BORROW,
    UNLEND_SHARES,
    UNLEND_ASSETS,
    REDEEM,
    WITHDRAW,
    DEALLOCATE,
    UNLEND_COLLATERAL,
    UNLEND_COLLATERALS,
    CANCEL,
    CANCEL_FOR_CASH,
    EXIT_ORDERS,
    REPAY_FULL,
    REPAY_FULL_FOR_CASH,
    REPAY_PARTIAL,
    SWAP,
    FILL_TICK,
    FILL_TICKS,
    BURN,
    ROUTER_LEVERAGE,
    MARGIN_FLOW,
    MOVE_COLLATERAL_LOAN,
    LEND_COLLATERAL
}

struct Step {
    Act act;
    bool isToken0;
    bool sizedByView;
    uint128 amount;
}

struct Views {
    uint256 capacity;
    uint256 maxShares;
    uint256 maxAssets;
    uint256 maxRedeem;
    uint256 maxWithdraw;
    uint256 deliverable;
    uint256 quote;
    uint256 quoterQuote;
    uint256 simulated;
    bool settlePending;
}

struct Measure {
    uint256 cash;
    uint256 shares;
    uint256 raw;
    uint256 lentOrder;
    uint256 lentCollat;
    uint256 otherLentOrder;
    uint256 loanShares;
    uint256 debt;
    uint256 sideCap;
    uint256 orderPrincipal;
}

struct Outcome {
    Act act;
    bool isToken0;
    bool ok;
    bool bookedBefore;
    bytes4 selector;
    uint256 out;
    Measure pre;
    Measure post;
    Views views;
}

struct DebtBook {
    int24 tick;
    uint128 amount;
    LoanId moveLoan;
    bytes moveBatch;
    int24 moveDown;
    int24 moveUp;
}

struct ExitBook {
    uint128 shares;
    uint128 assets;
    uint128 deallocate;
    uint128 swapIn;
    uint128 burn;
    LoanId collateralLoan;
    bytes collateralBatch;
    int24 collateralMoveTick;
    LoanId[] pairLoans;
    bytes pairBatch;
    uint256 orderId;
    bytes orderBatch;
    int24 orderTick;
}

function flatCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(MIN_A), 1e16, 0, 0);
}

function defaultCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(100 * 4 * A_MULTIPLIER), 1e16, 0, 0);
}

function gammaKneeCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(1000 * 4 * A_MULTIPLIER), uint64(MAX_GAMMA_SMALL), 0, 0);
}

function extremeCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(3000 * 4 * A_MULTIPLIER), 9.5e16, 2500, 500);
}

function veryConcentratedCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(1000 * 4 * A_MULTIPLIER), 4.5e16, 2500, 500);
}

library LentExitAfterDebtActs {
    function books(Act act) internal pure returns (bool books_) {
        books_ = (act >= Act.BORROW && act <= Act.FLASH_BORROW) || act == Act.ROUTER_LEVERAGE;
    }

    function booksTheOtherToken(Act act) internal pure returns (bool books_) {
        books_ = act == Act.MARGIN_FLOW || act == Act.MOVE_COLLATERAL_LOAN;
    }

    function exits(Act act) internal pure returns (bool exits_) {
        exits_ = act >= Act.UNLEND_SHARES && act <= Act.FILL_TICKS;
    }

    function name(Act act) internal pure returns (string memory name_) {
        string[30] memory names = [
            string("none"),
            "borrow",
            "borrowMultiple",
            "moveLoanTick down",
            "moveLoanTick up",
            "executeFor move",
            "router borrow",
            "borrow callback",
            "flash borrow",
            "unlendShares",
            "unlendAssets",
            "satellite redeem",
            "satellite withdraw",
            "adapter deallocate",
            "unlendCollateral",
            "unlendCollaterals",
            "cancelOrder",
            "cancelOrder for cash",
            "exitOrders",
            "repay full",
            "repay full for cash",
            "repay partial",
            "swap",
            "fillTick",
            "fillTicks",
            "burn",
            "router leverage open",
            "margin flow",
            "move collateral loan",
            "lendCollateral"
        ];
        name_ = names[uint256(act)];
    }
}

contract LentExitAfterDebtBundler is IUniPoolFlashBorrower, IUniPoolPairBorrowCallback {
    using LentExitAfterDebtActs for Act;

    error LentExitAfterDebtBundlerOnlySelf();
    error LentExitAfterDebtBundlerOnlyPair();

    uint256 internal constant FLASH_AMOUNT = 1e18;

    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;
    IUniPoolRouter internal immutable ROUTER;
    UniPoolQuoter internal immutable QUOTER;
    IERC4626 internal immutable SUPPLY0;
    IERC4626 internal immutable SUPPLY1;

    mapping(bool => MockMorphoVaultV2) internal _vault;
    mapping(bool => UniPoolMorphoSupplyAdapter) internal _adapter;
    mapping(bool => DebtBook) internal _debt;
    mapping(bool => ExitBook) internal _exit;

    Step[] internal _steps;
    mapping(uint256 => Outcome) internal _outcomes;
    uint256 public count;
    uint256 internal _booked;
    bool internal _payByCallback;

    constructor(IUniPoolPair pair, IUniPoolRouter router, UniPoolQuoter quoter) {
        PAIR = pair;
        ROUTER = router;
        QUOTER = quoter;
        (IERC20 token0, IERC20 token1) = pair.getTokens();
        (TOKEN0, TOKEN1) = (token0, token1);
        (address supply0, address supply1) = pair.getSupplyTokens();
        (SUPPLY0, SUPPLY1) = (IERC4626(supply0), IERC4626(supply1));
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
    }

    function setVault(bool isToken0, MockMorphoVaultV2 vault, UniPoolMorphoSupplyAdapter adapter) external {
        _vault[isToken0] = vault;
        _adapter[isToken0] = adapter;
    }

    function lend(bool isToken0, uint128 amount) external {
        PAIR.lendAssets(isToken0, amount, address(this));
    }

    function placeLentOrder(bool isToken0, int24 tick, uint128 amount) external {
        ExitBook storage e = _exit[isToken0];
        (e.orderId,, e.orderBatch) = PAIR.placeOrder(isToken0, tick, amount, true, address(this));
        e.orderTick = tick;
    }

    function openCollateralLoan(bool collateralIsToken0, int24 tick, uint128 amount, int24 moveTick) external {
        ExitBook storage e = _exit[collateralIsToken0];
        (LoanId loanId,, bytes memory batch) = PAIR.borrow(_single(!collateralIsToken0, amount, tick));
        e.collateralBatch = PAIR.lendCollateral(loanId, batch);
        e.collateralLoan = loanId;
        e.collateralMoveTick = moveTick;
    }

    function openCollateralPair(bool collateralIsToken0, int24 tick, uint128 amount) external {
        ExitBook storage e = _exit[collateralIsToken0];
        (LoanId[] memory loanIds,, bytes memory batch) =
            PAIR.borrow(_multiple(!collateralIsToken0, amount, tick, address(this)));
        batch = PAIR.lendCollateral(loanIds[0], batch);
        e.pairBatch = PAIR.lendCollateral(loanIds[1], batch);
        e.pairLoans = loanIds;
    }

    function openMoveLoan(bool isToken0, int24 tick, uint128 amount, int24 down, int24 up) external {
        DebtBook storage d = _debt[isToken0];
        (d.moveLoan,, d.moveBatch) = PAIR.borrow(_single(isToken0, amount, tick));
        (d.moveDown, d.moveUp) = (down, up);
    }

    function configureDebt(bool isToken0, int24 tick, uint128 amount) external {
        (_debt[isToken0].tick, _debt[isToken0].amount) = (tick, amount);
    }

    function configureExit(bool isToken0, uint128 shares, uint128 assets, uint128 deallocate, uint128 swapIn) external {
        ExitBook storage e = _exit[isToken0];
        (e.shares, e.assets, e.deallocate, e.swapIn) = (shares, assets, deallocate, swapIn);
    }

    function configureBurn(uint128 lpAmount) external {
        _exit[true].burn = lpAmount;
    }

    function run(Step[] calldata steps) external {
        delete _steps;
        for (uint256 i; i < steps.length; ++i) {
            _steps.push(steps[i]);
            delete _outcomes[i];
        }
        count = 0;
        _booked = 0;
        _runFrom(0);
    }

    function act(uint256 i) external returns (uint256 out_) {
        require(msg.sender == address(this), LentExitAfterDebtBundlerOnlySelf());
        Step memory step = _steps[i];
        if (step.act.books()) return _book(step);
        if (step.act.exits() || step.act == Act.BURN) return _leave(step, _outcomes[i].views);
        _margin(step);
    }

    function flash(uint256 i) external {
        require(msg.sender == address(this), LentExitAfterDebtBundlerOnlySelf());
        PAIR.flashLoan(address(TOKEN0), FLASH_AMOUNT, abi.encode(i));
    }

    function onUniPoolFlashLoan(address, uint256, uint256, bytes calldata data) external {
        require(msg.sender == address(PAIR), LentExitAfterDebtBundlerOnlyPair());
        uint256 i = abi.decode(data, (uint256));
        _exec(i);
        _runFrom(i + 1);
    }

    function uniPoolPairBorrowCallback(
        IERC20 token,
        uint256 amount,
        address to,
        uint256 loanFee,
        address feeTo,
        bytes calldata
    ) external {
        require(msg.sender == address(PAIR), LentExitAfterDebtBundlerOnlyPair());
        token.transfer(to, amount);
        if (loanFee != 0) token.transfer(feeTo, loanFee);
    }

    function outcome(uint256 i) external view returns (Outcome memory outcome_) {
        outcome_ = _outcomes[i];
    }

    function exitBook(bool isToken0) external view returns (ExitBook memory book_) {
        book_ = _exit[isToken0];
    }

    function debtBook(bool isToken0) external view returns (DebtBook memory book_) {
        book_ = _debt[isToken0];
    }

    function supportsInterface(bytes4 interfaceId) external view returns (bool supports_) {
        supports_ = interfaceId == type(IERC165).interfaceId
            || (_payByCallback && interfaceId == type(IUniPoolPairBorrowCallback).interfaceId);
    }

    function _runFrom(uint256 i) internal {
        for (; i < _steps.length; ++i) {
            if (_steps[i].act == Act.FLASH_BORROW) {
                _flashFrom(i);
                return;
            }
            _exec(i);
        }
    }

    function _flashFrom(uint256 i) internal {
        try this.flash(i) { }
        catch (bytes memory reason) {
            Outcome storage o = _outcomes[i];
            o.act = Act.FLASH_BORROW;
            o.isToken0 = _steps[i].isToken0;
            o.ok = false;
            o.selector = bytes4(reason);
            count = i + 1;
        }
    }

    function _exec(uint256 i) internal {
        Step memory step = _steps[i];
        Outcome storage o = _outcomes[i];
        o.act = step.act;
        o.isToken0 = step.isToken0;
        o.bookedBefore = _isBooked(step.isToken0);
        _readViews(o.views, step);
        _measure(o.pre, step);
        try this.act(i) returns (uint256 out) {
            o.ok = true;
            o.out = out;
            if (step.act.books()) _markBooked(step.isToken0);
            if (step.act.booksTheOtherToken()) _markBooked(!step.isToken0);
        } catch (bytes memory reason) {
            o.selector = bytes4(reason);
        }
        _measure(o.post, step);
        if (i + 1 > count) count = i + 1;
    }

    function _book(Step memory step) internal returns (uint256 out_) {
        bool t = step.isToken0;
        DebtBook storage d = _debt[t];
        Act a = step.act;
        if (a == Act.BORROW || a == Act.CALLBACK_BORROW || a == Act.FLASH_BORROW) {
            _payByCallback = a == Act.CALLBACK_BORROW;
            PAIR.borrow(_single(t, d.amount, d.tick));
            _payByCallback = false;
        } else if (a == Act.BORROW_MULTIPLE) {
            PAIR.borrow(_multiple(t, d.amount, d.tick, address(this)));
        } else if (a == Act.MOVE_DOWN || a == Act.MOVE_UP) {
            (, d.moveBatch) =
                PAIR.moveLoanTick(_move(d.moveLoan, a == Act.MOVE_DOWN ? d.moveDown : d.moveUp), d.moveBatch);
        } else if (a == Act.EXECUTE_FOR_MOVE) {
            Action memory move = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(_move(d.moveLoan, d.moveUp))
            });
            d.moveBatch = PAIR.executeFor(address(this), _delegation(_one(move)), "", _oneBatch(d.moveBatch))[0];
        } else if (a == Act.ROUTER_BORROW) {
            bytes[] memory inputs = new bytes[](1);
            inputs[0] = abi.encode(
                address(PAIR),
                _multiple(t, d.amount, d.tick, ActionConstants.MSG_SENDER),
                IUniPoolModule.PaymentType.TransferFrom
            );
            ROUTER.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE))), inputs);
        } else {
            _leverage(t);
        }
        out_ = d.amount;
    }

    function _leverage(bool isToken0) internal {
        uint128 amount = _exit[!isToken0].swapIn;
        uint128 debt = _debt[isToken0].amount;
        BorrowMultipleParams memory params = _multiple(isToken0, debt, _debt[isToken0].tick, address(0));
        params.loanParams = _oneLoan(debt, _debt[isToken0].tick);
        params.owner = ActionConstants.MSG_SENDER;
        params.to = ActionConstants.ADDRESS_THIS;
        (IERC20 tokenIn, IERC20 tokenOut) = isToken0 ? (TOKEN0, TOKEN1) : (TOKEN1, TOKEN0);
        if (amount > debt) tokenIn.transfer(address(ROUTER), amount - debt);
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (address(tokenIn), address(PAIR), address(tokenOut));
        bytes[] memory inputs = new bytes[](4);
        inputs[0] = abi.encode(address(PAIR), params, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = abi.encode(
            uint256(amount), uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer
        );
        inputs[2] = abi.encode(address(tokenIn), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        inputs[3] = abi.encode(address(tokenOut), ActionConstants.MSG_SENDER, uint256(0), uint256(0));
        ROUTER.execute(
            abi.encodePacked(
                bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)),
                bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)),
                bytes1(uint8(Commands.SWEEP)),
                bytes1(uint8(Commands.SWEEP))
            ),
            inputs
        );
    }

    function _leave(Step memory step, Views memory v) internal returns (uint256 out_) {
        Act a = step.act;
        if (a <= Act.DEALLOCATE) return _leaveSupply(step, v);
        if (a <= Act.UNLEND_COLLATERALS) return _leaveCollateral(step);
        if (a <= Act.EXIT_ORDERS) return _leaveOrder(step);
        if (a <= Act.REPAY_PARTIAL) return _leaveLoan(step);
        if (a == Act.BURN) {
            (uint128 amount0, uint128 amount1) = PAIR.burn(_exit[true].burn, address(this));
            return uint256(amount0) + amount1;
        }
        out_ = _take(step);
    }

    function _leaveSupply(Step memory step, Views memory v) internal returns (uint256 out_) {
        bool x = step.isToken0;
        ExitBook storage e = _exit[x];
        Act a = step.act;
        IERC4626 satellite = x ? SUPPLY0 : SUPPLY1;
        if (a == Act.UNLEND_SHARES || a == Act.REDEEM) {
            uint256 shares = _size(step, v.maxShares, e.shares);
            if (a == Act.REDEEM) shares = _size(step, v.maxRedeem, e.shares);
            if (a == Act.UNLEND_SHARES) (out_,) = PAIR.unlendShares(x, uint128(shares), address(this));
            else out_ = satellite.redeem(shares, address(this), address(this));
        } else if (a == Act.UNLEND_ASSETS) {
            out_ = _size(step, v.maxAssets, e.assets);
            PAIR.unlendAssets(x, uint128(out_), address(this));
        } else if (a == Act.WITHDRAW) {
            out_ = _size(step, v.maxWithdraw, e.assets);
            satellite.withdraw(out_, address(this), address(this));
        } else {
            out_ = _size(step, v.deliverable, e.deallocate);
            _vault[x].deallocate(IMorphoVaultV2Adapter(address(_adapter[x])), abi.encode(PAIR), out_);
        }
    }

    function _leaveCollateral(Step memory step) internal returns (uint256 out_) {
        ExitBook storage e = _exit[step.isToken0];
        if (step.act == Act.UNLEND_COLLATERAL) {
            e.collateralBatch = PAIR.unlendCollateral(e.collateralLoan, e.collateralBatch);
        } else {
            Action memory unlend =
                Action({ kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERALS), data: abi.encode(e.pairLoans) });
            e.pairBatch = PAIR.executeFor(address(this), _delegation(_one(unlend)), "", _oneBatch(e.pairBatch))[0];
        }
        out_ = 0;
    }

    function _leaveOrder(Step memory step) internal returns (uint256 out_) {
        ExitBook storage e = _exit[step.isToken0];
        if (step.act == Act.EXIT_ORDERS) {
            OrderExit[] memory exitList = new OrderExit[](1);
            exitList[0] = OrderExit({
                kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
                orderId: e.orderId,
                amount: 0,
                requireCash: false,
                tick: 0
            });
            e.orderBatch = PAIR.exitOrders(exitList, address(this), _oneBatch(e.orderBatch))[0];
        } else {
            (out_, e.orderBatch) =
                PAIR.cancelOrder(e.orderId, 0, step.act == Act.CANCEL_FOR_CASH, address(this), e.orderBatch);
        }
    }

    function _leaveLoan(Step memory step) internal returns (uint256 out_) {
        ExitBook storage e = _exit[step.isToken0];
        uint128 amount = PAIR.getLoan(e.collateralBatch, e.collateralLoan).amount;
        if (step.act == Act.REPAY_PARTIAL) amount /= 2;
        (, out_, e.collateralBatch) = PAIR.repay(
            RepayParams({
                loanId: e.collateralLoan,
                amount: amount,
                to: address(this),
                deadline: uint40(block.timestamp),
                requireCash: step.act == Act.REPAY_FULL_FOR_CASH,
                callbackData: ""
            }),
            e.collateralBatch
        );
    }

    function _take(Step memory step) internal returns (uint256 out_) {
        bool x = step.isToken0;
        ExitBook storage e = _exit[x];
        if (step.act == Act.SWAP) {
            uint128 amountIn = step.amount != 0 ? step.amount : e.swapIn;
            PAIR.swap(
                SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: x, to: address(this), callBackData: "" })
            );
        } else if (step.act == Act.FILL_TICK) {
            (out_,) = PAIR.fillTick(
                FillTickParams({
                    isToken0Out: x, tick: e.orderTick, amountIn: e.swapIn, amountOut: 0, to: address(this)
                })
            );
        } else {
            TickFill[] memory fills = new TickFill[](1);
            fills[0] = TickFill({ tick: e.orderTick, amountOut: 0 });
            (out_,) = PAIR.fillTicks(x, e.swapIn, fills, address(this));
        }
    }

    function _margin(Step memory step) internal {
        ExitBook storage e = _exit[step.isToken0];
        if (step.act == Act.MARGIN_FLOW) {
            Action[] memory actions = new Action[](3);
            actions[0] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_COLLATERAL), data: abi.encode(e.collateralLoan)
            });
            actions[1] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK),
                data: abi.encode(_move(e.collateralLoan, e.collateralMoveTick))
            });
            actions[2] = Action({
                kind: uint8(IUniPoolPairCore.ActionKind.LEND_COLLATERAL), data: abi.encode(e.collateralLoan)
            });
            e.collateralBatch =
                PAIR.executeFor(address(this), _delegation(actions), "", _oneBatch(e.collateralBatch))[0];
        } else if (step.act == Act.MOVE_COLLATERAL_LOAN) {
            (, e.collateralBatch) = PAIR.moveLoanTick(_move(e.collateralLoan, e.collateralMoveTick), e.collateralBatch);
        } else {
            e.collateralBatch = PAIR.lendCollateral(e.collateralLoan, e.collateralBatch);
        }
    }

    function _readViews(Views storage v, Step memory step) internal {
        bool x = step.isToken0;
        try PAIR.getLentExitCapacity(x) returns (uint256 capacity) {
            v.capacity = capacity;
        } catch { }
        try PAIR.getMaxUnlendShares(address(this), x) returns (uint128 shares) {
            v.maxShares = shares;
        } catch { }
        try PAIR.getMaxUnlendAssets(address(this), x) returns (uint128 assets) {
            v.maxAssets = assets;
        } catch { }
        IERC4626 satellite = x ? SUPPLY0 : SUPPLY1;
        v.maxRedeem = satellite.maxRedeem(address(this));
        v.maxWithdraw = satellite.maxWithdraw(address(this));
        UniPoolMorphoSupplyAdapter adapter = _adapter[x];
        if (address(adapter) != address(0)) {
            try adapter.deliverableAssets(PAIR) returns (uint256 deliverable) {
                v.deliverable = deliverable;
            } catch { }
        }
        if (step.act != Act.SWAP) return;
        uint128 amountIn = step.amount != 0 ? step.amount : _exit[x].swapIn;
        address tokenIn = address(x ? TOKEN1 : TOKEN0);
        v.settlePending = block.timestamp > PAIR.getLastUpdateTimestamp() || _liquidationPending();
        try QUOTER.simulateAmountOut(address(PAIR), tokenIn, amountIn) returns (
            uint128 simulated, uint256, uint256, uint256
        ) {
            v.simulated = simulated;
        } catch { }
        try PAIR.quoteAmountOut(x, amountIn) returns (uint128 quote, uint256, uint256, uint256) {
            v.quote = quote;
        } catch { }
        try QUOTER.quoteAmountOut(address(PAIR), tokenIn, amountIn) returns (uint128 quote, uint256, uint256, uint256) {
            v.quoterQuote = quote;
        } catch { }
    }

    function _liquidationPending() internal view returns (bool pending_) {
        (uint256 reserve0, uint256 reserve1) = PAIR.getReserves();
        try PAIR.previewReserves() returns (uint256 settled0, uint256 settled1) {
            pending_ = settled0 != reserve0 || settled1 != reserve1;
        } catch {
            pending_ = true;
        }
    }

    function _measure(Measure storage m, Step memory step) internal {
        bool x = step.isToken0;
        address watched = step.act == Act.DEALLOCATE ? address(_vault[x]) : address(this);
        m.cash = (x ? TOKEN0 : TOKEN1).balanceOf(watched);
        (uint128 raw, uint128 shares,) = PAIR.getSupplyPosition(address(this), x);
        (m.raw, m.shares) = (raw, shares);
        (,,, uint128 lentOrder, uint128 lentCollat,) = PAIR.getSideLedger(x);
        (m.lentOrder, m.lentCollat) = (lentOrder, lentCollat);
        (,,, m.otherLentOrder,,) = PAIR.getSideLedger(!x);
        m.debt = x ? PAIR.getTotalBorrowed0() : PAIR.getTotalBorrowed1();
        try PAIR.getSideCap(x) returns (uint256 sideCap) {
            m.sideCap = sideCap;
        } catch { }
        ExitBook storage e = _exit[x];
        if (e.orderBatch.length != 0) {
            try PAIR.getOrderValue(e.orderBatch, e.orderId) returns (OrderValue memory order) {
                m.orderPrincipal = order.principal;
            } catch { }
        }
        if (step.act == Act.UNLEND_COLLATERALS) {
            m.loanShares = _loanShares(e.pairBatch, e.pairLoans.length == 0 ? LoanId.wrap(0) : e.pairLoans[0]);
        } else {
            m.loanShares = _loanShares(e.collateralBatch, e.collateralLoan);
        }
    }

    function _loanShares(bytes memory batch, LoanId loanId) internal view returns (uint256 shares_) {
        if (batch.length == 0) return 0;
        try PAIR.getIsLoanActive(batch, loanId) returns (bool active) {
            if (!active) return 0;
        } catch {
            return 0;
        }
        try PAIR.getLoan(batch, loanId) returns (LoanInfo memory info) {
            shares_ = info.isLent ? info.collateralShares : 0;
        } catch { }
    }

    function _markBooked(bool isToken0) internal {
        _booked |= isToken0 ? 1 : 2;
    }

    function _isBooked(bool isToken0) internal view returns (bool booked_) {
        booked_ = _booked & (isToken0 ? 1 : 2) != 0;
    }

    function _size(Step memory step, uint256 viewed, uint256 configured) internal pure returns (uint256 size_) {
        size_ = step.sizedByView ? viewed : step.amount != 0 ? step.amount : configured;
    }

    function _single(bool isToken0, uint128 amount, int24 tick) internal view returns (BorrowParams memory params_) {
        params_ = BorrowParams({
            isToken0: isToken0,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max }),
            owner: address(this),
            to: address(this),
            callbackData: ""
        });
    }

    function _multiple(bool isToken0, uint128 amount, int24 tick, address who)
        internal
        pure
        returns (BorrowMultipleParams memory params_)
    {
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = LoanParams({ amountOut: amount / 2, liquidationTick: tick, maxCollateralIn: type(uint128).max });
        loans[1] = LoanParams({
            amountOut: amount - amount / 2, liquidationTick: tick + 1, maxCollateralIn: type(uint128).max
        });
        params_ = BorrowMultipleParams({ isToken0: isToken0, loanParams: loans, owner: who, to: who, callbackData: "" });
    }

    function _oneLoan(uint128 amount, int24 tick) internal pure returns (LoanParams[] memory loans_) {
        loans_ = new LoanParams[](1);
        loans_[0] = LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max });
    }

    function _move(LoanId loanId, int24 tick) internal view returns (MoveLoanTickParams memory params_) {
        params_ = MoveLoanTickParams({
            loanId: loanId, tick: tick, maxCollateralIn: type(uint128).max, to: address(this), callbackData: ""
        });
    }

    function _one(Action memory action) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = action;
    }

    function _oneBatch(bytes memory batch) internal pure returns (bytes[] memory batches_) {
        batches_ = new bytes[](1);
        batches_[0] = batch;
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory delegation_) {
        delegation_ = Delegation({
            actions: actions, executor: address(0), nonce: 0, deadline: uint40(block.timestamp), reusable: false
        });
    }
}

abstract contract UniPoolPairLentExitAfterDebtDoorFixture is UniPoolPairFillFixture, BackingSurplusOracle {
    uint128 internal constant FUNDS = 50_000_000e18;
    uint128 internal constant LEND0 = 100_000e18;
    uint128 internal constant LEND1 = 50_000e18;
    uint128 internal constant ALLOCATION0 = 20_000e18;
    uint128 internal constant ALLOCATION1 = 10_000e18;
    uint128 internal constant ORDER0 = 4000e18;
    uint128 internal constant ORDER1 = 2000e18;
    uint128 internal constant DEBT0 = 1000e18;
    uint128 internal constant DEBT1 = 500e18;
    int24 internal constant MARGIN = 40;
    int24 internal constant MOVE_STEP = 4;
    uint16 internal constant BURN_BPS = 10;

    LentExitAfterDebtBundler internal bundler;
    IUniPoolRouter internal router;
    UniPoolQuoter internal quoter;
    mapping(bool => OrderValue) internal orderValue;

    function setUp() public virtual override {
        super.setUp();
        _deployPeriphery();
        bundler = new LentExitAfterDebtBundler(_p(), router, quoter);
        token0.mint(address(bundler), FUNDS);
        token1.mint(address(bundler), FUNDS);
        _deployVault(true, ALLOCATION0);
        _deployVault(false, ALLOCATION1);
        bundler.lend(true, LEND0);
        bundler.lend(false, LEND1);
        _placeOrder(true, ORDER0);
        _placeOrder(false, ORDER1);
        bundler.configureExit(true, _tenth(true), LEND0 / 10, ALLOCATION0 / 10, _swapInThroughTheWall(true));
        bundler.configureExit(false, _tenth(false), LEND1 / 10, ALLOCATION1 / 10, _swapInThroughTheWall(false));
        _holdBeforeAnyLoan();
        _openLoans(true, DEBT0, DEBT1);
        _openLoans(false, DEBT1, DEBT0);
        _fundBurn();
        if (_pastBudget()) {
            _lowerTheLendBudgetUnderTheLentTotal(true);
            _lowerTheLendBudgetUnderTheLentTotal(false);
        }
    }

    function _holdBeforeAnyLoan() internal virtual { }

    function _pastBudget() internal pure virtual returns (bool pastBudget_) {
        pastBudget_ = false;
    }

    function _curve()
        internal
        pure
        virtual
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_);

    /// @dev {_swapInThroughTheWall} sizes a swap that crosses a whole lent wall in one block, past what the spread
    /// guard admits on the default, gamma knee and extreme curves.
    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _pairConfig() internal view virtual override returns (PairCreationConfig memory config_) {
        config_ = super._pairConfig();
        (uint64 ann, uint64 gamma, uint24 lpFeePips, uint24 protocolFeePips) = _curve();
        (config_.curve.ann, config_.curve.gamma) = (ann, gamma);
        if (lpFeePips != 0) {
            (config_.fees.lpSwapFeePips, config_.fees.protocolSwapFeePips) = (lpFeePips, protocolFeePips);
        }
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _p() internal view returns (IUniPoolPair p_) {
        p_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _p();
    }

    function _setLendBorrowBps(uint16 bps) internal {
        factory.setLendBorrowBps(bps, _pairs());
    }

    function _lowerTheLendBudgetUnderTheLentTotal(bool isToken0) internal {
        (,, uint128 supply, uint128 lentOrder, uint128 lentCollat,) = _p().getSideLedger(isToken0);
        (uint256 reserve0, uint256 reserve1) = _p().getReserves();
        uint256 lentTotal = uint256(supply) + lentOrder + lentCollat;
        uint256 capBefore = _p().getSideCap(isToken0);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _p(), isToken0: isToken0 });
        factory.setLendFactor(uint32(lentTotal * 5000 / (isToken0 ? reserve0 : reserve1)), tokens);
        assertLt(_p().getSideCap(isToken0), capBefore, "setup: the lent total runs past the lend budget");
    }

    function _deployPeriphery() internal {
        UniPoolRouter implementation = deployUniPoolRouter(
            IUniPoolFactory(address(factory)),
            IAllowanceTransfer(address(new MockPermit2())),
            IWETH9(address(new WETH9()))
        );
        router = IUniPoolRouter(
            deployRouterProxy(address(implementation), owner, address(new MockAggregator()), address(0), address(0))
        );
        quoter = deployQuoter(owner, address(factory));
    }

    function _deployVault(bool isToken0, uint128 allocation) internal {
        MockERC20 asset = isToken0 ? token0 : token1;
        MockMorphoVaultV2 vault = new MockMorphoVaultV2(address(asset), address(0xC04A));
        UniPoolMorphoSupplyAdapterFactory adapterFactory = deployUniPoolMorphoSupplyAdapterFactory(
            IUniPoolFactory(address(factory)), IMorphoVaultV2Factory(address(0xFAC7)), 0
        );
        UniPoolMorphoSupplyAdapter adapter =
            UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        asset.mint(address(vault), allocation);
        vault.allocate(IMorphoVaultV2Adapter(address(adapter)), abi.encode(_p()), allocation);
        bundler.setVault(isToken0, vault, adapter);
    }

    function _placeOrder(bool isToken0, uint128 cap) internal {
        int24 tick = isToken0 ? _tickBelowTheSpot(1) : _tickAboveTheSpot(1);
        (uint256 onTick, uint256 inRange) = _p().getAvailableLentOrder(tick, isToken0);
        uint128 amount = uint128(FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), cap));
        bundler.placeLentOrder(isToken0, tick, amount);
        ExitBook memory book = bundler.exitBook(isToken0);
        orderValue[isToken0] = _p().getOrderValue(book.orderBatch, book.orderId);
    }

    function _openLoans(bool collateralIsToken0, uint128 moveDebt, uint128 collateralDebt) internal {
        bool loanIsToken0 = !collateralIsToken0;
        int24 tick = _liquidationTick(loanIsToken0, MARGIN);
        bundler.configureDebt(collateralIsToken0, _liquidationTick(collateralIsToken0, MARGIN), moveDebt);
        bundler.openMoveLoan(
            collateralIsToken0,
            _liquidationTick(collateralIsToken0, MARGIN),
            moveDebt,
            _liquidationTick(collateralIsToken0, MARGIN - MOVE_STEP),
            _liquidationTick(collateralIsToken0, MARGIN + MOVE_STEP)
        );
        bundler.openCollateralLoan(collateralIsToken0, tick, collateralDebt, tick + MOVE_STEP);
        bundler.openCollateralPair(collateralIsToken0, tick, collateralDebt);
    }

    function _fundBurn() internal {
        IERC20 lpToken = IERC20(_p().getLPToken());
        uint256 amount = lpToken.balanceOf(lp) * BURN_BPS / 10_000;
        vm.prank(lp);
        lpToken.transfer(address(bundler), amount);
        bundler.configureBurn(uint128(amount));
    }

    function _tenth(bool isToken0) internal view returns (uint128 shares_) {
        (, uint128 shares,) = _p().getSupplyPosition(address(bundler), isToken0);
        shares_ = shares / 10;
    }

    function _liquidationTick(bool isToken0, int24 margin) internal returns (int24 tick_) {
        IUniPoolPair p = _p();
        p.updateState();
        (uint256 r0, uint256 r1) = p.getReserves();
        uint256 price = isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1;
        uint256 multiplier = isToken0 ? p.getInterestMultiplier0() : p.getInterestMultiplier1();
        tick_ = p.calcTickAtPrice(price, multiplier, p.previewYieldAccumulator(isToken0), true) + p.getTickBuffer()
            + margin;
    }

    function _tickBelowTheSpot(int24 ticks) internal view returns (int24 tick_) {
        (, uint256 priceSell) = _p().getPriceBand();
        tick_ = TickMath._calcTickAtPrice(priceSell, TickMath.Rounding.Down, tickGrid) - ticks;
    }

    function _tickAboveTheSpot(int24 ticks) internal view returns (int24 tick_) {
        (uint256 priceBuy,) = _p().getPriceBand();
        tick_ = TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Up, tickGrid) + ticks;
    }

    function _swapInThroughTheWall(bool isToken0Out) internal view returns (uint128 amountIn_) {
        uint256 order = orderValue[isToken0Out].principal;
        amountIn_ = uint128(order);
        (, uint256 wallOut,,) = _p().quoteAmountOut(isToken0Out, amountIn_);
        for (uint256 i; wallOut < order && i < 24; ++i) {
            amountIn_ *= 2;
            (, wallOut,,) = _p().quoteAmountOut(isToken0Out, amountIn_);
        }
        assertGe(wallOut, order, "setup: the swap crosses the whole lent wall");
    }
}
