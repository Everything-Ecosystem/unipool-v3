// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    LoanId,
    LoanInfo,
    LoanParams,
    MoveLoanTickParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { UniPoolCapacityModelCurve } from "../../src/models/UniPoolCapacityModelCurve.sol";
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
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;

contract MockCapacityModelZero is ICapacityModel {
    function grossBorrowCapacity(BorrowCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (0, 0);
    }

    function grossOrderCapacity(OrderCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (0, 0);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (0, 0);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (0, 0);
    }
}

contract MockCapacityModelUnlimited is ICapacityModel {
    function grossBorrowCapacity(BorrowCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossOrderCapacity(OrderCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }
}

contract MockCapacityModelReverting is ICapacityModel {
    error MockCapacityModelBroken();

    function grossBorrowCapacity(BorrowCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelBroken();
    }

    function grossOrderCapacity(OrderCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelBroken();
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelBroken();
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelBroken();
    }
}

contract MockCapacityModelReportingD is ICapacityModel {
    error MockCapacityModelSawD(uint256 invariantD);

    function grossBorrowCapacity(BorrowCapacityContext calldata ctx)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelSawD(ctx.curve.invariantD);
    }

    function grossOrderCapacity(OrderCapacityContext calldata)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }

    function grossBorrowCapacityFor(BorrowCapacityContext calldata ctx, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        revert MockCapacityModelSawD(ctx.curve.invariantD);
    }

    function grossOrderCapacityFor(OrderCapacityContext calldata, uint256, uint256)
        external
        pure
        returns (uint256 tickCap, uint256 rangeCap)
    {
        return (type(uint256).max, type(uint256).max);
    }
}

/// @title End-to-end proof of the pluggable borrow-capacity model seam: the factory default is wired into every new
/// pair, the factory-gated swap updates a targeted pair or the default (single-authority zero-address bounds,
/// events), and — the TRUST ENVELOPE — a hostile model can only reshape NEW borrows within the global `sideCap`
/// gate (an unlimited model bypasses the tick shape but never the global cap; a reverting model blocks borrows
/// only, while repay and liquidation stay live because they never consult the model).
contract UniPoolPairCapacityModelTest is Test {
    uint256 constant WAD = 1e18;
    bytes32 internal constant STORAGE_MAIN = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;
    uint256 internal constant CHECKPOINT_UNSOLVED = 1 << 63;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        token0.mint(owner, 3_000_000e18);
        token1.mint(owner, 1_500_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
    }

    function _setPairModel(ICapacityModel newModel) internal {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setCapacityModel(address(newModel), pairs);
    }

    function _liqTick(int16 margin) internal returns (int24 liqTick) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
    }

    /// @dev Builds and funds a token0 `BorrowParams` at an explicit liquidation tick (the proven Capacity-suite
    /// borrow shape); the caller pranks and calls `borrow` so reverts can be asserted at the call site.
    function _borrowParams(uint128 amount, int24 liqTick) internal returns (BorrowParams memory bp) {
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        bp = BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });
        token1.mint(borrower, 100_000_000e18);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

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
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    /* ───────────────────────────── wiring
    ───────────────────────────── */

    /// @notice `createPairWithConfig` wires the factory's default model into the pair.
    function test_createPairWithConfig_wiresFactoryDefaultModel() public view {
        address defaultModel = factory.getCapacityModel();
        assertTrue(defaultModel != address(0), "the factory holds the default model it was initialized with");
        assertGt(defaultModel.code.length, 0, "the default model is a live contract");
        assertEq(
            address(IUniPoolPair(address(pair)).getCapacityModel()),
            defaultModel,
            "the pair initializes from the factory default"
        );
    }

    /// @notice A targeted `setCapacityModel` updates (and announces on) the listed pair only, leaving the factory
    /// default for new pairs untouched.
    function test_setCapacityModel_targetedPairUpdatesAndEmits() public {
        UniPoolCapacityModelCurve newModel = deployUniPoolCapacityModelCurve();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));

        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.CapacityModelUpdated(address(newModel));
        factory.setCapacityModel(address(newModel), pairs);

        assertEq(
            address(IUniPoolPair(address(pair)).getCapacityModel()),
            address(newModel),
            "the pair follows the targeted update"
        );
        assertTrue(factory.getCapacityModel() != address(newModel), "the factory default is untouched");
    }

    /// @notice An empty pairs list updates the factory default (announced), which only NEW pairs pick up.
    function test_setCapacityModel_emptyListSetsFactoryDefaultForNewPairs() public {
        UniPoolCapacityModelCurve newModel = deployUniPoolCapacityModelCurve();

        vm.expectEmit(address(factory));
        emit IUniPoolFactory.CapacityModelUpdated(address(newModel));
        factory.setCapacityModel(address(newModel), new IUniPoolPair[](0));

        assertEq(factory.getCapacityModel(), address(newModel), "the factory default is updated");
        assertTrue(
            address(IUniPoolPair(address(pair)).getCapacityModel()) != address(newModel),
            "the existing pair is untouched"
        );

        MockERC20 c = new MockERC20("Mock C", "MCKC");
        c.mint(owner, 1_000_000e18);
        c.approve(address(factory), type(uint256).max);
        (IUniPoolPair pair2,) =
            createOpenPair(factory, address(token0), address(c), 10_000, 1_000_000e18, 1_000_000e18, lp);
        assertEq(
            address(IUniPoolPair(address(pair2)).getCapacityModel()),
            address(newModel),
            "a new pair picks up the new default"
        );
    }

    /// @notice The zero address is typed-rejected on both authorities (a zero model would brick new borrows).
    function test_setCapacityModel_revertsOnZeroAddress() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.setCapacityModel(address(0), new IUniPoolPair[](0));

        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        pair.setCapacityModel(ICapacityModel(address(0)));
    }

    /// @notice The pair setter is factory-gated and the factory forwarder is owner-gated.
    function test_setCapacityModel_gatedOnBothLayers() public {
        UniPoolCapacityModelCurve newModel = deployUniPoolCapacityModelCurve();

        vm.prank(address(0xBAD));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setCapacityModel(newModel);

        vm.prank(address(0xBAD));
        vm.expectRevert(
            abi.encodeWithSignature(
                "AccessControlUnauthorizedAccount(address,bytes32)", address(0xBAD), keccak256("CONFIGURATOR_ROLE")
            )
        );
        factory.setCapacityModel(address(newModel), new IUniPoolPair[](0));
    }

    /* ───────────────────────────── trust envelope
    ───────────────────────────── */

    /// @notice A zero-capacity model blocks every new borrow with the typed per-tick error reporting exactly 0
    /// available — the model owns the tick shape.
    function test_borrow_zeroCapacityModelBlocksNewBorrows() public {
        _setPairModel(new MockCapacityModelZero());
        int24 liqTick = _liqTick(10);
        BorrowParams memory bp = _borrowParams(1e18, liqTick);

        vm.prank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxBorrowable.selector, true, liqTick, uint128(1e18), uint256(0)
            )
        );
        pair.borrow(bp);
    }

    /// @notice An unlimited model bypasses the TICK shape (a single-tick borrow far above the default per-tick and
    /// per-range caps succeeds) but NEVER the global `sideCap` gate — the trust envelope: a hostile model cannot
    /// mint capacity beyond the side's total.
    function test_borrow_unlimitedModelBypassesTickShapeNotGlobalCap() public {
        int24 liqTick = _liqTick(10);
        // 5% of reserve0 on ONE tick: far above the default gross tick cap (~1% of reserve) and range cap
        BorrowParams memory bp = _borrowParams(100_000e18, liqTick);
        vm.prank(borrower);
        vm.expectRevert(); // UniPoolPairExceedsMaxBorrowable under the default depth-proportional model
        pair.borrowTracked(bp);

        _setPairModel(new MockCapacityModelUnlimited());
        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(bp);
        assertEq(
            IUniPoolPair(address(pair)).getLoan(loanId).amount, 100_000e18, "the tick shape is the model's to bypass"
        );

        // reserve0 = 2M at 85% borrowLimitBps => sideCap 1.7M; 100k borrowed => 1.75M exceeds the remainder
        BorrowParams memory bpHuge = _borrowParams(1_750_000e18, liqTick);
        vm.prank(borrower);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairExceedsMaxTotalBorrow.selector);
        pair.borrow(bpHuge);
    }

    /// @notice A reverting model blocks ONLY new borrows (the revert bubbles); repay and permissionless liquidation
    /// never consult the model and stay live — the bounded blast radius that makes the model swappable.
    function test_borrow_revertingModelBlocksOnlyNewBorrows() public {
        BorrowParams memory bp = _borrowParams(10_000e18, _liqTick(10));
        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(bp);

        _setPairModel(new MockCapacityModelReverting());
        BorrowParams memory bpBlocked = _borrowParams(1e18, _liqTick(12));
        vm.prank(borrower);
        vm.expectRevert(MockCapacityModelReverting.MockCapacityModelBroken.selector);
        pair.borrow(bpBlocked);

        _repayToken0(loanId);
        assertEq(IUniPoolPair(address(pair)).getLoan(loanId).amount, 0, "full repay stays live under a broken model");
        pair.liquidate();
    }

    function _placeToken0Order(address who, uint128 amount, int24 tick, bool wantsLent)
        internal
        returns (uint256 orderId)
    {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, amount, wantsLent, address(0));
        vm.stopPrank();
    }

    /// @notice A hostile model blocks ONLY new LENT placements: under a zero or reverting model a non-lent
    /// placement still succeeds and a pre-existing lent order still cancels — the order-domain trust envelope.
    function test_placeOrder_hostileModelBlocksOnlyNewLentPlacements() public {
        int24 restTick = _liqTick(0) - 3;
        uint256 orderId = _placeToken0Order(borrower, 1000e18, restTick, true);

        _setPairModel(new MockCapacityModelZero());
        token0.mint(borrower, 2000e18);
        vm.startPrank(borrower);
        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolPairCore.UniPoolPairExceedsMaxLentOrder.selector, true, restTick, uint128(1000e18), uint256(0)
            )
        );
        pair.placeOrderTracked(true, restTick, 1000e18, true, address(0));
        pair.placeOrderTracked(true, restTick, 1000e18, false, address(0));
        vm.stopPrank();

        _setPairModel(new MockCapacityModelReverting());
        token0.mint(borrower, 1000e18);
        vm.startPrank(borrower);
        vm.expectRevert(MockCapacityModelReverting.MockCapacityModelBroken.selector);
        pair.placeOrderTracked(true, restTick, 1000e18, true, address(0));
        vm.stopPrank();

        vm.prank(borrower);
        uint256 cancelled = pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(cancelled, 1000e18, "a resting lent order exits in full under a broken model");
    }

    /* ───────────────────────────── preview getter
    ───────────────────────────── */

    /// @notice The `getAvailableBorrow` preview follows the pair's ACTIVE model: it nets a same-block borrow 1:1
    /// from the tick's availability and drops to zero under a zero-capacity model.
    function test_getAvailableBorrow_previewFollowsActiveModel() public {
        int24 liqTick = _liqTick(10);
        (uint256 onTickBefore, uint256 inRangeBefore) = IUniPoolPair(address(pair)).getAvailableBorrow(liqTick, true);
        assertGt(onTickBefore, 0, "fresh pool has tick capacity");
        assertGt(inRangeBefore, 0, "fresh pool has range capacity");

        uint128 amount = 1000e18;
        BorrowParams memory bp = _borrowParams(amount, liqTick);
        vm.prank(borrower);
        pair.borrowTracked(bp);

        (uint256 onTickAfter,) = IUniPoolPair(address(pair)).getAvailableBorrow(liqTick, true);
        assertEq(onTickAfter, onTickBefore - amount, "a same-block borrow nets 1:1 off the tick's availability");

        _setPairModel(new MockCapacityModelZero());
        (uint256 onTickZero, uint256 inRangeZero) = IUniPoolPair(address(pair)).getAvailableBorrow(liqTick, true);
        assertEq(onTickZero, 0, "the preview reads the active model (tick leg)");
        assertEq(inRangeZero, 0, "the preview reads the active model (range leg)");
    }

    function test_borrow_handsTheModelTheReservesOwnSolveNotTheCheckpoint() public {
        BorrowParams memory bp = _borrowParams(1000e18, _liqTick(10));
        uint256 solvedD = _leaveAStaleFlaggedCheckpoint();
        _setPairModel(new MockCapacityModelReportingD());
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(MockCapacityModelReportingD.MockCapacityModelSawD.selector, solvedD));
        pair.borrow(bp);
    }

    function test_getAvailableBorrow_handsTheModelTheSameSolveAsBorrow() public {
        int24 liqTick = _liqTick(10);
        uint256 solvedD = _leaveAStaleFlaggedCheckpoint();
        _setPairModel(new MockCapacityModelReportingD());
        vm.expectRevert(abi.encodeWithSelector(MockCapacityModelReportingD.MockCapacityModelSawD.selector, solvedD));
        IUniPoolPair(address(pair)).getAvailableBorrow(liqTick, true);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_moveLoanTick_handsTheModelTheReservesOwnSolveNotTheCheckpoint() public {
        int24 liqTick = _liqTick(10);
        BorrowParams memory bp = _borrowParams(1000e18, liqTick);
        vm.prank(borrower);
        (LoanId loanId,) = pair.borrowTracked(bp);
        uint256 solvedD = _leaveAStaleFlaggedCheckpoint();
        _setPairModel(new MockCapacityModelReportingD());
        MoveLoanTickParams memory params = MoveLoanTickParams({
            loanId: loanId, tick: liqTick + 1, maxCollateralIn: type(uint128).max, to: address(0), callbackData: ""
        });
        vm.prank(borrower);
        vm.expectRevert(abi.encodeWithSelector(MockCapacityModelReportingD.MockCapacityModelSawD.selector, solvedD));
        pair.moveLoanTick(params);
    }

    function _leaveAStaleFlaggedCheckpoint() internal returns (uint256 solvedD) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 precision0, uint64 precision1) =
            IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        bool ok;
        (solvedD, ok) = CryptoSwapMath._tryGetD(ann, gamma, r0 * precision0, r1 * precision1 * priceScale / WAD);
        assertTrue(ok, "setup: the reserves price");
        uint256 stale = solvedD - solvedD / 1e6;
        bytes32 stampSlot = bytes32(uint256(STORAGE_MAIN) + 4);
        vm.store(address(pair), stampSlot, vm.load(address(pair), stampSlot) | bytes32(CHECKPOINT_UNSOLVED << 64));
        vm.store(address(pair), bytes32(uint256(STORAGE_MAIN) + 9), bytes32(stale));
        (,,, uint256 checkpoint,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertEq(checkpoint, stale, "setup: the pair serves a flagged checkpoint that is not the reserves' own solve");
    }
}
