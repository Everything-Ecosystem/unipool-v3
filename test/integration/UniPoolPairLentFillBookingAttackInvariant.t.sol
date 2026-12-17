// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    InterestParams,
    LoanInfo,
    OrderFilledData,
    OrderValue,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolFactoryConstants as Constants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { CurvePreset, CurvePresets } from "../gas/fixtures/CurvePresets.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { LentFillBookingHandler } from "./UniPoolPairLentFillBookingInvariant.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract LentFillBookingAttackHandler is LentFillBookingHandler {
    using FixedPointMathLib for uint256;

    UniPoolFactory internal factory;

    uint256 public numKnob;
    uint256 public numDonate;
    uint256 public numSwapWalls;
    uint256 public wallsCompared;
    uint256 public grownWallsCompared;
    uint256 public exitsRefused;
    uint256 public exitsShortPaid;
    uint256 public exitsWhole;
    uint256 public swapsRecorded;
    uint256 public lentFillsSeen;

    struct WallFill {
        uint256 orderId;
        uint256 filled;
        bool whole;
    }

    constructor(UniPoolFactory factory_, UniPoolPairFillHarness pair_, MockERC20 token0_, MockERC20 token1_)
        LentFillBookingHandler(pair_, token0_, token1_)
    {
        factory = factory_;
    }

    function h_knob(uint256 seed) external act {
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = _views();
        uint16[7] memory rates = [uint16(0), 1, 2, 100, 5000, 9000, 10_000];
        uint16[4] memory limits = [uint16(8500), 1000, 5000, 9999];
        uint24[4] memory cuts = [uint24(150_000), 0, 500_000, 900_000];
        uint256 which = seed % 3;
        if (which == 0) {
            try factory.setLendBorrowBps(rates[(seed >> 8) % 7], pairs) { } catch { }
        } else if (which == 1) {
            try factory.setBorrowLimitBps(limits[(seed >> 8) % 4], pairs) { } catch { }
        } else {
            PairToken[] memory t0 = new PairToken[](1);
            t0[0] = PairToken({ pair: _views(), isToken0: true });
            try factory.setInterestRates(
                InterestParams({
                    protocolInterestFeePips: cuts[(seed >> 8) % 4],
                    optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                    interestRateBaseBps: DefaultPairConfig.INTEREST_RATE_BASE_BPS,
                    interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
                    interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
                }),
                t0
            ) { }
                catch { }
        }
        ++numKnob;
    }

    function h_donate(uint256 amountSeed) external act {
        uint256 amount = bound(amountSeed, 1, 50e18);
        token0.mint(address(this), amount);
        token0.transfer(address(pair), amount);
        ++numDonate;
    }

    function h_swapWalls(uint256 amountSeed) external act {
        uint128 amountIn = uint128(bound(amountSeed, 1e15, 400e18));
        _settle();
        uint256 snap = vm.snapshotState();
        (bool ok, WallFill[] memory fills, uint256 n) = _swapRecording(amountIn);
        vm.revertToState(snap);
        if (!ok) return;
        uint256 compared;
        uint256 grown;
        bool violated;
        for (uint256 i; i < n; ++i) {
            ++compared;
            if (_isGrown(fills[i].orderId)) ++grown;
            if (!_handTakesAndApplies(fills[i])) {
                violated = true;
                break;
            }
        }
        vm.revertToStateAndDelete(snap);
        ++swapsRecorded;
        lentFillsSeen += n;
        wallsCompared += compared;
        grownWallsCompared += grown;
        if (violated) ++handViolations;
        token1.mint(address(this), amountIn);
        PassStart memory s = _passStart();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        ) { }
            catch { }
        _passEnd(s);
        ++numSwapWalls;
    }

    function exitAll() external {
        for (uint256 i; i < loans.length; ++i) {
            LoanInfo memory loan = _views().getLoan(LoanBook.batchOf(address(pair), loans[i]), loans[i]);
            if (loan.owner == address(0)) continue;
            token0.mint(
                address(this), Repay._calcAmountToRepay(loan.scaledDebt, _views().getInterestMultiplier0()) + 1e18
            );
            try pair.repay(
                RepayParams({
                    loanId: loans[i],
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                }),
                LoanBook.batchOf(address(pair), loans[i])
            ) returns (
                bool, uint256, bytes memory batch
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), batch);
            } catch { }
        }
        _settle();
        for (uint256 i; i < orderIds.length; ++i) {
            uint256 value = _resting(orderIds[i]);
            if (value == 0) continue;
            uint256 before = token0.balanceOf(address(this));
            try pair.cancelOrder(
                orderIds[i], 0, true, address(0), OrderBook.batchOf(address(pair), orderIds[i])
            ) returns (
                uint256, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
                if (token0.balanceOf(address(this)) - before < value) ++exitsShortPaid;
                else ++exitsWhole;
            } catch {
                ++exitsRefused;
            }
            if (_S(true) < 0 || _S(false) < 0) ++shortViolations;
        }
        (, uint128 shares, uint256 supplied) = _views().getSupplyPosition(address(this), true);
        if (shares != 0) {
            uint256 before = token0.balanceOf(address(this));
            try pair.unlendShares(true, shares, address(this)) {
                if (token0.balanceOf(address(this)) - before < supplied) ++exitsShortPaid;
                else ++exitsWhole;
            } catch {
                ++exitsRefused;
            }
            if (_S(true) < 0 || _S(false) < 0) ++shortViolations;
        }
    }

    function _swapRecording(uint128 amountIn) internal returns (bool ok_, WallFill[] memory fills_, uint256 n_) {
        token1.mint(address(this), amountIn);
        vm.recordLogs();
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: address(this), callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
        Vm.Log[] memory logs = vm.getRecordedLogs();
        fills_ = new WallFill[](logs.length);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length < 2 || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (!d.inputIsToken0 || !d.isLent) continue;
            uint256 id = orderAt[int24(int256(uint256(logs[i].topics[1])) >> 232)];
            if (id == 0) continue;
            fills_[n_] = WallFill({ orderId: id, filled: d.filledInput, whole: d.remainingFactorAfter == 0 });
            ++n_;
        }
    }

    function _handTakesAndApplies(WallFill memory f) internal returns (bool takes_) {
        OrderValue memory v = OrderBook.getOrderValue(IUniPoolPairViews(address(pair)), f.orderId);
        if (v.value == 0) return false;
        uint256 more = v.principal == 0 ? TOLERANCE : TOLERANCE * v.value.divUp(v.principal);
        uint256 ask = f.whole ? 0 : f.filled.zeroFloorSub(more);
        if (!f.whole && ask == 0) return true;
        try pair.cancelOrder(f.orderId, ask, true, address(0), OrderBook.batchOf(address(pair), f.orderId)) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            takes_ = true;
        } catch { }
    }
}

abstract contract LentFillBookingAttackInvariantTest is BackingSurplusOracle {
    address internal owner = address(this);
    address internal lp = address(0xA11CE);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    LentFillBookingAttackHandler internal handler;

    function _curve() internal pure virtual returns (uint256 index_);

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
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
        token0.mint(owner, 1000e18);
        token1.mint(owner, 500e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        CurvePreset memory curve = CurvePresets.every()[_curve()];
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = curve.ann;
        config.curve.gamma = curve.gamma;
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            10_000,
            1000e18,
            500e18,
            lp,
            atMinTickBuffer(factory, 10_000, config)
        );
        pair = UniPoolPairFillHarness(address(p));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = p;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
        vm.startPrank(address(factory));
        p.setLentOrderFactor(Constants.MAX_LENT_ORDER_FACTOR_BPS);
        p.setLendFactor(true, 30_000);
        vm.stopPrank();

        handler = new LentFillBookingAttackHandler(factory, pair, token0, token1);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(handler));
        bytes4[] memory selectors = new bytes4[](22);
        selectors[0] = LentFillBookingHandler.h_place.selector;
        selectors[1] = LentFillBookingHandler.h_place.selector;
        selectors[2] = LentFillBookingHandler.h_place.selector;
        selectors[3] = LentFillBookingHandler.h_lend.selector;
        selectors[4] = LentFillBookingHandler.h_unlend.selector;
        selectors[5] = LentFillBookingHandler.h_borrow.selector;
        selectors[6] = LentFillBookingHandler.h_borrow.selector;
        selectors[7] = LentFillBookingHandler.h_borrow.selector;
        selectors[8] = LentFillBookingHandler.h_repay.selector;
        selectors[9] = LentFillBookingHandler.h_warp.selector;
        selectors[10] = LentFillBookingHandler.h_warp.selector;
        selectors[11] = LentFillBookingHandler.h_liquidate.selector;
        selectors[12] = LentFillBookingAttackHandler.h_swapWalls.selector;
        selectors[13] = LentFillBookingAttackHandler.h_swapWalls.selector;
        selectors[14] = LentFillBookingAttackHandler.h_swapWalls.selector;
        selectors[15] = LentFillBookingHandler.h_fillTick.selector;
        selectors[16] = LentFillBookingHandler.h_fillTick.selector;
        selectors[17] = LentFillBookingHandler.h_cancel.selector;
        selectors[18] = LentFillBookingAttackHandler.h_knob.selector;
        selectors[19] = LentFillBookingAttackHandler.h_knob.selector;
        selectors[20] = LentFillBookingAttackHandler.h_donate.selector;
        selectors[21] = LentFillBookingHandler.h_lend.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_poolIsNeverShort() public {
        _check("invariant");
        assertEq(handler.shortViolations(), 0, "a step left the pool short");
    }

    function invariant_positiveFrontStaysWithinTheReceivable() public view {
        assertEq(handler.receivableViolations(), 0, "a step booked a front past the supplier receivable");
    }

    function invariant_noPassBooksPastThePostFillSideCap() public view {
        assertEq(handler.capViolations(), 0, "a pass booked past the post-fill side cap");
    }

    function invariant_noLentFillExitsMoreThanTheHandCancelsAfterTheWallsAbove() public view {
        assertEq(handler.handViolations(), 0, "a lent fill paid more than the hand cancel of the same order");
    }

    function afterInvariant() external {
        emit log_named_uint("passes", handler.passes());
        emit log_named_uint("passes within the cap", handler.passesWithinCap());
        emit log_named_uint("swap walls compared with hand cancels", handler.wallsCompared());
        emit log_named_uint("of which grown", handler.grownWallsCompared());
        emit log_named_uint("swaps recorded", handler.swapsRecorded());
        emit log_named_uint("lent fills seen in swaps", handler.lentFillsSeen());
        emit log_named_uint("fillTicks compared with a hand cancel", handler.lentFillsCompared());
        emit log_named_uint("knob changes", handler.numKnob());
        emit log_named_uint("donations", handler.numDonate());
        emit log_named_uint("multi-wall swaps", handler.numSwapWalls());
        emit log_named_uint("liquidations", handler.numLiquidate());
        handler.exitAll();
        emit log_named_uint("exits whole once every loan is repaid", handler.exitsWhole());
        assertEq(handler.exitsRefused(), 0, "a lender cannot leave in cash once every loan is repaid");
        assertEq(handler.exitsShortPaid(), 0, "a lender left with less than its value once every loan is repaid");
        assertEq(handler.shortViolations(), 0, "the exits left the pool short");
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingAttackFlatCurveModelInvariantTest is LentFillBookingAttackInvariantTest {
    function _curve() internal pure override returns (uint256 index_) { }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 48
/// forge-config: default.invariant.fail-on-revert = false
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
/// forge-config: ci.invariant.fail-on-revert = false
contract UniPoolPairLentFillBookingAttackConcentratedCurveModelInvariantTest is LentFillBookingAttackInvariantTest {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 7;
    }
}
