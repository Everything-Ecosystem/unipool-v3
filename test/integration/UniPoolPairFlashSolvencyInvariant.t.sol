// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdInvariant } from "forge-std/StdInvariant.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LoanId, LoanParams, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import {
    DefaultPairConfig,
    ceilingCurvePairCreationConfig,
    defaultPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

/// @dev The fuzz actor. Drives arbitrary sequences of same-pair operations — plain and FLASH-WRAPPED — so the
/// invariant below can assert the pair stays solvent under any composition the flash enables. All flash principal is
/// pulled back (PULL); every op is funded from the actor's own large stash so the flash confers no funding advantage.
/// The point: prove the pair stays physically solvent by its OWN gates, with NO senior-floor belt
/// in the flash — i.e. the belt is provably redundant on correct code.
contract FlashSolvencyHandler is CommonBase, IUniPoolFlashBorrower, IERC165, IUniPoolSwapCallback {
    IUniPoolPair internal immutable PAIR;
    MockERC20 internal immutable T0;
    MockERC20 internal immutable T1;

    uint8 internal constant CB_NONE = 0;
    uint8 internal constant CB_SWAP = 1;
    uint8 internal constant CB_LEND = 2;
    uint8 internal constant CB_UNLEND = 3;
    uint8 internal cbMode;
    uint128 internal cbSwapAmt;
    bool internal cbSwapT0In;
    bool internal cbUnlendT0;
    uint128 internal cbUnlendShares;

    uint256 public ops;

    modifier tick() {
        unchecked {
            ++ops;
        }
        _;
    }

    constructor(IUniPoolPair pair, MockERC20 t0, MockERC20 t1) {
        PAIR = pair;
        T0 = t0;
        T1 = t1;
        t0.approve(address(pair), type(uint256).max);
        t1.approve(address(pair), type(uint256).max);
    }

    function _b(uint256 x, uint256 lo, uint256 hi) internal pure returns (uint128) {
        return uint128(lo + (x % (hi - lo + 1)));
    }

    // ---- plain (non-flash) actions: build up senior obligations + move the curve ----
    function lend(uint96 amt) external tick {
        PAIR.lendAssets(true, _b(amt, 1e18, 80_000e18), address(0));
    }

    function lendT1(uint96 amt) external tick {
        try PAIR.lendAssets(false, _b(amt, 1e18, 80_000e18), address(0)) { } catch { }
    }

    /// @dev Open a loan on side `t0` (collateral is the other token, drawn from our stash) so the borrowed side
    /// accrues UNREALIZED interest — the fuel that makes a later lent-exit FRONT. Without it the cross-side front
    /// path (the token-match guard's job) is never exercised.
    function borrow(uint96 amt, bool t0) external tick {
        uint128 amountOut = _b(amt, 1e18, 8000e18);
        (uint256 r0, uint256 r1) = PAIR.getReserves();
        int24 currentTick = t0
            ? PAIR.calcTickAtPrice(
                (r1 * 1e18) / r0, PAIR.getInterestMultiplier0(), PAIR.previewYieldAccumulator(true), true
            )
            : PAIR.calcTickAtPrice(
                (r0 * 1e18) / r1, PAIR.getInterestMultiplier1(), PAIR.previewYieldAccumulator(false), true
            );
        int24 liqTick = currentTick + PAIR.getTickBuffer() + 8;
        try PAIR.borrow(
            BorrowParams({
                isToken0: t0,
                owner: address(this),
                to: address(this),
                callbackData: "",
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                })
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(PAIR), lbBatch1);
        } catch { }
    }

    /// @dev Advance time and accrue — turns outstanding debt into unrealized supplier yield.
    function warp(uint16 d) external tick {
        vm.warp(vm.getBlockTimestamp() + (1 hours + (uint256(d) % uint256(45 days))));
        try PAIR.updateState() { } catch { }
    }

    function unlend(uint96 amt) external tick {
        (, uint128 held,) = PAIR.getSupplyPosition(address(this), true);
        if (held == 0) return;
        try PAIR.unlendShares(true, _b(amt, 1, held), address(0)) { } catch { }
    }

    function lendShares(uint96 amt) external tick {
        try PAIR.lendShares(true, _b(amt, 1e18, 80_000e18), address(0)) { } catch { }
    }

    function unlendAssets(uint96 amt) external tick {
        (uint128 raw,, uint256 value) = PAIR.getSupplyPosition(address(this), true);
        if (raw == 0 || value == 0) return;
        try PAIR.unlendAssets(true, _b(amt, 1, value), address(0)) { } catch { }
    }

    function swap(uint96 amt, bool t0In) external tick {
        _swap(_b(amt, 1e18, 60_000e18), t0In);
    }

    /// @dev Rest a limit order on either side (creates a senior `orderBalance`, later filled by swaps into a senior
    /// `fillClaimsOwed`) — this is the "other side" the flash's belt worried about; the invariant proves it stays
    /// backed regardless.
    function placeOrder(uint96 amt, bool isToken0, uint8 jit) external tick {
        (uint64 lnBase,,, uint16 rangeSize) = PAIR.getTickGrid();
        int24 spot = TickMath._calcTickAtPrice(
            UniPoolPairFillHarness(address(PAIR)).spotWad(),
            TickMath.Rounding.Down,
            TickMath._buildGrid(lnBase, rangeSize)
        );
        int16 off = int16(uint16(jit % 40)) + 10;
        int24 tick = isToken0 ? spot - off : spot + off;
        try PAIR.placeOrder(isToken0, tick, _b(amt, 1e18, 30_000e18), false, address(0)) returns (
            uint256, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), bookBatch);
        } catch { }
    }

    // ---- FLASH-wrapped actions: the stress cases (both sides move under a lowered balanceOf) ----
    function flashSwap(uint96 fAmt, uint96 sAmt, bool t0In) external tick {
        cbMode = CB_SWAP;
        cbSwapAmt = _b(sAmt, 1e18, 60_000e18);
        cbSwapT0In = t0In;
        PAIR.flashLoan(address(T0), _b(fAmt, 1e18, 200_000e18), "");
        cbMode = CB_NONE;
    }

    function flashSeqLend(uint96 fAmt) external tick {
        cbMode = CB_LEND;
        PAIR.flashLoan(address(T0), _b(fAmt, 1e18, 200_000e18), "");
        cbMode = CB_NONE;
    }

    /// @dev Flash token1 (the direction the base handler never took) and, in the callback, exit on the OTHER side
    /// (unlend token0). This is the CROSS-SIDE stress: a flash of Y while a token X gate is read — the case the
    /// token-match guard protects. The invariant below must hold that neither side's senior deficit appears.
    function flashT1CrossUnlend(uint96 fAmt, uint96 uAmt) external tick {
        (, uint128 held,) = PAIR.getSupplyPosition(address(this), true);
        cbMode = CB_UNLEND;
        cbUnlendT0 = true;
        cbUnlendShares = held == 0 ? 0 : _b(uAmt, 1, held);
        PAIR.flashLoan(address(T1), _b(fAmt, 1e18, 200_000e18), "");
        cbMode = CB_NONE;
    }

    /// @dev Flash token0 and, in the callback, exit on the OTHER side (unlend token1) — the mirror cross-side stress.
    function flashT0CrossUnlend(uint96 fAmt, uint96 uAmt) external tick {
        (, uint128 held,) = PAIR.getSupplyPosition(address(this), false);
        cbMode = CB_UNLEND;
        cbUnlendT0 = false;
        cbUnlendShares = held == 0 ? 0 : _b(uAmt, 1, held);
        PAIR.flashLoan(address(T0), _b(fAmt, 1e18, 200_000e18), "");
        cbMode = CB_NONE;
    }

    // ---- flash callback: compose on the SAME pair, then the pair PULLs the principal from our stash ----
    function onUniPoolFlashLoan(address, uint256 amount, uint256, bytes calldata) external {
        if (cbMode == CB_SWAP) {
            _swap(cbSwapAmt, cbSwapT0In);
        } else if (cbMode == CB_LEND) {
            try PAIR.lendAssets(true, uint128(amount), address(0)) { } catch { }
        } else if (cbMode == CB_UNLEND) {
            if (cbUnlendShares == 0) return;
            try PAIR.unlendShares(cbUnlendT0, cbUnlendShares, address(0)) { } catch { }
        }
    }

    // ---- swap callback: pay the input from our own stash (plain transfer, never a re-entrant accounting op) ----
    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        token.transfer(msg.sender, amount);
    }

    function _swap(uint128 amt, bool t0In) internal {
        if (amt == 0) return;
        try PAIR.swap(
            SwapParams({ amountIn: amt, amountOut: 0, isToken0Out: !t0In, to: address(this), callBackData: "" })
        ) { }
            catch { }
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IUniPoolSwapCallback).interfaceId || id == type(IERC165).interfaceId;
    }
}

/// @notice Stateful fuzz invariant: across arbitrary plain + flash-composed sequences the junior wedge holds on
/// both sides. This is the
/// pair-level guarantee that makes the flash's senior-floor DELTA belt redundant — the belt only ever fires on a pair
/// bug, and this invariant is the proper canary for such a bug.
/// @dev Bounded handler actions may legitimately revert (budget/liquidity limits) → tolerate reverts; only the
/// invariant assertions gate.
/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairFlashSolvencyInvariant is StdInvariant, Test {
    uint256 constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    FlashSolvencyHandler internal handler;

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = OnePercentGrid.TIER;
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
            factory, address(token0), address(token1), _tier(), 2_000_000e18, 1_000_000e18, lp, _pairConfig()
        );
        pair = UniPoolPairFillHarness(address(p));

        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        vm.prank(address(factory));
        pair.setLendFactor(false, 10_000);
        // remove the spread guard so fuzzed swaps move the curve freely (matches the fill fixture)
        IUniPoolPair[] memory tolOff = new IUniPoolPair[](1);
        tolOff[0] = IUniPoolPair(address(pair));
        factory.setSwapPriceToleranceBps(type(uint16).max, tolOff);

        handler = new FlashSolvencyHandler(IUniPoolPair(address(pair)), token0, token1);
        token0.mint(address(handler), 20_000_000e18); // large stash so ops are funded from own capital
        token1.mint(address(handler), 20_000_000e18);

        // fuzz ONLY the action entrypoints (not the flash/swap callbacks, which the pair drives)
        bytes4[] memory sels = new bytes4[](13);
        sels[0] = handler.lend.selector;
        sels[1] = handler.unlend.selector;
        sels[2] = handler.swap.selector;
        sels[3] = handler.placeOrder.selector;
        sels[4] = handler.flashSwap.selector;
        sels[5] = handler.flashSeqLend.selector;
        sels[6] = handler.lendT1.selector;
        sels[7] = handler.flashT1CrossUnlend.selector;
        sels[8] = handler.flashT0CrossUnlend.selector;
        sels[9] = handler.borrow.selector;
        sels[10] = handler.warp.selector;
        sels[11] = handler.lendShares.selector;
        sels[12] = handler.unlendAssets.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: sels }));
        targetContract(address(handler));
    }

    /// @notice The junior wedge (curve claim vs pricing reserve) stays sound on both sides.
    function invariant_wedgeBothSides() public view {
        _assertWedge(pair.ledger0(), "token0");
        _assertWedge(pair.ledger1(), "token1");
    }

    function _assertWedge(Ledger memory l, string memory side) internal view {
        // Junior wedge on the TRUE basis `reserveShares·L/RAY + reserveDust` — the value Mint prices LPs off
        // ({UniPoolPairSupplyIndex._lpPricingBasis}) — which must stay >= pricingReserve. Each reserve fold moves the
        // wedge by at most 1 wei against the pool (swap-out / burn ceil rounding) and one action drives at most two
        // adverse folds per side, so the accumulated drift is bounded by `2 * ops` — a proven, depth-invariant
        // slack, not the old empirical constant that a deep campaign always overran. This slack is NOT headroom for
        // a write-down bug: a floored `rsFloor` inverts the wedge by a fixed jump and is caught EXACTLY (tolerance
        // 0) by WriteDownJuniorSlice.testFuzz_wedgeHoldsAfterWriteDown.
        uint256 claim = (uint256(l.reserveShares) * l.supplyIndex) / RAY + l.reserveDust;
        uint256 slack = 64 + 2 * handler.ops();
        assertGe(claim + slack, l.pricingReserve, string.concat("WEDGE inverted beyond op-derived slack on ", side));
    }
}

/// forge-config: default.invariant.fail-on-revert = false
contract UniPoolPairFlashSolvencyInvariantCeilingCurve is UniPoolPairFlashSolvencyInvariant {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }
}
