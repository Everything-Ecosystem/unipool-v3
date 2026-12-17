// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, LoanId, LoanInfo, LoanParams, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import {
    Ledger,
    UniPoolPairClaimHarness,
    deployUniPoolPairClaimHarness
} from "../harness/UniPoolPairClaimHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for UniPoolPairClaimHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for UniPoolPairClaimHarness;

/// @dev Minimal 18-decimal ERC20 (precision == 1 for the curve). Mirrors the other integration harnesses' mock.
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

/// @title End-to-end proof of the V3 cancel + burn-front settlement paths under the capacity-fold model.
/// @notice Drives real `placeOrder` / `borrow` (to create utilization) / `cancelOrder` / `repay` / `burn` against a
/// deployed pair and asserts, on the live ledgers read out of storage, the LOCKED settlement model: a cancel under
/// mere utilization is availability-gated (full/partial/zero, always REAL — the reserve-first waterfall attributes
/// borrows to the pricing reserve, so mere utilization never defers it) and a burn pays principal + the FULL interest
/// leg, fronting from the LP reserve (`frontedYield`) what the side's realized surplus cannot cover or reverting
/// block-and-retry. Nothing is ever deferred. Scenarios:
///  (a) place → borrow the input side → cancel → the FULL resting escrow paid real, NO claim (the cancel-liveness
/// rule); (b) borrow the WHOLE input's size → cancel still pays full real (reserve-first attribution);
///  (e) burn with accrued-but-illiquid interest fronts the forgone interest for the burning LP (early exiters paid);
///  (f)/(f') skim reserves the full reserve claim (does not drain realized LP interest) yet still recovers a genuine
///      donation.
///
/// DETERMINISM: the cancel scenarios (a)/(b) borrow and cancel in the same block (elapsed 0 ⇒ no interest, exact
/// integer math). The burn scenario (e) deliberately warps a year WITH a loan open to accrue the
/// unrealized-interest wedge the front needs.
contract UniPoolPairClaimsTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;
    uint256 constant BPS = 1e4;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairClaimHarness internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        // beacon points at the claim harness (adds view getters only; layout unchanged → deploy-compatible)
        UniPoolPairClaimHarness pairImpl = deployUniPoolPairClaimHarness();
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

        // the pair self-custodies collateral and order input — no vault to deploy or wire.
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        // balanced 2:1 genesis (token1 worth ~2 token0)
        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairClaimHarness(address(p));
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    /// @dev Place a token0-input limit order of `inputAmount` at `tick`, funding + approving the maker first. token0
    /// input rests on the token0 grid (sells token0), so its physical tokens land in `token0.orderBalance`; a LENT
    /// order additionally books its value in `token0.totalSupplyShares` (a non-lent one is pure custody, no yield
    /// leg); borrowing token0 later makes the pair physically short that side.
    function _placeToken0Order(address who, uint128 inputAmount, int24 tick, bool lent)
        internal
        returns (uint256 orderId)
    {
        token0.mint(who, inputAmount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, inputAmount, lent, address(0));
        vm.stopPrank();
    }

    /// @dev Open a token0 loan collateralised by token1: borrows `borrowAmount` of token0 (sends it OUT of the pair →
    /// utilizes the token0 side) against token1 collateral. Mirrors the two-ledger harness's borrow flow (price→tick
    /// conversion so the loan validates). MUST be called with no interest-bearing warp pending (see the contract-level
    /// determinism note). Returns the loan id + user index.
    function _borrowToken0(uint128 borrowAmount) internal returns (LoanId loanId) {
        pair.updateState(); // make the multipliers/price current before reading them

        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true); // token1 supply index = yield acc
        // for token0 loans
        uint256 price = (r1 * WAD) / r0; // token1 per token0
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 6;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        // fund + approve the borrower for token1 collateral (the pair pulls it directly via transferFrom).
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Fully repay a token0 loan (principal + any interest), pre-funding the borrower. Frees token0 back into the
    /// pair (the freed liquidity is what a claim redeems against).
    function _repayToken0(LoanId loanId) internal {
        _repayToken0Amount(loanId, IUniPoolPair(address(pair)).getLoan(loanId).amount);
    }

    /// @dev Repay `amount` of a token0 loan (partial when below the loan's principal), pre-funding the borrower.
    function _repayToken0Amount(LoanId loanId, uint128 amount) internal {
        LoanInfo memory loan = IUniPoolPair(address(pair)).getLoan(loanId);
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 slice = FixedPointMathLib.fullMulDiv(loan.scaledDebt, amount, loan.amount);
        uint256 amountToRepay = Repay._calcAmountToRepay(slice, m0);
        token0.mint(borrower, amountToRepay + 1e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    /// @dev Place `inputAmount` token0 order, then borrow `borrowAmount` token0 to utilize the side. Returns the order
    /// id + the loan handle. After this the pair is physically short token0 by `borrowAmount` and the order is
    /// immediately cancellable at elapsed 0.
    function _placeThenUtilize(uint128 inputAmount, uint128 borrowAmount, int24 tick)
        internal
        returns (uint256 orderId, LoanId loanId)
    {
        orderId = _placeToken0Order(maker, inputAmount, tick, true);
        loanId = _borrowToken0(borrowAmount);
    }

    /* ─────────────────────── (a) cancel under utilization → FULL REAL,
    no claim ─────────────────────── */

    /// @notice (a) a cancel under MERE utilization (`totalBorrowed <= pricingReserve`) pays the FULL
    /// resting escrow REAL — the reserve-first waterfall attributes the 3000 debt to the (huge) pricing reserve, so
    /// the order escrow is fully available. An earlier settlement model paid only `input − borrowed` here (the strict
    /// base treated the maker's own escrow as lent) and deferred the rest; that defer path is REPLACED. The reserve's
    /// missing 3000 stays attributed to the debt — repayments are its faucet — and the physical identity floor
    /// `balanceOf >= zeroFloorSub(pricingReserve, totalBorrowed) + ...` holds with a zero margin after the payout
    /// (the maker took only what was theirs).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelUnderUtilizationPaysFullRealR2() public {
        int24 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inputAmount = 5000e18;
        uint128 borrowAmount = 3000e18;

        (uint256 orderId,) = _placeThenUtilize(inputAmount, borrowAmount, tick);

        uint256 makerBalBefore = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));

        // (a1) the FULL resting escrow paid real (elapsed 0 ⇒ exact integer math) and reported by the return value.
        assertEq(cancelled, inputAmount, "cancelOrder returns the full cancelled amount");
        assertEq(token0.balanceOf(maker) - makerBalBefore, inputAmount, "full resting escrow paid real");

        // (a2) the order is fully gone (full cancel prunes).
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order storage cleared");

        // (a3) the physical identity floor holds with margin 0: the balance is exactly the netted reserve.
        assertEq(
            token0.balanceOf(address(pair)),
            uint256(pair.ledger0().pricingReserve) - borrowAmount,
            "balance == pricingReserve - totalBorrowed (the escrow left; the debt stays the reserve's)"
        );
    }

    /* ─────────────── (b) cancel with the WHOLE input's size borrowed → still full real
    ─────────────── */

    /// @notice (b) Even when the borrow equals the whole order input (the earlier "fully utilized ⇒ full defer"
    /// state), the cancel pays the FULL input real: the debt is the RESERVE's under the waterfall (5000 ≪ the 2M
    /// reserve), so the maker's escrow was never attributed to it. Nothing is ever deferred.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_cancelFullyUtilizedInputStillPaysRealR2() public {
        int24 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inputAmount = 5000e18;
        uint128 borrowAmount = 5000e18; // borrow exactly the input's size

        (uint256 orderId,) = _placeThenUtilize(inputAmount, borrowAmount, tick);

        uint256 makerBalAfterPlace = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));

        assertEq(cancelled, inputAmount, "full input cancelled real (reserve-first attribution)");
        assertEq(token0.balanceOf(maker) - makerBalAfterPlace, inputAmount, "maker paid 1:1, immediately");
    }

    /* ───────────────── (f) the LP redeems the full realized interest via burn
    ───────────────── */

    /// @notice (f) The rightful owner recovers realized LP interest: after a repay realizes the accrued-interest wedge
    /// (reserveShares*L/RAY - pricingReserve) as physical surplus, the LP's `burn` pays out the FULL reserve CLAIM
    /// reserveShares*L/RAY, not the bare `pricingReserve`. Here: borrow -> warp a year -> repay (realizes interest, LP
    /// has NOT burned) -> the LP burns its whole position and receives back at least the realized reserve claim.
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lpRedeemsFullRealizedInterestViaBurn() public {
        LoanId loanId = _borrowToken0(10_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        _repayToken0(loanId);

        Ledger memory l0 = pair.ledger0();
        uint256 reserveClaim = (uint256(l0.reserveShares) * l0.supplyIndex) / RAY;
        assertGt(reserveClaim - l0.pricingReserve, 0, "precondition: LP has a realized interest wedge");
        assertEq(l0.totalBorrowed, 0, "precondition: nothing lent out (surplus is fully physical)");

        // the genesis LP burns its entire position; it must recover at least the realized reserve claim (interest
        // wedge included), leaving behind only the genesis lock's proportional share.
        uint256 lockedShare =
            (reserveClaim * IUniPoolPair(address(pair)).getLockedLiquidity()) / lpOf(address(pair)).totalSupply();
        uint256 lpBurn = lpOf(address(pair)).balanceOf(lp);
        uint256 lpBefore = token0.balanceOf(lp);
        this._extBurn(lpBurn);
        uint256 redeemed = token0.balanceOf(lp) - lpBefore;

        assertGe(
            redeemed,
            reserveClaim - lockedShare - 16,
            "LP redeems the full realized reserve claim (interest wedge included) via burn"
        );
    }

    /* ───────────────────────────── (e) burn with
    accrued-but-illiquid interest fronts the forgone interest
    ───────────────────────────── */

    /// @notice (e) When a burning LP's accrued interest leg exceeds the side's realized free surplus (the borrowed
    /// side is utilized, so the interest is unrealized), the burn still pays it IN FULL: the interest the surplus
    /// cannot cover is FRONTED from the LP reserve (`frontedYield`) — the early exiter takes the advance on the
    /// remaining LPs and is no longer silently shortchanged. We open a token0 loan, warp a year so interest accrues
    /// into the index but stays unrealized (no repay), then burn a small LP slice and assert the token0 side's
    /// `frontedYield` grew (the shortfall class is retired — nothing is deferred).
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burnFrontsForgoneInterest() public {
        // open a token0 loan and accrue a year of interest (unrealized: never repaid, so the borrowed side is short).
        _borrowToken0(12_000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();

        // the borrowed side (token0) must carry a real, unrealized interest wedge for the forgone leg to exist.
        Ledger memory l0 = pair.ledger0();
        assertGt((uint256(l0.reserveShares) * l0.supplyIndex) / RAY, l0.pricingReserve, "token0 interest wedge present");

        int128 frontedBefore = IUniPoolPair(address(pair)).getFrontedYield(true);

        // burn a small slice of the genesis LP position (lp holds the genesis LP tokens).
        uint256 lpBurn = lpOf(address(pair)).totalSupply() / 20; // 5% of supply
        assertGt(lpBurn, 0, "burn slice non-zero");
        this._extBurn(lpBurn);

        // the forgone (unrealized) interest on the utilized token0 side was fronted from the LP reserve.
        assertGt(
            IUniPoolPair(address(pair)).getFrontedYield(true), frontedBefore, "burn fronted the forgone token0 interest"
        );
    }

    /// @dev Burn `lpBurn` of `lp`'s LP tokens as `lp`. External so the state effects are
    /// isolated; the front recording happens inside `burn` (before the payout transfer, CEI).
    function _extBurn(uint256 lpBurn) external {
        require(msg.sender == address(this), "only self");
        vm.startPrank(lp);
        pair.burn(lpBurn, lp);
        vm.stopPrank();
    }
}
