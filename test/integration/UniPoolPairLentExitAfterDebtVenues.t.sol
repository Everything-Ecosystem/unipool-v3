// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, TickGrid } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { MAX_A, MAX_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import {
    LentExitBypassScenarioTests,
    LentExitBypassScenarios,
    Op,
    Trace
} from "./UniPoolPairLentExitAfterDebtAttack.t.sol";
import { defaultCurve } from "./UniPoolPairLentExitAfterDebtFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

function ceilingCurve() pure returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_) {
    (ann_, gamma_, lpFeePips_, protocolFeePips_) = (uint64(MAX_A), uint64(MAX_GAMMA), 0, 0);
}

abstract contract UniPoolPairLentExitAfterDebtVenueFixture is LentExitBypassScenarios {
    address internal constant VENUE_FEE_COLLECTOR = address(0xFEE);
    address internal constant VENUE_LP = address(0xA11CE);
    uint256 internal constant GENESIS0 = 2_000_000;
    uint256 internal constant GENESIS1 = 1_000_000;

    UniPoolFactory internal venueFactory;
    UniPoolPairFillHarness internal venuePair;
    DecimalMockERC20 internal venueToken0;
    DecimalMockERC20 internal venueToken1;
    TickGrid internal venueGrid;

    function setUp() public virtual {
        _deployVenue();
        _deployAttacker();
        replan();
        Op[] memory lend = new Op[](1);
        lend[0] = Op.LEND;
        attacker.run(true, lend, false);
        attacker.run(false, lend, false);
        replan();
        _check("setup");
    }

    function _decimals() internal pure virtual returns (uint8 decimals0_, uint8 decimals1_);

    function _curve()
        internal
        pure
        virtual
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_);

    function _deployVenue() internal {
        (uint8 decimals0, uint8 decimals1) = _decimals();
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (venueToken0, venueToken1) = address(a) < address(b) ? (a, b) : (b, a);
        venueToken0.setDecimals(decimals0);
        venueToken1.setDecimals(decimals1);
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), address(this));
        venueFactory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            VENUE_FEE_COLLECTOR,
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        uint128 genesis0 = _amount(true, GENESIS0);
        uint128 genesis1 = _amount(false, GENESIS1);
        venueToken0.mint(address(this), genesis0);
        venueToken1.mint(address(this), genesis1);
        venueToken0.approve(address(venueFactory), type(uint256).max);
        venueToken1.approve(address(venueFactory), type(uint256).max);
        (IUniPoolPair created,) = createOpenPairWithConfig(
            venueFactory,
            address(venueToken0),
            address(venueToken1),
            OnePercentGrid.TIER,
            genesis0,
            genesis1,
            VENUE_LP,
            _venueConfig()
        );
        venuePair = UniPoolPairFillHarness(address(created));
        (uint64 lnBase,,, uint16 rangeSize) = created.getTickGrid();
        venueGrid = TickMath._buildGrid(lnBase, rangeSize);
        vm.prank(address(venueFactory));
        created.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        IUniPoolPair[] memory pairs = _venuePairs();
        venueFactory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        venueFactory.setMaxBorrowPerTickAndRange(200_000, 100_000, pairs);
    }

    function _venueConfig() internal pure returns (PairCreationConfig memory config_) {
        config_ = unguardedPairCreationConfig();
        (uint64 ann, uint64 gamma, uint24 lpFeePips, uint24 protocolFeePips) = _curve();
        (config_.curve.ann, config_.curve.gamma) = (ann, gamma);
        if (lpFeePips != 0) {
            (config_.fees.lpSwapFeePips, config_.fees.protocolSwapFeePips) = (lpFeePips, protocolFeePips);
        }
    }

    function _venuePairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(venuePair));
    }

    function _venue() internal view override returns (IUniPoolPair venue_) {
        venue_ = IUniPoolPair(address(venuePair));
    }

    function _mintTo(bool isToken0, address to, uint256 amount) internal override {
        (isToken0 ? venueToken0 : venueToken1).mint(to, amount);
    }

    function _unit(bool isToken0) internal view override returns (uint256 unit_) {
        unit_ = 10 ** (isToken0 ? venueToken0 : venueToken1).decimals();
    }

    function _orderTick(bool isToken0) internal view override returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = _venue().getPriceBand();
        tick_ = isToken0
            ? TickMath._calcTickAtPrice(priceSell, TickMath.Rounding.Down, venueGrid) - 1
            : TickMath._calcTickAtPrice(priceBuy, TickMath.Rounding.Up, venueGrid) + 1;
    }

    function _restingLentOrder(bool) internal pure override returns (uint256 principal_) {
        principal_ = 0;
    }

    function _setVenueLendBorrowBps(uint16 bps) internal override {
        venueFactory.setLendBorrowBps(bps, _venuePairs());
    }

    function _skipsFlashRoutes() internal pure override returns (bool skips_) {
        skips_ = false;
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = venuePair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = MockERC20(address(isT0 ? venueToken0 : venueToken1));
    }
}

abstract contract UniPoolPairLentExitAfterDebtVenueTest is
    UniPoolPairLentExitAfterDebtVenueFixture,
    LentExitBypassScenarioTests
{
    function test_venue_holdsLentSupplyOnBothSidesAndBooksLoansOfBoth() public view {
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            (,, uint128 supply,,,) = _venue().getSideLedger(x);
            assertGt(supply, 0, "setup: the side holds lent supply");
            (uint256 onTick, uint256 inRange) = _venue().getAvailableBorrow(_loanTickAt(x, LOAN_MARGIN), x);
            assertGt(onTick < inRange ? onTick : inRange, 0, "setup: the side books a loan at the plan's tick");
        }
    }
}

abstract contract UniPoolPairLentExitAfterDebtCeilingCurveTest is UniPoolPairLentExitAfterDebtVenueFixture {
    function test_ceilingCurve_booksNoLoanOnAnyTickSoNoLentExitIsFencedAfterARefusedBorrow() public {
        _setVenueLendBorrowBps(9000);
        int24[8] memory margins = [int24(-400), -100, -40, 0, 40, 400, 1600, 3200];
        for (uint256 side; side < 2; ++side) {
            bool x = side == 0;
            for (uint256 i; i < margins.length; ++i) {
                (uint256 onTick, uint256 inRange) = _venue().getAvailableBorrow(_loanTickAt(x, margins[i]), x);
                assertEq(onTick < inRange ? onTick : inRange, 0, "the ceiling curve books no loan on this tick");
            }
            (uint256 orderOnTick, uint256 orderInRange) = _venue().getAvailableLentOrder(_orderTick(x), x);
            assertEq(
                orderOnTick < orderInRange ? orderOnTick : orderInRange, 0, "the ceiling curve admits no lent order"
            );
            attacker.run(x, _ops(Op.LEND, Op.BORROW, Op.UNLEND_SHARES), true);
            Trace[] memory traces = attacker.traces();
            assertTrue(traces[0].ok, "the lend goes through");
            assertFalse(traces[1].ok, "the borrow is refused");
            assertTrue(traces[2].ok, "the unlend in the same transaction pays");
            (uint256 violations,, string memory first) = _inspect(traces, 9000);
            assertEq(violations, 0, first);
            _check(x ? "token0" : "token1");
        }
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassMixedDecimalsCurveModelTest is UniPoolPairLentExitAfterDebtVenueTest {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (6, 18);
    }

    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
/// forge-config: default.fuzz.runs = 128
/// forge-config: ci.fuzz.runs = 128
contract UniPoolPairLentExitAfterDebtBypassInverseDecimalsCurveModelTest is UniPoolPairLentExitAfterDebtVenueTest {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 6);
    }

    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = defaultCurve();
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLentExitAfterDebtCeilingCurveCurveModelTest is UniPoolPairLentExitAfterDebtCeilingCurveTest {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 18);
    }

    function _curve()
        internal
        pure
        override
        returns (uint64 ann_, uint64 gamma_, uint24 lpFeePips_, uint24 protocolFeePips_)
    {
        (ann_, gamma_, lpFeePips_, protocolFeePips_) = ceilingCurve();
    }
}
