// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    Ledger,
    UniPoolPairLedgerHarness,
    deployUniPoolPairLedgerHarness
} from "../harness/UniPoolPairLedgerHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairLedgerHarness;

/// @dev Minimal 18-decimal ERC20 (precision == 1 for the curve). Mirrors the deploy harness's mock.
contract MockERC20 is IERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory _name, string memory _symbol) {
        name = _name;
        symbol = _symbol;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @title End-to-end proof of the V3 two-ledger model (Path B, "interest off the price").
/// @notice Drives real borrow / time-warp / repay / liquidate / swap / mint flows against a deployed pair (no fork, no
/// Aave) and asserts, on the live ledgers read out of storage:
///  - the SOLVENCY WEDGE per side: `reserveShares · supplyIndex / RAY >= pricingReserve` (genesis 0, grows via L);
///  - the DEBT IDENTITY: `scaledBorrow · interestMultiplier / RAY ~= totalBorrowed` mirror (within rounding);
///  - LP value grows through `supplyIndex` (interest) while the curve price (pricingReserve) is interest-invariant;
///  - bad-debt socialization on a shortfall down-nudges `supplyIndex` without inverting the wedge;
///  - burn never pays out more than the claim (solvency direction only).
contract UniPoolPairTwoLedgerTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0); // distinct from `trader`

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairLedgerHarness internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    // coverage counters: prove the fuzz actually exercises the lending flows (not just mint/swap/warp) so the wedge +
    // debt-identity assertions have real subjects. Asserted against a floor at the end of the sequence.
    uint256 internal nBorrows;
    uint256 internal nLiquidations;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        // beacon points at the LEDGER HARNESS impl (adds view getters only; layout unchanged → deploy-compatible)
        UniPoolPairLedgerHarness pairImpl = deployUniPoolPairLedgerHarness();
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

        // the pair self-custodies collateral — no vault to deploy or wire into the factory.
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        // balanced 2:1 genesis (token1 worth ~2 token0)
        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairLedgerHarness(address(p));
        // Mechanism suite: disable the swap spread guard — these tests intentionally do large (>tolerance) swaps to
        // reach fill/sweep/liquidation states. The guard itself is covered by UniPoolPairSwapSpreadGuard.t.sol.
        IUniPoolPair[] memory _tolOff = new IUniPoolPair[](1);
        _tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _tolOff);
    }

    /* ───────────────────────────── invariant helpers
    ───────────────────────────── */

    /// @dev The LITERAL solvency wedge for one side: `reserveShares · L / RAY >= pricingReserve`. With
    /// the reserve-side swap mirror now applied in {UniPoolPairSwap}, a swap credits/debits `reserveShares`
    /// in lockstep with its `pricingReserve` move, so there is NO un-mirrored swap inflow to subtract — every op
    /// (mint / borrow / swap / repay / liquidate) keeps the two ledgers aligned and the wedge holds outright.
    /// The conversion truncates, so the claim can floor a few wei below the exact product; a small dust budget absorbs
    /// that while a REAL inversion (interest leaking into the curve, an over-credited burn, the swap mirror dropped, or
    /// a bad-debt nudge that drops the index too far) still fails by orders of magnitude.
    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        // dust budget: 32 wei. Every share-credit floors (DOWN): the swap mirror's in-side `toShares(deltaIn, L)`, the
        // mint mirror's `toShares(amount, L)`, and liquidation's collateral `toShares(.., L)` each truncate by `<
        // L/RAY` underlying. Over the 16-op fuzz sequence (with L bounded near RAY by the capped APR + bounded warps)
        // the
        // accumulated solvency-favoring slack stays a couple dozen wei — negligible vs the ~1e24 reserve magnitudes,
        // while a genuine inversion (the un-mirrored swap inflow the reserve-side mirror fixes was millions × 1e18)
        // still trips.
        assertGe(claim + 32, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    /// @dev Execute a swap. With the reserve-side share mirror now in {UniPoolPairSwap}, a swap keeps `reserveShares`
    /// and `pricingReserve` in lockstep per side, so there is nothing to book — the literal wedge holds directly.
    /// Revert-tolerant: a swap that reverts (e.g. insufficient liquidity) leaves the reserves untouched.
    function _swapAndBook(uint128 amountIn, bool isToken0Out, address from) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(from, amountIn);
        vm.prank(from);
        tin.approve(address(pair), type(uint256).max);
        // self-external call so the fuzz sequence survives a reverting swap without aborting
        try this._extSwap(amountIn, isToken0Out, from) { } catch { }
    }

    /// @dev External swap entry so {_swapAndBook} can `try`/`catch`. Pranks `from` as the swapper.
    function _extSwap(uint128 amountIn, bool isToken0Out, address from) external {
        require(msg.sender == address(this), "only self");
        vm.prank(from);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: from, callBackData: "" })
        );
    }

    /// @dev Debt identity: aggregate debt is `D = scaledBorrow · M / RAY`, while `totalBorrowed` is the
    /// running PRINCIPAL mirror (it never grows with interest). The two are equal at borrow time (M == entry) and `D`
    /// grows above the principal as interest accrues, so the always-true relationship is `D >= totalBorrowed` — the
    /// scaled accumulator reconstructs at least the outstanding principal. We assert both directions of the bound:
    ///  - lower: `D + dust >= totalBorrowed` (the O(1) accumulator never UNDER-states principal; favors solvency);
    ///  - upper: `D <= totalBorrowed · maxInterestFactor` — with the default 33.5% max APR and the bounded warps in
    ///    these tests, accrued interest can never make `D` exceed ~2x principal, catching a runaway/double-count.
    /// When the mirror is zero the loan fully unwound, so the accumulator must have clamped its dust to ~0.
    function _assertDebtIdentity(Ledger memory l, string memory side) internal pure {
        uint256 agg = (l.scaledBorrow * l.interestMultiplier) / RAY; // aggregateDebt, rounded down here
        if (l.totalBorrowed == 0) {
            // Principal fully repaid/liquidated. `scaledBorrow` is exactly zero after a clean repay (onRepay clamps the
            // dust) but may hold a transient interest-portion residual immediately after a LIQUIDATION (which removes
            // debt at the current, not entry, multiplier); that residual is zeroed by the next `updateState`. So the
            // only always-true statement here is that any residual debt cannot exceed the interest on the side's
            // historical borrowing — we bound it by the supply backing as a loose runaway guard.
            assertLe(
                agg,
                (l.totalSupplyShares * l.supplyIndex) / RAY + 1,
                string.concat("phantom debt exceeds backing on ", side)
            );
            return;
        }
        // lower bound: aggregate debt is never below the outstanding principal (the mirror), modulo floor dust
        assertGe(agg + 8, l.totalBorrowed, string.concat("aggregate debt understates principal on ", side));
        // upper bound: interest is bounded — D stays within 2x principal across these tests' warps (sanity vs
        // runaway)
        assertLe(agg, uint256(l.totalBorrowed) * 2, string.concat("aggregate debt runaway vs principal on ", side));
    }

    function _assertDebtIdentityBoth() internal view {
        _assertDebtIdentity(pair.ledger0(), "token0");
        _assertDebtIdentity(pair.ledger1(), "token1");
    }

    /* ───────────────────────────── shared flow helpers
    ───────────────────────────── */

    /// @dev Open a token1-collateralised token0 loan of `borrowAmount`, picking a liquidation tick a few ticks above
    /// the current tick (mirrors the contract's own price→tick conversion so the borrow validates). Returns the loan
    /// id and
    /// the user index.
    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState(); // make the multipliers/price current before reading them

        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        // collateral side (token1) supply index is the yield accumulator for token0 loans
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        // price of token0 in token1 terms, on the real reserves, rounded up like validateBorrow
        uint256 price = (r1 * WAD) / r0; // token1 per token0 ~ 0.5 (token0 is the cheaper coin)
        // map to a tick; round up to mirror the contract, then add buffer + offset so the loan opens above current
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;

        // generous collateral cap; collateral is computed by the contract and pulled from the borrower into the pair
        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        // fund + approve the borrower for collateral (token1). The pair self-custodies collateral: `borrow` pulls it
        // via `token1.transferFrom(borrower, address(pair))` directly → the borrower must approve the PAIR (the
        // spender).
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /* ───────────────────────────── (a) borrow → warp →
    accrue ───────────────────────────── */

    /// @notice (a) A token0 loan, a one-year warp, then `updateState` must: grow `supplyIndex0`, grow the reserve claim
    /// `reserveShares0 · L0 / RAY` (LPs earned the borrow interest), keep the wedge ≥ 0, and the debt identity hold.
    function test_borrowWarpAccruesInterestToLPs() public {
        _assertWedgeBoth();

        LoanId loanId = _openToken0Loan(10_000e18, 6);
        Ledger memory before = pair.ledger0();
        assertGt(before.scaledBorrow, 0, "scaledBorrow recorded on borrow");
        assertGt(before.totalBorrowed, 0, "totalBorrowed mirror recorded");
        _assertWedgeBoth();
        _assertDebtIdentityBoth();

        uint256 claimBefore = (uint256(before.reserveShares) * before.supplyIndex) / RAY;
        uint256 priceReserveBefore = before.pricingReserve;
        uint256 lBefore = before.supplyIndex;

        // accrue ~1y of interest on the open token0 debt
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        Ledger memory afterL = pair.ledger0();
        // supply index grew: borrower interest credited to suppliers/LPs
        assertGt(afterL.supplyIndex, lBefore, "supplyIndex0 grew with accrued interest");
        // reserve claim grew (reserveShares unchanged on a pure accrual, L grew)
        uint256 claimAfter = (uint256(afterL.reserveShares) * afterL.supplyIndex) / RAY;
        assertGt(claimAfter, claimBefore, "reserve claim (LP value) grew via the index");
        // the PRICE reserve is interest-invariant: no borrow, swap, mint or burn happened, only accrual
        assertEq(afterL.pricingReserve, priceReserveBefore, "pricing reserve unchanged by pure interest accrual");
        // protocol took its slice off the top continuously (15% default fee on a non-zero interest step)
        assertGt(
            afterL.protocolFeesAccumulated, before.protocolFeesAccumulated, "protocol interest fee accrued continuously"
        );

        _assertWedgeBoth();
        _assertDebtIdentityBoth();
        // the loan is still open and its tick was not crossed by a pure accrual
        assertEq(
            IUniPoolPair(address(pair)).getLoan(loanId).owner, borrower, "loan still owned by borrower after accrual"
        );
        assertGt(afterL.totalBorrowed, 0, "loan principal still outstanding");
    }

    /* ───────────────────────────── (b) repay → no interest
    leak into price ───────────────────────────── */

    /// @notice (b) Repaying after interest accrual decrements `scaledBorrow`, and crucially the realized interest does
    /// NOT leak into `pricingReserve` (the curve price is unmoved by interest — the defining Path-B property). The
    /// wedge holds throughout.
    function test_repayDoesNotLeakInterestIntoPrice() public {
        LoanId loanId = _openToken0Loan(10_000e18, 6);

        vm.warp(vm.getBlockTimestamp() + 180 days);
        pair.updateState();

        Ledger memory beforeRepay = pair.ledger0();
        (uint256 pr0Before, uint256 pr1Before) = IUniPoolPair(address(pair)).getReserves();
        uint256 scaledBefore = beforeRepay.scaledBorrow;
        assertGt(scaledBefore, 0, "debt present before repay");

        // amount to repay = principal + interest; pre-fund the borrower for the interest portion
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, beforeRepay.interestMultiplier);
        token0.mint(borrower, amountToRepay + 1e18);

        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(success, "repay succeeded");

        Ledger memory afterRepay = pair.ledger0();
        (uint256 pr0After, uint256 pr1After) = IUniPoolPair(address(pair)).getReserves();

        // scaledBorrow decremented to (near) zero — the loan fully unwound
        assertLt(afterRepay.scaledBorrow, scaledBefore, "scaledBorrow decremented on repay");
        assertEq(afterRepay.totalBorrowed, 0, "totalBorrowed mirror cleared");
        assertLe(afterRepay.scaledBorrow, 8, "scaledBorrow clamps to dust on full unwind");

        // THE Path-B PROPERTY: interest did not move the curve. The direct-repay path leaves the pricing reserves
        // exactly where the pre-repay state left them (an interest accrual happened inside repay's updateState, but
        // that only touched the index, never the pricing reserve).
        assertEq(pr0After, pr0Before, "token0 pricing reserve unchanged by repay (no interest leak)");
        assertEq(pr1After, pr1Before, "token1 pricing reserve unchanged by repay (no interest leak)");

        _assertWedgeBoth();
        _assertDebtIdentityBoth();
    }

    /* ───────────────────────────── (c) liquidation
    ───────────────────────────── */

    /// @notice (c) Push the price against an open token0 loan with a big token0→token1 swap until its liquidation
    /// tick is crossed, then liquidate. Assert: the loan tick was consumed (settled), `scaledBorrow` decremented, the
    /// collateral
    /// was reassigned into the collateral side's reserve (its claim grew), and the wedge still holds on both sides
    /// (bad-debt down-nudge, if any, never inverts it).
    function test_liquidationSettlesAndHoldsWedge() public {
        LoanId loanId = _openToken0Loan(8000e18, 6);
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        int24 liqTick = loan.tick;

        Ledger memory l0Before = pair.ledger0();
        Ledger memory l1Before = pair.ledger1();
        uint256 scaled0Before = l0Before.scaledBorrow;
        uint256 collatClaimBefore = (uint256(l1Before.reserveShares) * l1Before.supplyIndex) / RAY;
        _assertWedgeBoth();

        // drive the price the ADVERSE way for a token0 loan: its liquidation price is reserve1/reserve0 (collateral in
        // the numerator) and sits ABOVE the current price, so the loan liquidates when token0 gets MORE expensive
        // (reserve1/reserve0 rises). Buy token0 OUT (token1 in) to push reserve0 down / reserve1 up. The swap mirror
        // moves token1's `reserveShares` in lockstep with its pricing reserve, so the wedge holds across the swap.
        // The liquidation engine prices on the lagging virtual reserves (anti-MEV: a single swap can't trigger a
        // liquidation), so we warp PAST `priceDecay` to let them converge, then `updateState`, then liquidate.
        _swapAndBook(1_400_000e18, true, trader);
        _assertWedgeBoth();

        // let the virtual reserves converge (priceDecay = 120s) AND some interest accrue, then liquidate.
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        pair.liquidate(100);

        Ledger memory l0After = pair.ledger0();
        Ledger memory l1After = pair.ledger1();

        // the loan's tick was consumed: its version bumped (the loan is gone)
        uint232 versionAfter = IUniPoolPair(address(pair)).getTickVersion(liqTick, true);
        assertGt(versionAfter, loan.tickVersion, "liquidation bumped the loan's tick version (tick settled)");
        // borrowed-side scaled debt decremented by the seized principal
        assertLt(l0After.scaledBorrow, scaled0Before, "scaledBorrow decremented on liquidation");
        assertEq(l0After.totalBorrowed, 0, "totalBorrowed mirror cleared by the liquidation");
        // seized collateral was reassigned into the collateral side's reserve shares → its claim grew
        uint256 collatClaimAfter = (uint256(l1After.reserveShares) * l1After.supplyIndex) / RAY;
        assertGt(collatClaimAfter, collatClaimBefore, "seized collateral reassigned into the collateral reserve claim");

        // Liquidation removes scaled debt at the CURRENT multiplier (not entry), so it sheds slightly less than was
        // booked → a small interest-portion residual remains in `scaledBorrow` while `totalBorrowed == 0`. By design
        // (UniPoolPairLiquidate, UniPoolPairState `_accrueSupplyIndex`) the NEXT `updateState` detects the
        // borrow-multiplier reset (totalBorrowed hit zero) and zeroes the residual. Trigger it, then assert the debt
        // identity holds cleanly.
        pair.updateState();
        Ledger memory l0Settled = pair.ledger0();
        assertEq(l0Settled.scaledBorrow, 0, "scaledBorrow residual wiped by the post-liquidation multiplier reset");

        // the defining solvency target survives a liquidation (bad-debt nudge clamps so the wedge is never inverted)
        _assertWedgeBoth();
        _assertDebtIdentityBoth();
    }

    /* ───────────────────────────── (c2) burn interim
    liquidity gate ───────────────────────────── */

    /// @notice (c2) With real interest accrued into the index but NOT yet physically repaid, a burn pays its
    /// LP the FULL claim (principal + full interest): the interest beyond the realized free surplus is FRONTED from the
    /// reserve (recorded in `frontedYield`), no longer capped-and-forgone. We open a token0 loan, warp a full year
    /// (the borrowed side's `supplyIndex` grows so the LP's interest leg exceeds its ~0 free surplus) WITHOUT repaying,
    /// then burn a genesis-LP slice and assert the payout is the full claim, above the old surplus cap, with
    /// `frontedYield` grown. At `L == RAY` the interest leg is 0 and nothing is fronted (deploy-harness byte-neutral).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burnFrontsInterestBeyondRealizedSurplus() public {
        // open a loan and let a year of interest accrue into the index (no repay → interest is unrealized in the
        // pair)
        _openToken0Loan(12_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // the borrowed side (token0) must now carry a real, unrealized interest wedge for the gate to bind
        Ledger memory l0 = pair.ledger0();
        assertGt((uint256(l0.reserveShares) * l0.supplyIndex) / RAY, l0.pricingReserve, "token0 interest wedge present");

        // burn a small genesis-LP slice (lp holds the genesis LP tokens from the pair creation). Capture each side's
        // `principal + freeSurplus` cap and full claim AT THE INSTANT BEFORE the burn (the LP-token transfer + burn
        // inside `_extBurnGate` is the only state change after this, and it reads the same pre-burn supply), then
        // perform the real burn and assert the realized payout respects the cap.
        uint256 lpBurn = lpOf(address(pair)).totalSupply() / 20; // 5% of supply
        assertGt(lpBurn, 0, "burn slice non-zero");

        (uint256 cap0, uint256 fullClaim0, bool gateBound0) = _capLeg(pair.ledger0(), address(token0), lpBurn);
        (, uint256 fullClaim1,) = _capLeg(pair.ledger1(), address(token1), lpBurn);

        int128 frontedBefore = IUniPoolPair(address(pair)).getFrontedYield(true);
        (uint128 out0, uint128 out1) = this._extBurnGate(lpBurn);

        // BURN FRONTING: the burn returned (no revert) and paid each LP its FULL claim — the interest beyond the
        // realized free surplus was FRONTED from the reserve, not capped-and-forgone.
        assertApproxEqAbs(out0, fullClaim0, 4, "token0 burn paid the full claim (interest fronted, no cap)");
        assertApproxEqAbs(out1, fullClaim1, 4, "token1 burn paid the full claim");
        // the front actually FIRED on the borrowed (under-funded) side: its interest leg exceeded its free surplus, so
        // the payout is ABOVE the old surplus cap and `frontedYield` grew by the advanced amount.
        assertTrue(gateBound0, "token0 interest did not exceed free surplus (front path not exercised?)");
        assertGt(out0, cap0, "token0 payout does not exceed the old surplus cap despite unrealized interest");
        assertGt(
            IUniPoolPair(address(pair)).getFrontedYield(true),
            frontedBefore,
            "token0 interest beyond surplus was fronted"
        );

        // the pool stays solvent across the gated burn
        _assertWedgeBoth();
        _assertDebtIdentityBoth();
    }

    /// @dev Burn `lpBurn` of the LP's tokens, returning the realized per-side payout. The burn fraction reads the
    /// pre-burn supply, matching the caps captured by the caller.
    function _extBurnGate(uint256 lpBurn) external returns (uint128 out0, uint128 out1) {
        require(msg.sender == address(this), "only self");
        vm.startPrank(lp);
        (out0, out1) = pair.burn(lpBurn, lp);
        vm.stopPrank();
    }

    /// @dev For one side, valued on the pre-burn ledger: full claim = `reserveShares·L/RAY · num/den` (DOWN),
    /// principal = `pricingReserve · num/den` (DOWN), interest = claim − principal, freeSurplus = `balanceOf −
    /// (pricingReserve + protocolFeesAccumulated + collateralBalance)` (DOWN). Mirrors {UniPoolPairBurn._claimAmount}
    /// exactly — including the `collateralBalance` term: the pair now self-custodies the OTHER side's loan collateral
    /// in its own balance, so that escrowed collateral must be excluded from this side's free surplus (it is owed back
    /// to borrowers, not payable to a burning LP). The interim gate pays `principal + min(interest, freeSurplus)`; the
    /// cap returned here is `principal + freeSurplus` (the absolute most the gate may pay). `bound_` is true when the
    /// interest leg exceeds the free surplus (so the gate must forgo some interest). The burn fee fraction is
    /// `lpBurn·(PIPS − burnFeePips) / (totalSupply · PIPS)`, identical to {UniPoolPairBurn}'s non-last-LP path.
    function _capLeg(Ledger memory l, address token, uint256 lpBurn)
        private
        view
        returns (uint256 cap_, uint256 fullClaim_, bool bound_)
    {
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        uint256 numerator = lpBurn * (PIPS - burnFeePips);
        uint256 denominator = lpOf(address(pair)).totalSupply() * PIPS;
        fullClaim_ = ((uint256(l.reserveShares) * l.supplyIndex) / RAY) * numerator / denominator;
        uint256 principal = uint256(l.pricingReserve) * numerator / denominator;
        uint256 interest = fullClaim_ > principal ? fullClaim_ - principal : 0;
        uint256 reservePlusFees = uint256(l.pricingReserve) + l.protocolFeesAccumulated + l.collateralBalance;
        uint256 bal = IERC20(token).balanceOf(address(pair));
        uint256 freeSurplus = bal > reservePlusFees ? bal - reservePlusFees : 0;
        cap_ = principal + freeSurplus;
        bound_ = interest > freeSurplus;
    }

    /* ───────────────────────────── (d) fuzz: wedge + debt
    identity over random sequences
    ───────────────────────────── */

    /// @notice (d) Drive a random sequence of mint / borrow / swap / warp / repay / liquidate and assert AFTER EVERY
    /// op: - the WEDGE per side `reserveShares · L / RAY >= pricingReserve` (bounded floor dust);
    ///  - the DEBT IDENTITY `scaledBorrow · M / RAY ~= totalBorrowed`;
    ///  - burn never pays out more than the claim (solvency direction only — not symmetric).
    /// The op selector and a bounded magnitude come from the fuzz inputs; bad inputs (e.g. an invalid-tick borrow) are
    /// swallowed so the sequence keeps walking the state machine rather than aborting on a revert.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_wedgeAndDebtIdentityHoldOverSequences(uint8[16] calldata ops, uint16[16] calldata mags) public {
        // resident-loan bookkeeping; ids tracked so repay can target a live one
        LoanId[] memory liveLoans = new LoanId[](32);
        uint256 liveCount;

        // Seed one loan up front so EVERY run has a borrowed-side subject for the wedge + debt-identity assertions (the
        // random op stream alone may never select a successful borrow). The random sequence then stresses it with
        // mints/swaps/warps/repays/liquidations on top.
        try this._extBorrow(10_000e18, 6) returns (LoanId id, bool ok) {
            if (ok) {
                liveLoans[liveCount] = id;
                liveCount++;
                nBorrows++;
            }
        } catch { }
        _assertWedgeBoth();
        _assertDebtIdentityBoth();

        for (uint256 i = 0; i < ops.length; i++) {
            uint256 op = ops[i] % 6;
            uint256 mag = uint256(mags[i]) + 1; // 1..65536

            if (op == 0) {
                // MINT proportional liquidity (keeps the ratio so the proportionality check passes)
                (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
                uint128 a0 = uint128((r0 * mag) / 1_000_000); // up to ~6.5% of reserves
                uint128 a1 = uint128((r1 * mag) / 1_000_000);
                if (a0 == 0 || a1 == 0) continue;
                token0.mint(lp, a0);
                token1.mint(lp, a1);
                vm.startPrank(lp);
                token0.approve(address(pair), type(uint256).max);
                token1.approve(address(pair), type(uint256).max);
                try pair.mint(a0, a1, lp, "") { } catch { }
                vm.stopPrank();
            } else if (op == 1) {
                // BORROW token0 (token1 collateral). Cap the amount well under the per-tick borrow cap (~18k on the
                // genesis reserves) so a good share of these actually open a loan rather than reverting on the cap.
                uint128 amt = uint128(1e18 + (mag % 12_000) * 1e18); // 1k..12k token0
                try this._extBorrow(amt, int16(int256(2 + (mag % 40)))) returns (LoanId id, bool ok) {
                    if (ok && liveCount < liveLoans.length) {
                        liveLoans[liveCount] = id;
                        liveCount++;
                        nBorrows++;
                    }
                } catch { }
            } else if (op == 2) {
                // SWAP, direction toggled by parity; bounded input. The swap mirror keeps `reserveShares` aligned with
                // the pricing reserve on both sides, so the literal wedge holds with no booking needed.
                bool t0Out = (mag % 2) == 0;
                uint128 amtIn = uint128((mag * 1e18) / 4 + 1e18);
                _swapAndBook(amtIn, t0Out, trader);
            } else if (op == 3) {
                // WARP forward to accrue interest, then accrue into the index
                vm.warp(vm.getBlockTimestamp() + (mag % 90) * 1 days + 1);
                try pair.updateState() { } catch { }
            } else if (op == 4) {
                // REPAY a live loan in full (pre-fund generously for interest)
                if (liveCount == 0) continue;
                uint256 pick = mag % liveCount;
                LoanId id = liveLoans[pick];
                LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(id);
                if (loan.owner == address(0) || loan.amount == 0) {
                    // already gone (repaid/liquidated): compact it out
                    liveLoans[pick] = liveLoans[liveCount - 1];
                    liveCount--;
                    continue;
                }
                token0.mint(borrower, uint256(loan.amount) * 4 + 1e18); // cover principal + worst-case interest
                vm.startPrank(borrower);
                token0.approve(address(pair), type(uint256).max);
                RepayParams memory lbRepay1 = RepayParams({
                    loanId: id,
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                });
                try pair.repay(lbRepay1, LoanBook.batchOf(address(pair), lbRepay1.loanId)) returns (
                    bool, uint256, bytes memory lbBatch1
                ) {
                    LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                } catch { }
                vm.stopPrank();
            } else {
                // LIQUIDATE whatever is underwater, then `updateState` to settle the post-liquidation scaled-debt
                // residual (liquidation removes debt at the CURRENT multiplier, leaving an interest-portion residual
                // that the multiplier reset zeroes once `totalBorrowed` hit zero — same as any later action would
                // do).
                try pair.liquidate(50) returns (LiquidationResult memory r) {
                    if (r.liquidatedTicks0 > 0 || r.liquidatedTicks1 > 0) nLiquidations++;
                } catch { }
                try pair.updateState() { } catch { }
            }

            // ── invariants AFTER every op ──
            _assertWedgeBoth();
            _assertDebtIdentityBoth();
            _assertBurnNeverOverpaysClaim();
        }

        // coverage floor: the sequence must have opened at least one loan, else the wedge/debt assertions never had a
        // borrowed-side subject. (Liquidations are price-path dependent and not guaranteed every run, so only borrows
        // are floored; `nLiquidations` is surfaced for the run summary.) `ops`/`mags` are large enough that the fuzzer
        // hits a valid borrow in essentially every run; if this ever trips, widen the borrow op's tick/amount range.
        assertGt(nBorrows, 0, "fuzz never opened a loan: wedge/debt-identity had no borrowed-side subject");
    }

    /// @dev External wrapper so the fuzz body can `try`/`catch` a reverting borrow (invalid tick, over cap, …)
    /// without
    /// aborting the whole sequence. Returns `ok == false` on the caught-revert path (handled by the outer try/catch).
    function _extBorrow(uint128 amt, int16 tickOffset) external returns (LoanId id, bool ok) {
        require(msg.sender == address(this), "only self");
        id = _openToken0Loan(amt, tickOffset);
        ok = true;
    }

    /// @dev Solvency direction only: the total LP claim the pool would have to pay out if EVERYONE burned never exceeds
    /// the reserve claim it actually holds. Reading it through {getReserves} (principal) + the index wedge would be
    /// circular; instead we assert the basic non-over-credit: per side the reserve claim `reserveShares · L / RAY` is
    /// at least the pricing reserve (so a proportional burn, which pays `frac · claim` and removes `frac · pricing`
    /// from the curve, can always be backed). This is the same direction as the wedge but framed as "burn ≤ claim".
    function _assertBurnNeverOverpaysClaim() internal {
        // Drive a real burn of a tiny proportional slice and assert the realized payout never exceeds the slice's
        // claim (solvency direction only — the pool may pay LESS, e.g. the burn fee, but never MORE). This exercises
        // the actual {UniPoolPairBurn} claim path rather than re-deriving it, so it is a genuine check distinct from
        // the wedge. A reverting burn (e.g. the proportional-deposit / borrow-cap guards) is swallowed.
        uint256 ts = lpOf(address(pair)).totalSupply();
        if (ts == 0) return;
        // mint a small proportional position to `lp`, then burn exactly it
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint128 a0 = uint128(r0 / 2000); // 0.05% of reserves
        uint128 a1 = uint128(r1 / 2000);
        if (a0 == 0 || a1 == 0) return;
        token0.mint(lp, a0);
        token1.mint(lp, a1);
        try this._extMintThenBurn(a0, a1) returns (uint128 out0, uint128 out1, uint256 claim0, uint256 claim1) {
            // solvency direction: payout must not exceed the burned slice's claim (burn fee/rounding only makes it
            // smaller, never larger). Claims captured at the instant of burn inside the external call.
            assertLe(out0, claim0 + 4, "burn paid MORE than the token0 claim");
            assertLe(out1, claim1 + 4, "burn paid MORE than the token1 claim");
        } catch (bytes memory reason) {
            assertNotEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector,
                "the loans are earlier transactions'"
            );
        }
    }

    /// @dev Mint a proportional position, capture its per-side claim AT THE INSTANT OF BURN, then burn it. Returns the
    /// realized payout and the captured claim so the caller can assert payout ≤ claim.
    function _extMintThenBurn(uint128 a0, uint128 a1)
        external
        returns (uint128 out0, uint128 out1, uint256 claim0, uint256 claim1)
    {
        require(msg.sender == address(this), "only self");
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 lpMinted = pair.mint(a0, a1, lp, "");
        // claim of `lpMinted` over the current supply, per side, off `reserveShares · L / RAY` — pre-burn snapshot
        uint256 ts = lpOf(address(pair)).totalSupply();
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        claim0 = (uint256(l0.reserveShares) * l0.supplyIndex / RAY) * lpMinted / ts;
        claim1 = (uint256(l1.reserveShares) * l1.supplyIndex / RAY) * lpMinted / ts;
        (out0, out1) = pair.burn(lpMinted, lp);
        vm.stopPrank();
    }
}
