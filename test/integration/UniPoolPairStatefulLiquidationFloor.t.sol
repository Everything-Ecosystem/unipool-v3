// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { LiquidationCascadeActions, LiquidationTally } from "./UniPoolPairStatefulLiquidationCascade.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract LiquidationFloorActions is LiquidationCascadeActions {
    uint256 public shocksPastALiveTick;
    uint256 public shockedTicksLiquidated;
    uint256 public shockedSidesParked;

    function priceShockThenLiquidateItsTick(bool isToken0, uint256 depthSeed) external {
        uint256 depth = bound(depthSeed, 1, LIQUIDATION_SHOCK_DEPTH);
        (bool found, int24 target) = liquidationTargetTick(isToken0, depth);
        uint232 version = found ? pairViews.getTickVersion(target, isToken0) : 0;
        uint256 shocks = liquidationShocks;
        for (uint256 i; i < 4 && liquidationShocks == shocks; ++i) {
            this.priceShock(isToken0, depthSeed);
        }
        if (!found || liquidationShocks == shocks) return;
        shocksPastALiveTick++;
        if (pairViews.getTickVersion(target, isToken0) > version) {
            shockedTicksLiquidated++;
            return;
        }
        _liquidationCensus();
        LiquidationResult memory full = pairViews.liquidate(type(uint256).max);
        _liquidationCensus();
        if (pairViews.getTickVersion(target, isToken0) > version) {
            shockedTicksLiquidated++;
        } else {
            assertTrue(
                isToken0 ? full.parked0 : full.parked1,
                "a shock left a live loan tick due, and a full liquidation neither settled it nor parked its side"
            );
            shockedSidesParked++;
        }
        _snap();
    }
}

contract LiquidationFloorHandler is LiquidationFloorActions {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        IUniPoolFactory factory,
        address admin
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initLiquidationCascade(factory, admin);
    }
}

abstract contract UniPoolPairStatefulLiquidationFloor is UniPoolPairStatefulWalk {
    LiquidationFloorHandler internal floors;

    function setUp() public override {
        super.setUp();
        _register(LiquidationCascadeActions.priceShock.selector, "bu");
        _register(LiquidationCascadeActions.liquidateDeep.selector, "u");
        _register(LiquidationCascadeActions.pauseDoors.selector, "u");
        _register(LiquidationCascadeActions.unpauseDoors.selector, "");
        _register(LiquidationCascadeActions.rampCurve.selector, "uuu");
        _register(LiquidationCascadeActions.stopCurveRamp.selector, "u");
        _register(LiquidationCascadeActions.restOnALoanTick.selector, "ubbu");
        _register(LiquidationCascadeActions.transferOrderToDelegateWhileOpen.selector, "u");
        _register(LiquidationCascadeActions.transferOrderDelegatedWhileOpen.selector, "u");
        _register(LiquidationCascadeActions.transferLiquidityPositionWhileOpen.selector, "uuuu");
        _register(LiquidationCascadeActions.distributeFeesWhileOpen.selector, "u");
        _register(LiquidationCascadeActions.crashPastTheLowestLoanWhileOpen.selector, "b");
        _register(LiquidationFloorActions.priceShockThenLiquidateItsTick.selector, "bu");
    }

    function invariant_aShockPastALiveLoanTickLiquidatesItOrParksItsSide() public {
        _assertEveryStatefulIdentity();
        floors.assertAFullLiquidationLeavesNoTickDue();
    }

    function afterInvariant() external view override {
        LiquidationTally memory tally = floors.liquidationTally();
        console.log("liquidated ticks token0 / token1:", tally.ticks0, tally.ticks1);
        console.log(
            "shocks past a live tick / its tick liquidated / its side parked:",
            floors.shocksPastALiveTick(),
            floors.shockedTicksLiquidated(),
            floors.shockedSidesParked()
        );
        if (floors.shocksPastALiveTick() == 0) return;
        assertGt(
            tally.ticks0 + tally.ticks1 + floors.shockedSidesParked(),
            0,
            "a run whose shocks crossed live loan ticks liquidated no tick and parked no side"
        );
    }

    function test_tour_shocksOnBothSidesLiquidateTheirTicks() public {
        floors.supplyLend(true, 10_000e18);
        floors.openLoan(true, 500_000e18, 40);
        floors.openLoan(true, 300_000e18, 30);
        floors.openLoan(false, 200_000e18, 12);
        floors.openLoan(false, 150_000e18, 20);
        assertEq(floors.loansOpened(), 4, "arrangement: the four loans did not open");

        _shockUntilATickIsCrossed(true);
        _shockUntilATickIsCrossed(false);

        LiquidationTally memory tally = floors.liquidationTally();
        assertEq(floors.shocksPastALiveTick(), 2, "a shock on each side crossed a live loan tick");
        assertEq(floors.shockedTicksLiquidated(), 2, "both shocked ticks were liquidated");
        assertGt(tally.ticks0, 0, "no token0 loan tick was liquidated");
        assertGt(tally.ticks1, 0, "no token1 loan tick was liquidated");
        _assertEveryStatefulIdentity();
        floors.assertAFullLiquidationLeavesNoTickDue();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyShockPastALiveTickLiquidatesItOrParksItsSide() public {
        _walk(_walkSeed(), 96, 16);
        assertGt(floors.shocksPastALiveTick(), 0, "the walk shocked no live loan tick");
        assertGt(floors.liquidationTally().ticks0 + floors.liquidationTally().ticks1, 0, "the walk liquidated no tick");
    }

    function _walkSeed() internal pure virtual returns (uint256 seed_);

    function _shockUntilATickIsCrossed(bool isToken0) internal {
        uint256 crossed = floors.shocksPastALiveTick();
        for (uint256 i; i < 8 && floors.shocksPastALiveTick() == crossed; ++i) {
            floors.priceShockThenLiquidateItsTick(isToken0, 1);
        }
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        floors.assertAFullLiquidationLeavesNoTickDue();
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        floors = new LiquidationFloorHandler(pair, token0, token1, IUniPoolFactory(address(factory)), owner);
        handler_ = floors;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory inherited = super._handlerSelectors();
        bytes4[] memory added = _floorSelectors();
        selectors_ = new bytes4[](inherited.length + added.length);
        for (uint256 i; i < inherited.length; ++i) {
            selectors_[i] = _pauseAware(inherited[i]);
        }
        for (uint256 i; i < added.length; ++i) {
            selectors_[inherited.length + i] = added[i];
        }
    }

    function _floorSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](21);
        selectors_[0] = LiquidationCascadeActions.priceShock.selector;
        selectors_[1] = LiquidationFloorActions.priceShockThenLiquidateItsTick.selector;
        selectors_[2] = LiquidationFloorActions.priceShockThenLiquidateItsTick.selector;
        selectors_[3] = LiquidationFloorActions.priceShockThenLiquidateItsTick.selector;
        selectors_[4] = LiquidationCascadeActions.liquidateDeep.selector;
        selectors_[5] = LiquidationCascadeActions.liquidateDeep.selector;
        selectors_[6] = LiquidationCascadeActions.pauseDoors.selector;
        selectors_[7] = LiquidationCascadeActions.unpauseDoors.selector;
        selectors_[8] = LiquidationCascadeActions.rampCurve.selector;
        selectors_[9] = LiquidationCascadeActions.stopCurveRamp.selector;
        selectors_[10] = LiquidationCascadeActions.restOnALoanTick.selector;
        selectors_[11] = LiquidationCascadeActions.restOnALoanTick.selector;
        selectors_[12] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[13] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[14] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[15] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[16] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[17] = UniPoolPairInvariantHandler.moveLoan.selector;
        selectors_[18] = UniPoolPairInvariantHandler.transferLoanToDelegate.selector;
        selectors_[19] = UniPoolPairInvariantHandler.toggleCollateralLend.selector;
        selectors_[20] = UniPoolPairInvariantHandler.supplyLend.selector;
    }

    function _pauseAware(bytes4 selector) internal pure returns (bytes4 selector_) {
        if (selector == UniPoolPairInvariantHandler.transferOrderToDelegate.selector) {
            return LiquidationCascadeActions.transferOrderToDelegateWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.transferOrderDelegated.selector) {
            return LiquidationCascadeActions.transferOrderDelegatedWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.transferLiquidityPosition.selector) {
            return LiquidationCascadeActions.transferLiquidityPositionWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.distributeFees.selector) {
            return LiquidationCascadeActions.distributeFeesWhileOpen.selector;
        }
        if (selector == UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector) {
            return LiquidationCascadeActions.crashPastTheLowestLoanWhileOpen.selector;
        }
        selector_ = selector;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 64
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulLiquidationFloorUnguardedTest is UniPoolPairStatefulLiquidationFloor {
    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 81;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 64
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulLiquidationFloorProductionGuardTest is UniPoolPairStatefulLiquidationFloor {
    function test_setUp_thePairKeepsTheProductionSwapPriceGuard() public view {
        assertEq(
            _pairViews().getSwapPriceToleranceBps(),
            DefaultPairConfig.SWAP_PRICE_TOLERANCE_BPS,
            "the cascade runs under the default ten percent swap price guard"
        );
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 82;
    }
}
