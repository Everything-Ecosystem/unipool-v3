// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { console2 } from "forge-std/console2.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { ExecBucket, FillTickParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../../src/libraries/TickMath.sol";
import { OnePercentGrid } from "../../utils/OnePercentGrid.sol";
import { OrderBook } from "../../utils/OrderBook.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { SpotHarness, deploySpotHarness } from "./SwapExactOut.t.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;

contract UniPoolRouterChainedFillTicksTest is UniPoolRouterFixture {
    bytes1 internal constant FILL_TICK_BYTE = bytes1(uint8(Commands.UNIPOOL_FILL_TICK));
    bytes internal constant FILL_TICK = abi.encodePacked(FILL_TICK_BYTE);
    bytes internal constant FILL_TICK_FLAGGED = abi.encodePacked(FILL_TICK_BYTE | Commands.FLAG_ALLOW_REVERT);
    bytes internal constant SWEEP = abi.encodePacked(bytes1(uint8(Commands.SWEEP)));

    uint128 internal constant TALL_WALL = 200_000e18;
    uint128 internal constant SMALL_WALL = 1000e18;
    uint128 internal constant FILL_IN = 5000e18;
    uint128 internal constant OVERSIZED_FILL_IN = 10_000e18;

    struct FillSnapshot {
        uint256 reserve0;
        uint256 reserve1;
        uint128 orderBalance0;
        uint128 collateralBalance0;
        uint128 supplyBalance0;
        uint128 lentOrderTotal0;
        uint128 lentCollatTotal0;
        uint256 fillClaimsOwed0;
        uint128 orderBalance1;
        uint128 collateralBalance1;
        uint128 supplyBalance1;
        uint128 lentOrderTotal1;
        uint128 lentCollatTotal1;
        uint256 fillClaimsOwed1;
        uint256 fillerToken0;
        uint256 fillerToken1;
        uint256 pairToken0;
        uint256 pairToken1;
        ExecBucket[3] buckets;
    }

    IUniPoolPair internal p;
    IUniPoolPair internal pBC;
    MockERC20 internal bc0;
    MockERC20 internal bc1;

    address internal maker = makeAddr("maker");
    address internal filler = makeAddr("filler");

    function setUp() public override {
        super.setUp();
        UpgradeableBeacon(factory.getPairBeacon()).upgradeTo(address(deploySpotHarness()));
        p = IUniPoolPair(address(pair));
        pBC = pairBC;
        (IERC20 bcToken0,) = pBC.getTokens();
        (bc0, bc1) = address(bcToken0) == address(token1) ? (token1, tokenC) : (tokenC, token1);

        _fund(maker);
        _fund(filler);
    }

    function test_execute_chainedFillTicks_bestPriceFirstOnOneSideFillsEachTickAtItsOwnQuote() public {
        int24 st = _spotTick(p);
        int24[3] memory ticks = [st + 5, st + 10, st + 15];
        uint256[3] memory orderIds;
        for (uint256 i; i < 3; ++i) {
            orderIds[i] = _place(p, maker, false, ticks[i], TALL_WALL);
        }

        uint128[3] memory quotedOut;
        uint128[3] memory quotedUsed;
        uint256[3] memory expectedCollected;
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < 3; ++i) {
            (quotedOut[i], quotedUsed[i]) = p.quoteFillTick(false, ticks[i], FILL_IN);
            assertEq(quotedUsed[i], FILL_IN, "the wall absorbs the whole offer");
            vm.prank(filler);
            p.fillTick(
                FillTickParams({ isToken0Out: false, tick: ticks[i], amountIn: FILL_IN, amountOut: 0, to: filler })
            );
            vm.prank(maker);
            (expectedCollected[i],) = p.collectOrder(orderIds[i], address(0));
        }
        vm.revertToState(snap);

        address[3] memory recipients = [makeAddr("bestPrice-r0"), makeAddr("bestPrice-r1"), makeAddr("bestPrice-r2")];
        bytes memory commands = abi.encodePacked(FILL_TICK, FILL_TICK, FILL_TICK);
        bytes[] memory inputs = new bytes[](3);
        for (uint256 i; i < 3; ++i) {
            inputs[i] = _fillInput(
                address(p),
                false,
                ticks[i],
                FILL_IN,
                quotedOut[i],
                recipients[i],
                IUniPoolModule.PaymentType.TransferFrom
            );
        }

        uint256 fillerToken0Before = token0.balanceOf(filler);
        uint256 pairToken0Before = token0.balanceOf(address(pair));

        vm.prank(filler);
        router.execute(commands, inputs);

        for (uint256 i; i < 3; ++i) {
            assertEq(token1.balanceOf(recipients[i]), quotedOut[i], "each fill pays exactly its own quote");
        }
        assertEq(
            fillerToken0Before - token0.balanceOf(filler), uint256(FILL_IN) * 3, "the filler paid every fill's input"
        );
        assertEq(
            token0.balanceOf(address(pair)) - pairToken0Before,
            uint256(FILL_IN) * 3,
            "the pair holds every fill's input"
        );

        for (uint256 i; i < 3; ++i) {
            vm.prank(maker);
            (uint256 collected,) = p.collectOrder(orderIds[i], address(0));
            assertEq(collected, expectedCollected[i], "the order's filled amount matches the simulated fill");
        }

        _assertRouterClean(token0, address(pair));
        _assertRouterClean(token1, address(pair));
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_execute_chainedFillTicks_acrossTwoPairsSweepsTheOversizedFillsLeftover() public {
        bool bcFillIsToken0Out = address(bc0) == address(tokenC);
        int24 tickP = _spotTick(p) + 10;
        int24 tickBC = bcFillIsToken0Out ? _spotTick(pBC) - 10 : _spotTick(pBC) + 10;

        _place(p, maker, false, tickP, SMALL_WALL);
        _place(pBC, maker, bcFillIsToken0Out, tickBC, TALL_WALL);

        (uint128 quotedOutP, uint128 quotedUsedP) = p.quoteFillTick(false, tickP, OVERSIZED_FILL_IN);
        assertLt(quotedUsedP, OVERSIZED_FILL_IN, "the small wall cannot absorb the whole oversized offer");
        (uint128 quotedOutBC, uint128 quotedUsedBC) = pBC.quoteFillTick(bcFillIsToken0Out, tickBC, FILL_IN);
        assertEq(quotedUsedBC, FILL_IN, "the tall wall absorbs the whole offer");

        bytes memory commands = abi.encodePacked(FILL_TICK, FILL_TICK, SWEEP);
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _fillInput(
            address(p),
            false,
            tickP,
            OVERSIZED_FILL_IN,
            0,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[1] = _fillInput(
            address(pBC),
            bcFillIsToken0Out,
            tickBC,
            FILL_IN,
            0,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[2] = _sweepInput(address(token0), ActionConstants.MSG_SENDER);

        uint256 fillerToken0Before = token0.balanceOf(filler);
        uint256 fillerToken1Before = token1.balanceOf(filler);
        uint256 fillerTokenCBefore = tokenC.balanceOf(filler);

        vm.prank(filler);
        router.execute(commands, inputs);

        assertEq(
            fillerToken0Before - token0.balanceOf(filler),
            quotedUsedP,
            "the sweep returns the oversized fill's unused input"
        );
        assertEq(
            token1.balanceOf(filler) + uint256(FILL_IN) - fillerToken1Before,
            quotedOutP,
            "the first pair's fill output nets against the second pair's shared-token1 input"
        );
        assertEq(
            tokenC.balanceOf(filler) - fillerTokenCBefore, quotedOutBC, "the second pair's fill pays its own quote"
        );

        _assertRouterClean(token0, address(p));
        _assertRouterClean(token1, address(p));
        _assertRouterCleanGeneric(token1, address(pBC));
        _assertRouterCleanGeneric(tokenC, address(pBC));
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
        _assertPairNotShortGeneric(pBC, bc0, true, "pairBC token0");
        _assertPairNotShortGeneric(pBC, bc1, false, "pairBC token1");
    }

    function test_execute_chainedFillTicks_bothSidesOfOnePairInOneBatch() public {
        int24 sellTick = _spotTick(p) + 10;
        int24 buyTick = _spotTick(p) - 10;

        _place(p, maker, false, sellTick, TALL_WALL);
        _place(p, maker, true, buyTick, TALL_WALL);

        (uint128 outSell, uint128 usedSell) = p.quoteFillTick(false, sellTick, FILL_IN);
        (uint128 outBuy, uint128 usedBuy) = p.quoteFillTick(true, buyTick, FILL_IN);
        assertEq(usedSell, FILL_IN, "the sell-side wall absorbs the whole offer");
        assertEq(usedBuy, FILL_IN, "the buy-side wall absorbs the whole offer");

        address recipientSell = makeAddr("bothSides-sell");
        address recipientBuy = makeAddr("bothSides-buy");

        bytes memory commands = abi.encodePacked(FILL_TICK, FILL_TICK);
        bytes[] memory inputs = new bytes[](2);
        inputs[0] = _fillInput(
            address(p), false, sellTick, FILL_IN, outSell, recipientSell, IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[1] = _fillInput(
            address(p), true, buyTick, FILL_IN, outBuy, recipientBuy, IUniPoolModule.PaymentType.TransferFrom
        );

        uint256 fillerToken0Before = token0.balanceOf(filler);
        uint256 fillerToken1Before = token1.balanceOf(filler);

        vm.prank(filler);
        router.execute(commands, inputs);

        assertEq(fillerToken0Before - token0.balanceOf(filler), FILL_IN, "the sell-side fill charges the filler");
        assertEq(fillerToken1Before - token1.balanceOf(filler), FILL_IN, "the buy-side fill charges the filler");
        assertEq(token1.balanceOf(recipientSell), outSell, "the sell-side fill pays its own quote");
        assertEq(token0.balanceOf(recipientBuy), outBuy, "the buy-side fill pays its own quote");

        _assertRouterClean(token0, address(p));
        _assertRouterClean(token1, address(p));
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");
    }

    function test_execute_chainedFillTicks_flaggedEmptyTickDoesNotAbortTheOtherFills() public {
        int24 tick0 = _spotTick(p) + 5;
        int24 emptyTick = _spotTick(p) + 10;
        int24 tick2 = _spotTick(p) + 15;

        _place(p, maker, false, tick0, TALL_WALL);
        _place(p, maker, false, tick2, TALL_WALL);

        (uint128 out0, uint128 used0) = p.quoteFillTick(false, tick0, FILL_IN);
        (uint128 out2, uint128 used2) = p.quoteFillTick(false, tick2, FILL_IN);
        assertEq(used0, FILL_IN, "the first wall absorbs the whole offer");
        assertEq(used2, FILL_IN, "the third wall absorbs the whole offer");

        address r0 = makeAddr("flagged-r0");
        address r2 = makeAddr("flagged-r2");

        bytes memory flaggedCommands = abi.encodePacked(FILL_TICK, FILL_TICK_FLAGGED, FILL_TICK);
        bytes[] memory inputs = new bytes[](3);
        inputs[0] = _fillInput(address(p), false, tick0, FILL_IN, 0, r0, IUniPoolModule.PaymentType.TransferFrom);
        inputs[1] = _fillInput(
            address(p),
            false,
            emptyTick,
            FILL_IN,
            0,
            ActionConstants.MSG_SENDER,
            IUniPoolModule.PaymentType.TransferFrom
        );
        inputs[2] = _fillInput(address(p), false, tick2, FILL_IN, 0, r2, IUniPoolModule.PaymentType.TransferFrom);

        uint256 fillerToken0Before = token0.balanceOf(filler);

        vm.prank(filler);
        router.execute(flaggedCommands, inputs);

        assertEq(token1.balanceOf(r0), out0, "the fill before the flagged failure lands");
        assertEq(token1.balanceOf(r2), out2, "the fill after the flagged failure still lands");
        assertEq(
            fillerToken0Before - token0.balanceOf(filler),
            uint256(used0) + used2,
            "only the two good fills charge the filler"
        );
        _assertRouterClean(token0, address(p));
        _assertRouterClean(token1, address(p));
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");

        bytes memory unflaggedCommands = abi.encodePacked(FILL_TICK, FILL_TICK, FILL_TICK);
        uint256 fillerToken0BeforeRevert = token0.balanceOf(filler);
        vm.prank(filler);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        router.execute(unflaggedCommands, inputs);
        assertEq(token0.balanceOf(filler), fillerToken0BeforeRevert, "a reverted batch changes nothing");
    }

    function test_execute_chainedFillTicks_matchesTheSameFillsSentAsSeparateTransactions() public {
        int24 st = _spotTick(p);
        int24[3] memory ticks = [st + 5, st + 10, st + 15];
        for (uint256 i; i < 3; ++i) {
            _place(p, maker, false, ticks[i], TALL_WALL);
        }

        uint256 baseline = vm.snapshotState();

        bytes[] memory inputs = new bytes[](3);
        for (uint256 i; i < 3; ++i) {
            inputs[i] = _fillInput(
                address(p),
                false,
                ticks[i],
                FILL_IN,
                0,
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.TransferFrom
            );
        }

        bytes memory chainedCommands = abi.encodePacked(FILL_TICK, FILL_TICK, FILL_TICK);
        vm.prank(filler);
        uint256 gasChained = gasleft();
        router.execute(chainedCommands, inputs);
        gasChained -= gasleft();

        FillSnapshot memory afterChained = _snapshot(ticks);
        vm.revertToState(baseline);

        bytes memory oneCommand = abi.encodePacked(FILL_TICK);
        uint256 gasSeparate;
        for (uint256 i; i < 3; ++i) {
            bytes[] memory oneInput = new bytes[](1);
            oneInput[0] = inputs[i];
            vm.prank(filler);
            uint256 g = gasleft();
            router.execute(oneCommand, oneInput);
            gasSeparate += g - gasleft();
        }

        FillSnapshot memory afterSeparate = _snapshot(ticks);
        _assertSnapshotEq(afterChained, afterSeparate);
        _assertPairNotShort(p, token0, true, "pair token0");
        _assertPairNotShort(p, token1, false, "pair token1");

        console2.log("chained three-fill batch gas", gasChained);
        console2.log("three separate execute calls gas", gasSeparate);
    }

    function _snapshot(int24[3] memory ticks) internal view returns (FillSnapshot memory snap_) {
        (snap_.reserve0, snap_.reserve1) = p.getReserves();
        (
            snap_.orderBalance0,
            snap_.collateralBalance0,
            snap_.supplyBalance0,
            snap_.lentOrderTotal0,
            snap_.lentCollatTotal0,
            snap_.fillClaimsOwed0
        ) = p.getSideLedger(true);
        (
            snap_.orderBalance1,
            snap_.collateralBalance1,
            snap_.supplyBalance1,
            snap_.lentOrderTotal1,
            snap_.lentCollatTotal1,
            snap_.fillClaimsOwed1
        ) = p.getSideLedger(false);
        snap_.fillerToken0 = token0.balanceOf(filler);
        snap_.fillerToken1 = token1.balanceOf(filler);
        snap_.pairToken0 = token0.balanceOf(address(pair));
        snap_.pairToken1 = token1.balanceOf(address(pair));
        for (uint256 i; i < 3; ++i) {
            snap_.buckets[i] = p.getExecBucket(ticks[i], false);
        }
    }

    function _assertSnapshotEq(FillSnapshot memory a, FillSnapshot memory b) internal pure {
        assertEq(a.reserve0, b.reserve0, "reserve0");
        assertEq(a.reserve1, b.reserve1, "reserve1");
        assertEq(a.orderBalance0, b.orderBalance0, "orderBalance0");
        assertEq(a.collateralBalance0, b.collateralBalance0, "collateralBalance0");
        assertEq(a.supplyBalance0, b.supplyBalance0, "supplyBalance0");
        assertEq(a.lentOrderTotal0, b.lentOrderTotal0, "lentOrderTotal0");
        assertEq(a.lentCollatTotal0, b.lentCollatTotal0, "lentCollatTotal0");
        assertEq(a.fillClaimsOwed0, b.fillClaimsOwed0, "fillClaimsOwed0");
        assertEq(a.orderBalance1, b.orderBalance1, "orderBalance1");
        assertEq(a.collateralBalance1, b.collateralBalance1, "collateralBalance1");
        assertEq(a.supplyBalance1, b.supplyBalance1, "supplyBalance1");
        assertEq(a.lentOrderTotal1, b.lentOrderTotal1, "lentOrderTotal1");
        assertEq(a.lentCollatTotal1, b.lentCollatTotal1, "lentCollatTotal1");
        assertEq(a.fillClaimsOwed1, b.fillClaimsOwed1, "fillClaimsOwed1");
        assertEq(a.fillerToken0, b.fillerToken0, "fillerToken0");
        assertEq(a.fillerToken1, b.fillerToken1, "fillerToken1");
        assertEq(a.pairToken0, b.pairToken0, "pairToken0");
        assertEq(a.pairToken1, b.pairToken1, "pairToken1");
        for (uint256 i; i < 3; ++i) {
            _assertExecBucketEq(a.buckets[i], b.buckets[i], string.concat("bucket", vm.toString(i)));
        }
    }

    function _assertExecBucketEq(ExecBucket memory a, ExecBucket memory b, string memory label) internal pure {
        assertEq(a.orderNormShares, b.orderNormShares, string.concat(label, ": orderNormShares"));
        assertEq(a.remainingFactor, b.remainingFactor, string.concat(label, ": remainingFactor"));
        assertEq(a.count, b.count, string.concat(label, ": count"));
        assertEq(a.outputOwed, b.outputOwed, string.concat(label, ": outputOwed"));
        assertEq(a.filledYieldValue, b.filledYieldValue, string.concat(label, ": filledYieldValue"));
        assertEq(a.orderFixedNorm, b.orderFixedNorm, string.concat(label, ": orderFixedNorm"));
        assertEq(a.restingShares, b.restingShares, string.concat(label, ": restingShares"));
        assertEq(
            a.orderYieldPrincipalNorm, b.orderYieldPrincipalNorm, string.concat(label, ": orderYieldPrincipalNorm")
        );
        assertEq(a.potNorm, b.potNorm, string.concat(label, ": potNorm"));
        assertEq(a.yieldFillAcc, b.yieldFillAcc, string.concat(label, ": yieldFillAcc"));
    }

    function _place(IUniPoolPair pool, address owner, bool inputIsToken0, int24 tick, uint128 amount)
        internal
        returns (uint256 orderId_)
    {
        vm.prank(owner);
        (orderId_,) = pool.placeOrderTracked(inputIsToken0, tick, amount, false, owner);
    }

    function _fillInput(
        address poolAddr,
        bool isToken0Out,
        int24 tick,
        uint128 amountIn,
        uint128 amountOut,
        address to,
        IUniPoolModule.PaymentType payment
    ) internal pure returns (bytes memory input_) {
        input_ = abi.encode(
            poolAddr,
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: amountOut, to: to }),
            payment
        );
    }

    function _sweepInput(address token, address to) internal pure returns (bytes memory input_) {
        input_ = abi.encode(token, to, uint256(0), uint256(0));
    }

    function _spotTick(IUniPoolPair pool) internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(
            SpotHarness(address(pool)).spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID
        );
    }

    function _assertRouterClean(MockERC20 token, address poolAddr) internal view {
        assertEq(token.balanceOf(address(router)), 0, "the router ends empty");
        assertEq(token.allowance(address(router), poolAddr), 0, "no allowance outlives the batch");
    }

    function _assertRouterCleanGeneric(IERC20 token, address poolAddr) internal view {
        assertEq(token.balanceOf(address(router)), 0, "the router ends empty");
        assertEq(token.allowance(address(router), poolAddr), 0, "no allowance outlives the batch");
    }

    function _assertPairNotShortGeneric(IUniPoolPair pool, IERC20 tok, bool isToken0, string memory label)
        internal
        view
    {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            pool.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + pool.getRealizedFeeReserve(isToken0);
        assertGe(tok.balanceOf(address(pool)), senior, string.concat("pool is short on ", label));
    }

    function _fund(address account) internal {
        token0.mint(account, 10_000_000e18);
        token1.mint(account, 10_000_000e18);
        tokenC.mint(account, 10_000_000e18);
        vm.startPrank(account);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        tokenC.approve(address(router), type(uint256).max);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        tokenC.approve(address(permit2), type(uint256).max);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        token1.approve(address(pairBC), type(uint256).max);
        tokenC.approve(address(pairBC), type(uint256).max);
        vm.stopPrank();
    }
}
