// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    ExecBucket,
    FillTickParams,
    LoanId,
    LoanParams,
    PairCreationConfig,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { UniPoolPairSweep as Sweep } from "../../src/libraries/UniPoolPairSweep.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPairViews;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract MockERC20Dec6 {
    string public name = "Mock 6";
    string public symbol = "MCK6";
    uint8 public constant decimals = 6;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    event Transfer(address indexed from, address indexed to, uint256 value);
    event Approval(address indexed owner, address indexed spender, uint256 value);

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
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        emit Transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
        return true;
    }
}

abstract contract UniPoolPairFillTickFixture is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

    uint256 constant BPS = 1e4;

    address internal owner = address(this);

    address internal feeCollector = address(0xFEE);

    address internal lp = address(0xA11CE);

    address internal maker = address(0x1A4E);

    address internal filler = address(0xF177);

    address internal taker = address(0xB0B);

    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;

    MockERC20 internal token1;

    UniPoolFactory internal factory;

    UniPoolPairFillHarness internal pair;

    function _pairConfig() internal pure virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function setUp() public virtual {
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
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp, _pairConfig()
        );
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);
    }

    function _place(address who, bool inputIsToken0, uint128 inputAmount, int24 tick, bool wantsLent)
        internal
        returns (uint256 id)
    {
        MockERC20 tin = inputIsToken0 ? token0 : token1;
        tin.mint(who, inputAmount);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (id,) = pair.placeOrderTracked(inputIsToken0, tick, inputAmount, wantsLent, address(0));
        vm.stopPrank();
    }

    function _fill(address who, bool isToken0Out, int24 tick, uint128 amountIn, uint128 minOut)
        internal
        returns (uint128 out, uint128 used)
    {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(who, amountIn);
        vm.startPrank(who);
        tin.approve(address(pair), type(uint256).max);
        (out, used) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: minOut, to: who })
        );
        vm.stopPrank();
    }

    function _spotTick() internal view returns (int24) {
        return TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
    }

    function _assertWedge(Ledger memory l, string memory side) internal pure {
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY;
        assertGe(claim + 64, l.pricingReserve, string.concat("WEDGE inverted on ", side));
    }

    function _assertWedgeBoth() internal view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    function _assertInSideConservation(Ledger memory in0, uint128 used) internal view returns (uint256 netUsed) {
        Ledger memory in1 = pair.ledger1();
        netUsed = in1.fillClaimsOwed - in0.fillClaimsOwed;
        uint256 protocolFee = in1.protocolFeesAccumulated - in0.protocolFeesAccumulated;
        uint256 lpFee = in1.pricingReserve - in0.pricingReserve;
        assertLe(netUsed + protocolFee + lpFee, used, "the ledgers never book more than the gross");
        assertLe(used - (netUsed + protocolFee + lpFee), 1, "gross = maker output + protocolFee + lpFee + the crumb");
    }

    function _assertMakerCollects(uint256 id, uint256 netUsed) internal {
        uint256 makerT1Before = token1.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(id, address(0));
        assertEq(claimed, 0, "collect pays real");
        assertEq(token1.balanceOf(maker) - makerT1Before, collected, "maker collected the reserved output");
        assertApproxEqAbs(collected, netUsed, 2, "maker got the whole reserved pot");
    }

    function _bookedSince(Ledger memory in0) internal view returns (uint256 booked_) {
        Ledger memory in1 = pair.ledger1();
        booked_ = in1.fillClaimsOwed - in0.fillClaimsOwed + in1.protocolFeesAccumulated - in0.protocolFeesAccumulated
            + in1.pricingReserve - in0.pricingReserve;
    }

    function _oneOutValue(int24 tick) internal pure returns (uint256 value_) {
        value_ = Sweep._outToInCeil(true, 1, TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID), 1, 1);
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(address(factory));
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}

contract UniPoolPairFillTickTest is UniPoolPairFillTickFixture {
    using FixedPointMathLib for uint256;

    function test_fillTick_wallLimited_paysMakerAtB_exactConservation() public {
        int24 tick = _spotTick();
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 10_000e18;
        uint256 id = _place(maker, true, wall, tick, false);

        Ledger memory in0 = pair.ledger1();
        Ledger memory out0 = pair.ledger0();
        uint256 fillerT0Before = token0.balanceOf(filler);

        (uint128 out, uint128 used) = _fill(filler, true, tick, 20_000e18, 0);

        assertEq(out, wall, "whole wall filled");
        assertLt(used, 20_000e18, "wall-limited: charged less than offered");
        assertEq(token0.balanceOf(filler) - fillerT0Before, out, "filler received the maker input");

        uint256 netUsed = _assertInSideConservation(in0, used);
        assertApproxEqRel(netUsed, uint256(wall).fullMulDiv(WAD, b), 1e9, "maker paid at B");

        Ledger memory out1 = pair.ledger0();
        assertEq(out0.orderBalance - out1.orderBalance, wall, "maker escrow released");
        assertEq(out1.pricingReserve, out0.pricingReserve, "out-side reserve untouched");
        _assertWedgeBoth();
        _assertMakerCollects(id, netUsed);
    }

    function test_fillTick_takerLimited_usesFullAmountIn() public {
        int24 tick = _spotTick();
        uint128 wall = 50_000e18;
        _place(maker, true, wall, tick, false);

        uint128 offered = 1000e18;
        (uint128 out, uint128 used) = _fill(filler, true, tick, offered, 0);

        assertEq(used, offered, "taker-limited: full offer consumed");
        assertGt(out, 0);
        assertLt(out, wall, "partial fill");
        Ledger memory l0 = pair.ledger0();
        assertEq(l0.orderBalance, wall - out, "remainder still resting");
        _assertWedgeBoth();
    }

    function test_fillTick_quoteParity() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);

        (uint128 qOut1, uint128 qUsed1) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, 1000e18);
        (uint128 out1, uint128 used1) = _fill(filler, true, tick, 1000e18, 0);
        assertEq(qOut1, out1, "quote/exec out match (taker-limited)");
        assertEq(qUsed1, used1, "quote/exec used match (taker-limited)");

        (uint128 qOut2, uint128 qUsed2) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, 50_000e18);
        (uint128 out2, uint128 used2) = _fill(filler, true, tick, 50_000e18, 0);
        assertEq(qOut2, out2, "quote/exec out match (wall-limited)");
        assertEq(qUsed2, used2, "quote/exec used match (wall-limited)");
    }

    function test_fillTick_rfqAnytime_deepOutOfTheMoneyWall() public {
        int24 tick = _spotTick() + 200;
        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 wall = 5000e18;
        _place(maker, false, wall, tick, false);

        uint256 spotBefore = pair.spotWad();
        Ledger memory in0 = pair.ledger0();
        Ledger memory out0 = pair.ledger1();

        (uint128 out, uint128 used) = _fill(filler, false, tick, 80_000e18, 0);

        assertEq(out, wall, "far in-path wall fully fillable, no price condition");
        Ledger memory in1 = pair.ledger0();
        Ledger memory out1 = pair.ledger1();
        uint256 netUsed = in1.fillClaimsOwed - in0.fillClaimsOwed;
        assertApproxEqRel(netUsed, uint256(wall).fullMulDiv(b, WAD), 1e9, "maker paid at B, not at spot");
        assertEq(out1.pricingReserve, out0.pricingReserve, "maker-side reserve untouched");
        uint256 lpFee = in1.pricingReserve - in0.pricingReserve;
        assertEq(netUsed + (in1.protocolFeesAccumulated - in0.protocolFeesAccumulated) + lpFee, used, "conservation");
        assertApproxEqRel(pair.spotWad(), spotBefore, 1e14, "spot moved by the fee inflow only");
        _assertWedgeBoth();
    }

    function test_fillTick_lentOrder_fillsAndReleasesShares() public {
        int24 tick = _spotTick();
        uint128 wall = 10_000e18;
        _place(maker, true, wall, tick, true);

        Ledger memory l0 = pair.ledger0();
        (uint128 out,) = _fill(filler, true, tick, 20_000e18, 0);
        Ledger memory l1 = pair.ledger0();

        assertEq(out, wall, "lent wall fully filled (nothing borrowed)");
        assertEq(l0.lentOrderTotal - l1.lentOrderTotal, wall, "lent principal released");
        assertLt(l1.totalSupplyShares, l0.totalSupplyShares, "yield shares released");
        _assertWedgeBoth();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_lentOrder_spilled_blocksThenRetriesAfterRepay() public {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(10_000);
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, ps);

        int24 tick = _spotTick();
        uint128 wall = 10_000e18;
        _place(maker, true, wall, tick, true);

        pair.updateState();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (uint256(pair.ledger1().pricingReserve) * WAD) / pair.ledger0().pricingReserve,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            ) + IUniPoolPair(address(pair)).getTickBuffer() + 10;
        token1.mint(borrower, 500_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        LoanId[] memory loanIds = new LoanId[](60);
        uint128[] memory loanAmounts = new uint128[](60);
        uint256 loanCount;
        for (int16 i = 0; i < 60; ++i) {
            uint256 borrowed = pair.ledger0().totalBorrowed;
            uint256 reserve = pair.ledger0().pricingReserve;
            if (borrowed > reserve + 4000e18) break;
            uint128 want;
            {
                (uint256 onTick, uint256 inRange) = IUniPoolPair(address(pair)).getAvailableBorrow(liqTick + i, true);
                want = uint128(
                    FixedPointMathLib.min(
                        FixedPointMathLib.min(150_000e18, reserve + 6000e18 - borrowed),
                        FixedPointMathLib.min(onTick, inRange)
                    )
                );
            }
            try pair.borrow(
                BorrowParams({
                    isToken0: true,
                    loanParams: LoanParams({
                        amountOut: want, liquidationTick: liqTick + i, maxCollateralIn: type(uint128).max
                    }),
                    owner: borrower,
                    to: borrower,
                    callbackData: ""
                })
            ) returns (
                LoanId id_, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
                loanIds[loanCount] = id_;
                loanAmounts[loanCount] = want;
                ++loanCount;
            } catch { }
        }
        vm.stopPrank();

        assertGt(pair.ledger0().totalBorrowed, pair.ledger0().pricingReserve, "borrows spilled into the lent escrow");

        (uint128 outCapped,) = _fill(filler, true, tick, 30_000e18, 0);
        assertLt(outCapped, wall, "spilled escrow caps the external fill");
        assertEq(pair.ledger0().orderBalance, wall - outCapped, "blocked remainder stays resting");

        token0.mint(borrower, 3_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanIds[loanCount - 1],
                amount: loanAmounts[loanCount - 1],
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        (uint128 outRetry,) = _fill(filler, true, tick, 30_000e18, 0);
        assertGt(outRetry, 0, "repaying frees capacity for the retry");
        assertLe(outCapped + outRetry, wall, "the retry never fills past the wall");

        vm.startPrank(borrower);
        for (uint256 j = loanCount - 1; j > 0; --j) {
            pair.repay(
                RepayParams({
                    loanId: loanIds[j - 1],
                    amount: loanAmounts[j - 1],
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
        }
        vm.stopPrank();
        assertEq(pair.ledger0().totalBorrowed, 0, "all debt repaid");

        uint128 outRest;
        if (outCapped + outRetry < wall) (outRest,) = _fill(filler, true, tick, 30_000e18, 0);
        assertEq(outCapped + outRetry + outRest, wall, "full wall fillable once the debt is gone (block-and-retry)");
        _assertWedgeBoth();
    }

    function test_fillTick_selfFill_costsOnlyTheFee() public {
        int24 tick = _spotTick();
        uint128 wall = 10_000e18;
        uint256 id = _place(maker, true, wall, tick, false);

        (uint128 out, uint128 used) = _fill(maker, true, tick, 20_000e18, 0);
        assertEq(out, wall);

        vm.prank(maker);
        (uint256 collected,) = pair.collectOrder(id, address(0));
        assertLt(collected, used, "self-fill net cost is the fee");
        Ledger memory l1 = pair.ledger1();
        assertGe(used - collected, l1.protocolFeesAccumulated, "fee retained by the pool");
    }

    function test_fillTick_partialThenCancelRemainder() public {
        int24 tick = _spotTick();
        uint128 wall = 50_000e18;
        uint256 id = _place(maker, true, wall, tick, false);

        (uint128 out,) = _fill(filler, true, tick, 1000e18, 0);
        assertGt(out, 0);

        vm.warp(vm.getBlockTimestamp() + 7 days);
        uint256 makerT0Before = token0.balanceOf(maker);
        vm.prank(maker);
        uint256 cancelled = pair.cancelOrder(id, 0, false, address(0));
        assertEq(cancelled, wall - out, "unfilled remainder cancellable");
        assertEq(token0.balanceOf(maker) - makerT0Before, cancelled);
        _assertWedgeBoth();
    }

    function test_fillTick_swapAfterExternalFill_stalePriorityIntact() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);
        _place(maker, true, 10_000e18, tick - 1, false);

        (uint128 out,) = _fill(filler, true, tick, 50_000e18, 0);
        assertEq(out, 10_000e18, "external fill took the targeted tick only");

        token1.mint(taker, 300_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: 300_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = IUniPoolPairCore.OrderFilled.selector;
        uint256 fills;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == sig) fills++;
        }
        assertEq(fills, 1, "the untouched wall still fills first on the next swap");
        assertEq(pair.ledger0().orderBalance, 0, "both walls now consumed");
    }

    function test_fillTick_emitsTickFilled() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);

        token1.mint(filler, 20_000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 20_000e18, amountOut: 0, to: filler })
        );
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes32 sig = keccak256("TickFilled(address,bool,int24,uint128,uint128,address)");
        bool seen;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != sig) continue;
            seen = true;
            assertEq(address(uint160(uint256(logs[i].topics[1]))), filler, "sender topic");
            assertEq(int24(uint24(uint256(logs[i].topics[2]))), tick, "tick topic");
            (bool isToken0Out, uint128 evIn, uint128 evOut) = abi.decode(logs[i].data, (bool, uint128, uint128));
            assertTrue(isToken0Out);
            assertEq(evIn, used);
            assertEq(evOut, out);
        }
        assertTrue(seen, "TickFilled emitted");
    }

    function test_fillTick_revertZeroAmount() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: 0, amountIn: 0, amountOut: 0, to: filler }));
    }

    function test_fillTick_revertEmptyTick() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);
        token1.mint(filler, 1000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick - 5, amountIn: 1000e18, amountOut: 0, to: filler })
        );
        vm.stopPrank();
    }

    function test_fillTick_revertEmptySide() public {
        token1.mint(filler, 1000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: 0, amountIn: 1000e18, amountOut: 0, to: filler }));
        vm.stopPrank();
    }

    function test_fillTick_revertMinOutTooHigh() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);
        token1.mint(filler, 20_000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 20_000e18, amountOut: 10_001e18, to: filler })
        );
        vm.stopPrank();
    }

    function test_fillTick_tokenRecipientReceivesTheOutput() public {
        int24 tick = _spotTick();
        _place(maker, true, 10_000e18, tick, false);
        token1.mint(filler, 1000e18);
        uint256 held = token0.balanceOf(address(token0));
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        (uint128 amountOut,) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1000e18, amountOut: 0, to: address(token0) })
        );
        vm.stopPrank();
        assertGt(amountOut, 0, "output paid");
        assertEq(token0.balanceOf(address(token0)) - held, amountOut, "the token address holds the output");
    }

    function test_fillTick_revertOutOfBoundsTick() public {
        _place(maker, true, 10_000e18, _spotTick(), false);
        token1.mint(filler, 1000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(TickMath.TickMathInvalidTick.selector);
        pair.fillTick(
            FillTickParams({
                isToken0Out: true, tick: OnePercentGrid.MAX_TICK + 1, amountIn: 1000e18, amountOut: 0, to: filler
            })
        );
        vm.stopPrank();
    }

    function test_fillTick_revertOutOfBoundsTick_emptySide() public {
        token1.mint(filler, 1000e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(TickMath.TickMathInvalidTick.selector);
        pair.fillTick(
            FillTickParams({
                isToken0Out: true, tick: OnePercentGrid.MAX_TICK + 1, amountIn: 1000e18, amountOut: 0, to: filler
            })
        );
        vm.stopPrank();
        vm.expectRevert(TickMath.TickMathInvalidTick.selector);
        IUniPoolPair(address(pair)).quoteFillTick(true, OnePercentGrid.MAX_TICK + 1, 1000e18);
    }

    function test_fillTick_dynamicFee_oversizedOfferCannotRateShop() public {
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = IUniPoolPair(address(pair));
        factory.setDynamicFee(50_000, 5e15, ps);

        token0.mint(taker, 600_000e18);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 600_000e18, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();

        int24 tick = _spotTick();
        uint128 wall = 10_000e18;
        _place(maker, true, wall, tick, false);

        uint256 snap = vm.snapshotState();
        (uint128 outExact, uint128 usedExact) = _fill(filler, true, tick, 30_000e18, 0);
        vm.revertToState(snap);
        (uint128 outOver, uint128 usedOver) = _fill(filler, true, tick, 3_000_000e18, 0);

        assertEq(outExact, wall);
        assertEq(outOver, wall);
        assertEq(usedOver, usedExact, "oversizing the offer cannot lower the charged fee");
    }

    function test_fillTick_quoteRevertsWhereExecWould() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        IUniPoolPair(address(pair)).quoteFillTick(true, 0, 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        IUniPoolPair(address(pair)).quoteFillTick(true, 0, 1000e18);
    }

    function testFuzz_fillTick_conservationAndParity(uint128 wall, uint128 offered, bool wantsLent) public {
        wall = uint128(bound(wall, 1e18, 100_000e18));
        offered = uint128(bound(offered, 1e18, 100_000e18));
        int24 tick = _spotTick();
        _place(maker, true, wall, tick, wantsLent);

        (bool okQ, bytes memory retQ) =
            address(pair).staticcall(abi.encodeCall(IUniPoolPairViews.quoteFillTick, (true, tick, offered)));

        token1.mint(filler, offered);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        Ledger memory in0 = pair.ledger1();
        (bool okF, bytes memory retF) = address(pair)
            .call(
                abi.encodeCall(
                    IUniPoolPairCore.fillTick,
                    (FillTickParams({ isToken0Out: true, tick: tick, amountIn: offered, amountOut: 0, to: filler }))
                )
            );
        vm.stopPrank();

        assertEq(okQ, okF, "quote/exec success parity");
        if (!okF) return;
        (uint128 qOut, uint128 qUsed) = abi.decode(retQ, (uint128, uint128));
        (uint128 out, uint128 used) = abi.decode(retF, (uint128, uint128));
        assertEq(qOut, out, "quote/exec out match");
        assertEq(qUsed, used, "quote/exec used match");
        assertLe(used, offered, "never charged more than offered");
        assertLe(out, wall, "never delivers more than the wall");

        uint256 booked = _bookedSince(in0);
        assertLe(booked, used, "the ledgers never book more than the gross");
        assertLe(used - booked, _oneOutValue(tick), "conservation up to the crumb the pair keeps");
        _assertWedgeBoth();
    }

    function test_fillTick_6decimals() public {
        MockERC20Dec6 a = new MockERC20Dec6();
        MockERC20Dec6 b = new MockERC20Dec6();
        (MockERC20Dec6 t0, MockERC20Dec6 t1) = address(a) < address(b) ? (a, b) : (b, a);
        t0.mint(owner, 2_000_000e6);
        t1.mint(owner, 1_000_000e6);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p6,) = createOpenPair(factory, address(t0), address(t1), 10_000, 2_000_000e6, 1_000_000e6, lp);
        vm.prank(address(factory));
        p6.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        UniPoolPairFillHarness pair6 = UniPoolPairFillHarness(address(p6));
        IUniPoolPair[] memory ps = new IUniPoolPair[](1);
        ps[0] = p6;
        factory.setSwapPriceToleranceBps(type(uint16).max, ps);

        int24 tick = TickMath._calcTickAtPrice(pair6.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID);
        t0.mint(maker, 10_000e6);
        vm.startPrank(maker);
        t0.approve(address(pair6), type(uint256).max);
        pair6.placeOrderTracked(true, tick, 10_000e6, false, address(0));
        vm.stopPrank();

        (uint128 qOut, uint128 qUsed) = IUniPoolPair(address(pair6)).quoteFillTick(true, tick, 20_000e6);
        t1.mint(filler, 20_000e6);
        vm.startPrank(filler);
        t1.approve(address(pair6), type(uint256).max);
        (uint128 out, uint128 used) = pair6.fillTick(
            FillTickParams({ isToken0Out: true, tick: tick, amountIn: 20_000e6, amountOut: 0, to: filler })
        );
        vm.stopPrank();

        assertEq(out, 10_000e6, "6-dec wall fully filled");
        assertEq(qOut, out, "6-dec quote/exec out match");
        assertEq(qUsed, used, "6-dec quote/exec used match");
        assertEq(t0.balanceOf(filler), out);
    }

    function test_fillTick_dustFillOfSubMinWall_allOrSkip() public {
        uint256 highIndex = 1e15 * RAY;
        pair.forceSupplyIndex(true, highIndex);

        int24 tick = _spotTick();
        uint128 principal = 1e15;
        uint256 orderId = _place(maker, true, principal, tick, true);

        ExecBucket memory b0 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(ExecMath._bucketResting(b0.orderNormShares, b0.remainingFactor), 1, "wall rests on exactly one share");
        assertEq(pair.ledger0().orderBalance, principal, "full principal booked as resting escrow");

        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 1e9, amountOut: 0, to: filler }));
        vm.stopPrank();

        ExecBucket memory b1 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(b1.remainingFactor, b0.remainingFactor, "min-residual clamp: the dust fill skipped the wall whole");
        assertEq(pair.ledger0().orderBalance, principal, "no principal consumed, nothing strandable");

        (uint128 filled,) = _fill(filler, true, tick, 10e15, 0);
        assertEq(filled, principal, "a full-size fill consumes the whole wall");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersion(tick, true), 1, "mass-closed, no residual dust");

        uint256 makerBefore = token1.balanceOf(maker);
        vm.prank(maker);
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(pair.ledger0().orderBalance, 0, "custody fully released");
        assertGt(token1.balanceOf(maker) - makerBefore, 0, "maker settled the full fill output");
    }

    function test_fillTick_clampLeavesExactlyMinResidual_quoteParity() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 3 * minTokenAmount;
        _place(maker, true, wall, tick, false);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        uint128 amountIn = uint128(uint256(5 * minTokenAmount / 2).fullMulDiv(WAD, b) + 2);
        (uint128 qOut, uint128 qUsed) = IUniPoolPair(address(pair)).quoteFillTick(true, tick, amountIn);
        (uint128 out, uint128 used) = _fill(filler, true, tick, amountIn, 0);
        assertEq(out, qOut, "quote out == exec out across the clamp");
        assertEq(used, qUsed, "quote used == exec used across the clamp");
        assertEq(out, wall - minTokenAmount, "the fill consumed exactly wall minus one minimum");
        assertLt(used, amountIn, "the clamped fill repriced wall-limited: the shaved offer was never charged");

        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        assertApproxEqAbs(
            ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor),
            minTokenAmount,
            1,
            "exactly one placement minimum survives (factor-floor wei aside)"
        );
    }

    function test_fillTick_cancelCreatedSubMinResidual_thenFullConsume() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        _place(maker, true, minTokenAmount, tick, false);
        uint256 idB = _place(lp, true, 5 * minTokenAmount, tick, false);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        (uint128 out,) = _fill(filler, true, tick, uint128(uint256(4 * minTokenAmount).fullMulDiv(WAD, b) + 2), 0);
        assertApproxEqAbs(out, 4 * minTokenAmount, 2, "a partial fill outside the poison zone is unclamped");

        vm.prank(lp);
        pair.cancelOrder(idB, 0, false, address(0));
        ExecBucket memory bkt = pair.getExecBucketDead0AtVersion(tick, 0);
        uint256 resting = ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor);
        assertGt(resting, 0, "the co-maker's residual survives the cancel");
        assertLt(resting, minTokenAmount, "a cancel-created sub-min bucket residual is legal");

        vm.startPrank(filler);
        token1.mint(filler, 1e18);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientOutput.selector);
        pair.fillTick(
            FillTickParams({
                isToken0Out: true,
                tick: tick,
                amountIn: uint128(uint256(minTokenAmount / 10).fullMulDiv(WAD, b)),
                amountOut: 0,
                to: filler
            })
        );
        vm.stopPrank();

        (uint128 out2,) = _fill(filler, true, tick, uint128(uint256(2 * minTokenAmount).fullMulDiv(WAD, b)), 0);
        assertApproxEqAbs(out2, resting, 1, "the sub-min residual stays consumable whole");
        assertEq(IUniPoolPair(address(pair)).getExecTickVersionDead(tick, true), 1, "mass-closed clean");
    }

    function test_fillTick_clampUsesMakerInputSideFloor_asymmetricMins() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
        factory.setMinTokenAmount(true, 1e15, pairs);
        factory.setMinTokenAmount(false, 7e14, pairs);
        int24 tick = _spotTick() + 200;
        uint128 wall = 3e15;
        _place(maker, false, wall, tick, false);

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        (uint128 out,) = _fill(filler, false, tick, uint128(uint256(21e14).fullMulDiv(b, WAD) + 2), 0);
        assertApproxEqAbs(out, 21e14, 2, "a residual between the two floors is unclamped: min1 governs, not min0");
        ExecBucket memory bkt = pair.getExecBucketDead1AtVersion(tick, 0);
        assertApproxEqAbs(
            ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor),
            9e14,
            2,
            "the wall rests below min0 and above min1"
        );

        (uint128 out2,) = _fill(filler, false, tick, uint128(uint256(4e14).fullMulDiv(b, WAD) + 2), 0);
        assertApproxEqAbs(out2, 2e14, 2, "the clamp floors at the maker-INPUT side's min1");
        bkt = pair.getExecBucketDead1AtVersion(tick, 0);
        assertApproxEqAbs(
            ExecMath._bucketResting(bkt.orderFixedNorm, bkt.remainingFactor),
            7e14,
            2,
            "exactly min1 (7e14) survives, not min0 (1e15)"
        );
    }

    function test_fillTick_clampLeavesExactlyMinResidual_lentWall_underlyingUnits() public {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _zeroFees(pairs);
        pair.forceSupplyIndex(true, 2 * RAY);
        int24 tick = _spotTick();
        (uint128 minTokenAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
        uint128 wall = 4 * minTokenAmount;
        _place(maker, true, wall, tick, true);

        ExecBucket memory b0 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertEq(
            ExecMath._bucketResting(b0.orderNormShares, b0.remainingFactor) * 2,
            wall,
            "shares are half the principal at index 2 RAY"
        );

        uint256 b = TickMath._calcPriceAtTick(tick, OnePercentGrid.GRID);
        (uint128 out,) = _fill(filler, true, tick, uint128(uint256(7 * minTokenAmount / 2).fullMulDiv(WAD, b) + 2), 0);
        assertApproxEqAbs(out, wall - minTokenAmount, 1, "the clamp measures the lent residual in underlying units");
        ExecBucket memory b1 = IUniPoolPair(address(pair)).getExecBucket(tick, true);
        assertApproxEqAbs(
            ExecMath._bucketResting(b1.orderNormShares, b1.remainingFactor) * 2,
            minTokenAmount,
            2,
            "one placement minimum of drifting underlying survives"
        );
    }
}
