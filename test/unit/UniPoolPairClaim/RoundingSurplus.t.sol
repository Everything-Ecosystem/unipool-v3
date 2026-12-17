// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import {
    RoundingSurplusHarness,
    SurplusSeed,
    deployRoundingSurplusHarness
} from "../../harness/RoundingSurplusHarness.t.sol";
import { MockERC20 } from "../../integration/UniPoolPairTwoLedger.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../utils/LPToken.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { DefaultPairConfig } from "../../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../../utils/SupplyTokenBeacon.sol";

contract RoundingSurplusTest is Test {
    uint256 internal constant RAY = 1e27;

    RoundingSurplusHarness internal pair;
    MockERC20 internal token0;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployRoundingSurplusHarness()), address(this));
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        (MockERC20 t0, MockERC20 t1) = address(a) < address(b) ? (a, b) : (b, a);
        token0 = t0;
        t0.mint(address(this), 1000e18);
        t1.mint(address(this), 1000e18);
        t0.approve(address(factory), type(uint256).max);
        t1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(t0), address(t1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = RoundingSurplusHarness(address(p));
    }

    function _lpOnly() internal pure returns (SurplusSeed memory st_) {
        st_ = SurplusSeed({
            reserveShares: 3,
            reserveDust: 0,
            reserveDustFraction: 0,
            supplyIndex: 11 * RAY / 10,
            totalSupplyShares: 3,
            supplyPositionShares: 0,
            pricingReserve: 3,
            totalBorrowed: 0,
            scaledBorrow: 0,
            interestMultiplier: RAY,
            fillClaimsOwed: 0,
            interestCutFraction: 0
        });
    }

    function _set(SurplusSeed memory st, uint256 balance) internal {
        pair.seed(st);
        deal(address(token0), address(pair), balance);
    }

    function _ownerless() internal view returns (int256 ownerless_) {
        (ownerless_,) = pair.surplus();
    }

    function test_roundingSurplus_valuesTheLpClaimAtItsCeiledValue() public {
        _set(_lpOnly(), 10);
        assertEq(_ownerless(), 6, "10 held, the LP value 3.3 counted as 4");
    }

    function test_roundingSurplus_valuesTheLpClaimAtTheCurveReserveWhenItTopsTheValue() public {
        SurplusSeed memory st = _lpOnly();
        st.pricingReserve = 9;
        _set(st, 10);
        assertEq(_ownerless(), 1, "10 held, the curve reserve 9 tops the LP value 3.3");
    }

    function test_roundingSurplus_valuesEveryOtherShareAtItsCeiledValue() public {
        SurplusSeed memory st = _lpOnly();
        st.totalSupplyShares = 6;
        st.supplyPositionShares = 3;
        _set(st, 10);
        assertEq(_ownerless(), 2, "10 held, the LP value and the supplier value 3.3 each counted as 4");
    }

    function test_roundingSurplus_countsTheFilledOutputOwed() public {
        SurplusSeed memory st = _lpOnly();
        st.fillClaimsOwed = 5;
        _set(st, 10);
        assertEq(_ownerless(), 1, "10 held, the LP value counted as 4 and 5 owed to filled makers");
    }

    function test_roundingSurplus_floorsTheReceivable() public {
        SurplusSeed memory st = _lpOnly();
        st.pricingReserve = 6;
        st.totalBorrowed = 3;
        st.scaledBorrow = 3;
        st.interestMultiplier = 11 * RAY / 10;
        _set(st, 10);
        assertEq(_ownerless(), 7, "10 held plus the receivable 3.3 counted as 3, the curve reserve 6 owed");
    }

    function test_roundingSurplus_countsTheProtocolsCarriedCutAsAWholeUnitWhileTheSideHasDebt() public {
        SurplusSeed memory st = _lpOnly();
        st.pricingReserve = 6;
        st.totalBorrowed = 3;
        st.scaledBorrow = 3;
        st.interestMultiplier = 11 * RAY / 10;
        st.interestCutFraction = 1;
        _set(st, 10);
        assertEq(
            _ownerless(), 6, "10 held plus the receivable 3.3 counted as 3, the curve reserve 6 and the carry 1 owed"
        );
    }

    function test_roundingSurplus_leavesTheCarriedCutOutOnceTheSideHasNoDebt() public {
        SurplusSeed memory st = _lpOnly();
        st.interestMultiplier = 11 * RAY / 10;
        st.interestCutFraction = 1;
        _set(st, 10);
        assertEq(_ownerless(), 6, "10 held, the LP value counted as 4, the carry the reset writes off not owed");
    }

    function test_roundingSurplus_skimmableStopsAtTheExitBase() public {
        SurplusSeed memory st = _lpOnly();
        st.reserveShares = 0;
        st.totalSupplyShares = 0;
        st.pricingReserve = 5;
        st.totalBorrowed = 5;
        st.scaledBorrow = 8;
        st.interestMultiplier = RAY;
        _set(st, 4);
        (int256 ownerless, uint256 skimmable) = pair.surplus();
        assertEq(ownerless, 7, "4 held plus 8 receivable, the curve reserve 5 owed");
        assertEq(pair.exitBase(), 4, "the cash no payout gate reserves");
        assertEq(skimmable, 4, "the skim never takes the receivable it has not collected");
    }

    function test_roundingSurplus_nothingIsSkimmableWhenTheSideOwesMoreThanItHolds() public {
        _set(_lpOnly(), 3);
        (int256 ownerless, uint256 skimmable) = pair.surplus();
        assertEq(ownerless, -1, "3 held, the LP value counted as 4");
        assertEq(skimmable, 0);
    }

    function test_roundingSurplus_skimmableLeavesThePrepaidCreditBehind() public {
        _set(_lpOnly(), 10);
        pair.setFront(-4);
        (int256 ownerless, uint256 skimmable) = pair.surplus();
        assertEq(ownerless, 6, "10 held, the LP value counted as 4");
        assertEq(pair.exitBase(), 7, "10 held, the curve reserve 3 reserved");
        assertEq(skimmable, 3, "the skim leaves the prepaid credit 4 in the exit base");
    }

    function test_roundingSurplus_nothingIsSkimmableWhileTheCreditTopsTheExitBase() public {
        _set(_lpOnly(), 10);
        pair.setFront(-9);
        (int256 ownerless, uint256 skimmable) = pair.surplus();
        assertEq(ownerless, 6, "10 held, the LP value counted as 4");
        assertEq(skimmable, 0, "the prepaid credit 9 tops the exit base 7");
    }

    function test_roundingSurplus_aPositiveFrontHoldsNothingBack() public {
        _set(_lpOnly(), 10);
        pair.setFront(2);
        (int256 ownerless, uint256 skimmable) = pair.surplus();
        assertEq(pair.exitBase(), 9, "the front 2 is attributed to the curve reserve 3");
        assertEq(skimmable, uint256(ownerless), "an outstanding front is no claim on the cash");
    }
}
