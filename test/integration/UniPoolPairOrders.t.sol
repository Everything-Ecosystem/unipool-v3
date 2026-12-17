// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { ExecBucket, Order, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import {
    Ledger,
    UniPoolPairOrderHarness,
    deployUniPoolPairOrderHarness
} from "../harness/UniPoolPairOrderHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairOrderHarness;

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

/// @title End-to-end proof of the V3 limit-order PLACE + CANCEL lifecycle (P10 stage 2a).
/// @notice Drives real `placeOrder` / `cancelOrder` against a deployed pair (no fork, no vault) and asserts, on the
/// live ledgers read out of storage:
///  - PLACE pulls the input, books it into the supply pool as SHARES (`totalSupplyShares`) + physical `orderBalance`,
///    and — the load-bearing correctness point — leaves `reserveShares` untouched (maker capital is NOT
/// LP-redeemable);
///  - the {Order}, the {ExecBucket} (`orderNormShares`/`count`/`remainingFactor`), and the exec version are recorded;
///  - CANCEL returns the full input 1:1 (at genesis `L == RAY`), clears the bucket + bitmap, and
///    shrinks the ledger back — with the solvency wedge holding throughout;
///  - two orders sharing a tick fill/cancel pro-rata: cancelling one leaves the other's resting intact.
contract UniPoolPairOrdersTest is Test {
    uint256 constant WAD = 1e18;
    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal maker2 = address(0x3A22);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairOrderHarness internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        // beacon points at the order ledger harness (adds view getters only; layout unchanged → deploy-compatible)
        UniPoolPairOrderHarness pairImpl = deployUniPoolPairOrderHarness();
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
        pair = UniPoolPairOrderHarness(address(p));
    }

    /* ───────────────────────────── helpers
    ───────────────────────────── */

    /// @dev The solvency wedge for one side: `reserveShares · L / RAY >= pricingReserve`. Orders touch neither
    /// `reserveShares` nor `pricingReserve`, so placing/cancelling an order must leave this holding outright (a small
    /// dust budget absorbs the share-credit floors, identical to the two-ledger harness).
    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 32, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    /// @dev Place a token0-input limit order of `inputAmount` at `tick`, funding + approving the maker first. Returns
    /// the order id. token0 input rests on the token0 grid (sells token0): under the anti-crossed gate it must rest
    /// STRICTLY BELOW the raw spot (B < spot) and fills when the spot FALLS onto it (the pinned direction model).
    function _placeToken0Order(address who, uint128 inputAmount, int16 tick) internal returns (uint256 orderId) {
        token0.mint(who, inputAmount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, inputAmount, true, address(0));
        vm.stopPrank();
    }

    /* ───────────────────────────── (1) place
    ───────────────────────────── */

    /// @notice (1) Placing a buy/sell limit order: the input is pulled into the pair, its VALUE joins the supply pool
    /// as shares (`totalSupplyShares` grows) and its physical tokens are self-custodied (`orderBalance` grows), while
    /// `reserveShares` is UNTOUCHED (the maker's capital is not LP-redeemable). The {Order}, {ExecBucket} and exec
    /// bitmap/version are recorded, and the wedge holds.
    function test_placeOrder() public {
        _assertWedgeBoth();

        int16 tick = 60; // B(60) ~1.82 < spot ~2: placement must be on the RESTING side (anti-crossed gate)
        uint128 inputAmount = 5000e18;

        Ledger memory before = pair.ledger0();
        // at genesis L == RAY, so shares == underlying 1:1
        assertEq(before.supplyIndex, RAY, "genesis supplyIndex == RAY");

        // fund + approve the maker, then snapshot balances AFTER funding so the "pulled from maker" delta is meaningful
        // (the shared helper mints-then-places atomically, which would leave a zero pre/post delta).
        token0.mint(maker, inputAmount);
        vm.prank(maker);
        token0.approve(address(pair), type(uint256).max);
        uint256 makerBalBefore = token0.balanceOf(maker);
        uint256 pairBalBefore = token0.balanceOf(address(pair));
        uint256 nextIdBefore = IUniPoolPair(address(pair)).getNextOrderId();

        vm.prank(maker);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, inputAmount, true, address(0));

        // (a) the input was pulled from the maker into the pair
        assertEq(makerBalBefore - token0.balanceOf(maker), inputAmount, "input pulled from maker");
        assertEq(token0.balanceOf(address(pair)) - pairBalBefore, inputAmount, "input landed in the pair");

        // (b) BINARY LEND BOOKING: the order opted IN (`wantsLent`) and the shared budget admitted it, so its WHOLE
        //     input joins the supply pool as yield shares (100%) and the dead leg is empty. `orderBalance` carries the
        //     FULL deposit; reserveShares is UNTOUCHED (the correctness point: maker capital is not folded into the LP
        //     reserve). At L == RAY shares == input 1:1.
        uint256 yieldLeg = inputAmount; // LENT ⇒ the whole input is the yield leg
        Ledger memory afterL = pair.ledger0();
        assertEq(afterL.reserveShares, before.reserveShares, "reserveShares UNTOUCHED by placing an order");
        assertEq(
            afterL.totalSupplyShares - before.totalSupplyShares,
            yieldLeg,
            "totalSupplyShares grew by the whole input (lent, L==RAY)"
        );
        assertEq(afterL.orderBalance - before.orderBalance, inputAmount, "orderBalance grew by the FULL input");
        // the other side is entirely unaffected
        Ledger memory other = pair.ledger1();
        assertEq(other.orderBalance, 0, "token1 side untouched by a token0 order");

        // (c) the Order was recorded with the YIELD-LEG shares, the frozen split, entryFactor RAY (fresh bucket)
        assertEq(orderId, nextIdBefore, "order id is the one the view announced");
        Order memory o = IUniPoolPair(address(pair)).getOrder(orderId);
        assertEq(o.owner, maker, "order owner");
        assertEq(o.tick, tick, "order tick");
        assertTrue(o.inputIsToken0, "order inputIsToken0");
        assertEq(o.inputShares, yieldLeg, "order inputShares == the whole input (lent, L==RAY)");
        assertTrue(o.isLent, "the binary lend flag (BPS) is FROZEN into the order");
        assertEq(o.entryFactor, RAY, "fresh-bucket entryFactor == RAY");
        assertEq(
            o.bucketVersion,
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true),
            "order bucketVersion == current exec version"
        );

        // (d) the ExecBucket norms BOTH legs + count, opened at the full factor: yield shares in `orderNormShares`,
        //     dead principal in `orderFixedNorm`, and the yield leg's principal sibling — the wall's total depth is
        //     dead + yieldValue == the full input at L==RAY.
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(b.count, 1, "bucket count");
        assertEq(b.remainingFactor, RAY, "fresh bucket remainingFactor == RAY");
        assertEq(b.orderNormShares, ExecMath._normalize(yieldLeg, RAY), "bucket orderNormShares (yield leg)");
        assertEq(
            b.orderFixedNorm,
            ExecMath._normalize(inputAmount - yieldLeg, RAY),
            "bucket orderFixedNorm (dead leg principal)"
        );
        assertEq(
            b.orderYieldPrincipalNorm,
            ExecMath._normalize(yieldLeg, RAY),
            "bucket orderYieldPrincipalNorm (yield-leg principal sibling)"
        );
        // yield-leg resting (shares) + dead-leg resting (principal) == the full input at a fresh full factor
        assertEq(
            ExecMath._bucketResting(b.orderNormShares, b.remainingFactor)
                + ExecMath._bucketResting(b.orderFixedNorm, b.remainingFactor),
            inputAmount,
            "two-leg wall depth == full input (L==RAY)"
        );

        _assertWedgeBoth();
    }

    function test_getNextOrderId_isTheIdTheNextOrderReceives() public {
        uint256 announced = IUniPoolPair(address(pair)).getNextOrderId();
        uint256 firstId = _placeToken0Order(maker, 5000e18, 60);
        assertEq(firstId, announced, "fresh pair: the first order takes the announced id");

        announced = IUniPoolPair(address(pair)).getNextOrderId();
        uint256 secondId = _placeToken0Order(maker2, 5000e18, 40);
        assertEq(secondId, announced, "after one order: the next order takes the announced id");
        assertEq(IUniPoolPair(address(pair)).getNextOrderId(), secondId + 1, "the view moves past the assigned id");
    }

    /* ───────────────────────────── (2) cancel
    ───────────────────────────── */

    /// @notice (2) Placing then cancelling returns the FULL input 1:1 (genesis L == RAY), clears
    /// the bucket + exec bitmap, decrements the supply/order ledger back to the pre-place state, and the wedge holds.
    function test_cancelOrder() public {
        int16 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inputAmount = 5000e18;

        Ledger memory pre = pair.ledger0();
        uint256 makerBalPre = token0.balanceOf(maker);

        uint256 orderId = _placeToken0Order(maker, inputAmount, tick);
        // after place, the maker spent the input
        assertEq(token0.balanceOf(maker), makerBalPre, "maker balance zeroed by the place (minted exactly inputAmount)");

        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));

        // (a) the full input was returned 1:1 (no fill happened, L == RAY)
        assertEq(token0.balanceOf(maker) - makerBalPre, inputAmount, "full input returned to maker on cancel");

        // (b) the bucket + exec bitmap were cleared (count back to 0, resting 0, version unchanged since no fill)
        ExecBucket memory b = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(b.count, 0, "bucket count cleared");
        assertEq(b.orderNormShares, 0, "bucket orderNormShares cleared");
        assertEq(b.remainingFactor, 0, "bucket factor reset on empty");
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersion(tick, true),
            0,
            "exec version unchanged (cancel is not a fill)"
        );

        // (c) the supply/order ledger shrank back to the pre-place state (orderBalance and totalSupplyShares restored)
        Ledger memory post = pair.ledger0();
        assertEq(post.orderBalance, pre.orderBalance, "orderBalance restored to pre-place");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "totalSupplyShares restored to pre-place");
        assertEq(post.reserveShares, pre.reserveShares, "reserveShares never moved");

        // (d) the order was removed from storage
        assertEq(IUniPoolPair(address(pair)).getOrder(orderId).owner, address(0), "order storage cleared");

        // (e) the wedge still holds (order lifecycle never touched the reserve/curve)
        _assertWedgeBoth();
    }

    function test_getOrder_readsEachRecordAndClearsOnlyTheCancelledOne() public {
        uint256 firstId = _placeToken0Order(maker, 5000e18, 60);
        uint256 secondId = _placeToken0Order(maker, 7000e18, 55);
        assertEq(secondId, firstId + 1, "ids are consecutive");

        Order memory first = IUniPoolPair(address(pair)).getOrder(firstId);
        Order memory second = IUniPoolPair(address(pair)).getOrder(secondId);
        assertEq(first.owner, maker, "first order owner");
        assertEq(second.owner, maker, "second order owner");
        assertEq(first.inputAmount, 5000e18, "first order input");
        assertEq(second.inputAmount, 7000e18, "second order input");

        vm.prank(maker);
        pair.cancelOrder(firstId, 0, false, address(0));

        assertEq(IUniPoolPair(address(pair)).getOrder(firstId).owner, address(0), "the cancelled record is cleared");
        Order memory kept = IUniPoolPair(address(pair)).getOrder(secondId);
        assertEq(kept.owner, maker, "the other order keeps its owner");
        assertEq(kept.inputAmount, 7000e18, "the other order keeps its data");
    }

    function test_getSideLedger_reflectsEscrowsAndLentWeights() public {
        uint128 orderInput = 5000e18;
        uint128 supplyInput = 1000e18;
        _placeToken0Order(maker, orderInput, 60);
        token0.mint(owner, supplyInput);
        token0.approve(address(pair), supplyInput);
        pair.lendAssets(true, supplyInput, address(0));

        (
            uint128 orderBalance,
            uint128 collateralBalance,
            uint128 supplyBalance,
            uint128 lentOrderTotal,
            uint128 lentCollatTotal,
            uint256 fillClaimsOwed
        ) = IUniPoolPair(address(pair)).getSideLedger(true);
        Ledger memory raw = pair.ledger0();
        assertEq(orderBalance, raw.orderBalance, "orderBalance mirrors storage");
        assertEq(orderBalance, orderInput, "order escrow equals the resting input");
        assertEq(collateralBalance, raw.collateralBalance, "collateralBalance mirrors storage");
        assertEq(collateralBalance, 0, "no loans placed");
        assertEq(supplyBalance, supplyInput, "standalone supply escrow");
        assertEq(lentOrderTotal, orderInput, "lent order admitted in full at the default factor");
        assertEq(lentCollatTotal, 0, "no lent collateral");
        assertEq(fillClaimsOwed, 0, "no fills yet");

        (uint128 orderBalance1,, uint128 supplyBalance1, uint128 lentOrderTotal1,,) =
            IUniPoolPair(address(pair)).getSideLedger(false);
        assertEq(orderBalance1, 0, "token1 order escrow untouched");
        assertEq(supplyBalance1, 0, "token1 supply escrow untouched");
        assertEq(lentOrderTotal1, 0, "token1 lent weight untouched");
    }

    /* ───────────────────────────── (4) two orders same tick,
    pro-rata ───────────────────────────── */

    /// @notice (4) Two orders on the SAME tick+side share one bucket (and the shared `remainingFactor` / per-order
    /// `entryFactor` math). Cancelling one removes exactly its resting from the bucket and leaves the other order's
    /// resting fully intact — the bucket aggregate equals the surviving order's resting.
    function test_twoOrdersSameTickProRata() public {
        int16 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inA = 3000e18; // maker
        uint128 inB = 7000e18; // maker2

        uint256 idA = _placeToken0Order(maker, inA, tick);
        uint256 idB = _placeToken0Order(maker2, inB, tick);

        // both joined the same fresh bucket at RAY: count 2. BINARY lend: both orders opted IN and were admitted, so
        // the SHARES aggregate carries the WHOLE inputs (A + B at L==RAY) and the dead legs are empty. (Scoped so the
        // bucket/order reads free up before the cancels — legacy codegen.)
        {
            ExecBucket memory b0 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
            assertEq(b0.count, 2, "two orders in the bucket");
            assertEq(
                ExecMath._bucketResting(b0.orderNormShares, b0.remainingFactor),
                uint256(inA) + inB,
                "bucket YIELD-LEG resting == A + B (both lent, L==RAY)"
            );
            assertEq(
                ExecMath._bucketResting(b0.orderNormShares, b0.remainingFactor)
                    + ExecMath._bucketResting(b0.orderFixedNorm, b0.remainingFactor),
                inA + inB,
                "two-leg bucket depth == A + B"
            );
            Order memory oB = IUniPoolPair(address(pair)).getOrder(idB);
            assertEq(
                ExecMath._memberResting(oB.inputShares, oB.entryFactor, b0.scale - oB.entryScale, b0.remainingFactor),
                inB,
                "B's YIELD-LEG resting == inB (lent) before any cancel"
            );
        }

        // cancel A. maker2's order must be untouched.
        _cancelAndAssertReturn(maker, idA, inA, "A got its full input back");

        // the bucket now holds only B, and B's resting is intact (its entryFactor/remainingFactor were untouched by A's
        // cancel); the bucket aggregate reconciles with B's resting within the exec-math floor dust.
        {
            ExecBucket memory b1 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
            assertEq(b1.count, 1, "bucket count down to 1 after cancelling A");
            Order memory oBAfter = IUniPoolPair(address(pair)).getOrder(idB);
            uint256 bRestingAfter = ExecMath._memberResting(
                oBAfter.inputShares, oBAfter.entryFactor, b1.scale - oBAfter.entryScale, b1.remainingFactor
            );
            // binary lend: B's SHARES resting is its whole input (inB); untouched by A's cancel.
            assertEq(bRestingAfter, inB, "B YIELD-LEG resting unchanged by A's cancel");
            assertApproxEqAbs(
                ExecMath._bucketResting(b1.orderNormShares, b1.remainingFactor),
                bRestingAfter,
                2,
                "bucket aggregate == B resting after cancelling A"
            );
            assertEq(IUniPoolPair(address(pair)).getOrder(idB).owner, maker2, "B still resting");
        }

        // B is still cancellable and gets its full input; the bucket empties.
        _cancelAndAssertReturn(maker2, idB, inB, "B got its full input back");
        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).count, 0, "bucket empty after both cancels");

        _assertWedgeBoth();
    }

    /// @dev Cancel `orderId` as `who` (index 0) and assert the token0 balance delta equals `expectedReturn`. Split out
    /// to keep {test_twoOrdersSameTickProRata}'s stack shallow (legacy codegen).
    function _cancelAndAssertReturn(address who, uint256 orderId, uint128 expectedReturn, string memory reason)
        private
    {
        uint256 balPre = token0.balanceOf(who);
        vm.prank(who);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(token0.balanceOf(who) - balPre, expectedReturn, reason);
    }

    /* ───────────────────────────── (5) resting maker capital
    is owed to the maker ───────────────────────────── */

    /// @notice (5) The security property behind the `reserveShares`-vs-`orderBalance` decision: resting maker capital
    /// self-custodied in the pair is owed to the maker (tracked in `orderBalance`), never free surplus. We place an
    /// order, then the maker cancels for the FULL input.
    function test_orderCapitalOwedToMaker() public {
        int16 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inputAmount = 5000e18;
        uint256 orderId = _placeToken0Order(maker, inputAmount, tick);

        // the maker's capital is owed to them: they cancel and get the FULL input back.
        _cancelAndAssertReturn(maker, orderId, inputAmount, "maker recovers full input after cancel");
    }

    /* ───────────────────────────── (6) only the maker may
    cancel ───────────────────────────── */

    /// @notice (6) A non-owner cannot cancel a resting order (the resting input is the maker's). The order stays live.
    function test_onlyOwnerCanCancel() public {
        int16 tick = 60; // B(60) ~1.82 < spot ~2: the resting side for a token0-sell (anti-crossed gate)
        uint128 inputAmount = 5000e18;
        uint256 orderId = _placeToken0Order(maker, inputAmount, tick);

        // maker2 is not the owner: the owner check trips before anything else (a stranger can't even probe by index).
        vm.prank(maker2);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderNotFound.selector);
        pair.cancelOrder(orderId, 0, false, address(0));

        // the order is untouched and the real owner can still cancel it for the full input.
        assertEq(
            IUniPoolPair(address(pair)).getOrder(orderId).owner, maker, "order untouched by the unauthorized cancel"
        );
        _cancelAndAssertReturn(maker, orderId, inputAmount, "owner still cancels for the full input");
    }

    function test_placeOrder_revertsWhenLentSharesRoundToZero() public {
        vm.prank(address(factory));
        pair.setMinTokenAmount(true, 1e12);
        pair.setSupplyIndex(true, 2e39);

        int16 tick = 60;
        uint128 amount = 1e12;
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGe(amount, min0, "precondition: passes the input-side dust floor");
        assertGt(
            uint256(amount) * WAD / TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID),
            0,
            "precondition: nonzero output at B"
        );
        assertEq(uint256(amount) * RAY / 2e39, 0, "precondition: lent yield shares round to zero");

        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderSharesZero.selector);
        pair.placeOrderTracked(true, tick, amount, true, address(0));
        vm.stopPrank();

        assertEq(IUniPoolPair(address(pair)).getExecBucket(tick, true).count, 0, "no order rested");
        assertEq(pair.ledger0().orderBalance, 0, "no principal booked into custody");
    }

    function test_placeOrder_nonLentSubShareOrderStillPlacesAndRefunds() public {
        vm.prank(address(factory));
        pair.setMinTokenAmount(true, 1e12);
        pair.setSupplyIndex(true, 2e39);

        int16 tick = 60;
        uint128 amount = 1e12;
        assertEq(uint256(amount) * RAY / 2e39, 0, "same index where a LENT order would mint zero shares");

        token0.mint(maker, amount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, amount, false, address(0));
        vm.stopPrank();

        Order memory o = IUniPoolPair(address(pair)).getOrder(orderId);
        assertFalse(o.isLent, "booked non-lent");
        assertEq(pair.ledger0().orderBalance, amount, "full deposit in custody as dead-leg principal");

        uint256 makerBalPre = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(cancelled, amount, "non-lent cancel returns the full principal");
        assertEq(token0.balanceOf(maker) - makerBalPre, amount, "maker recovered the full deposit");
    }

    function test_perTokenMinTokenAmountFloorsIndependent() public {
        vm.startPrank(address(factory));
        pair.setMinTokenAmount(true, 1000e18);
        pair.setMinTokenAmount(false, 5e18);
        vm.stopPrank();
        (uint128 f0, uint128 f1) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertEq(f0, 1000e18, "token0 floor");
        assertEq(f1, 5e18, "token1 floor");

        int16 tick0 = 60;
        int16 tick1 = 80;

        token0.mint(maker, 2000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(true, tick0, uint128(1000e18 - 1), true, address(0));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(true, tick0, 5e18, true, address(0));
        (uint256 id0,) = pair.placeOrderTracked(true, tick0, 1000e18, true, address(0));
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getOrder(id0).owner, maker, "token0 order at its floor placed");

        token1.mint(maker2, 2000e18);
        vm.startPrank(maker2);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderBelowMinimum.selector);
        pair.placeOrderTracked(false, tick1, uint128(5e18 - 1), true, address(0));
        (uint256 id1,) = pair.placeOrderTracked(false, tick1, 5e18, true, address(0));
        vm.stopPrank();
        assertEq(IUniPoolPair(address(pair)).getOrder(id1).owner, maker2, "token1 order at its lower floor placed");
    }
}

/// @title Zero-proceeds order guard: extreme-but-valid tick prices where an order's FULL output at `B` rounds below one
/// raw output unit. Placement must reject such an order (passing the input-side floor alone, it could be
/// capacity-filled for ZERO maker proceeds — the whole input delivered to the taker for nothing), while a healthy
/// extreme-pool order (output at `B` >= 1 raw unit) still places, fills at `B`, and collects its full proceeds.
contract UniPoolPairExtremePriceOrderTest is Test {
    uint256 constant WAD = 1e18;
    int16 constant TICK = 3600;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal maker = address(0x1A4E);
    address internal taker = address(0xB0B);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairOrderHarness internal pair;

    uint256 internal b;
    uint128 internal genesis1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UniPoolPairOrderHarness pairImpl = deployUniPoolPairOrderHarness();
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

        // genesis pegs the spot ~1.5% above the wall's B: one raw token1 unit is worth ~3.6e15 raw token0 — the
        // extreme-but-valid market configuration where a floor-passing token0 order can be worth zero token1 at B.
        // Sized so the token0 value units stay inside the Curve domain (MAX_X/MAX_D = 1e33).
        b = TickMath._calcPriceAtTick(TICK, OnePercentGrid.GRID);
        genesis1 = 5e16;
        uint128 genesis0 = uint128(b * 1015 / 1000 * genesis1 / WAD);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairOrderHarness(address(p));

        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);
    }

    /// @notice An order whose FULL input converts to zero raw output at `B` reverts at placement: it passes the
    /// input-side floor, and would later be capacity-filled for zero maker proceeds.
    function test_placeOrder_revertsWhenFullOutputAtTickRoundsToZero() public {
        uint128 orderAmount = 1e15;
        (uint128 min0,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        assertGe(orderAmount, min0, "precondition: passes the input-side dust floor");
        assertEq(uint256(orderAmount) * WAD / b, 0, "precondition: the full output at B rounds to zero");
        token0.mint(maker, orderAmount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairOrderOutputZero.selector);
        pair.placeOrderTracked(true, TICK, orderAmount, false, address(0));
        vm.stopPrank();
    }

    /// @notice A healthy extreme-pool order (output at `B` is a few raw units) still places, capacity-fills at `B`,
    /// and collects its priced proceeds real, minus the one-unit floor residue the reserve keeps — the gate rejects
    /// only the zero-proceeds class.
    function test_extremePriceOrderWithNonzeroOutputFillsAndCollects() public {
        uint128 orderAmount = uint128((b / WAD) * 4);
        uint256 expectedOut = uint256(orderAmount) * WAD / b;
        assertGt(expectedOut, 0, "precondition: the full output at B is nonzero");

        token0.mint(maker, orderAmount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, TICK, orderAmount, false, address(0));
        vm.stopPrank();

        uint128 amountIn = genesis1 / 2;
        token1.mint(taker, amountIn);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        assertEq(
            IUniPoolPair(address(pair)).getExecTickVersionDead(TICK, true),
            1,
            "the wall was capacity-filled (mass-close)"
        );

        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(orderId, address(0));
        assertEq(collected + 1, expectedOut, "maker collects the priced output at B minus the one-unit floor residue");
        assertEq(claimed, 0, "paid real, no defensive claim");
        assertEq(token1.balanceOf(maker), collected, "the collect paid real token1");
    }
}
