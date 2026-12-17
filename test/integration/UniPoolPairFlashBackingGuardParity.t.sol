// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;

/// @notice Places a LENT token1 order and cancels it — directly, or from inside a flash of token0. The cancel of a
/// grown lent order fronts the unrealized yield from the collective liquidity; the front is sized off token1's
/// _escrowExitPayoutBase / frontableCeiling. A flash of the OTHER token (token0) must leave every token1-side gate
/// byte-identical (the token-match guard returns 0 for the non-flashed side). If the guard were dropped, the token0
/// flash would inflate token1's backing and UNDER-BOOK the front.
contract CrossSideCancelActor is IUniPoolFlashBorrower, IERC165 {
    IUniPoolPair immutable PAIR;
    IERC20 immutable TOKEN0;
    uint256 public orderId;
    bool internal cancelInFlash;

    constructor(IUniPoolPair pair, IERC20 token0) {
        PAIR = pair;
        TOKEN0 = token0;
    }

    function placeLentOrderT1(int24 tick, uint128 amount) external {
        (orderId,) = PAIR.placeOrderTracked(false, tick, amount, true, address(0));
    }

    function cancelDirect() external {
        PAIR.cancelOrder(orderId, 0, false, address(0));
    }

    function cancelUnderToken0Flash(uint256 flashAmount) external {
        cancelInFlash = true;
        PAIR.flashLoan(address(TOKEN0), flashAmount, "");
        cancelInFlash = false;
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (cancelInFlash) {
            PAIR.cancelOrder(orderId, 0, false, address(0));
        }
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId;
    }
}

/// @notice Places a NON-LENT token1 wall, gets filled (owed token0 output), then COLLECTS — directly or from inside a
/// flash of the OUTPUT token (token0). The collect draws on `_fillPayoutBase` (gate #1). A same-side flash must leave
/// the collect byte-identical (its +A restores the exact as-if-no-flash backing); the payout itself is sized from
/// bucket accumulators, never balanceOf, and is
/// transfer-bounded.
contract FilledMakerCollectActor is IUniPoolFlashBorrower, IERC165 {
    IUniPoolPair immutable PAIR;
    IERC20 immutable TOKEN0;
    uint256 public orderId;
    bool internal collectInFlash;

    constructor(IUniPoolPair pair, IERC20 token0) {
        PAIR = pair;
        TOKEN0 = token0;
    }

    function placeToken1Wall(int24 tick, uint128 amount) external {
        (orderId,) = PAIR.placeOrderTracked(false, tick, amount, false, address(0));
    }

    function collectDirect() external {
        PAIR.collectOrder(orderId, address(0));
    }

    function collectUnderToken0Flash(uint256 flashAmount) external {
        collectInFlash = true;
        PAIR.flashLoan(address(TOKEN0), flashAmount, "");
        collectInFlash = false;
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        if (collectInFlash) {
            PAIR.collectOrder(orderId, address(0));
        }
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId;
    }
}

/// @title A flash of token X must leave EVERY gate on the NON-flashed side Y byte-identical (the token-match guard).
/// @notice The outstanding flash principal is added back at 5 balanceOf-derived reads, but ONLY for the flashed
/// token (UniPoolPairUtils._flashOutstanding returns 0 unless the queried token == the stored out-token). Without that
/// guard, a flash of token0 would inflate token1's backing and (a) mask a real token1 senior deficit and (b) under-book
/// the front a grown token1 exit must record — raiding token1's senior/non-lent floors with no frontedYield claim to
/// recover. These tests pin the cross-side invariance; removing the guard flips them.
contract UniPoolPairFlashBackingGuardParityTest is Test {
    uint256 constant RAY = 1e27;

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolPairFillHarness internal pair;
    CrossSideCancelActor internal actor;
    FilledMakerCollectActor internal maker;

    address internal borrower = address(0xB0B);
    address internal taker = address(0x7A4E);

    function setUp() public {
        address owner = address(this);
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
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
        (IUniPoolPair p,) = createOpenPair(
            factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, address(0xA11CE)
        );
        pair = UniPoolPairFillHarness(address(p));

        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        _zeroFees(address(factory), pairs);
        // enable token1 lending so the LENT order earns the token1 supply yield (grows above principal)
        vm.prank(address(factory));
        pair.setLendFactor(false, 10_000);
        // disable the per-tick lent-order admission cap so a large single lent order is admissible for the scenario
        vm.prank(address(factory));
        pair.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);

        actor = new CrossSideCancelActor(IUniPoolPair(address(pair)), IERC20(address(token0)));
        token1.mint(address(actor), 500_000e18);
        token0.mint(address(actor), 5_000_000e18); // for the token0 flash repay (fee == 0)
        vm.prank(address(actor));
        token1.approve(address(pair), type(uint256).max);

        maker = new FilledMakerCollectActor(IUniPoolPair(address(pair)), IERC20(address(token0)));
        token1.mint(address(maker), 500_000e18);
        token0.mint(address(maker), 5_000_000e18); // for the token0 (output-token) flash repay
        vm.prank(address(maker));
        token1.approve(address(pair), type(uint256).max);
    }

    function _fillMakerWall(uint128 swapIn) internal {
        token0.mint(taker, swapIn);
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        // token0-in / token1-out pushes the price up through the maker's token1 wall, filling it (maker owed token0)
        pair.swap(SwapParams({ amountIn: swapIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_fillPayoutBase_collectFilledDuringOutputTokenFlash_parity() public {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 1;
        vm.prank(address(maker));
        maker.placeToken1Wall(tick, 40_000e18);
        _fillMakerWall(400_000e18);

        uint256 snap = vm.snapshotState();

        uint256 balBefore = token0.balanceOf(address(maker));
        vm.prank(address(maker));
        maker.collectDirect();
        uint256 collectedNoFlash = token0.balanceOf(address(maker)) - balBefore;
        assertGt(collectedNoFlash, 0, "precondition: the filled wall pays token0 output on collect");

        vm.revertToState(snap);

        uint256 balBefore2 = token0.balanceOf(address(maker));
        vm.prank(address(maker));
        maker.collectUnderToken0Flash(1_000_000e18);
        uint256 collectedUnderFlash = token0.balanceOf(address(maker)) - balBefore2;

        assertEq(
            collectedUnderFlash,
            collectedNoFlash,
            "a flash of the OUTPUT token must not change the collected fill payout"
        );
    }

    function _placeGrownLentToken1Order(uint128 amount) internal {
        int24 tick = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, OnePercentGrid.GRID) + 20;
        vm.prank(address(actor));
        actor.placeLentOrderT1(tick, amount);
        // grow token1's supply index: borrow token1 against token0 collateral, accrue a year, never repay
        _borrowToken1(9000e18);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function _borrowToken1(uint128 amountOut) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m1 = IUniPoolPair(address(pair)).getInterestMultiplier1();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(false);
        uint256 price = (r0 * 1e18) / r1;
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice(price, m1, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 3;
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                owner: borrower,
                to: borrower,
                callbackData: "",
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                })
            })
        );
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_crossSide_token1CancelFront_unchangedByAToken0Flash() public {
        _placeGrownLentToken1Order(50_000e18);

        uint256 snap = vm.snapshotState();

        vm.prank(address(actor));
        actor.cancelDirect();
        int128 frontNoFlash = IUniPoolPair(address(pair)).getFrontedYield(false);
        assertGt(frontNoFlash, 0, "precondition: the token1 lent cancel fronted the unrealized growth");

        vm.revertToState(snap);

        vm.prank(address(actor));
        actor.cancelUnderToken0Flash(1_000_000e18);
        int128 frontUnderFlash = IUniPoolPair(address(pair)).getFrontedYield(false);

        assertEq(
            frontUnderFlash,
            frontNoFlash,
            "a token0 flash must NOT change the front a token1 exit books (token-match guard)"
        );
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_crossSide_token1CancelFront_invariantToToken0FlashSize(uint128 rawFlash) public {
        uint128 flashAmount = uint128(bound(uint256(rawFlash), 1e18, 1_500_000e18));
        _placeGrownLentToken1Order(50_000e18);

        uint256 snap = vm.snapshotState();
        vm.prank(address(actor));
        actor.cancelDirect();
        int128 frontNoFlash = IUniPoolPair(address(pair)).getFrontedYield(false);

        vm.revertToState(snap);
        vm.prank(address(actor));
        actor.cancelUnderToken0Flash(flashAmount);
        int128 frontUnderFlash = IUniPoolPair(address(pair)).getFrontedYield(false);

        assertEq(frontUnderFlash, frontNoFlash, "front invariant to token0 flash size");
    }

    /// @dev Lab-only zero swap fee. Production floors the static LP fee at `MIN_LP_SWAP_FEE_PIPS` (factory-side), so
    /// write the zero through the pair-side setter exactly as the factory would: this fixture isolates accounting
    /// from fee income.
    function _zeroFees(address factory_, IUniPoolPair[] memory ps) internal {
        for (uint256 i = 0; i < ps.length; i++) {
            vm.prank(factory_);
            ps[i].setFees(0, 0, 0, 0);
        }
    }
}
