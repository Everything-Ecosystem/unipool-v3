// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { Vm } from "forge-std/Vm.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import {
    Action,
    BorrowMultipleParams,
    Delegation,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    Order,
    OrderPlacement,
    RepayParams
} from "../../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../../src/interfaces/ICapacityModel.sol";
import { IUniPoolCapacityModelCurve } from "../../../src/interfaces/IUniPoolCapacityModelCurve.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { CapacityContextSpy } from "../../utils/CapacityContextSpy.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { OwnedLoans } from "../../utils/LoanLists.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../../utils/OpenPair.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { CurvePresets } from "../fixtures/CurvePresets.sol";
import { FeePresets } from "../fixtures/FeePresets.sol";
import { GasBenchCurves } from "../fixtures/GasBenchCurves.sol";
import { GasBenchFees } from "../fixtures/GasBenchFees.sol";
import { GasBenchFixture } from "../fixtures/GasBenchFixture.sol";
import { GasBenchGrids } from "../fixtures/GasBenchGrids.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract RouterGasBenchTest is GasBenchFixture {
    using FixedPointMathLib for uint256;

    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant HINT = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_CAPACITY_HINT)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant PULL = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));
    bytes internal constant WRAP = abi.encodePacked(bytes1(uint8(Commands.WRAP_ETH)));
    bytes internal constant UNWRAP = abi.encodePacked(bytes1(uint8(Commands.UNWRAP_ETH)));

    uint128 internal constant SWAP_AMOUNT = 50_000e18;
    uint128 internal constant STALE_FRONT_RUN = 50_000e18;
    uint128 internal constant ADD = 20_000e18;
    uint256 internal constant SLACK = 1e30;
    uint128 internal constant DEBT = 1000e18;
    uint256 internal constant COLLATERAL_FLASH = 10_000e18;
    uint128 internal constant MARGIN = 20_000e18;
    uint128 internal constant ROLL_DEBT = 10_000e18;
    uint256 internal constant LADDER = 5;
    uint128 internal constant FILL_IN = 5000e18;
    uint128 internal constant LEND = 10_000e18;
    uint256 internal constant ETH_IN = 1000e18;
    bytes32 internal constant PERMIT_DETAILS_TYPEHASH =
        keccak256("PermitDetails(address token,uint160 amount,uint48 expiration,uint48 nonce)");
    bytes32 internal constant PERMIT_SINGLE_TYPEHASH = keccak256(
        "PermitSingle(PermitDetails details,address spender,uint256 sigDeadline)PermitDetails(address token,uint160 amount,uint48 expiration,uint48 nonce)"
    );
    bytes32 internal constant PERMIT_BATCH_TYPEHASH = keccak256(
        "PermitBatch(PermitDetails[] details,address spender,uint256 sigDeadline)PermitDetails(address token,uint160 amount,uint48 expiration,uint48 nonce)"
    );

    UniPoolRouter internal router;
    IAllowanceTransfer internal permit2;
    WETH9 internal weth;
    MockERC20Flex internal tokenC;
    IUniPoolPair internal pairC;
    IUniPoolPair internal pairW;
    address internal roller;
    uint256 internal rollerKey;

    function setUp() public override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        weth = new WETH9();
        router = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(0xE450), address(0), address(0)
        );
        tokenC = new MockERC20Flex("Bench TokenC", "BTC", 18);
        tokenC.mint(owner, 2_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        uint24 tier = _pairTypeTier();
        (pairC,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenC), tier, 2_000_000e18, 2_000_000e18, lp, _pairTypeConfigOn(tier)
        );
        vm.deal(owner, 1_000_000e18);
        weth.deposit{ value: 1_000_000e18 }();
        weth.approve(address(factory), type(uint256).max);
        (pairW,) = createOpenPairWithConfig(
            factory, address(weth), address(token1), tier, 1_000_000e18, 1_000_000e18, lp, _pairTypeConfigOn(tier)
        );
        (roller, rollerKey) = makeAddrAndKey("roller");
        token0.mint(roller, ACTOR_BALANCE);
        token1.mint(roller, ACTOR_BALANCE);
        vm.startPrank(roller);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        address[8] memory who = [lp, lp2, maker, maker2, taker, taker2, borrower2, roller];
        for (uint256 i; i < who.length; ++i) {
            _allowRouter(who[i]);
        }
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.approve(address(router), type(uint256).max);
    }

    function _allowRouter(address who) internal {
        tokenC.mint(who, ACTOR_BALANCE);
        MockERC20Flex[3] memory tokens = [token0, token1, tokenC];
        vm.startPrank(who);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i].approve(address(router), type(uint256).max);
            tokens[i].approve(address(permit2), type(uint256).max);
            permit2.approve(address(tokens[i]), address(router), type(uint160).max, type(uint48).max);
        }
        vm.stopPrank();
    }

    function _cmd(uint256 command) internal pure returns (bytes memory commands_) {
        commands_ = abi.encodePacked(bytes1(uint8(command)));
    }

    function _singleMix(bytes memory input) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](1);
        inputs_[0] = input;
    }

    function _path(address tokenIn, IUniPoolPair hop, address tokenOut) internal pure returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (tokenIn, address(hop), tokenOut);
    }

    function _path(address tokenIn, IUniPoolPair hop0, address tokenMid, IUniPoolPair hop1, address tokenOut)
        internal
        pure
        returns (address[] memory path_)
    {
        path_ = new address[](5);
        (path_[0], path_[1], path_[2], path_[3], path_[4]) = (tokenIn, address(hop0), tokenMid, address(hop1), tokenOut);
    }

    function _swapInput(
        uint256 amountIn,
        uint128 amountOut,
        address[] memory path,
        address to,
        IUniPoolModule.PaymentType payment
    ) internal pure returns (bytes memory input_) {
        input_ = abi.encode(amountIn, amountOut, path, to, payment);
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _execute(address who, bytes memory commands, bytes[] memory inputs) internal returns (uint256 gas_) {
        bytes memory data = abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs);
        vm.prank(who);
        (gas_,) = _measureCall(address(router), data);
    }

    function _executeTracked(address who, bytes memory commands, bytes[] memory inputs)
        internal
        returns (uint256 gas_)
    {
        vm.recordLogs();
        gas_ = _execute(who, commands, inputs);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
        OrderBook.ingest(OrderBook.BOOK, address(pair), logs);
    }

    function _token0Path() internal view returns (address[] memory path_) {
        path_ = _path(address(token1), pair, address(token0));
    }

    function test_gas_routerSwap_exactInOneHop_empty() public {
        _enterState(State.Empty);
        bytes[] memory inputs = _singleMix(
            _swapInput(
                SWAP_AMOUNT, 0, _token0Path(), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 before = token0.balanceOf(taker);
        uint256 used = _execute(taker, SWAP_IN, inputs);
        assertGt(token0.balanceOf(taker), before, "ROUTER-01: the taker received token0");
        _record("ROUTER-01", "exact-in, 1 hop, 50k", used);
    }

    function test_gas_routerSwap_exactInTwoHops_empty() public {
        _enterState(State.Empty);
        bytes[] memory inputs = _singleMix(
            _swapInput(
                SWAP_AMOUNT,
                0,
                _path(address(token1), pair, address(token0), pairC, address(tokenC)),
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 before = tokenC.balanceOf(taker);
        uint256 used = _execute(taker, SWAP_IN, inputs);
        assertGt(tokenC.balanceOf(taker), before, "ROUTER-01: the taker received tokenC");
        _record("ROUTER-01", "exact-in, 2 hops, 50k", used);
    }

    function test_gas_routerSwap_exactOutOneHop_empty() public {
        _enterState(State.Empty);
        (uint128 quoted,,,) = pair.quoteAmountOut(true, SWAP_AMOUNT);
        uint128 amountOut = quoted - quoted / 10;
        (uint128 amountIn,) = pair.quoteAmountIn(true, amountOut);
        bytes[] memory inputs = _singleMix(
            _swapInput(
                amountIn, amountOut, _token0Path(), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 before = token0.balanceOf(taker);
        uint256 used = _execute(taker, _cmd(Commands.UNIPOOL_SWAP_EXACT_OUT), inputs);
        assertGe(token0.balanceOf(taker) - before, amountOut, "ROUTER-01: the taker received the exact output");
        _record("ROUTER-01", "exact-out, 1 hop", used);
    }

    function _planOf(uint128 amountIn) internal view returns (uint16 plan_) {
        try pair.quoteSwapPlan(true, amountIn) returns (uint16 plan) {
            plan_ = plan;
        } catch {
            plan_ = type(uint16).max;
        }
    }

    function _amountReaching(uint256 k) internal view returns (uint128 amount_) {
        uint128 lo = 1e18;
        uint128 hi = 4_000_000e18;
        while (hi - lo > 1e18) {
            uint128 mid = lo + (hi - lo) / 2;
            if (_planOf(mid) >= k) hi = mid;
            else lo = mid;
        }
        amount_ = hi;
    }

    function _hintedBook(uint256 n) internal returns (uint128 amountIn_, uint16 kStar_) {
        _placeWalls(_ticksDown(_spotTick(), n), LENT);
        _enterState(State.Empty);
        amountIn_ = _amountReaching(n / 2);
        kStar_ = pair.quoteSwapPlan(true, amountIn_);
        assertGt(kStar_, 0, "ROUTER-02: the plan reaches the book");
    }

    function _exactOutBook(uint256 n) internal returns (bytes memory input_, uint128 amountIn_, uint16 kStar_) {
        (uint128 reach,) = _hintedBook(n);
        (uint128 quoted,,,) = pair.quoteAmountOut(true, reach);
        uint128 amountOut = quoted - quoted / 50;
        (amountIn_,) = pair.quoteAmountIn(true, amountOut);
        kStar_ = pair.quoteSwapPlan(true, amountIn_);
        assertGt(kStar_, 0, "ROUTER-02: the exact-out plan reaches the book");
        input_ = _swapInput(
            amountIn_, amountOut, _token0Path(), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _exactIn(uint128 amountIn) internal view returns (bytes memory input_) {
        input_ = _swapInput(
            amountIn, 0, _token0Path(), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _swapRun(uint256 command, bytes memory input)
        internal
        returns (uint256 gas_, uint256 out_, uint256 ticks_)
    {
        bytes memory data = abi.encodeWithSignature("execute(bytes,bytes[])", _cmd(command), _singleMix(input));
        uint256 before = token0.balanceOf(taker);
        vm.recordLogs();
        vm.prank(taker);
        (gas_,) = _measureCall(address(router), data);
        out_ = token0.balanceOf(taker) - before;
        (ticks_,,) = _fillCounts();
    }

    function _unhintedVsHinted(
        string memory variant,
        uint256 unhinted,
        uint256 hinted,
        bytes memory input,
        uint256 word
    ) internal {
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas, uint256 unhintedOut, uint256 unhintedTicks) = _swapRun(unhinted, input);
        vm.revertToState(snap);
        (uint256 hintedGas, uint256 hintedOut, uint256 hintedTicks) = _swapRun(hinted, abi.encodePacked(input, word));
        vm.revertToState(snap);
        assertGt(unhintedTicks, 0, string.concat("ROUTER-02 ", variant, ": the swap fills walls"));
        assertEq(hintedOut, unhintedOut, string.concat("ROUTER-02 ", variant, ": hinted output == unhinted output"));
        assertEq(hintedTicks, unhintedTicks, string.concat("ROUTER-02 ", variant, ": hinted fills == unhinted fills"));
        _record("ROUTER-02", string.concat(variant, "/unhinted"), unhintedGas);
        _record("ROUTER-02", string.concat(variant, "/hinted"), hintedGas);
    }

    function test_gas_routerSwapHinted_exactInFresh_empty() public {
        uint256[2] memory ns = [uint256(8), 20];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            (uint128 amountIn, uint16 kStar) = _hintedBook(ns[i]);
            _unhintedVsHinted(
                string.concat("exact-in fresh, ", vm.toString(ns[i]), " walls"),
                Commands.UNIPOOL_SWAP_EXACT_IN,
                Commands.UNIPOOL_SWAP_EXACT_IN_HINTED,
                _exactIn(amountIn),
                uint256(kStar) + 1
            );
            vm.revertToState(root);
        }
    }

    function _frontRunUntilStale(uint128 amountIn, uint16 kStar) internal returns (string memory label_) {
        uint256 frontRun;
        for (uint256 i; i < 8 && pair.quoteSwapPlan(true, amountIn) == kStar; ++i) {
            _swap(taker2, false, STALE_FRONT_RUN);
            frontRun += STALE_FRONT_RUN;
        }
        assertNotEq(pair.quoteSwapPlan(true, amountIn), kStar, "ROUTER-02: the front-run moved the plan");
        label_ = string.concat(", ", vm.toString(frontRun / 1000e18), "k front-run the other way");
    }

    function test_gas_routerSwapHinted_exactInStale_empty() public {
        uint256[2] memory ns = [uint256(8), 20];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            (uint128 amountIn, uint16 kStar) = _hintedBook(ns[i]);
            string memory frontRun = _frontRunUntilStale(amountIn, kStar);
            _unhintedVsHinted(
                string.concat("exact-in stale, ", vm.toString(ns[i]), " walls", frontRun),
                Commands.UNIPOOL_SWAP_EXACT_IN,
                Commands.UNIPOOL_SWAP_EXACT_IN_HINTED,
                _exactIn(amountIn),
                uint256(kStar) + 1
            );
            vm.revertToState(root);
        }
    }

    function test_gas_routerSwapHinted_exactInGarbage_empty() public {
        uint256[2] memory ns = [uint256(8), 20];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            (uint128 amountIn, uint16 kStar) = _hintedBook(ns[i]);
            string memory label = string.concat("exact-in garbage, ", vm.toString(ns[i]), " walls");
            _unhintedVsHinted(
                string.concat(label, ", +3"),
                Commands.UNIPOOL_SWAP_EXACT_IN,
                Commands.UNIPOOL_SWAP_EXACT_IN_HINTED,
                _exactIn(amountIn),
                uint256(kStar) + 4
            );
            _unhintedVsHinted(
                string.concat(label, ", all-ones word"),
                Commands.UNIPOOL_SWAP_EXACT_IN,
                Commands.UNIPOOL_SWAP_EXACT_IN_HINTED,
                _exactIn(amountIn),
                type(uint256).max
            );
            vm.revertToState(root);
        }
    }

    function _wholeBook(uint256 n) internal {
        uint256 root = vm.snapshotState();
        if (n != 0) _placeWalls(_ticksDown(_spotTick(), n), LENT);
        _enterState(State.Empty);
        uint128 amountIn = _amountFilling(true, 1_500_000e18, n);
        uint16 kStar = pair.quoteSwapPlan(true, amountIn);
        assertEq(kStar, n, "ROUTER-02: the plan takes the whole book");
        bytes memory input = _exactIn(amountIn);
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas, uint256 unhintedOut, uint256 unhintedTicks) =
            _swapRun(Commands.UNIPOOL_SWAP_EXACT_IN, input);
        vm.revertToState(snap);
        (uint256 hintedGas, uint256 hintedOut, uint256 hintedTicks) =
            _swapRun(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED, abi.encodePacked(input, uint256(kStar) + 1));
        assertEq(unhintedTicks, n, "ROUTER-02: the whole book fills");
        assertEq(hintedOut, unhintedOut, "ROUTER-02: hinted output == unhinted output");
        assertEq(hintedTicks, unhintedTicks, "ROUTER-02: hinted fills == unhinted fills");
        string memory label = string.concat("exact-in whole book, ", vm.toString(n), n == 1 ? " wall" : " walls");
        _record("ROUTER-02", string.concat(label, "/unhinted"), unhintedGas);
        _record("ROUTER-02", string.concat(label, "/hinted"), hintedGas);
        vm.revertToState(root);
    }

    function test_gas_routerSwapHinted_exactInWholeBook_empty() public {
        uint256[4] memory ns = [uint256(0), 1, 8, 20];
        for (uint256 i; i < ns.length; ++i) {
            _wholeBook(ns[i]);
        }
    }

    function test_gas_routerSwapHinted_exactOutFresh_empty() public {
        (bytes memory input,, uint16 kStar) = _exactOutBook(8);
        _unhintedVsHinted(
            "exact-out fresh, 8 walls",
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED,
            input,
            uint256(kStar) + 1
        );
    }

    function test_gas_routerSwapHinted_exactOutStale_empty() public {
        (bytes memory input, uint128 amountIn, uint16 kStar) = _exactOutBook(8);
        _placeWalls(_ticksDown(_spotTick(), 8), UNLENT);
        if (pair.quoteSwapPlan(true, amountIn) == kStar) {
            string memory variant = "exact-out stale, 8 walls, an unlent wall added on every tick after the quote";
            string memory reason = "the added walls do not move the plan: the hint is not stale";
            _recordSkip("ROUTER-02", string.concat(variant, "/unhinted"), reason);
            _recordSkip("ROUTER-02", string.concat(variant, "/hinted"), reason);
            return;
        }
        _unhintedVsHinted(
            "exact-out stale, 8 walls, an unlent wall added on every tick after the quote",
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED,
            input,
            uint256(kStar) + 1
        );
    }

    function test_gas_routerSwapHinted_exactOutGarbage_empty() public {
        (bytes memory input,, uint16 kStar) = _exactOutBook(8);
        _unhintedVsHinted(
            "exact-out garbage, 8 walls, +3",
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED,
            input,
            uint256(kStar) + 4
        );
        _unhintedVsHinted(
            "exact-out garbage, 8 walls, all-ones word",
            Commands.UNIPOOL_SWAP_EXACT_OUT,
            Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED,
            input,
            type(uint256).max
        );
    }

    function test_gas_routerAddLiquidity_existingHolder_empty() public {
        _onReferenceOnly();
        _enterState(State.Empty);
        IERC20 lpToken = lpOf(address(pair));
        uint256 before = lpToken.balanceOf(lp);
        bytes[] memory inputs = _singleMix(
            abi.encode(
                IUniPoolModule.AddLiquidityParams({
                    pair: address(pair),
                    tokenA: address(token0),
                    tokenB: address(token1),
                    amountADesired: ADD,
                    amountBDesired: ADD,
                    amountAMin: 0,
                    amountBMin: 0,
                    vrAMaxDelta: SLACK,
                    vrBMaxDelta: SLACK,
                    to: ActionConstants.MSG_SENDER
                }),
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 used = _execute(lp, _cmd(Commands.UNIPOOL_ADD_LIQUIDITY), inputs);
        assertGt(lpToken.balanceOf(lp), before, "ROUTER-03: the holder received LP");
        _record("ROUTER-03", "add 20k + 20k, existing holder", used);
    }

    function test_gas_routerRemoveLiquidity_partial_empty() public {
        _onReferenceOnly();
        _enterState(State.Empty);
        IERC20 lpToken = lpOf(address(pair));
        uint256 lpBefore = lpToken.balanceOf(lp);
        uint256 before0 = token0.balanceOf(lp);
        uint256 before1 = token1.balanceOf(lp);
        bytes[] memory inputs = _singleMix(
            abi.encode(
                IUniPoolModule.RemoveLiquidityParams({
                    pair: address(pair),
                    tokenA: address(token0),
                    tokenB: address(token1),
                    liquidity: 1000e18,
                    amountAMin: 0,
                    amountBMin: 0,
                    to: ActionConstants.MSG_SENDER
                }),
                IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 used = _execute(lp, _cmd(Commands.UNIPOOL_REMOVE_LIQUIDITY), inputs);
        assertEq(lpBefore - lpToken.balanceOf(lp), 1000e18, "ROUTER-03: the LP was burned");
        assertGt(token0.balanceOf(lp), before0, "ROUTER-03: the holder received token0");
        assertGt(token1.balanceOf(lp), before1, "ROUTER-03: the holder received token1");
        _record("ROUTER-03", "remove 1000 LP", used);
    }

    function _rangeDeposits(uint256 n) internal view returns (OrderPlacement[] memory orders_) {
        int24 st = _spotTick();
        orders_ = new OrderPlacement[](n);
        for (uint256 i; i < n; ++i) {
            bool below = i % 2 == 0;
            int24 step = int24(int256(i / 2));
            orders_[i] = OrderPlacement({
                isLiquidity: true,
                inputIsToken0: false,
                isLent: false,
                tick: below ? st - 1 - step : st + 2 + step,
                inputAmount: 0,
                amount0Max: below ? 20_000e18 : 0,
                amount1Max: below ? 0 : 10_000e18,
                minShares: 0
            });
        }
    }

    function _rangeLoop(OrderPlacement[] memory orders, IUniPoolModule.PaymentType payment)
        internal
        returns (uint256 gas_)
    {
        bytes memory commands = new bytes(orders.length);
        bytes[] memory inputs = new bytes[](orders.length);
        for (uint256 i; i < orders.length; ++i) {
            commands[i] = bytes1(uint8(Commands.UNIPOOL_PLACE_LIQUIDITY));
            inputs[i] = abi.encode(
                address(pair),
                orders[i].tick,
                uint256(orders[i].amount0Max),
                uint256(orders[i].amount1Max),
                orders[i].minShares,
                ActionConstants.MSG_SENDER,
                payment
            );
        }
        gas_ = _execute(lp2, commands, inputs);
    }

    function _rangeBatch(OrderPlacement[] memory orders, IUniPoolModule.PaymentType payment)
        internal
        returns (uint256 gas_)
    {
        bytes[] memory inputs = _singleMix(abi.encode(address(pair), orders, ActionConstants.MSG_SENDER, payment));
        gas_ = _execute(lp2, _cmd(Commands.UNIPOOL_PLACE_ORDERS), inputs);
    }

    function _assertRange(OrderPlacement[] memory orders, string memory label) internal view {
        for (uint256 i; i < orders.length; ++i) {
            assertGt(pair.getLiquidityPosition(lp2, orders[i].tick).shares, 0, label);
        }
    }

    function _range(IUniPoolModule.PaymentType payment, string memory label) internal {
        _enterState(State.Empty);
        uint256[3] memory ns = [uint256(2), 10, 20];
        for (uint256 i; i < ns.length; ++i) {
            OrderPlacement[] memory orders = _rangeDeposits(ns[i]);
            uint256 snap = vm.snapshotState();
            uint256 loop = _rangeLoop(orders, payment);
            _assertRange(orders, "ROUTER-04: every 0x16 deposit landed");
            vm.revertToState(snap);
            uint256 batch = _rangeBatch(orders, payment);
            _assertRange(orders, "ROUTER-04: every 0x18 deposit landed");
            vm.revertToState(snap);
            string memory tag = string.concat(label, ", x", vm.toString(ns[i]));
            _record("ROUTER-04", string.concat(tag, ", one 0x16 each"), loop);
            _record("ROUTER-04", string.concat(tag, ", one 0x18"), batch);
        }
    }

    function test_gas_routerPlaceLiquidity_rangeTransferFrom_empty() public {
        _onReferenceOnly();
        _range(IUniPoolModule.PaymentType.TransferFrom, "transferFrom");
    }

    function test_gas_routerPlaceLiquidity_rangePermit2_empty() public {
        _onReferenceOnly();
        _range(IUniPoolModule.PaymentType.Permit2, "Permit2");
    }

    function _borrowerBook() internal view returns (uint256 loans_, uint256 token0_, uint256 token1_) {
        loans_ = OwnedLoans.countActive(pair, borrower2);
        token0_ = token0.balanceOf(borrower2);
        token1_ = token1.balanceOf(borrower2);
    }

    function _assertSameBooking(
        bytes memory commands,
        bytes[] memory unhinted,
        bytes memory hintedCommands,
        bytes[] memory hinted,
        string memory label
    ) internal returns (uint256 unhintedGas_, uint256 hintedGas_) {
        uint256 snap = vm.snapshotState();
        unhintedGas_ = _executeTracked(borrower2, commands, unhinted);
        (uint256 unhintedLoans, uint256 unhinted0, uint256 unhinted1) = _borrowerBook();
        vm.revertToState(snap);
        hintedGas_ = _executeTracked(borrower2, hintedCommands, hinted);
        (uint256 hintedLoans, uint256 hinted0, uint256 hinted1) = _borrowerBook();
        vm.revertToState(snap);
        assertGt(unhintedLoans, 0, string.concat("ROUTER-05 ", label, ": the loans are booked"));
        assertEq(hintedLoans, unhintedLoans, string.concat("ROUTER-05 ", label, ": hinted loans == unhinted loans"));
        assertEq(hinted0, unhinted0, string.concat("ROUTER-05 ", label, ": hinted token0 == unhinted token0"));
        assertEq(hinted1, unhinted1, string.concat("ROUTER-05 ", label, ": hinted token1 == unhinted token1"));
    }

    function _routerBorrow(State state) internal {
        _enterState(state);
        uint256[3] memory sizes = [uint256(1), 3, 9];
        for (uint256 s; s < sizes.length; ++s) {
            LoanParams[] memory loans = _loansAt(sizes[s], DEBT, _liquidationTick(true, 40), 3);
            IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
                _borrowHints(_captureBorrowCtx(true, loans[0].liquidationTick), loans);
            bytes memory borrow = abi.encode(
                address(pair),
                BorrowMultipleParams({
                    isToken0: true,
                    loanParams: loans,
                    owner: ActionConstants.MSG_SENDER,
                    to: ActionConstants.MSG_SENDER,
                    callbackData: ""
                }),
                IUniPoolModule.PaymentType.TransferFrom
            );
            bytes[] memory hinted = new bytes[](2);
            (hinted[0], hinted[1]) = (abi.encode(address(pair), hints), borrow);
            string memory label = string.concat("borrow x", vm.toString(sizes[s]));
            (uint256 unhintedGas, uint256 hintedGas) =
                _assertSameBooking(BORROW, _singleMix(borrow), abi.encodePacked(HINT, BORROW), hinted, label);
            _record("ROUTER-05", string.concat(label, "/unhinted"), unhintedGas);
            _record("ROUTER-05", string.concat(label, "/hinted"), hintedGas);
        }
    }

    function _routerBorrowInput(LoanParams[] memory loans) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true,
                loanParams: loans,
                owner: ActionConstants.MSG_SENDER,
                to: ActionConstants.MSG_SENDER,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function test_gas_routerCapacityHint_aloneAndStale_empty() public {
        _enterState(State.Empty);
        uint256 root = vm.snapshotState();
        uint256[3] memory sizes = [uint256(1), 3, 9];
        for (uint256 s; s < sizes.length; ++s) {
            LoanParams[] memory loans = _loansAt(sizes[s], DEBT, _liquidationTick(true, 40), 3);
            IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
                _borrowHints(_captureBorrowCtx(true, loans[0].liquidationTick), loans);
            uint256 used = _execute(borrower2, HINT, _singleMix(abi.encode(address(pair), hints)));
            _record("ROUTER-05", string.concat("capacity hint alone x", vm.toString(sizes[s])), used);
            vm.revertToState(root);
        }
        LoanParams[] memory one = _loansAt(1, DEBT, _liquidationTick(true, 40), 3);
        IUniPoolCapacityModelCurve.CapacityHint[] memory stale =
            _borrowHints(_captureBorrowCtx(true, one[0].liquidationTick), one);
        bytes memory borrow = _routerBorrowInput(one);
        bytes[] memory hinted = new bytes[](2);
        (hinted[0], hinted[1]) = (abi.encode(address(pair), stale), borrow);
        _swap(taker2, false, 400_000e18);
        (uint256 unhintedGas, uint256 hintedGas) =
            _assertSameBooking(BORROW, _singleMix(borrow), abi.encodePacked(HINT, BORROW), hinted, "after a 400k swap");
        _record("ROUTER-05", "borrow x1, hint before a 400k swap/unhinted", unhintedGas);
        _record("ROUTER-05", "borrow x1, hint before a 400k swap/hinted", hintedGas);
        vm.revertToState(root);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (unhintedGas, hintedGas) =
            _assertSameBooking(BORROW, _singleMix(borrow), abi.encodePacked(HINT, BORROW), hinted, "30 days later");
        _record("ROUTER-05", "borrow x1, hint taken 30 days earlier/unhinted", unhintedGas);
        _record("ROUTER-05", "borrow x1, hint taken 30 days earlier/hinted", hintedGas);
    }

    function test_gas_routerBorrow_hintedVsUnhinted_empty() public {
        _routerBorrow(State.Empty);
    }

    function test_gas_routerBorrow_hintedVsUnhinted_loans() public {
        _routerBorrow(State.Loans);
    }

    function _leverageOpen(LoanParams[] memory loans, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        returns (bytes memory commands_, bytes[] memory outer_)
    {
        uint256 cost = _collateralCost(loans);
        (commands_, outer_) = _leverageOpen(
            loans, hints, FixedPointMathLib.max(COLLATERAL_FLASH, cost), uint128(FixedPointMathLib.max(MARGIN, cost))
        );
    }

    function _collateralCost(LoanParams[] memory loans) internal returns (uint256 cost_) {
        uint256 snap = vm.snapshotState();
        uint256 before = token1.balanceOf(seeder);
        vm.prank(seeder);
        try pair.borrow(
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: seeder, to: seeder, callbackData: "" })
        ) returns (
            LoanId[] memory, uint128, bytes memory
        ) {
            cost_ = before - token1.balanceOf(seeder);
        } catch { }
        vm.revertToState(snap);
    }

    function _leverageOpen(
        LoanParams[] memory loans,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        uint256 flash,
        uint128 margin
    ) internal view returns (bytes memory commands_, bytes[] memory outer_) {
        uint256 debt;
        for (uint256 i; i < loans.length; ++i) {
            debt += loans[i].amountOut;
        }
        bytes memory borrow = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true,
                loanParams: loans,
                owner: ActionConstants.MSG_SENDER,
                to: ActionConstants.ADDRESS_THIS,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory swap = _swapInput(
            debt,
            0,
            _path(address(token0), pair, address(token1)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory topUp = abi.encode(address(token1), flash, uint160(margin));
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
        outer_[0] = abi.encode(address(pair), address(token1), flash, subCommands, sub);
        outer_[1] = _sweepInput(address(token0));
        outer_[2] = _sweepInput(address(token1));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _captureInBatch(address who, bytes memory commands, bytes[] memory outer, int24 tick)
        internal
        returns (ICapacityModel.BorrowCapacityContext memory ctx_)
    {
        uint256 snap = vm.snapshotState();
        _installCapacitySpy(tick);
        vm.prank(who);
        (bool ok, bytes memory ret) =
            address(router).call(abi.encodeWithSignature("execute(bytes,bytes[])", commands, outer));
        assertFalse(ok, "the spy captured the batch's capacity query");
        while (bytes4(ret) == IUniPoolRouter.RouterExecutionFailed.selector) {
            (, ret) = abi.decode(_stripSelector(ret), (uint256, bytes));
        }
        assertEq(bytes4(ret), CapacityContextSpy.CapturedBorrow.selector, "spy capture");
        ctx_ = abi.decode(_stripSelector(ret), (ICapacityModel.BorrowCapacityContext));
        vm.revertToState(snap);
    }

    function _routerLeverage(State state) internal {
        _enterState(state);
        uint256[3] memory sizes = [uint256(1), 3, 9];
        for (uint256 s; s < sizes.length; ++s) {
            LoanParams[] memory loans = _loansAt(sizes[s], DEBT, _liquidationTick(true, 40), 3);
            (bytes memory commands, bytes[] memory outer) =
                _leverageOpen(loans, new IUniPoolCapacityModelCurve.CapacityHint[](0));
            IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
                _borrowHints(_captureInBatch(borrower2, commands, outer, loans[0].liquidationTick), loans);
            (bytes memory hintedCommands, bytes[] memory hintedOuter) = _leverageOpen(loans, hints);
            string memory label = string.concat("leverage open x", vm.toString(sizes[s]));
            (uint256 unhintedGas, uint256 hintedGas) =
                _assertSameBooking(commands, outer, hintedCommands, hintedOuter, label);
            _record("ROUTER-05", string.concat(label, "/unhinted"), unhintedGas);
            _record("ROUTER-05", string.concat(label, "/hinted"), hintedGas);
        }
    }

    function test_gas_routerLeverageOpen_amountsDiffer_loans() public {
        _enterState(State.Loans);
        LoanParams[] memory loans = _loansAt(9, DEBT, _liquidationTick(true, 40), 3);
        for (uint256 i; i < loans.length; ++i) {
            loans[i].amountOut = DEBT + uint128(i) * 1e18;
        }
        (bytes memory commands, bytes[] memory outer) =
            _leverageOpen(loans, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints =
            _borrowHints(_captureInBatch(borrower2, commands, outer, loans[0].liquidationTick), loans);
        (bytes memory hintedCommands, bytes[] memory hintedOuter) = _leverageOpen(loans, hints);
        (uint256 unhintedGas, uint256 hintedGas) =
            _assertSameBooking(commands, outer, hintedCommands, hintedOuter, "leverage open x9, amounts differ");
        _executeTracked(borrower2, commands, outer);
        _assertPoolNotShort("leverage open x9, amounts differ: the pool is not short");
        _record("ROUTER-05", "leverage open x9, amounts differ/unhinted", unhintedGas);
        _record("ROUTER-05", "leverage open x9, amounts differ/hinted", hintedGas);
    }

    function test_gas_routerLeverageOpen_hintedVsUnhinted_empty() public {
        _routerLeverage(State.Empty);
    }

    function test_gas_routerLeverageOpen_hintedVsUnhinted_loans() public {
        _routerLeverage(State.Loans);
    }

    struct Ladder {
        LoanParams[] loans;
        uint256 debt;
        uint128 cost;
    }

    function _maxedLadder(
        LoanParams[] memory loans,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints,
        bool certified
    ) internal returns (Ladder memory ladder_) {
        uint256 snap = vm.snapshotState();
        uint256 before = token1.balanceOf(seeder);
        ladder_.loans = new LoanParams[](loans.length);
        for (uint256 i; i < loans.length; ++i) {
            int24 tick = loans[i].liquidationTick;
            (uint256 exact, uint256 room) = _borrowMaxes(tick, true, hints[i].legs);
            uint128 amount = uint128(certified ? room : exact);
            ladder_.loans[i] =
                LoanParams({ amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max });
            ladder_.debt += amount;
            vm.prank(seeder);
            pair.borrowTracked(_borrowParams(seeder, true, amount, tick));
        }
        ladder_.cost = uint128(before - token1.balanceOf(seeder));
        vm.revertToState(snap);
    }

    function _marginFirstLeverageOpen(Ladder memory ladder, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        view
        returns (Batch memory batch_)
    {
        uint256 upfront = ladder.cost / 2;
        (bytes memory commands, bytes[] memory outer) =
            _leverageOpen(ladder.loans, hints, ladder.cost - upfront, ladder.cost);
        batch_.commands = abi.encodePacked(TOP_UP, commands);
        batch_.inputs = new bytes[](outer.length + 1);
        batch_.inputs[0] = abi.encode(address(token1), upfront, uint160(upfront));
        for (uint256 i; i < outer.length; ++i) {
            batch_.inputs[i + 1] = outer[i];
        }
    }

    function _leverageTwin(
        string memory variant,
        Ladder memory ladder,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal returns (uint256 unhintedGas_, uint256 hintedGas_) {
        Batch memory unhinted = _marginFirstLeverageOpen(ladder, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        Batch memory hinted = _marginFirstLeverageOpen(ladder, hints);
        string memory row = _rowName("ROUTER-11", variant);
        uint256 snap = vm.snapshotState();
        (unhintedGas_, hintedGas_) = _routerUnhintedThenHinted(row, borrower2, unhinted, hinted);
        assertEq(
            OwnedLoans.countActive(pair, borrower2), ladder.loans.length, string.concat(row, ": every loan is open")
        );
        vm.revertToState(snap);
    }

    function _ladderHints(LoanParams[] memory loans)
        internal
        returns (IUniPoolCapacityModelCurve.CapacityHint[] memory hints_)
    {
        (bytes memory commands, bytes[] memory outer) =
            _leverageOpen(loans, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        hints_ = _borrowHints(_captureInBatch(borrower2, commands, outer, loans[0].liquidationTick), loans);
    }

    function _leverageAtTheMax(uint24 tier, int16 span, string memory grid) internal {
        _onTier(tier);
        if (_capacityHintsRefused()) vm.skip(true);
        _allowRouter(borrower2);
        LoanParams[] memory loans = _loansAt(9, DEBT, _liquidationTick(true, 40 * span), 3);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _ladderHints(loans);
        Ladder memory exact = _maxedLadder(loans, hints, false);
        Ladder memory certified = _maxedLadder(loans, hints, true);
        string memory variant = string.concat("leverage open x9, ", grid, " grid, at the ");
        _logCertifiedShare(string.concat("ROUTER-11 ", variant, "Max"), exact.debt, certified.debt);
        (uint256 unhintedGas, uint256 hintedGas) = _leverageTwin(string.concat(variant, "exact Max"), exact, hints);
        _record("ROUTER-11", string.concat(variant, "exact Max/unhinted"), unhintedGas);
        _record("ROUTER-11", string.concat(variant, "exact Max/hinted"), hintedGas);
        (, hintedGas) = _leverageTwin(string.concat(variant, "certified Max"), certified, hints);
        _record("ROUTER-11", string.concat(variant, "certified Max/hinted"), hintedGas);
    }

    function test_gas_routerLeverageOpenHinted_atTheMaxOnePercentGrid_empty() public {
        _leverageAtTheMax(OnePercentGrid.TIER, 1, "1 %");
    }

    function test_gas_routerLeverageOpenHinted_atTheMaxBasisPointGrid_empty() public {
        _leverageAtTheMax(BASIS_POINT_TIER, 10, "1 bp");
    }

    function test_gas_routerLeverageOpenHinted_atTheMaxFinestGrid_empty() public {
        _leverageAtTheMax(FINEST_TIER, 50, "0.17 bp");
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rollerKey, pair.hashDelegation(roller, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _delegation(Action[] memory actions) internal view returns (Delegation memory delegation_) {
        delegation_ = Delegation({
            actions: actions,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
    }

    function _oneAction(Action memory action) internal pure returns (Action[] memory actions_) {
        actions_ = new Action[](1);
        actions_[0] = action;
    }

    function _repayAction(LoanId loanId, uint128 amount) internal view returns (Action memory action_) {
        action_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(router),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
                })
            )
        });
    }

    function _debtOf(LoanInfo memory loan) internal view returns (uint256 debt_) {
        debt_ = uint256(loan.scaledDebt).fullMulDivUp(pair.previewInterestMultiplier0(vm.getBlockTimestamp()), RAY);
    }

    function _rollBatch(
        bytes memory executeFor,
        LoanParams[] memory loans,
        uint256 flashAmount,
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints
    ) internal view returns (bytes memory commands_, bytes[] memory outer_) {
        bytes memory subCommands;
        bytes[] memory sub;
        if (hints.length != 0) {
            subCommands = abi.encodePacked(HINT, EXECUTE_FOR, BORROW);
            sub = new bytes[](3);
            (sub[0], sub[1], sub[2]) = (abi.encode(address(pair), hints), executeFor, _rollBorrow(loans));
        } else {
            subCommands = abi.encodePacked(EXECUTE_FOR, BORROW);
            sub = new bytes[](2);
            (sub[0], sub[1]) = (executeFor, _rollBorrow(loans));
        }
        outer_ = new bytes[](4);
        outer_[0] = abi.encode(address(token1), ActionConstants.ADDRESS_THIS, uint160(MARGIN));
        outer_[1] = abi.encode(address(pair), address(token0), flashAmount, subCommands, sub);
        outer_[2] = _sweepInput(address(token0));
        outer_[3] = _sweepInput(address(token1));
        commands_ = abi.encodePacked(PULL, FLASH, SWEEP, SWEEP);
    }

    function _rollBorrow(LoanParams[] memory loans) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true,
                loanParams: loans,
                owner: ActionConstants.MSG_SENDER,
                to: ActionConstants.ADDRESS_THIS,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.Transfer
        );
    }

    function _openRoll(State state, int24 tickDelta)
        internal
        returns (LoanId loanId_, LoanParams[] memory loans_, bytes memory executeFor_, uint256 flashAmount_)
    {
        loanId_ = _openLoan(roller, true, ROLL_DEBT, 40);
        _enterState(state);
        LoanInfo memory loan = pair.getLoan(loanId_);
        flashAmount_ = _debtOf(loan);
        loans_ = new LoanParams[](1);
        loans_[0] = LoanParams({
            amountOut: uint128(flashAmount_ + pair.flashFee(address(token0), flashAmount_)),
            liquidationTick: loan.tick + tickDelta,
            maxCollateralIn: type(uint128).max
        });
        Delegation memory delegation = _delegation(_oneAction(_repayAction(loanId_, loan.amount)));
        executeFor_ =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
    }

    function _roll(State state, int24 tickDelta) internal returns (uint256 gas_) {
        (LoanId loanId, LoanParams[] memory loans, bytes memory executeFor, uint256 flashAmount) =
            _openRoll(state, tickDelta);
        (bytes memory commands, bytes[] memory outer) =
            _rollBatch(executeFor, loans, flashAmount, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        gas_ = _executeTracked(roller, commands, outer);
        assertEq(OwnedLoans.countActive(pair, roller), 1, "ROUTER-06: the roller holds one loan");
        assertEq(pair.getLoan(loanId).amount, 0, "ROUTER-06: the old loan is closed");
    }

    function _openMove(State state, int24 tickDelta)
        internal
        returns (LoanId loanId_, int24 target_, bytes memory executeFor_)
    {
        loanId_ = _openLoan(roller, true, ROLL_DEBT, 40);
        _enterState(state);
        target_ = pair.getLoan(loanId_).tick + tickDelta;
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId_,
            tick: target_,
            maxCollateralIn: type(uint128).max,
            to: roller,
            callbackData: abi.encode(IUniPoolModule.PaymentType.Permit2, roller)
        });
        Delegation memory delegation = _delegation(
            _oneAction(Action({ kind: uint8(IUniPoolPairCore.ActionKind.MOVE_LOAN_TICK), data: abi.encode(params) }))
        );
        executeFor_ =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
    }

    function _moveBatch(bytes memory executeFor, IUniPoolCapacityModelCurve.CapacityHint[] memory hints)
        internal
        view
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        if (hints.length != 0) {
            commands_ = abi.encodePacked(HINT, EXECUTE_FOR);
            inputs_ = new bytes[](2);
            (inputs_[0], inputs_[1]) = (abi.encode(address(pair), hints), executeFor);
        } else {
            commands_ = EXECUTE_FOR;
            inputs_ = _singleMix(executeFor);
        }
    }

    function _moveThroughTheRouter(State state, int24 tickDelta) internal returns (uint256 gas_) {
        (LoanId loanId, int24 target, bytes memory executeFor) = _openMove(state, tickDelta);
        (bytes memory commands, bytes[] memory inputs) =
            _moveBatch(executeFor, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        gas_ = _executeTracked(roller, commands, inputs);
        assertEq(pair.getLoan(loanId).tick, target, "ROUTER-06: the loan moved");
    }

    function _openLadder(State state)
        internal
        returns (LoanId[] memory ids_, LoanParams[] memory loans_, bytes memory executeFor_, uint256 flashAmount_)
    {
        int24 first = _liquidationTick(true, 40);
        LoanParams[] memory open = new LoanParams[](LADDER);
        for (uint256 i; i < LADDER; ++i) {
            open[i] = LoanParams({
                amountOut: ROLL_DEBT / uint128(LADDER),
                liquidationTick: first + int24(int256(i)),
                maxCollateralIn: type(uint128).max
            });
        }
        vm.prank(roller);
        (ids_,) = pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: open, owner: roller, to: roller, callbackData: "" })
        );
        _enterState(state);
        Action[] memory repays = new Action[](LADDER);
        loans_ = new LoanParams[](LADDER);
        for (uint256 i; i < LADDER; ++i) {
            uint256 k = LADDER - 1 - i;
            LoanInfo memory loan = pair.getLoan(ids_[k]);
            uint256 debt = _debtOf(loan);
            flashAmount_ += debt;
            repays[i] = _repayAction(ids_[k], loan.amount);
            loans_[k] = LoanParams({
                amountOut: uint128(debt), liquidationTick: loan.tick + 10, maxCollateralIn: type(uint128).max
            });
        }
        loans_[0].amountOut += uint128(pair.flashFee(address(token0), flashAmount_));
        Delegation memory delegation = _delegation(repays);
        executeFor_ =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
    }

    function _ladderRoll(State state) internal returns (uint256 gas_) {
        (LoanId[] memory ids, LoanParams[] memory loans, bytes memory executeFor, uint256 flashAmount) =
            _openLadder(state);
        (bytes memory commands, bytes[] memory outer) =
            _rollBatch(executeFor, loans, flashAmount, new IUniPoolCapacityModelCurve.CapacityHint[](0));
        gas_ = _executeTracked(roller, commands, outer);
        assertEq(OwnedLoans.countActive(pair, roller), LADDER, "ROUTER-06: the roller holds the ladder");
        assertEq(pair.getLoan(ids[0]).amount, 0, "ROUTER-06: the old ladder is closed");
    }

    struct Batch {
        bytes commands;
        bytes[] inputs;
    }

    function _routerHintedVsUnhinted(
        string memory id,
        string memory variant,
        address who,
        Batch memory unhinted,
        Batch memory hinted
    ) internal {
        uint256 snap = vm.snapshotState();
        (uint256 unhintedGas, uint256 hintedGas) =
            _routerUnhintedThenHinted(_rowName(id, variant), who, unhinted, hinted);
        vm.revertToState(snap);
        _record(id, string.concat(variant, "/unhinted"), unhintedGas);
        _record(id, string.concat(variant, "/hinted"), hintedGas);
    }

    function _routerUnhintedThenHinted(string memory row, address who, Batch memory unhinted, Batch memory hinted)
        internal
        returns (uint256 unhintedGas_, uint256 hintedGas_)
    {
        uint256 snap = vm.snapshotState();
        unhintedGas_ = _executeTracked(who, unhinted.commands, unhinted.inputs);
        bytes32 holdings = _holdingsOf(who);
        _assertPoolNotShort(string.concat(row, ": the pool is not short, unhinted"));
        vm.revertToState(snap);
        hintedGas_ = _executeTracked(who, hinted.commands, hinted.inputs);
        assertEq(_holdingsOf(who), holdings, string.concat(row, ": hinted holdings == unhinted holdings"));
        _assertPoolNotShort(string.concat(row, ": the pool is not short, hinted"));
    }

    function _rollTwin(string memory variant, bytes memory executeFor, LoanParams[] memory loans, uint256 flashAmount)
        internal
    {
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        Batch memory unhinted;
        (unhinted.commands, unhinted.inputs) = _rollBatch(executeFor, loans, flashAmount, none);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(
            _captureInBatch(roller, unhinted.commands, unhinted.inputs, loans[0].liquidationTick), loans
        );
        Batch memory hinted;
        (hinted.commands, hinted.inputs) = _rollBatch(executeFor, loans, flashAmount, hints);
        _routerHintedVsUnhinted("ROUTER-09", variant, roller, unhinted, hinted);
    }

    function _moveTwin(State state, int24 tickDelta, string memory variant) internal {
        (, int24 target, bytes memory executeFor) = _openMove(state, tickDelta);
        IUniPoolCapacityModelCurve.CapacityHint[] memory none;
        Batch memory unhinted;
        (unhinted.commands, unhinted.inputs) = _moveBatch(executeFor, none);
        IUniPoolCapacityModelCurve.CapacityHint[] memory hints = _borrowHints(
            _captureInBatch(roller, unhinted.commands, unhinted.inputs, target), _loansAt(1, ROLL_DEBT, target, 1)
        );
        Batch memory hinted;
        (hinted.commands, hinted.inputs) = _moveBatch(executeFor, hints);
        _routerHintedVsUnhinted("ROUTER-09", variant, roller, unhinted, hinted);
    }

    function _routerLoanMovesHinted(State state) internal {
        uint256 root = vm.snapshotState();
        (, LoanParams[] memory loans, bytes memory executeFor, uint256 flashAmount) = _openRoll(state, 20);
        _rollTwin("roll, add margin (+20 ticks)", executeFor, loans, flashAmount);
        vm.revertToState(root);
        (, loans, executeFor, flashAmount) = _openRoll(state, -20);
        _rollTwin("roll, remove margin (-20 ticks)", executeFor, loans, flashAmount);
        vm.revertToState(root);
        _moveTwin(state, 20, "EXECUTE_FOR moveLoanTick, +20 ticks");
        vm.revertToState(root);
        _moveTwin(state, -20, "EXECUTE_FOR moveLoanTick, -20 ticks");
        vm.revertToState(root);
        (, loans, executeFor, flashAmount) = _openLadder(state);
        _rollTwin("roll of a 5-loan ladder, +10 ticks", executeFor, loans, flashAmount);
        vm.revertToState(root);
    }

    function test_gas_routerMoveLoanTickHinted_movesAndRolls_empty() public {
        _routerLoanMovesHinted(State.Empty);
    }

    function test_gas_routerMoveLoanTickHinted_movesAndRolls_loans() public {
        _routerLoanMovesHinted(State.Loans);
    }

    function _routerLoanMoves(State state) internal {
        uint256 root = vm.snapshotState();
        _record("ROUTER-06", "roll, add margin (+20 ticks)", _roll(state, 20));
        vm.revertToState(root);
        _record("ROUTER-06", "roll, remove margin (-20 ticks)", _roll(state, -20));
        vm.revertToState(root);
        _record("ROUTER-06", "EXECUTE_FOR moveLoanTick, +20 ticks", _moveThroughTheRouter(state, 20));
        vm.revertToState(root);
        _record("ROUTER-06", "EXECUTE_FOR moveLoanTick, -20 ticks", _moveThroughTheRouter(state, -20));
        vm.revertToState(root);
        _record("ROUTER-06", "roll of a 5-loan ladder, +10 ticks", _ladderRoll(state));
        vm.revertToState(root);
    }

    function test_gas_routerMoveLoanTick_movesAndRolls_empty() public {
        _routerLoanMoves(State.Empty);
    }

    function test_gas_routerMoveLoanTick_movesAndRolls_loans() public {
        _routerLoanMoves(State.Loans);
    }

    function test_gas_routerSwap_fromNativeEth_empty() public {
        _enterState(State.Empty);
        vm.deal(taker, ETH_IN);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = abi.encode(ActionConstants.ADDRESS_THIS, ETH_IN);
        inputs[1] = _swapInput(
            ETH_IN,
            0,
            _path(address(weth), pairW, address(token1)),
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.Transfer
        );
        bytes memory data = abi.encodeWithSignature("execute(bytes,bytes[])", abi.encodePacked(WRAP, SWAP_IN), inputs);
        uint256 before = token1.balanceOf(taker);
        vm.prank(taker);
        (uint256 used,) = _measureCall(address(router), ETH_IN, data);
        assertEq(taker.balance, 0, "ROUTER-07: the ETH was spent");
        assertGt(token1.balanceOf(taker), before, "ROUTER-07: the taker received token1");
        _record("ROUTER-07", "WRAP_ETH + exact-in, ETH in", used);
    }

    function test_gas_routerSwap_toNativeEth_empty() public {
        _enterState(State.Empty);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _swapInput(
            ETH_IN,
            0,
            _path(address(token1), pairW, address(weth)),
            ActionConstants.ADDRESS_THIS,
            IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[1] = abi.encode(ActionConstants.MSG_SENDER, uint256(0));
        uint256 before = taker.balance;
        uint256 used = _execute(taker, abi.encodePacked(SWAP_IN, UNWRAP), inputs);
        assertGt(taker.balance, before, "ROUTER-07: the taker received ETH");
        assertEq(weth.balanceOf(address(router)), 0, "ROUTER-07: no WETH left on the router");
        _record("ROUTER-07", "exact-in + UNWRAP_ETH, ETH out", used);
    }

    function test_gas_routerLend_firstDeposit_empty() public {
        _enterState(State.Empty);
        bytes[] memory inputs = _singleMix(
            abi.encode(
                address(pair), true, uint256(LEND), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.TransferFrom
            )
        );
        uint256 used = _execute(taker, _cmd(Commands.UNIPOOL_LEND), inputs);
        assertGt(pair.getSupplyPositionSharesOf(taker, true), 0, "ROUTER-08: the supply landed");
        _record("ROUTER-08", "UNIPOOL_LEND, first deposit", used);
    }

    function _placeOrderInput(int24 tick, bool isLent) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            address(pair),
            true,
            tick,
            uint256(WALL_SIZE),
            isLent,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _routerPlaceOrder(bool isLent) internal returns (uint256 gas_) {
        uint256 orderId = pair.getNextOrderId();
        bytes[] memory inputs = _singleMix(_placeOrderInput(_spotTick() - 2, isLent));
        gas_ = _executeTracked(maker2, _cmd(Commands.UNIPOOL_PLACE_ORDER), inputs);
        Order memory order = pair.getOrder(orderId);
        assertEq(order.owner, maker2, "ROUTER-08: the order is the maker's");
        assertEq(order.isLent, isLent, "ROUTER-08: the order kind");
    }

    function test_gas_routerPlaceOrder_unlentAndLent_empty() public {
        _enterState(State.Empty);
        uint256 root = vm.snapshotState();
        _record("ROUTER-08", "UNIPOOL_PLACE_ORDER, unlent", _routerPlaceOrder(false));
        vm.revertToState(root);
        _record("ROUTER-08", "UNIPOOL_PLACE_ORDER, lent", _routerPlaceOrder(true));
    }

    function test_gas_routerPlaceOrderHinted_lent_empty() public {
        _enterState(State.Empty);
        int24 tick = _spotTick() - 2;
        bytes memory place = _placeOrderInput(tick, true);
        bytes[] memory hintedInputs = new bytes[](2);
        hintedInputs[0] = abi.encode(address(pair), _orderHint(_captureOrderCtx(true, tick)));
        hintedInputs[1] = place;
        _routerHintedVsUnhinted(
            "ROUTER-10",
            "UNIPOOL_PLACE_ORDER, lent",
            maker2,
            Batch({ commands: _cmd(Commands.UNIPOOL_PLACE_ORDER), inputs: _singleMix(place) }),
            Batch({ commands: abi.encodePacked(HINT, _cmd(Commands.UNIPOOL_PLACE_ORDER)), inputs: hintedInputs })
        );
    }

    function test_gas_routerFillTick_chained_empty() public {
        uint256[3] memory ns = [uint256(1), 3, 8];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            int24[] memory ticks = _ticksDown(_spotTick(), ns[i]);
            _placeWalls(ticks, UNLENT);
            _enterState(State.Empty);
            bytes memory commands = new bytes(ns[i]);
            bytes[] memory inputs = new bytes[](ns[i]);
            for (uint256 t; t < ns[i]; ++t) {
                commands[t] = bytes1(uint8(Commands.UNIPOOL_FILL_TICK));
                inputs[t] = abi.encode(
                    address(pair),
                    true,
                    ticks[t],
                    uint256(FILL_IN),
                    uint128(0),
                    ActionConstants.MSG_SENDER,
                    IUniPoolModule.PaymentType.TransferFrom
                );
            }
            vm.recordLogs();
            uint256 used = _execute(taker, commands, inputs);
            (uint256 filled,,) = _fillCounts();
            assertEq(filled, ns[i], "ROUTER-08: every chained fill lands on its tick");
            _record("ROUTER-08", string.concat("UNIPOOL_FILL_TICK x", vm.toString(ns[i]), ", unlent walls"), used);
            vm.revertToState(root);
        }
    }

    function test_gas_routerFlash_emptySubBatch_empty() public {
        _enterState(State.Empty);
        uint256 before = token0.balanceOf(address(pair));
        bytes[] memory inputs =
            _singleMix(abi.encode(address(pair), address(token0), uint256(WALL_SIZE), bytes(""), new bytes[](0)));
        vm.recordLogs();
        uint256 used = _execute(taker, FLASH, inputs);
        assertTrue(_hasLog(IUniPoolPairCore.FlashLoan.selector), "ROUTER-08: the pair lent");
        assertEq(token0.balanceOf(address(pair)), before, "ROUTER-08: the pair is whole again");
        _record("ROUTER-08", "UNIPOOL_FLASH, empty sub-batch, 20k token0", used);
    }

    function _permitDetails(address token) internal view returns (IAllowanceTransfer.PermitDetails memory details_) {
        details_ = IAllowanceTransfer.PermitDetails({
            token: token, amount: type(uint160).max, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 0
        });
    }

    function _signed(uint256 key, bytes32 structHash) internal view returns (bytes memory signature_) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        signature_ = abi.encodePacked(r, s, v);
    }

    function _signedPermit(uint256 key, address token) internal view returns (bytes memory input_) {
        IAllowanceTransfer.PermitSingle memory permit = IAllowanceTransfer.PermitSingle({
            details: _permitDetails(token), spender: address(router), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes32 structHash = keccak256(
            abi.encode(
                PERMIT_SINGLE_TYPEHASH,
                keccak256(abi.encode(PERMIT_DETAILS_TYPEHASH, permit.details)),
                permit.spender,
                permit.sigDeadline
            )
        );
        input_ = abi.encode(permit, _signed(key, structHash));
    }

    function _signedPermitBatch(uint256 key, address tokenA, address tokenB)
        internal
        view
        returns (bytes memory input_)
    {
        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](2);
        (details[0], details[1]) = (_permitDetails(tokenA), _permitDetails(tokenB));
        IAllowanceTransfer.PermitBatch memory permit = IAllowanceTransfer.PermitBatch({
            details: details, spender: address(router), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes32 detailsHash = keccak256(
            abi.encodePacked(
                keccak256(abi.encode(PERMIT_DETAILS_TYPEHASH, details[0])),
                keccak256(abi.encode(PERMIT_DETAILS_TYPEHASH, details[1]))
            )
        );
        bytes32 structHash =
            keccak256(abi.encode(PERMIT_BATCH_TYPEHASH, detailsHash, permit.spender, permit.sigDeadline));
        input_ = abi.encode(permit, _signed(key, structHash));
    }

    function _addInput(IUniPoolModule.PaymentType payment) internal view returns (bytes memory input_) {
        input_ = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: ADD,
                amountBDesired: ADD,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: SLACK,
                vrBMaxDelta: SLACK,
                to: ActionConstants.MSG_SENDER
            }),
            payment
        );
    }

    function _pair(bytes memory first, bytes memory second) internal pure returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](2);
        (inputs_[0], inputs_[1]) = (first, second);
    }

    function _fundForPermit2(address signer) internal {
        token0.mint(signer, ACTOR_BALANCE);
        token1.mint(signer, ACTOR_BALANCE);
        vm.startPrank(signer);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        vm.stopPrank();
    }

    function _allowRouterThroughPermit2(address who, MockERC20Flex token) internal {
        vm.prank(who);
        permit2.approve(address(token), address(router), type(uint160).max, type(uint48).max);
    }

    function test_gas_routerPermit2Signature_empty() public {
        _enterState(State.Empty);
        (address signer, uint256 key) = makeAddrAndKey("permit signer");
        bytes memory single = _signedPermit(key, address(token1));
        bytes memory batch = _signedPermitBatch(key, address(token0), address(token1));
        bytes memory swap =
            _swapInput(SWAP_AMOUNT, 0, _token0Path(), ActionConstants.MSG_SENDER, IUniPoolModule.PaymentType.Permit2);
        bytes memory add = _addInput(IUniPoolModule.PaymentType.Permit2);
        bytes memory permitThenSwap = abi.encodePacked(_cmd(Commands.PERMIT2_PERMIT), SWAP_IN);
        bytes memory permitThenAdd =
            abi.encodePacked(_cmd(Commands.PERMIT2_PERMIT_BATCH), _cmd(Commands.UNIPOOL_ADD_LIQUIDITY));
        uint256 root = vm.snapshotState();
        _fundForPermit2(signer);
        uint256 used = _execute(signer, permitThenSwap, _pair(single, swap));
        assertGt(token0.balanceOf(signer), ACTOR_BALANCE, "ROUTER-13: the signer received token0");
        _record("ROUTER-13", "PERMIT2_PERMIT + exact-in, 1 hop, 50k", used);
        vm.revertToState(root);
        _fundForPermit2(signer);
        _allowRouterThroughPermit2(signer, token1);
        used = _execute(signer, SWAP_IN, _singleMix(swap));
        _record("ROUTER-13", "exact-in, 1 hop, 50k, the allowance already set", used);
        vm.revertToState(root);
        _fundForPermit2(signer);
        used = _execute(signer, permitThenAdd, _pair(batch, add));
        assertGt(lpOf(address(pair)).balanceOf(signer), 0, "ROUTER-13: the signer received LP");
        _record("ROUTER-13", "PERMIT2_PERMIT_BATCH of 2 tokens + add 20k + 20k, new holder", used);
        vm.revertToState(root);
        _fundForPermit2(signer);
        _allowRouterThroughPermit2(signer, token0);
        _allowRouterThroughPermit2(signer, token1);
        used = _execute(signer, _cmd(Commands.UNIPOOL_ADD_LIQUIDITY), _singleMix(add));
        _record("ROUTER-13", "add 20k + 20k, new holder, the allowances already set", used);
    }

    function _keeperReady() internal {
        vm.prank(taker);
        token0.approve(address(router), type(uint256).max);
    }

    function test_gas_routerLiquidate_due() public {
        _enterState(State.Due);
        uint256 root = vm.snapshotState();
        _keeperReady();
        vm.prank(taker);
        (uint256 direct, bytes memory ret) = _measureCall(address(pair), _liquidateCall(0));
        LiquidationResult memory result = abi.decode(ret, (LiquidationResult));
        assertGt(result.liquidatedTicks0 + result.liquidatedTicks1, 0, "ROUTER-14: the backlog is due");
        vm.revertToState(root);
        _keeperReady();
        uint256 routed = _execute(taker, _cmd(Commands.UNIPOOL_LIQUIDATE), _singleMix(abi.encode(address(pair))));
        assertEq(_dueTicks(), 0, "ROUTER-14: the command drains the backlog");
        _record("ROUTER-14", "liquidate(), direct", direct);
        _record("ROUTER-14", "UNIPOOL_LIQUIDATE", routed);
    }
}

abstract contract RouterGasBenchLeverage is GasBenchCurves {
    using FixedPointMathLib for uint256;

    bytes internal constant SWAP_IN = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN)));
    bytes internal constant BORROW = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE)));
    bytes internal constant EXECUTE_FOR = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_EXECUTE_FOR)));
    bytes internal constant FLASH = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH)));
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));
    bytes internal constant TOP_UP = abi.encodePacked(bytes1(uint8(Commands.PERMIT2_TOP_UP)));

    uint128 internal constant DEBT = 1000e18;
    uint256 internal constant COLLATERAL_FLASH = 10_000e18;
    uint128 internal constant MARGIN = 20_000e18;

    UniPoolRouter internal router;
    IAllowanceTransfer internal permit2;
    address internal roller;
    uint256 internal rollerKey;

    function setUp() public virtual override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        router = deployRouter(
            owner, address(factory), address(permit2), address(new WETH9()), address(0xE450), address(0), address(0)
        );
        (roller, rollerKey) = makeAddrAndKey("roller");
    }

    function _allowRouter(address who) internal {
        MockERC20Flex[2] memory tokens = [token0, token1];
        vm.startPrank(who);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i].approve(address(pair), type(uint256).max);
            tokens[i].approve(address(router), type(uint256).max);
            tokens[i].approve(address(permit2), type(uint256).max);
            permit2.approve(address(tokens[i]), address(router), type(uint160).max, type(uint48).max);
        }
        vm.stopPrank();
    }

    function _swapInput(uint256 amountIn, address tokenIn, address tokenOut)
        internal
        view
        returns (bytes memory input_)
    {
        address[] memory path = new address[](3);
        (path[0], path[1], path[2]) = (tokenIn, address(pair), tokenOut);
        input_ =
            abi.encode(amountIn, uint128(0), path, ActionConstants.ADDRESS_THIS, IUniPoolModule.PaymentType.Transfer);
    }

    function _sweepInput(address token) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, ActionConstants.MSG_SENDER, uint256(0), uint256(0));
    }

    function _innermost(bytes memory ret) internal pure returns (bytes4 selector_) {
        while (ret.length > 4 && bytes4(ret) == IUniPoolRouter.RouterExecutionFailed.selector) {
            (, ret) = abi.decode(_stripSelector(ret), (uint256, bytes));
        }
        selector_ = bytes4(ret);
    }

    function _tryExecute(address who, bytes memory commands, bytes[] memory inputs)
        internal
        returns (bool ok_, bytes4 selector_, uint256 gas_)
    {
        bytes memory data = abi.encodeWithSignature("execute(bytes,bytes[])", commands, inputs);
        vm.recordLogs();
        vm.prank(who);
        bytes memory ret;
        (ok_, gas_, ret) = _tryMeasureCall(address(router), 0, data);
        if (ok_) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            LoanBook.ingest(LoanBook.BOOK, address(pair), logs);
            OrderBook.ingest(OrderBook.BOOK, address(pair), logs);
        } else {
            selector_ = _innermost(ret);
        }
    }

    function _leverageOpen(LoanParams[] memory loans)
        internal
        view
        returns (bytes memory commands_, bytes[] memory outer_)
    {
        uint256 debt;
        for (uint256 i; i < loans.length; ++i) {
            debt += loans[i].amountOut;
        }
        bytes[] memory sub = new bytes[](3);
        sub[0] = abi.encode(
            address(pair),
            BorrowMultipleParams({
                isToken0: true,
                loanParams: loans,
                owner: ActionConstants.MSG_SENDER,
                to: ActionConstants.ADDRESS_THIS,
                callbackData: ""
            }),
            IUniPoolModule.PaymentType.Transfer
        );
        sub[1] = _swapInput(debt, address(token0), address(token1));
        sub[2] = abi.encode(address(token1), COLLATERAL_FLASH, uint160(MARGIN));
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(
            address(pair), address(token1), COLLATERAL_FLASH, abi.encodePacked(BORROW, SWAP_IN, TOP_UP), sub
        );
        outer_[1] = _sweepInput(address(token0));
        outer_[2] = _sweepInput(address(token1));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _sign(Delegation memory delegation) internal view returns (bytes memory signature_) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(rollerKey, pair.hashDelegation(roller, delegation));
        signature_ = abi.encodePacked(r, s, v);
    }

    function _repayAction(LoanId loanId, uint128 amount) internal view returns (Action memory action_) {
        action_ = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.REPAY),
            data: abi.encode(
                RepayParams({
                    loanId: loanId,
                    amount: amount,
                    to: address(router),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: abi.encode(IUniPoolModule.PaymentType.Transfer, address(router))
                })
            )
        });
    }

    function _repaysOf(LoanId[] memory ids)
        internal
        view
        returns (Action[] memory repays_, uint256 debt_, uint256 collateral_)
    {
        repays_ = new Action[](ids.length);
        uint256 multiplier = pair.previewInterestMultiplier0(vm.getBlockTimestamp());
        for (uint256 i; i < ids.length; ++i) {
            uint256 k = ids.length - 1 - i;
            LoanInfo memory loan = pair.getLoan(ids[k]);
            debt_ += uint256(loan.scaledDebt).fullMulDivUp(multiplier, RAY);
            collateral_ += loan.collateral;
            repays_[i] = _repayAction(ids[k], loan.amount);
        }
    }

    function _closeBatch(LoanId[] memory ids) internal view returns (bytes memory commands_, bytes[] memory outer_) {
        (Action[] memory repays, uint256 debt, uint256 collateral) = _repaysOf(ids);
        Delegation memory delegation = Delegation({
            actions: repays,
            executor: address(router),
            nonce: 0,
            deadline: uint40(vm.getBlockTimestamp() + 1 hours),
            reusable: false
        });
        bytes[] memory sub = new bytes[](2);
        sub[0] =
            abi.encode(address(pair), delegation, _sign(delegation), LoanBook.batchesFor(address(pair), delegation));
        sub[1] = _swapInput(collateral, address(token1), address(token0));
        outer_ = new bytes[](3);
        outer_[0] = abi.encode(address(pair), address(token0), debt, abi.encodePacked(EXECUTE_FOR, SWAP_IN), sub);
        outer_[1] = _sweepInput(address(token0));
        outer_[2] = _sweepInput(address(token1));
        commands_ = abi.encodePacked(FLASH, SWEEP, SWEEP);
    }

    function _measureLeverageClose(string memory variant, LoanId[] memory ids) internal {
        (bytes memory commands, bytes[] memory outer) = _closeBatch(ids);
        (bool ok, bytes4 selector, uint256 used) = _tryExecute(roller, commands, outer);
        if (!ok) {
            _recordRevert("ROUTER-12", variant, selector, used);
            return;
        }
        assertEq(
            OwnedLoans.countActive(pair, roller), 0, string.concat("ROUTER-12 ", variant, ": the loans are closed")
        );
        _assertPoolNotShort(string.concat("ROUTER-12 ", variant, ": the pool is not short"));
        _record("ROUTER-12", variant, used);
    }
}

contract RouterGasBenchCurvesTest is RouterGasBenchLeverage {
    function _curveLeverageOpen(uint256 n) internal {
        string memory variant = string.concat("leverage open x", vm.toString(n), ", ", CURVE_LOAN_AT);
        uint256 snap = vm.snapshotState();
        (bytes memory commands, bytes[] memory outer) =
            _leverageOpen(_loansAt(n, DEBT, _liquidationTick(true, CURVE_LOAN_OFFSET), 3));
        (bool ok, bytes4 selector, uint256 used) = _tryExecute(borrower2, commands, outer);
        if (ok) {
            assertEq(
                OwnedLoans.countActive(pair, borrower2), n, string.concat("ROUTER-05 ", variant, ": the loans are open")
            );
            _assertPoolNotShort(string.concat("ROUTER-05 ", variant, ": the pool is not short"));
            _record("ROUTER-05", variant, used);
        } else {
            _recordRevert("ROUTER-05", variant, selector, used);
        }
        vm.revertToState(snap);
    }

    function _curveLeverageClose(uint256 n) internal {
        string memory variant = string.concat("leverage close x", vm.toString(n), ", ", CURVE_LOAN_AT);
        BorrowMultipleParams memory open = BorrowMultipleParams({
            isToken0: true,
            loanParams: _loansAt(n, DEBT, _liquidationTick(true, CURVE_LOAN_OFFSET), 3),
            owner: roller,
            to: roller,
            callbackData: ""
        });
        uint256 snap = vm.snapshotState();
        vm.prank(roller);
        try pair.borrow(open) returns (LoanId[] memory ids, uint128, bytes memory batch) {
            _keep(batch);
            _measureLeverageClose(variant, ids);
        } catch {
            _recordSkip("ROUTER-12", variant, "the loans cannot be opened");
        }
        vm.revertToState(snap);
    }

    function _curveLeverage() internal {
        _allowRouter(borrower2);
        token0.mint(roller, ACTOR_BALANCE);
        token1.mint(roller, ACTOR_BALANCE);
        _allowRouter(roller);
        _curveLeverageOpen(1);
        _curveLeverageOpen(9);
        _curveLeverageClose(1);
        _curveLeverageClose(9);
    }

    function test_gas_routerLeverage_openAndCloseOnEveryCurve_empty() public {
        _onEveryCurve(CurvePresets.every(), OnePercentGrid.TIER, _curveLeverage);
    }
}

abstract contract RouterGasBenchGridRows is RouterGasBenchLeverage, GasBenchGrids {
    function setUp() public virtual override(GasBenchFixture, RouterGasBenchLeverage) {
        super.setUp();
    }

    function _gridLeverageOpen() internal {
        string memory variant = _at(string.concat("leverage open x9, ", CURVE_LOAN_AT));
        (LoanParams[] memory loans, bool fits) = _sizedLoans(true, 9, DEBT, CURVE_LOAN_OFFSET);
        if (!fits) {
            _recordSkip("ROUTER-05", variant, "no borrow room for loans of the minimum size");
            return;
        }
        uint256 snap = vm.snapshotState();
        (bytes memory commands, bytes[] memory outer) = _leverageOpen(loans);
        (bool ok, bytes4 selector, uint256 used) = _tryExecute(borrower2, commands, outer);
        if (ok) {
            assertEq(
                OwnedLoans.countActive(pair, borrower2), 9, string.concat("ROUTER-05 ", variant, ": the loans are open")
            );
            _assertPoolNotShort(string.concat("ROUTER-05 ", variant, ": the pool is not short"));
            _record("ROUTER-05", variant, used);
        } else {
            _recordRevert("ROUTER-05", variant, selector, used);
        }
        vm.revertToState(snap);
    }

    function _gridLeverageClose() internal {
        string memory variant = _at(string.concat("leverage close x9, ", CURVE_LOAN_AT));
        (LoanParams[] memory loans, bool fits) = _sizedLoans(true, 9, DEBT, CURVE_LOAN_OFFSET);
        if (!fits) {
            _recordSkip("ROUTER-12", variant, "no borrow room for loans of the minimum size");
            return;
        }
        BorrowMultipleParams memory open =
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: roller, to: roller, callbackData: "" });
        uint256 snap = vm.snapshotState();
        vm.prank(roller);
        try pair.borrow(open) returns (LoanId[] memory ids, uint128, bytes memory batch) {
            _keep(batch);
            _measureLeverageClose(variant, ids);
        } catch {
            _recordSkip("ROUTER-12", variant, "the loans cannot be opened");
        }
        vm.revertToState(snap);
    }

    function _gridLeverage() internal {
        _allowRouter(borrower2);
        token0.mint(roller, ACTOR_BALANCE);
        token1.mint(roller, ACTOR_BALANCE);
        _allowRouter(roller);
        _gridLeverageOpen();
        _gridLeverageClose();
    }
}

contract RouterGasBenchGridsTest is RouterGasBenchGridRows {
    function test_gas_routerLeverage_openAndCloseOnEveryCurveOnTheFinestGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FINEST_TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_openAndCloseOnEveryCurveOnTheOneBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), BASIS_POINT_TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_openAndCloseOnEveryCurveOnTheFiveBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), FIVE_BASIS_POINTS_TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_openAndCloseOnEveryCurveOnTheTenBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), TEN_BASIS_POINTS_TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_openAndCloseOnEveryCurveOnTheThirtyBpGrid_empty() public {
        _onEveryCurveOf(CurvePresets.every(), THIRTY_BASIS_POINTS_TIER, _gridLeverage);
    }
}

contract RouterGasBenchFeesTest is RouterGasBenchGridRows, GasBenchFees {
    function setUp() public override(GasBenchFixture, RouterGasBenchGridRows) {
        super.setUp();
    }

    function test_gas_routerLeverage_staticFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.staticFee()), CurvePresets.every(), OnePercentGrid.TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_dynamicFeeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicFee()), CurvePresets.every(), OnePercentGrid.TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_surchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.surcharged()), CurvePresets.every(), OnePercentGrid.TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_dynamicFeeAndSurchargeOnEveryCurve_empty() public {
        _onEveryFee(_only(FeePresets.dynamicSurcharged()), CurvePresets.every(), OnePercentGrid.TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_feeTypesOnTheFinestGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultCurve(), FINEST_TIER, _gridLeverage);
    }

    function test_gas_routerLeverage_feeTypesOnTheConcentratedCurvesOnTheOneBpGrid_empty() public {
        _onEveryFee(FeePresets.types(), _theDefaultAndTheConcentratedCurves(), BASIS_POINT_TIER, _gridLeverage);
    }
}
