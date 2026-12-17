// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test, Vm } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, FeeParams, LoanId, LoanParams, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFees as FeesLib } from "../../src/libraries/UniPoolPairFees.sol";
import { UniPoolPairSwap as SwapLib } from "../../src/libraries/UniPoolPairSwap.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, logUniform } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

/// @dev Pays a swap's input via the {IUniPoolSwapCallback} path instead of a pre-approved `transferFrom`: holds its
/// own token balance and forwards exactly `amount` to the pair when called back. Also used (via
/// {onlyTransferFraction}) to prove the pool's post-callback balance check reverts on a short payment.
contract SwapCallbackPayer is IUniPoolSwapCallback {
    address public immutable pair;
    /// @dev In basis points (10_000 == pay in full); < 10_000 shorts the payment to test
    /// {UniPoolPairInsufficientInput}.
    uint256 public payFractionBps = 10_000;

    constructor(address _pair) {
        pair = _pair;
    }

    function setPayFractionBps(uint256 bps) external {
        payFractionBps = bps;
    }

    function doSwap(SwapParams calldata params) external {
        IUniPoolPair(pair).swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        require(msg.sender == pair, "bad caller");
        token.transfer(pair, (uint256(amount) * payFractionBps) / 10_000);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

/// @title Dedicated unit/functional coverage for {UniPoolPairSwap}, exercised through a deployed `UniPoolPair`.
/// @notice Complements {UniPoolPairSmokeTest} (one happy-path smoke swap) and {UniPoolPairSwapFillTest} (order-fill
/// mechanics) with the swap library's OWN surface: input validation, the slippage floor, the callback payment path
/// (and its balance-short revert), protocol-fee accrual, the `getAmountIn`/`getAmountOut` pricing helpers (and their
/// approximate round-trip), chained multi-hop `getAmountsOut`/`getAmountsIn`, and the liquidity-availability guard
/// once collateral has been borrowed out of one side.
contract UniPoolPairSwapTest is Test {
    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        // balanced 2:1 genesis (token1 worth ~2 token0), same shape the other integration harnesses use.
        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
    }

    /* ───────────────────────────── input validation
    ───────────────────────────── */

    /// @custom:scenario A zero `amountIn` reverts before any state is touched.
    function test_swap_revertsOnZeroAmountIn() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.swap(SwapParams({ amountIn: 0, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
    }

    function test_swap_outputTokenRecipientReceivesTheOutput() public {
        _assertSwapPaysTo(address(token0));
    }

    function test_swap_inputTokenRecipientReceivesTheOutput() public {
        _assertSwapPaysTo(address(token1));
    }

    function _assertSwapPaysTo(address to) internal {
        uint128 amountIn = 1000e18;
        token1.mint(trader, amountIn);
        uint256 pairBefore = token0.balanceOf(address(pair));
        uint256 toBefore = token0.balanceOf(to);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: to, callBackData: "" }));
        vm.stopPrank();
        uint256 paid = pairBefore - token0.balanceOf(address(pair));
        assertGt(paid, 0, "output paid");
        assertEq(token0.balanceOf(to) - toBefore, paid, "the recipient holds exactly the pair's outflow");
    }

    /// @custom:scenario A slippage floor above the curve's actual output reverts with `InsufficientOutput`, and the
    /// reserves are left untouched (the revert happens before any state write survives).
    function test_swap_revertsOnSlippageFloor() public {
        uint128 amountIn = 1000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        (uint256 r0Before, uint256 r1Before) = IUniPoolPair(address(pair)).getReserves();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: type(uint128).max, isToken0Out: true, to: trader, callBackData: ""
            })
        );
        vm.stopPrank();
        (uint256 r0After, uint256 r1After) = IUniPoolPair(address(pair)).getReserves();
        assertEq(r0After, r0Before, "reverted swap must not move reserve0");
        assertEq(r1After, r1Before, "reverted swap must not move reserve1");
    }

    /// @custom:scenario A dust `amountIn` that floors to a zero curve output after fees reverts with
    /// `InsufficientOutput` (the `amountOut > 0` branch), rather than silently paying out nothing.
    function test_swap_revertsOnDustInputRoundingToZeroOutput() public {
        token1.mint(trader, 1);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.swap(SwapParams({ amountIn: 1, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    /* ───────────────────────────── callback payment path
    ───────────────────────────── */

    /// @custom:scenario A caller implementing {IUniPoolSwapCallback} pays the input from the callback instead of a
    /// pre-approved `transferFrom` — no allowance is ever granted to the pair.
    function test_swap_payViaCallback() public {
        SwapCallbackPayer payer = new SwapCallbackPayer(address(pair));
        uint128 amountIn = 1000e18;
        token1.mint(address(payer), amountIn);
        // deliberately no `approve`: the direct-transfer path would fail, proving the callback path was used.
        assertEq(token1.allowance(address(payer), address(pair)), 0, "no allowance granted");

        uint256 outBalBefore = token0.balanceOf(trader);
        payer.doSwap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));

        assertGt(token0.balanceOf(trader) - outBalBefore, 0, "trader received token0 via the callback-paid swap");
        assertEq(token1.balanceOf(address(payer)), 0, "payer's full input was pulled by the callback");
    }

    /// @custom:scenario A callback payer that forwards less than `amountIn` trips the post-transfer balance check
    /// (`InsufficientInput`), not a silent under-payment.
    function test_swap_revertsWhenCallbackUnderpays() public {
        SwapCallbackPayer payer = new SwapCallbackPayer(address(pair));
        payer.setPayFractionBps(9000); // pays only 90% of the requested input
        uint128 amountIn = 1000e18;
        token1.mint(address(payer), amountIn);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientInput.selector);
        payer.doSwap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
    }

    /* ───────────────────────────── fee accrual
    ───────────────────────────── */

    /// @custom:scenario The protocol fee accrues on the INPUT side only, exactly
    /// `amountIn * protocolSwapFeePips / PIPS` (no resting orders ⇒ the sweep's residual equals the full
    /// `amountIn`, so the fee base is the gross input).
    function test_swap_accruesProtocolFeeOnInputSideOnly() public {
        uint128 amountIn = 10_000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);

        (uint256 fee0Before, uint256 fee1Before) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        (uint256 fee0After, uint256 fee1After) = IUniPoolPair(address(pair)).getAccumulatedProtocolFees();

        (, uint24 protocolSwapFeePips,) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 expectedFee = (uint256(amountIn) * protocolSwapFeePips) / PIPS;
        assertEq(fee1After - fee1Before, expectedFee, "token1 (input side) accrued the exact protocol fee");
        assertEq(fee0After, fee0Before, "token0 (output side) accrues no protocol fee from this swap");
    }

    /* ───────────────────────────── pricing helpers
    ───────────────────────────── */

    /// @dev Builds the pair's current Curve V2 state from its public getters (mirrors {UniPoolPairFees._curveState}
    /// without touching internal storage).
    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory st) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        st = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }

    function _liveFees() internal view returns (FeeParams memory fees) {
        (,, fees) = IUniPoolPair(address(pair)).getReservesAndFees();
    }

    /// @custom:scenario {FeesLib.getAmountOut}, computed off-chain from the live reserves, predicts the EXACT output
    /// a real `swap` call pays out (both read the same curve state; no orders are resting to perturb it).
    function test_getAmountOut_matchesRealSwapOutput() public {
        uint128 amountIn = 5000e18;
        uint128 predicted = FeesLib.getAmountOut(_liveCurve(), true, amountIn, _liveFees());

        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        uint256 outBalBefore = token0.balanceOf(trader);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        uint256 actual = token0.balanceOf(trader) - outBalBefore;

        assertEq(actual, predicted, "getAmountOut must predict the exact realized output pre-trade");
    }

    /// @custom:scenario {FeesLib.getAmountIn} is the (rounded-up) inverse of {FeesLib.getAmountOut}: quoting the
    /// input required for a target output, then feeding that exact output into `getAmountOut`, lands back on the
    /// target within the curve's OWN Newton-iteration convergence tolerance (`diff < max(x, d) / 1e14`, see
    /// {CryptoSwapMath._getD}/{_getY}) — `getDx`'s floor+1 and the fee grossing/netting round-trip are exact in real
    /// arithmetic, so any residual gap is that solver slack, not a directional (favours-the-house or
    /// favours-the-trader) bias.
    function testFuzz_getAmountIn_isConservativeInverseOfGetAmountOut(uint128 amountOut, bool isToken0Out) public view {
        // keep the target output comfortably inside the curve's safe domain relative to the 2:1 genesis reserves.
        amountOut = uint128(bound(amountOut, 1e18, 500_000e18));
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _liveFees();

        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);

        assertApproxEqRel(achievedOut, amountOut, 1e9, "getAmountIn should be a tight inverse of getAmountOut");
    }

    /// forge-config: default.fuzz.runs = 512
    /// forge-config: ci.fuzz.runs = 512
    function testFuzz_getAmountIn_coversADustTargetWithinTheReserveMargin(uint256 targetSeed, bool isToken0Out) public {
        _assertDustTargetCovered(isToken0Out, uint128(logUniform(targetSeed, 1, 1e18 - 1)));
    }

    function test_getAmountIn_coversTheDustEdgeTargetsWithinTheReserveMargin() public {
        uint128[4] memory targets = [uint128(1), 2, 1e9 + 7, 1e18 - 1];
        for (uint256 k; k < targets.length; ++k) {
            _assertDustTargetCovered(true, targets[k]);
            _assertDustTargetCovered(false, targets[k]);
        }
    }

    function _marginedInputCeiling(
        CryptoSwapMath.CurveState memory curve,
        bool isToken0Out,
        uint128 amountOut,
        FeeParams memory fees
    ) internal pure returns (uint256 gross_) {
        (uint256 solvedD,) = CryptoSwapMath._trySolveReserveD(curve);
        (, CryptoSwapMath.CurveState memory basis) =
            FeesLib.getAmountInAndBasisAtSolvedD(curve, isToken0Out, amountOut, fees, solvedD);
        uint256 dx = CryptoSwapMath._getDx(basis, isToken0Out ? 1 : 0, isToken0Out ? 0 : 1, amountOut);
        uint256 net = dx + FixedPointMathLib.max(dx / 1e14, (isToken0Out ? basis.reserve1 : basis.reserve0) / 1e16) + 1;
        uint256 bound = uint256(fees.swapFeeGamma == 0 ? fees.lpSwapFeePips : fees.lpSwapOutFeePips)
            + fees.protocolSwapFeePips + fees.utilizationFeeMaxPips;
        gross_ = (net * PIPS + PIPS - bound - 1) / (PIPS - bound);
    }

    function _assertDustTargetCovered(bool isToken0Out, uint128 amountOut) internal {
        CryptoSwapMath.CurveState memory curve = _liveCurve();
        FeeParams memory fees = _liveFees();
        string memory what =
            string.concat(isToken0Out ? "token0 out, target " : "token1 out, target ", vm.toString(amountOut));
        uint128 requiredIn = FeesLib.getAmountIn(curve, isToken0Out, amountOut, fees);
        uint128 achievedOut = FeesLib.getAmountOut(curve, isToken0Out, requiredIn, fees);
        assertGe(achievedOut, amountOut, string.concat(what, ": the input never under-quotes a dust target"));
        assertLe(
            requiredIn,
            _marginedInputCeiling(curve, isToken0Out, amountOut, fees),
            string.concat(what, ": the input stays within the stated precision margin, grossed up at the rate bound")
        );
        uint256 snap = vm.snapshotState();
        MockERC20 tokenIn = isToken0Out ? token1 : token0;
        MockERC20 tokenOut = isToken0Out ? token0 : token1;
        tokenIn.mint(trader, requiredIn);
        vm.startPrank(trader);
        tokenIn.approve(address(pair), type(uint256).max);
        uint256 before = tokenOut.balanceOf(trader);
        pair.swap(
            SwapParams({
                amountIn: requiredIn, amountOut: amountOut, isToken0Out: isToken0Out, to: trader, callBackData: ""
            })
        );
        vm.stopPrank();
        assertEq(
            tokenOut.balanceOf(trader) - before,
            achievedOut,
            string.concat(what, ": the swap of the quoted input delivers the curve's output")
        );
        vm.revertToState(snap);
    }

    /* ───────────────────────────── multi-hop chaining
    ───────────────────────────── */

    /// @custom:scenario {SwapLib._getAmountsOut} chains real, independently-priced pairs (token0/token1, then
    /// token1/token2), each named on the path, matching a manual two-hop `getAmountOut` computation.
    function test_getAmountsOut_chainsAcrossTwoRealPairs() public {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        (address tB, address tC) =
            address(token1) < address(tokenC) ? (address(token1), address(tokenC)) : (address(tokenC), address(token1));
        uint128 g0 = 1_500_000e18;
        uint128 g1 = 1_500_000e18;
        MockERC20(tB).mint(owner, g0);
        MockERC20(tC).mint(owner, g1);
        IERC20(tB).approve(address(factory), type(uint256).max);
        IERC20(tC).approve(address(factory), type(uint256).max);
        (IUniPoolPair secondPair,) = createOpenPair(factory, tB, tC, 10_000, g0, g1, lp);

        address[] memory path = new address[](5);
        path[0] = address(token0);
        path[1] = address(pair);
        path[2] = address(token1);
        path[3] = address(secondPair);
        path[4] = address(tokenC);

        uint128 amountIn = 10_000e18;
        uint128[] memory amountsOut = SwapLib._getAmountsOut(address(factory), amountIn, path);
        assertEq(amountsOut.length, 3, "one amount per path node");
        assertEq(amountsOut[0], amountIn, "amounts[0] echoes the input");

        // manual two-hop cross-check against the same live curves.
        uint128 hop1Out = FeesLib.getAmountOut(_liveCurve(), false, amountIn, _liveFees());
        assertEq(amountsOut[1], hop1Out, "hop 1 output matches the first pair's curve");

        uint128 hop2Out = _quoteAmountOut(secondPair, tC < tB, hop1Out);
        assertEq(amountsOut[2], hop2Out, "hop 2 output matches the second pair's curve");
    }

    /// @dev Split out of {test_getAmountsOut_chainsAcrossTwoRealPairs} so its curve-state temporaries don't share a
    /// stack frame with the rest of that test (legacy codegen).
    function _quoteAmountOut(IUniPoolPair p, bool isToken0Out, uint128 amountIn) internal view returns (uint128) {
        (uint128 r0, uint128 r1, FeeParams memory fees) = p.getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            p.getCurveParams();
        CryptoSwapMath.CurveState memory curve = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
        return FeesLib.getAmountOut(curve, isToken0Out, amountIn, fees);
    }

    /// @custom:scenario `getAmountsOut`/`getAmountsIn` revert on a degenerate (single-token) path.
    /// @dev Routed through an external self-call: {SwapLib._getAmountsOut}/`getAmountsIn` are `internal` and get
    /// inlined into this contract, so a direct call shares this test's call frame and `vm.expectRevert` (which only
    /// intercepts reverts at a lower call depth) would not see it.
    function test_getAmountsOut_revertsOnShortPath() public {
        address[] memory path = new address[](1);
        path[0] = address(token0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        this._getAmountsOutExternal(1000e18, path);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPath.selector);
        this._getAmountsInExternal(1000e18, path);
    }

    function _getAmountsOutExternal(uint128 amountIn, address[] memory path) external view returns (uint128[] memory) {
        return SwapLib._getAmountsOut(address(factory), amountIn, path);
    }

    function _getAmountsInExternal(uint128 amountOut, address[] memory path) external view returns (uint128[] memory) {
        return SwapLib._getAmountsIn(address(factory), amountOut, path);
    }

    /* ───────────────────────────── liquidity-availability
    guard ───────────────────────────── */

    /// @dev Opens a token0 loan collateralised by token1, mirroring {UniPoolPairTwoLedger}'s helper: picks a
    /// liquidation tick `tickOffset` ticks above the current price (beyond the tick buffer) so `borrow` validates.
    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        uint256 price = (r1 * 1e18) / r0; // RAY price of token0 in token1 terms
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @custom:scenario Once a couple of small loans are outstanding on one side, a swap whose curve-priced output
    /// would exceed what remains free (`pricingReserve - totalBorrowed`) reverts with `InsufficientSwapLiquidity`
    /// instead of paying out into the loans' backing. The borrow ladder (per-tick / per-tick-range caps) keeps any
    /// SINGLE loan small — spreading a modest total across two ticks is enough here, because the trigger is an
    /// extreme `amountIn`: the Curve V2 curve pays out asymptotically MORE of the output reserve as the input grows
    /// (bounded by the curve's own safe-domain imbalance ratio, but that bound alone already sits within a couple
    /// of percent of the FULL reserve — comfortably above what two small loans free up below it).
    function test_swap_revertsWhenOutputExceedsAvailableLiquidity() public {
        _openToken0Loan(15e21, 4);
        _openToken0Loan(15e21, 8);

        // near the curve's safe-domain edge for this genesis (empirically ~98.9% of reserve0); comfortably below the
        // domain revert but above `reserve0 - totalBorrowed0` once the two loans above are outstanding.
        uint128 amountIn = 37_500_000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    /* ───────────────────────────── events
    ───────────────────────────── */

    /// @custom:scenario A successful swap emits `Swap` and the trailing group syncs.
    function test_swap_emitsSwapAndTrailingSyncs() public {
        uint128 amountIn = 1000e18;
        token1.mint(trader, amountIn);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);

        uint128 expectedOut = FeesLib.getAmountOut(_liveCurve(), true, amountIn, _liveFees());

        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Swap.selector) continue;
            found = true;
            assertEq(logs[i].topics[1], bytes32(uint256(uint160(trader))), "sender topic");
            assertEq(logs[i].topics[2], bytes32(uint256(uint160(trader))), "to topic");
            SwapFlowData memory d = abi.decode(logs[i].data, (SwapFlowData));
            assertTrue(d.isToken0Out, "direction");
            assertEq(d.amountIn, amountIn, "gross input");
            assertEq(d.amountOut, expectedOut, "output matches the pure-curve quote (no walls)");
            assertEq(d.wallOut, 0, "no walls resting");
            assertEq(d.residualOut, expectedOut, "whole output on the curve leg");
            assertEq(uint256(d.lpFee) + d.protocolFee + d.residualNetIn, amountIn, "fee + net conservation");
        }
        assertTrue(found, "Swap emitted");
    }
}
