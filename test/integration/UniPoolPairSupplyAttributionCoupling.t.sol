// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract SupplyAttributionAttacker is IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    IERC20 internal immutable TOKEN0;
    IERC20 internal immutable TOKEN1;

    uint128 internal lendAmount;
    uint128 internal swapIn;

    constructor(IUniPoolPair pair, IERC20 token0, IERC20 token1) {
        PAIR = pair;
        TOKEN0 = token0;
        TOKEN1 = token1;
        TOKEN0.approve(address(pair), type(uint256).max);
        TOKEN1.approve(address(pair), type(uint256).max);
    }

    function flashLendSwapUnlend(uint128 flashAmount, uint128 lendAmount_, uint128 swapIn_) external {
        lendAmount = lendAmount_;
        swapIn = swapIn_;
        PAIR.flashLoan(address(TOKEN0), flashAmount, "");
    }

    function plainSwap(uint128 swapIn_) external {
        PAIR.swap(
            SwapParams({ amountIn: swapIn_, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        (uint128 minted,) = PAIR.lendAssets(true, lendAmount, address(0));
        PAIR.swap(
            SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        );
        PAIR.unlendShares(true, minted, address(0));
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

contract UniPoolPairSupplyAttributionCouplingTest is Test {
    uint256 internal constant WAD = 1e18;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal supplier = address(0x5099);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    SupplyAttributionAttacker internal attacker;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);

        attacker = new SupplyAttributionAttacker(
            IUniPoolPair(address(pair)), IERC20(address(token0)), IERC20(address(token1))
        );
        token0.mint(address(attacker), 500_000e18);
        token1.mint(address(attacker), 500_000e18);
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _partitionSum(bool isToken0) internal view returns (uint256 sum_) {
        sum_ = _views().getFreeReserve(isToken0) + _views().getAvailableOrderEscrow(isToken0)
            + _views().getAvailableCollateralEscrow(isToken0) + _views().getAvailableSupplyEscrow(isToken0);
    }

    function _backingResidue(bool isToken0) internal view returns (uint256 residue_) {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 escrow = uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance;
        residue_ = (uint256(l.pricingReserve) + escrow) - (uint256(l.totalBorrowed) + l.frontedYield);
    }

    function _lend(address who, uint128 amount) internal {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, amount, address(0));
        vm.stopPrank();
    }

    /// Funds and approves the taker WITHOUT swapping, so a caller can arm `vm.expectRevert` immediately before the
    /// swap itself — arming it before the funding would match the `mint`, not the call under test.
    function _armTaker(uint128 amountIn) internal returns (address taker) {
        taker = address(0x7A4E);
        token1.mint(taker, amountIn);
        vm.prank(taker);
        token1.approve(address(pair), type(uint256).max);
    }

    function _takerSwap(address taker, uint128 amountIn) internal {
        vm.prank(taker);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
    }

    function _borrowToken0(uint128 amount) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 m0 = _views().getInterestMultiplier0();
        uint256 yieldAcc = _views().previewYieldAccumulator(true);
        int24 liqTick =
            _views().calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true) + _views().getTickBuffer() + int16(2);
        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function test_lend_raisesFreeReserveAndGrowsThePartitionByExactlyTheDeposit() public {
        _lend(supplier, 400_000e18);
        _borrowToken0(150_000e18);

        uint256 freeBefore = _views().getFreeReserve(true);
        uint256 sumBefore = _partitionSum(true);
        assertEq(sumBefore, _backingResidue(true), "partition does not close the backing identity before the lend");

        _lend(supplier, 200_000e18);

        assertGt(_views().getFreeReserve(true), freeBefore, "lending under standing debt must free reserve depth");
        assertEq(
            _partitionSum(true),
            sumBefore + 200_000e18,
            "the partition grew by more than the deposit: attribution minted depth"
        );
        assertEq(_partitionSum(true), _backingResidue(true), "partition does not close the backing identity after");
    }

    function test_lend_freeReserveGainNeverExceedsTheDeposit() public {
        _lend(supplier, 400_000e18);
        _borrowToken0(150_000e18);

        uint256 freeBefore = _views().getFreeReserve(true);
        _lend(supplier, 150_000e18);
        assertLe(
            _views().getFreeReserve(true) - freeBefore,
            150_000e18,
            "a deposit freed more reserve depth than it contributed"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_flashLendSwapUnlend_isExecutionNeutralVersusPlainSwap() public {
        _lend(supplier, 400_000e18);
        _borrowToken0(150_000e18);

        uint128 swapIn = 20_000e18;
        uint256 startToken0 = token0.balanceOf(address(attacker));
        uint256 startToken1 = token1.balanceOf(address(attacker));

        uint256 snap = vm.snapshotState();
        attacker.plainSwap(swapIn);
        uint256 plainOut = token0.balanceOf(address(attacker)) - startToken0;
        assertGt(plainOut, 0, "baseline plain swap produced no output");
        vm.revertToState(snap);

        attacker.flashLendSwapUnlend(100_000e18, 100_000e18, swapIn);

        uint256 wrappedOut = token0.balanceOf(address(attacker)) - startToken0;
        assertEq(wrappedOut, plainOut, "the lend/unlend wrapper moved the taker's execution price");
        assertEq(startToken1 - token1.balanceOf(address(attacker)), swapIn, "the wrapper changed the input paid");
        assertEq(_partitionSum(true), _backingResidue(true), "token0 backing identity broken by the round trip");
        assertEq(_partitionSum(false), _backingResidue(false), "token1 backing identity broken by the round trip");
    }

    /// @notice The fuzzed twin of the two fixed-amount coupling tests above. Those pin ONE point each; the
    /// anti-mint property ("a deposit grows the physical partition by exactly itself, and frees no more reserve
    /// depth than it contributed") is an invariant over both the standing debt and the deposit, and a single
    /// hard-coded pair of amounts cannot tell a real conservation law from an arithmetic coincidence.
    function testFuzz_lend_growsThePartitionByExactlyTheDeposit(uint128 borrowAmount, uint128 depositAmount) public {
        borrowAmount = uint128(bound(borrowAmount, 1e18, 90_000e18));
        depositAmount = uint128(bound(depositAmount, 1e15, 300_000e18));

        _lend(supplier, 400_000e18);
        _borrowToken0(borrowAmount);

        uint256 freeBefore = _views().getFreeReserve(true);
        uint256 sumBefore = _partitionSum(true);
        assertEq(sumBefore, _backingResidue(true), "the partition does not close the backing identity before");

        _lend(supplier, depositAmount);

        assertEq(_partitionSum(true), sumBefore + depositAmount, "the partition grew by other than the deposit");
        assertEq(_partitionSum(true), _backingResidue(true), "the partition does not close the backing identity after");
        // guarded form: a lend must never REDUCE the free reserve either, so the sum is the honest bound
        assertLe(
            _views().getFreeReserve(true),
            freeBefore + depositAmount,
            "a deposit freed more reserve depth than it contributed"
        );
        assertGe(_views().getFreeReserve(true), freeBefore, "a deposit reduced the free reserve");
    }

    /// @notice `getFreeReserve` is not a test convenience — it IS the swap residual gate's boundary, and this
    /// brackets
    /// that boundary on BOTH copies of the guard. `UniPoolPairSwap._applyFeesAndResidual` gates the execution on
    /// `residualOut < _freeReserve(tokenOut)`; the quote path carries a SECOND, hand-duplicated copy of the same
    /// `require` (its own comment: "replicated verbatim so the quote reverts typed exactly where the execution
    /// would"). Nothing pinned that the two copies read the same quantity, and a quote that does not mirror its gate
    /// is the exact shape that already bit `quoteFillTick`. The suite's other `InsufficientSwapLiquidity` assertions
    /// all check that the gate fires at the right MOMENT; none checks that it fires at the right BOUND.
    /// @dev SCOPE, stated honestly. What is pinned is the gated QUANTITY and the quote/execution AGREEMENT, bracketed
    /// to one wei of INPUT — not the `<` vs `<=` strictness. At this fixture's geometry one wei of input moves the
    /// output by ~345 wei, so no input produces `residualOut == free` and the comparator's edge is unobservable
    /// here. Mutation-checked:
    /// pointing EITHER copy of the `require` at `pricingReserve` instead of `_freeReserve` fails this test (the quote
    /// copy and the execution copy each on their own); loosening either comparator to `<=` does not, by the same
    /// granularity argument.
    function test_getFreeReserve_isTheExactResidualGateBoundary_execAndQuote() public {
        // two borrows at the per-range ceiling: enough standing debt that the free reserve sits inside the curve's
        // representable output range, so the boundary is reachable by a swap instead of only asymptotically
        _lend(supplier, 400_000e18);
        _borrowToken0(90_000e18);
        _borrowToken0(90_000e18);

        uint256 free = _views().getFreeReserve(true);
        assertGt(free, 0, "setup: a zero free reserve would make the boundary degenerate");

        // the largest GROSS input whose pure-curve residual stays STRICTLY under `free` (monotone in `amountIn`)
        uint128 lo = 5_000_000e18;
        uint128 hi = 10_000_000e18;
        assertLt(pair.pureCurveOut(true, lo), free, "setup: the search floor is already over the gate");
        assertGe(pair.pureCurveOut(true, hi), free, "setup: the search ceiling never reaches the gate");
        while (lo + 1 < hi) {
            uint128 mid = lo + (hi - lo) / 2;
            if (pair.pureCurveOut(true, mid) < free) lo = mid;
            else hi = mid;
        }
        assertEq(hi, lo + 1, "the search closed on adjacent inputs");
        assertLt(pair.pureCurveOut(true, lo), free, "lo is the last input strictly under the free reserve");
        assertGe(pair.pureCurveOut(true, hi), free, "hi is the first input that reaches it");
        // the bracket: the gate's boundary lies inside a ONE-WEI-OF-INPUT interval straddling `getFreeReserve`
        assertTrue(
            pair.pureCurveOut(true, lo) < free && free <= pair.pureCurveOut(true, hi),
            "the free reserve is not bracketed by the two adjacent inputs"
        );

        // identification: with no order in the path the residual IS the whole taker leg, so the pure-curve output
        // and the gated quantity are the same number. Assert that rather than assume it — if a wall ever enters
        // this fixture's path the search above stops meaning what it says, and this line fails first.
        (, uint256 wallOut,, uint256 residualOut) = _views().quoteAmountOut(true, lo);
        assertEq(wallOut, 0, "no wall in path: the residual is the whole output");
        assertEq(residualOut, pair.pureCurveOut(true, lo), "the gated quantity is the pure-curve residual");

        // the QUOTE flips at exactly `hi`
        _views().quoteAmountOut(true, lo);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _views().quoteAmountOut(true, hi);

        // the EXECUTION flips at the same wei — one wei of input apart, same typed error
        uint256 snap = vm.snapshotState();
        address taker = _armTaker(hi);
        _takerSwap(taker, lo);
        vm.revertToState(snap);
        taker = _armTaker(hi);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        _takerSwap(taker, hi);
    }
}
