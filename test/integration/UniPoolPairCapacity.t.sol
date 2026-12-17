// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairAvailability as Availability } from "../../src/libraries/UniPoolPairAvailability.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolPairState as State } from "../../src/libraries/UniPoolPairState.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

/// @title End-to-end proof of the GENERIC CAPACITY fold: the lendable order escrow joins the side's
/// borrow capacity (`sideCap`, cap-additive), the utilization/rate denominator switches to it, and — the hard
/// precondition — the whole pair stays LIVE once
/// `totalBorrowed > pricingReserve` (borrow-to-spill through escrow capacity) and even past 100% utilization
/// (escrow leaving while the debt stays): typed utilization reverts where the gates demand them, and NO panic/underflow
/// anywhere.
contract UniPoolPairCapacityTest is Test {
    uint256 constant RAY = 1e27;
    uint256 constant WAD = 1e18;
    uint256 constant BPS = 1e4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);
    address internal taker = address(0xB0B);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    // the spill fixture's loan stack, only ever repaid LIFO.
    LoanId[] internal spillLoans;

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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        vm.prank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        // Battery/stress suite: disable the swap spread guard (these tests do large swaps to drive capacity/spill
        // states). Under the ratio-space band the guard's tolerance is measured on P01 (far more sensitive than
        // get_p near the peg), so the default 1000bps would trip these large moves; guard is covered by its own suite.
        IUniPoolPair[] memory _tolOff = new IUniPoolPair[](1);
        _tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, _tolOff);
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick) internal returns (uint256 id) {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, true, address(0));
        vm.stopPrank();
    }

    function _swap(uint128 amountIn, bool isToken0Out) internal returns (uint256 out) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        MockERC20 tout = isToken0Out ? token0 : token1;
        tin.mint(taker, amountIn);
        uint256 balOutBefore = tout.balanceOf(taker);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        out = tout.balanceOf(taker) - balOutBefore;
    }

    /// @dev Open a token1-collateralised TOKEN0 loan of `amount` with `margin` ticks past the buffer (mirrors the
    /// proven SwapFill/Claims borrow shape). Reverts bubble to the caller.
    function _borrowToken0Margin(uint128 amount, int16 margin) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Fully repay a token0 loan (principal + interest at the CURRENT multiplier).
    function _repayToken0(LoanId loanId) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 amountToRepay = Repay._calcAmountToRepay(loan.scaledDebt, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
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
    }

    /// @dev The pair's CURRENT token0 interest params, as {State._calcInterestRate} consumes them.
    function _assertMultiplierOnTheFlooredCap() internal view {
        Ledger memory l0 = pair.ledger0();
        uint256 at = vm.getBlockTimestamp() + 1 days;
        assertEq(
            IUniPoolPair(address(pair)).previewInterestMultiplier0(at),
            State._calcInterestMultiplier(
                at - IUniPoolPair(address(pair)).getLastUpdateTimestamp(),
                uint128(l0.totalBorrowed),
                uint256(l0.totalBorrowed) + l0.frontedYield,
                _expectedSideCap0(),
                _params0(),
                IUniPoolPair(address(pair)).getInterestMultiplier0()
            ),
            "the accrual compounds on the same floored capacity"
        );
    }

    function _params0() internal view returns (InterestParams memory p) {
        (p,) = IUniPoolPair(address(pair)).getInterestParams();
    }

    /// @dev The token0 side's expected rate denominator (sideCap rounded UP — the rate-path doctrine), recomputed
    /// from public getters so the assertions can't be circular through the same storage reads.
    function _expectedSideCap0() internal view returns (uint256 cap) {
        Ledger memory l0 = pair.ledger0();
        cap = Availability._calcSideCap(
            l0.pricingReserve,
            IUniPoolPair(address(pair)).getBorrowLimitBps(),
            IUniPoolPair(address(pair)).getLendBorrowBps(),
            IUniPoolPair(address(pair)).getLendFactor(true),
            l0.lentOrderTotal,
            l0.lentCollatTotal,
            l0.supplyBalance,
            false
        );
    }

    /// @dev CRANK the pair so escrow capacity can push `totalBorrowed` past `pricingReserve`: borrow limit 99.99%,
    /// per-tick/range caps at their maxima (the borrows still route through the normal per-tick validation, just with
    /// roomy caps). Orders opt into lending per-order at placement (`_place` passes `wantsLent = true`).
    function _crankLimits() internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        factory.setBorrowLimitBps(9999, pairs);
    }

    /// @dev THE SPILL FIXTURE (the tB > pR regression battery's setup): crank the limits, rest a 600k token0 order
    /// (the capacity), fill a small token1-sell wall (a fill-backed token0 reservation for the collect leg), let the
    /// anti-MEV virtual reserves converge (no loans open, so nothing accrues), then borrow token0 in 100k chunks at
    /// laddered ticks until `totalBorrowed > pricingReserve` — every wei above `pricingReserve` exists ONLY because
    /// the escrow joined the capacity.
    function _spillSetup() internal returns (uint256 orderId, uint256 fillId, uint256 reservedFill) {
        _crankLimits();
        orderId = _place(maker, true, 600_000e18, _spotTick() - 2);
        int24 fillTick = _spotTick() + 1;
        fillId = _place(maker2, false, 4000e18, fillTick);
        _swap(220_000e18, false); // rising: fills maker2's token1-sell wall; the token0 wall stays resting
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(fillTick, false), 1, "fill seed: maker2's wall fully filled"
        );
        reservedFill = pair.getExecBucket1AtVersion(fillTick, 0).outputOwed;
        assertGt(reservedFill, 0, "fill seed: token0 output reserved (fill-backed)");
        // converge the virtual reserves past the seed swap (no loans open ⇒ interest-free warp), so the borrow
        // gate's lagged pricing accepts the laddered ticks.
        vm.warp(vm.getBlockTimestamp() + DefaultPairConfig.PRICE_DECAY + 1);

        // ladder 80k borrows at CONSECUTIVE near-spot ticks (curve liquidity — and with it the per-tick caps —
        // decays fast away from spot, so a dense near ladder is what reaches the target; ~10 chunks per 10-tick
        // range stays inside the cranked range cap) until the side is borrowed PAST its whole pricing reserve —
        // only reachable through the order escrow's capacity.
        uint256 i;
        while (pair.ledger0().totalBorrowed <= pair.ledger0().pricingReserve && i < 60) {
            try this.extBorrow(80_000e18, int16(int256(6 + i))) returns (LoanId id) {
                spillLoans.push(id);
            } catch { } // an individual tick/range cap miss is fine — the ladder moves on
            i++;
        }
        Ledger memory l0 = pair.ledger0();
        assertGt(l0.totalBorrowed, l0.pricingReserve, "SPILL REACHED: totalBorrowed > pricingReserve via escrow");
        assertLe(
            l0.totalBorrowed, IUniPoolPair(address(pair)).getSideCap(true), "still within the escrow-extended capacity"
        );
    }

    /// @dev External borrow wrapper so the ladder can try/catch individual per-tick cap misses.
    function extBorrow(uint128 amount, int16 margin) external returns (LoanId loanId) {
        require(msg.sender == address(this), "only self");
        loanId = _borrowToken0Margin(amount, margin);
    }

    function _expectedAvailOrder0() internal view returns (uint256 avail_) {
        Ledger memory l0 = pair.ledger0();
        uint256 lendable = l0.lentOrderTotal < l0.orderBalance ? l0.lentOrderTotal : l0.orderBalance;
        uint256 spill = Availability._calcEscrowAttribution(
            uint256(l0.totalBorrowed) + l0.frontedYield,
            l0.pricingReserve,
            IUniPoolPair(address(pair)).getBorrowLimitBps(),
            IUniPoolPair(address(pair)).getLendBorrowBps(),
            l0.lentOrderTotal,
            lendable
        );
        avail_ = uint256(l0.orderBalance) - spill;
    }

    /* ───────────────────── (A1) sideCap getter + the cap-additive order term
    ───────────────────── */

    /// @notice A LENT order (opt-in, admitted) RAISES the side's borrow capacity by `lendBorrowBps` of its input
    /// (the two-bucket lend/borrow cap, floored on the gate path: 500k lent adds 450k at the 90% default), and the
    /// extra capacity is actually borrowable: a borrow that exceeds the reserve-only cap succeeds once the order rests.
    function test_sideCapAdditive_gettersAndBorrowableThroughEscrow() public {
        uint256 capBefore = IUniPoolPair(address(pair)).getSideCap(true);
        Ledger memory l0 = pair.ledger0();
        assertEq(
            capBefore,
            Availability._calcMaxBorrowable(l0.pricingReserve, IUniPoolPair(address(pair)).getBorrowLimitBps(), false),
            "no escrow: sideCap == the reserve-only cap"
        );

        (uint256 availLent,) = IUniPoolPair(address(pair)).getAvailableLentOrder(_spotTick() - 2, true);
        uint128 orderIn = uint128(availLent);
        _place(maker, true, orderIn, _spotTick() - 2); // LENT (wantsLent default, admitted by the 1x budget)
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true) - capBefore,
            uint256(orderIn) * IUniPoolPair(address(pair)).getLendBorrowBps() / BPS,
            "the lent order added lendBorrowBps of its input of capacity"
        );
        // the availability views at zero spill: full availability.
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true), orderIn, "no spill: order escrow fully available"
        );
        assertEq(
            IUniPoolPair(address(pair)).getAvailableCollateralEscrow(false),
            pair.ledger1().collateralBalance,
            "f_c == 0: collateral escrow always fully available"
        );
    }

    /* ───────────────────── (A2) the rate denominator switched to sideCap
    ───────────────────── */

    /// @notice The utilization/rate denominator is the side CAPACITY, not the reserve cap: resting maker supply
    /// LOWERS the utilization and the borrow rate (the capacity-fold economics — the maker now adds the capacity it
    /// gets paid for), and the live rate equals {State._calcInterestRate} recomputed on the UP-rounded sideCap.
    function test_rateDenominatorSwitchesToSideCap() public {
        _borrowToken0Margin(15_000e18, 6);
        uint256 rateBefore = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        assertGt(rateBefore, 0, "utilized side has a nonzero rate");
        assertEq(
            rateBefore,
            State._calcInterestRate(uint128(pair.ledger0().totalBorrowed), _expectedSideCap0(), _params0()),
            "rate == calcInterestRate(tB, sideCap) with no escrow resting"
        );

        (uint256 availLent,) = IUniPoolPair(address(pair)).getAvailableLentOrder(_spotTick() - 2, true);
        _place(maker, true, uint128(availLent), _spotTick() - 2);
        uint256 rateAfter = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        assertLt(rateAfter, rateBefore, "resting maker supply lowers utilization => lower rate");
        assertEq(
            rateAfter,
            State._calcInterestRate(uint128(pair.ledger0().totalBorrowed), _expectedSideCap0(), _params0()),
            "rate == calcInterestRate(tB, sideCap) with the order's capacity in the denominator"
        );
    }

    // (A3) removed: the fractional per-side lend-bps knob (setLendBps/getLendBps) is gone under the binary lend-factor.

    /// @notice `setLendFactor` (the per-token binary lend-factor knob — currently unused but governable):
    /// factory-only, defaults to 1x, bounds at `MAX_LEND_FACTOR_BPS` with the typed error, ACCEPTS a factor above
    /// BPS (it is a multiple of the reserve, not a fraction), emits `LendFactorUpdated`, factory passthrough enforces
    /// owner + non-empty tokens, per-token.
    function test_setLendFactorGatesBoundsEventPassthrough() public {
        // genesis default is 1x (10000) on both sides.
        assertEq(IUniPoolPair(address(pair)).getLendFactor(true), 10_000, "token0 default lendFactor == 1x");
        assertEq(IUniPoolPair(address(pair)).getLendFactor(false), 10_000, "token1 default lendFactor == 1x");

        // non-factory caller cannot touch the factor.
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setLendFactor(true, 50_000);

        // bound: above MAX_LEND_FACTOR_BPS (1_000_000) is typed-rejected (anti-fat-finger).
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendFactorExceedsMax.selector);
        pair.setLendFactor(true, 1_000_001);

        // a factor ABOVE BPS is legitimate — the x5 example, and it sticks.
        vm.prank(address(factory));
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.LendFactorUpdated(true, 50_000);
        pair.setLendFactor(true, 50_000);
        assertEq(IUniPoolPair(address(pair)).getLendFactor(true), 50_000, "lendFactor updated to x5");
        assertEq(
            IUniPoolPair(address(pair)).getLendFactor(false),
            10_000,
            "the OTHER token side keeps its default (per-token)"
        );

        // factory passthrough: configurator-only + non-empty tokens.
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        vm.prank(maker);
        vm.expectRevert(
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", maker, keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setLendFactor(20_000, tokens);
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.setLendFactor(20_000, new PairToken[](0));
        factory.setLendFactor(20_000, tokens);
        assertEq(
            IUniPoolPair(address(pair)).getLendFactor(false), 20_000, "factory passthrough updated the token1 side"
        );
    }

    /// @notice `setLendFactor` runs the accrual preamble first: the factor is a budget
    /// (`lendFactorBps·pricingReserve/BPS`) the rate denominator counts the lent total up to. With no lent total
    /// past either budget the knob leaves the rate unchanged, so the pending window settles to EXACTLY its preview.
    /// (A cut under the lent total: `UniPoolPairLendBorrowCap.t.sol`.)
    function test_setLendFactor_accruesAndKeepsTheRateWhileTheLentFitsTheBudget() public {
        _borrowToken0Margin(15_000e18, 6);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint256 rateBefore = IUniPoolPair(address(pair)).calcVariableInterestRate0();
        uint256 mPreview = IUniPoolPair(address(pair)).previewInterestMultiplier0(vm.getBlockTimestamp());
        assertGt(mPreview, IUniPoolPair(address(pair)).getInterestMultiplier0(), "a 1-day window is pending");

        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setLendFactor(50_000, tokens);

        assertEq(IUniPoolPair(address(pair)).getLendFactor(true), 50_000, "the knob applied");
        assertEq(IUniPoolPair(address(pair)).getLastUpdateTimestamp(), vm.getBlockTimestamp(), "the preamble settled");
        assertEq(IUniPoolPair(address(pair)).getInterestMultiplier0(), mPreview, "settled to EXACTLY the preview");
        assertEq(
            IUniPoolPair(address(pair)).calcVariableInterestRate0(),
            rateBefore,
            "no lent total past the budget: the rate is unchanged"
        );
        assertEq(
            IUniPoolPair(address(pair)).getSideCap(true),
            _expectedSideCap0(),
            "the side cap is unchanged while the lent fits the budget"
        );
    }

    /* ───────────────────── (A4) the tB > pR regression battery (the hard
    precondition) ───────────────────── */

    /// @notice BORROW-TO-SPILL through escrow capacity, then the subtraction battery: the availability
    /// views report the two-bucket attributed spill against the ORDER escrow, BOTH swap directions live (the
    /// pro-rata attribution frees the reserve slice the escrow-funded debt does not claim), and a fill-backed collect
    /// still pays 100% REAL (fills are senior-most in `fillPayoutBase`, so the spill is borne by the junior escrow,
    /// never by fill
    /// claims — the fill-payout backing identity).
    function test_spillBattery_viewsSwapsCollectLive() public {
        (, uint256 fillId, uint256 reservedFill) = _spillSetup();
        Ledger memory l0 = pair.ledger0();

        // (1) two-bucket attribution: the ORDER escrow (f_o == 100% here) carries its pro-rata debt slice.
        assertEq(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            _expectedAvailOrder0(),
            "availOrderEscrow == orderBalance - the two-bucket attributed spill"
        );
        assertLt(
            IUniPoolPair(address(pair)).getAvailableOrderEscrow(true),
            uint256(l0.orderBalance) - (uint256(l0.totalBorrowed) - l0.pricingReserve),
            "the pro-rata attribution binds STRICTLY below the reserve-first overflow"
        );
        assertEq(
            IUniPoolPair(address(pair)).getAvailableCollateralEscrow(false),
            pair.ledger1().collateralBalance,
            "collateral (f_c == 0) never attributed, even at spill"
        );

        // (3) the HEALTHY direction (token1-out; its own reserve is unspilled) swaps fine — small enough that the
        // token0 inflow does not un-spill the side (the battery stays in-state).
        assertGt(_swap(1000e18, false), 0, "healthy-direction swap lives at spill");
        l0 = pair.ledger0();
        assertGt(l0.totalBorrowed, l0.pricingReserve, "still spilled after the small healthy swap");

        // (4) the SPILLED direction ALSO lives: the freed pro-rata reserve prices the curve leg
        // ({UniPoolPairAvailability._freeReserve}): no panic on `pricingReserve - totalBorrowed`, no typed revert.
        assertGt(_swap(1000e18, true), 0, "spilled-direction swap lives on the freed pro-rata reserve");
        l0 = pair.ledger0();
        assertGt(l0.totalBorrowed, l0.pricingReserve, "still spilled after the freed-reserve swap");

        // (5) FILL BACKING AT SPILL: maker2's fill-backed token0 output collects 100% REAL — the taker's payment
        // arrived at fill and was never borrowable; the waterfall base attributes the spill to the order escrow
        // instead.
        uint256 balBefore = token0.balanceOf(maker2);
        vm.prank(maker2);
        (uint256 collected, uint256 claimed) = pair.collectOrder(fillId, address(0));
        assertEq(claimed, 0, "fill-backed payout never deferred, even at tB > pR");
        assertEq(collected, reservedFill, "collected the FULL reserved slice, to the wei");
        assertEq(token0.balanceOf(maker2) - balBefore, collected, "paid real");

        // (6) repay lives (never utilization-gated) and shrinks the spill.
        uint256 tbBefore = pair.ledger0().totalBorrowed;
        _repayToken0(spillLoans[spillLoans.length - 1]);
        assertLt(pair.ledger0().totalBorrowed, tbBefore, "repay reduced the debt at spill");
    }

    /// @notice ESCROW CANNOT LEAVE WHILE THE DEBT STAYS (the two-bucket lend/borrow gate): cancelling the
    /// capacity-bearing lent order at spill blocks TWICE — physically first ({UniPoolPairInsufficientLiquidity},
    /// block-and-retry, healed by an unattributed inflow), then by the capacity gate
    /// ({UniPoolPairLentCapacityExceeded}: the exit
    /// would strand `totalBorrowed + frontedYield` above the post-debit sideCap), sized exactly by
    /// `getLentExitCapacity`. Repayments heal the headroom (block-and-retry), the retried cancel
    /// then goes FULL real and prunes, and utilization NEVER crosses 100% through a voluntary exit: the rate
    /// reprices on the shrunk reserve-only denominator, accrual + liquidation + updateState live, and the remaining
    /// repayments unwind the side 1:1. (Involuntary >100% mechanics live in UniPoolPairCollatRealOrClaim.t.sol.)
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_overUtilizationBattery_ratesGatesResolve() public {
        (uint256 orderId,,) = _spillSetup();
        Ledger memory pre = pair.ledger0();
        uint256 avail = IUniPoolPair(address(pair)).getAvailableOrderEscrow(true);
        assertEq(avail, _expectedAvailOrder0(), "avail == orderBalance - the two-bucket attributed spill");

        // cancel the 600k order while its lent escrow is borrowed out (spill > 0): the exit REVERTS — no partial pay,
        // no re-anchor, no claim. The maker must wait for liquidity (cooldown long past, L == RAY: no interest warp).
        uint256 makerBal = token0.balanceOf(maker);
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        pair.cancelOrder(orderId, 0, true, address(0));
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "order survives the blocked cancel");

        // an UNATTRIBUTED inflow (donation) re-supplies the physical token0 — but PHYSICAL is no longer the binding
        // constraint: the two-bucket capacity gate still blocks the retry, because the whole order leaving would strand
        // the debt above the post-debit sideCap. The sizer agrees the full principal cannot exit.
        token0.mint(address(this), 700_000e18);
        token0.transfer(address(pair), 700_000e18);
        assertLt(
            IUniPoolPair(address(pair)).getLentExitCapacity(true),
            uint256(pre.orderBalance),
            "sizer: the full lent principal cannot exit at spill"
        );
        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        pair.cancelOrder(orderId, 0, true, address(0));
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "order survives the capacity-gated cancel");

        // HEAL VIA REPAYMENTS (repay is never gated): LIFO-unwind loans until the sizer admits the FULL exit — the
        // block-and-retry loop the gate's error message prescribes.
        while (IUniPoolPair(address(pair)).getLentExitCapacity(true) < uint256(pre.orderBalance)) {
            _repayToken0(spillLoans[spillLoans.length - 1]);
            spillLoans.pop();
        }
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(cancelled, pre.orderBalance, "the whole order cancels full real once repayments free the headroom");
        assertEq(token0.balanceOf(maker) - makerBal, cancelled, "paid real");
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order pruned (full cancel)");
        assertEq(pair.ledger0().orderBalance, 0, "custody fully unwound");

        // (1) THE GATE HELD: the voluntary exit could not push utilization past 100% — the exact state the
        // pre-two-bucket-gate battery documented is unreachable, and the rate reprices on the shrunk reserve-only
        // denominator.
        Ledger memory l0 = pair.ledger0();
        assertLe(
            uint256(l0.totalBorrowed) + l0.frontedYield,
            IUniPoolPair(address(pair)).getSideCap(true),
            "capacity invariant holds through the voluntary exit"
        );
        assertEq(
            IUniPoolPair(address(pair)).calcVariableInterestRate0(),
            State._calcInterestRate(uint128(l0.totalBorrowed), _expectedSideCap0(), _params0()),
            "rate == calcInterestRate(tB, sideCap) on the reserve-only denominator"
        );
        _assertMultiplierOnTheFlooredCap();

        // (2) accrual, liquidation and updateState all live after the gated exit lifecycle.
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        assertGt(IUniPoolPair(address(pair)).getInterestMultiplier0(), RAY, "interest accrues after the exit");
        pair.liquidate();

        // (3) RESOLUTION VIA REPAYMENTS: unwind every remaining loan — the side resolves 1:1 with no claim machinery.
        for (uint256 j = spillLoans.length; j > 0; j--) {
            LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(spillLoans[j - 1]);
            if (loan.owner == address(0)) continue; // liquidated in (2) — also freed liquidity
            _repayToken0(spillLoans[j - 1]);
        }
        assertEq(pair.ledger0().totalBorrowed, 0, "repayments resolved the side 1:1");
    }

    /* ───────────── (A5) the burn gate's escrow-extended region, both boundary sides
    ───────────── */

    /// @dev The token0 side's largest burn principal that keeps it within its two-bucket cap (the post-burn
    /// {UniPoolPairAvailability._withinSideCap} check inverted: `reserve − (debt − lendable)·BPS/limit` (UP),
    /// saturating at 0), recomputed from public getters so the assertions can't be circular.
    function _burnHeadroom0() internal view returns (uint256 headroom_) {
        Ledger memory l = pair.ledger0();
        uint256 lendable = (uint256(l.lentOrderTotal) + l.lentCollatTotal + l.supplyBalance)
            * IUniPoolPair(address(pair)).getLendBorrowBps() / BPS;
        uint256 debt = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 rad = debt > lendable ? debt - lendable : 0;
        uint256 limit = IUniPoolPair(address(pair)).getBorrowLimitBps();
        uint256 required = (rad * BPS + limit - 1) / limit; // UP, mirrors fullMulDivUp
        headroom_ = uint256(l.pricingReserve) > required ? uint256(l.pricingReserve) - required : 0;
    }

    /// @dev The token0 principal a burn of `lpAmount` would take off the pricing reserve (the gated quantity).
    function _burnPrincipal0(uint256 lpAmount) internal view returns (uint256 principal_) {
        (,, uint24 burnFee) = IUniPoolPair(address(pair)).getFeesPips();
        principal_ = uint256(pair.ledger0().pricingReserve) * (lpAmount * (PIPS - burnFee))
            / (lpOf(address(pair)).totalSupply() * PIPS);
    }

    /// @notice The burn keeps utilization <= 100% on the post-burn ledger. In the ESCROW-EXTENDED region
    /// (`totalBorrowed ∈ (reserveCap, sideCap]`) — which the capacity fold made ROUTINE — the lent escrow's
    /// capacity carries part of the debt, so a burn whose principal fits the remaining headroom SUCCEEDS (a gate
    /// comparing the FULL debt to the reserve cap would brick EVERY burn until repayments), while a burn whose
    /// principal exceeds that headroom still reverts TYPED — both sides of the boundary, in the same spilled state.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burnGateEscrowExtendedRegionBothSides() public {
        _spillSetup();
        Ledger memory l0 = pair.ledger0();
        // the fixture IS the escrow-extended region: past the reserve cap (a reserve-only gate would revert everything
        // here — its headroom `pR − tB·BPS/limit` saturates at 0 since tB > pR > reserveCap), within the sideCap.
        assertGt(
            uint256(l0.totalBorrowed),
            uint256(l0.pricingReserve) * IUniPoolPair(address(pair)).getBorrowLimitBps() / BPS,
            "region: totalBorrowed beyond the reserve-only cap"
        );
        uint256 headroom = _burnHeadroom0();
        assertGt(headroom, 0, "region: the lent escrow's capacity leaves reserve headroom for LP exits");

        // (1) WITHIN the boundary: a 1% burn's token0 principal fits the headroom ⇒ the burn SUCCEEDS at spill.
        uint256 lpSmall = lpOf(address(pair)).totalSupply() / 100;
        assertLe(_burnPrincipal0(lpSmall), headroom, "geometry: the small burn's principal is inside the headroom");
        vm.startPrank(lp);
        (uint128 out0, uint128 out1) = pair.burn(lpSmall, lp);
        vm.stopPrank();
        assertGt(out0, 0, "burn LIVE in the escrow-extended region");
        assertGt(out1, 0, "both sides paid");
        Ledger memory post = pair.ledger0();
        assertGt(
            uint256(post.totalBorrowed),
            uint256(post.pricingReserve) * IUniPoolPair(address(pair)).getBorrowLimitBps() / BPS,
            "still in the escrow-extended region after the burn (the boundary test below is in-state)"
        );

        // (2) BEYOND the boundary: a burn whose principal exceeds the (post-burn-1) headroom reverts TYPED — it would
        // push the side past its cap.
        uint256 lpBig = lpOf(address(pair)).totalSupply() * 40 / 100;
        assertGt(_burnPrincipal0(lpBig), _burnHeadroom0(), "geometry: the big burn's principal exceeds the headroom");
        vm.startPrank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(lpBig, lp);
        vm.stopPrank();
    }

    /// @notice The burn interest-leg front is admitted against the POST-shrink reserve. In
    /// the escrow-extended spill region the lent escrow's capacity covers the whole debt (`escrowLendable >=
    /// totalBorrowed`), so the side-cap check passes ANY principal — exactly where fronting the interest against the
    /// PRE-burn reserve and then draining that same reserve with the principal leg would break the fill-payout backing
    /// and leave `frontedYield > pricingReserve`. The front is admitted post-shrink, so a deep burn here either keeps
    /// the backing whole or reverts block-and-retry — never double-spends the reserve.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burnFrontDoesNotDoubleSpendReserveInSpillRegion() public {
        _crankLimits();
        _place(maker, true, 400_000e18, _spotTick() - 2); // LENT order — the escrow capacity
        _borrowToken0Margin(100_000e18, 6); // small loan: tb=100k <= lentOrderTotal=400k, the escrow covers it
        vm.warp(vm.getBlockTimestamp() + 365 days); // accrue a real token0 interest wedge the front would have to
        // advance
        pair.updateState();
        Ledger memory l0 = pair.ledger0();
        assertGt((uint256(l0.reserveShares) * l0.supplyIndex) / RAY, l0.pricingReserve, "interest wedge present");
        assertGe(
            uint256(l0.lentOrderTotal) + l0.lentCollatTotal,
            uint256(l0.totalBorrowed) + l0.frontedYield,
            "escrow-attributed debt: the capacity gate passes any burn principal"
        );

        // a NEAR-TOTAL burn shrinks the reserve down toward `totalBorrowed`, so the post-shrink reserve cannot advance
        // the interest leg — fronting it against the ROOMY pre-burn reserve and then draining that reserve with the
        // 95% principal leg would leave the backing short by the fronted amount. The burn reverts block-and-retry
        // instead.
        uint256 lpAmount = lpOf(address(pair)).totalSupply() * 95 / 100;
        vm.startPrank(lp);
        try pair.burn(lpAmount, lp) {
            // if it went through, the post-shrink front was genuinely covered ⇒ the fill-payout backing + the
            // fronting
            // invariant hold on BOTH sides. (A regressed pre-shrink front would SUCCEED here with the backing short —
            // caught by these asserts.)
            _assertFrontWithinReserve(true);
            _assertFrontWithinReserve(false);
        } catch (bytes memory reason) {
            // block-and-retry: the post-shrink reserve cannot advance the interest, so the whole burn reverts and the
            // LP keeps its shares. Nothing is drained.
            assertNotEq(
                bytes4(reason),
                IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector,
                "the loan is an earlier transaction's"
            );
        }
        vm.stopPrank();
    }

    /// @dev The fronting storage invariant + a conservative fill-payout-backing lower bound on one side after a
    /// spill-region burn.
    function _assertFrontWithinReserve(bool isToken0) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 bal = (isToken0 ? token0 : token1).balanceOf(address(pair));
        assertLe(uint256(l.frontedYield), l.pricingReserve, "frontedYield <= pricingReserve (storage invariant)");
        uint256 gross = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 nettedReserve = uint256(l.pricingReserve) > gross ? uint256(l.pricingReserve) - gross : 0;
        uint256 escrowSpill = gross > l.pricingReserve ? gross - l.pricingReserve : 0;
        uint256 escrowSum = uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance;
        uint256 escrowNetted = escrowSum > escrowSpill ? escrowSum - escrowSpill : 0;
        assertGe(bal, nettedReserve + escrowNetted + l.fillClaimsOwed, "senior escrow stays backed after the burn");
    }
}
