// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { CommonBase } from "forge-std/Base.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { TickGrid } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import {
    Act,
    LentExitAfterDebtActs,
    LentExitAfterDebtBundler,
    Outcome,
    Step,
    UniPoolPairLentExitAfterDebtDoorFixture,
    defaultCurve,
    extremeCurve,
    flatCurve
} from "./UniPoolPairLentExitAfterDebtFixture.t.sol";

abstract contract LentExitAfterDebtBundleCheck {
    using LentExitAfterDebtActs for Act;

    uint256 internal constant MAX_STEPS = 8;
    uint16 internal constant DEFAULT_LEND_BORROW_BPS = 9000;

    function _randomSteps(uint256 seed, uint256 length) internal pure returns (Step[] memory steps_) {
        steps_ = new Step[](length);
        for (uint256 i; i < length; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            uint256 pick = r % 29;
            Act act = pick < 8
                ? Act(pick + 1)
                : pick < 24
                    ? Act(pick + 1)
                    : pick == 24
                        ? Act.ROUTER_LEVERAGE
                        : pick == 25
                            ? Act.MARGIN_FLOW
                            : pick == 26 ? Act.MOVE_COLLATERAL_LOAN : pick == 27 ? Act.LEND_COLLATERAL : Act.BORROW;
            steps_[i] = Step({ act: act, isToken0: (r >> 8) & 1 == 0, sizedByView: (r >> 9) & 1 == 0, amount: 0 });
        }
    }

    function _checkBundle(LentExitAfterDebtBundler bundler, uint16 bps)
        internal
        view
        returns (uint256 violations_, uint256 closedExits_, string memory first_)
    {
        uint256 n = bundler.count();
        for (uint256 i; i < n; ++i) {
            Outcome memory o = bundler.outcome(i);
            if (!o.act.exits()) continue;
            bool closed = o.bookedBefore && bps != 0;
            string memory fault = closed ? _closedFault(o) : _openFault(o);
            if (closed) ++closedExits_;
            if (bytes(fault).length != 0) {
                if (violations_ == 0) {
                    first_ = string.concat(o.act.name(), closed ? " (fenced): " : " (open): ", fault);
                }
                ++violations_;
            }
        }
    }

    function _closedFault(Outcome memory o) internal pure returns (string memory fault_) {
        Act a = o.act;
        if (o.views.capacity != 0 || o.views.maxShares != 0 || o.views.maxAssets != 0) return "a view quotes an exit";
        if (o.views.maxRedeem != 0 || o.views.maxWithdraw != 0 || o.views.deliverable != 0) {
            return "a satellite or adapter view quotes an exit";
        }
        bool collateralExit = a == Act.UNLEND_COLLATERAL || a == Act.UNLEND_COLLATERALS
            || (a >= Act.REPAY_FULL && a <= Act.REPAY_PARTIAL);
        if (collateralExit && o.pre.loanShares == 0) return "";
        bool orderExit = a == Act.CANCEL || a == Act.CANCEL_FOR_CASH || a == Act.EXIT_ORDERS;
        if (orderExit && o.pre.orderPrincipal == 0) return "";
        if (a == Act.SWAP || a == Act.FILL_TICK || a == Act.FILL_TICKS) {
            if (o.post.lentOrder != o.pre.lentOrder) return "a lent order filled";
            if (a == Act.SWAP && o.ok && !_quoted(o)) return "the swap missed its quote";
            return "";
        }
        bool collateralDoor = a == Act.UNLEND_COLLATERAL || a == Act.UNLEND_COLLATERALS
            || (a >= Act.REPAY_FULL && a <= Act.REPAY_PARTIAL);
        if (collateralDoor && o.pre.loanShares == 0) return "";
        if (o.post.cash != o.pre.cash) return "lent value left in cash";
        bool refusedFirst = a == Act.UNLEND_SHARES || a == Act.UNLEND_ASSETS || a == Act.REDEEM || a == Act.WITHDRAW;
        if (refusedFirst && (o.ok || o.selector != IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector)) {
            return "the fence is not the first refusal";
        }
        bool reHomes = a == Act.CANCEL || a == Act.EXIT_ORDERS || a == Act.REPAY_FULL || a == Act.REPAY_PARTIAL;
        if (!reHomes && o.ok && !(a == Act.DEALLOCATE && o.out == 0)) return "the exit went through";
        if (reHomes && o.ok && o.post.shares < o.pre.shares) return "a re-home burned shares";
    }

    function _openFault(Outcome memory o) internal pure returns (string memory fault_) {
        if (!o.ok && o.selector == IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector) {
            return "the fence refused an exit it does not cover";
        }
        if (o.act == Act.SWAP && o.ok && !_quoted(o)) return "the swap missed its quote";
    }

    function _quoted(Outcome memory o) internal pure returns (bool quoted_) {
        uint256 received = o.post.cash - o.pre.cash;
        quoted_ = received == o.views.simulated && o.views.quote == o.views.quoterQuote
            && (o.views.settlePending || received == o.views.quote);
    }
}

contract LentExitAfterDebtHandler is CommonBase, StdUtils, LentExitAfterDebtBundleCheck {
    LentExitAfterDebtBundler internal immutable BUNDLER;
    IUniPoolPair internal immutable PAIR;
    IUniPoolFactory internal immutable FACTORY;
    address internal immutable OWNER;
    TickGrid internal immutable GRID;

    uint16 public bps = 9000;
    uint256 public bundles;
    uint256 public closedExits;
    uint256 public violations;
    string public firstViolation;

    constructor(LentExitAfterDebtBundler bundler, IUniPoolPair pair, IUniPoolFactory factory, address owner) {
        (BUNDLER, PAIR, FACTORY, OWNER) = (bundler, pair, factory, owner);
        (uint64 lnBase,,, uint16 rangeSize) = pair.getTickGrid();
        GRID = TickMath._buildGrid(lnBase, rangeSize);
    }

    function bundle(uint256 seed, uint256 length) external {
        BUNDLER.run(_randomSteps(seed, bound(length, 1, MAX_STEPS)));
        (uint256 found, uint256 closed, string memory first) = _checkBundle(BUNDLER, bps);
        ++bundles;
        closedExits += closed;
        if (found != 0 && violations == 0) firstViolation = first;
        violations += found;
    }

    function setLendBorrowBps(uint256 seed) external {
        bps = [uint16(0), 5000, 9000, 10_000][seed % 4];
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = PAIR;
        vm.prank(OWNER);
        FACTORY.setLendBorrowBps(bps, pairs);
    }

    function warp(uint256 seconds_) external {
        vm.warp(vm.getBlockTimestamp() + bound(seconds_, 1, 3 days));
        vm.roll(vm.getBlockNumber() + 1);
    }

    function replenish(uint256 seed) external {
        bool x = seed & 1 == 0;
        uint128 amount = uint128(bound(seed >> 1, 1000e18, 20_000e18));
        try BUNDLER.lend(x, x ? amount : amount / 2) { } catch { }
        int24 tick = _wallTick(x);
        (uint256 onTick, uint256 inRange) = PAIR.getAvailableLentOrder(tick, x);
        uint256 order = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), x ? 4000e18 : 2000e18);
        if (order > 1e18) {
            try BUNDLER.placeLentOrder(x, tick, uint128(order)) { } catch { }
        }
        int24 loanTick = _liquidationTick(!x, 40);
        try BUNDLER.openCollateralLoan(x, loanTick, x ? 500e18 : 1000e18, loanTick + 4) { } catch { }
    }

    function _wallTick(bool x) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = PAIR.getPriceBand();
        tick_ = x
            ? TickMath._calcTickAtPrice(priceSell, TickMath.Rounding.Down, GRID) - 1
            : TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Up, GRID) + 1;
    }

    function _liquidationTick(bool isToken0, int24 margin) internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = PAIR.getReserves();
        uint256 price = isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1;
        uint256 multiplier = isToken0 ? PAIR.getInterestMultiplier0() : PAIR.getInterestMultiplier1();
        tick_ = PAIR.calcTickAtPrice(price, multiplier, PAIR.previewYieldAccumulator(isToken0), true)
            + PAIR.getTickBuffer() + margin;
    }
}

abstract contract UniPoolPairLentExitAfterDebtBundlesTest is
    UniPoolPairLentExitAfterDebtDoorFixture,
    LentExitAfterDebtBundleCheck
{
    function testFuzz_bundle_noLentValueOfATokenBorrowedEarlierInTheTransactionLeavesInCash(
        uint256 seed,
        uint256 length,
        uint256 bpsSeed
    ) public {
        uint16 bps = [uint16(0), 5000, 9000, 10_000][bpsSeed % 4];
        _setLendBorrowBps(bps);
        bundler.run(_randomSteps(seed, bound(length, 2, MAX_STEPS)));
        (uint256 violations,, string memory first) = _checkBundle(bundler, bps);
        assertEq(violations, 0, first);
        _check("bundle");
    }

    function testFuzz_bundle_aBorrowFirstFencesEveryLaterExitOfItsToken(uint256 seed, uint256 length, bool x) public {
        Step[] memory steps = _randomSteps(seed, bound(length, 2, MAX_STEPS));
        steps[0] = Step({ act: Act.BORROW, isToken0: x, sizedByView: false, amount: 0 });
        bundler.run(steps);
        assertTrue(bundler.outcome(0).ok, "the first borrow is booked");
        (uint256 violations,, string memory first) = _checkBundle(bundler, DEFAULT_LEND_BORROW_BPS);
        assertEq(violations, 0, first);
        _check("bundle");
    }
}

abstract contract UniPoolPairLentExitAfterDebtInvariantTest is UniPoolPairLentExitAfterDebtDoorFixture {
    LentExitAfterDebtHandler internal handler;

    function setUp() public virtual override {
        super.setUp();
        handler = new LentExitAfterDebtHandler(bundler, _p(), IUniPoolFactory(address(factory)), owner);
        bytes4[] memory selectors = new bytes4[](4);
        selectors[0] = LentExitAfterDebtHandler.bundle.selector;
        selectors[1] = LentExitAfterDebtHandler.setLendBorrowBps.selector;
        selectors[2] = LentExitAfterDebtHandler.warp.selector;
        selectors[3] = LentExitAfterDebtHandler.replenish.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function invariant_noLentValueOfATokenBorrowedEarlierInTheTransactionLeavesInCash() public view {
        assertEq(handler.violations(), 0, handler.firstViolation());
    }

    function invariant_poolIsNeverShort() public {
        _check("invariant");
    }
}

/// forge-config: default.fuzz.runs = 512
/// forge-config: ci.fuzz.runs = 512
contract UniPoolPairLentExitAfterDebtBundlesDefaultCurveCurveModelTest is UniPoolPairLentExitAfterDebtBundlesTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.fuzz.runs = 512
/// forge-config: ci.fuzz.runs = 512
contract UniPoolPairLentExitAfterDebtBundlesFlatCurveCurveModelTest is UniPoolPairLentExitAfterDebtBundlesTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = flatCurve();
    }
}

/// forge-config: default.fuzz.runs = 512
/// forge-config: ci.fuzz.runs = 512
contract UniPoolPairLentExitAfterDebtBundlesExtremeCurveCurveModelTest is UniPoolPairLentExitAfterDebtBundlesTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 15
contract UniPoolPairLentExitAfterDebtInvariantDefaultCurveCurveModelTest is UniPoolPairLentExitAfterDebtInvariantTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 15
contract UniPoolPairLentExitAfterDebtInvariantFlatCurveCurveModelTest is UniPoolPairLentExitAfterDebtInvariantTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = flatCurve();
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 15
contract UniPoolPairLentExitAfterDebtInvariantExtremeCurveCurveModelTest is UniPoolPairLentExitAfterDebtInvariantTest {
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = extremeCurve();
    }
}

/// forge-config: default.fuzz.runs = 512
/// forge-config: ci.fuzz.runs = 512
contract UniPoolPairLentExitAfterDebtBundlesPastBudgetDefaultCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtBundlesTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }

    function _pastBudget() internal pure override returns (bool pastBudget_) {
        pastBudget_ = true;
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 15
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 15
contract UniPoolPairLentExitAfterDebtInvariantPastBudgetDefaultCurveCurveModelTest is
    UniPoolPairLentExitAfterDebtInvariantTest
{
    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }

    function _pastBudget() internal pure override returns (bool pastBudget_) {
        pastBudget_ = true;
    }
}
