// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import {
    PayoutBasesZeroClampHarness,
    deployPayoutBasesZeroClampHarness
} from "../../harness/PayoutBasesZeroClampHarness.t.sol";
import { BudgetSeed } from "../../harness/SweepBudgetsHarness.t.sol";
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

contract PayoutBasesZeroClampTest is Test {
    uint256 internal constant RAY = 1e27;
    uint16 internal constant LEND_BORROW_BPS = 5000;
    uint16 internal constant BORROW_LIMIT_BPS = 5000;
    uint32 internal constant LEND_FACTOR_BPS = 10_000;

    PayoutBasesZeroClampHarness internal pair;
    MockERC20 internal token0;

    struct Bases {
        uint256 fill;
        uint256 orderEscrow;
        uint256 escrowExit;
    }

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployPayoutBasesZeroClampHarness()), address(this));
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
        pair = PayoutBasesZeroClampHarness(address(p));
        pair.setRates(LEND_BORROW_BPS, BORROW_LIMIT_BPS, LEND_FACTOR_BPS);
    }

    function _debtFreeLedger() internal pure returns (BudgetSeed memory st_) {
        st_.pricingReserve = 1000e18;
        st_.interestMultiplier = uint128(RAY);
        st_.orderBalance = 100e18;
        st_.fillClaimsOwed = 50e18;
    }

    function _utilizedLedger() internal pure returns (BudgetSeed memory st_) {
        st_.pricingReserve = 1000e18;
        st_.totalBorrowed = 1000e18;
        st_.scaledBorrow = 1000e18;
        st_.interestMultiplier = uint128(RAY);
        st_.protocolFeesAccumulated = 40e18;
        st_.orderBalance = 100e18;
        st_.collateralBalance = 30e18;
        st_.fillClaimsOwed = 50e18;
    }

    function _set(BudgetSeed memory st, uint256 balance) internal {
        pair.seed(st);
        deal(address(token0), address(pair), balance);
    }

    function _bases() internal view returns (Bases memory b_) {
        (b_.fill, b_.orderEscrow, b_.escrowExit) = pair.payoutBases();
    }

    function test_payoutBases_readZeroWithoutARevertOnASideItsReservationsOutweigh() public {
        _set(_debtFreeLedger(), 400e18);
        assertEq(pair.freeReserve(), 1000e18, "arrangement: the whole reserve is free and outweighs the balance");
        Bases memory got = _bases();
        assertEq(got.fill, 0, "fill payout base: the free reserve alone outweighs the balance");
        assertEq(got.orderEscrow, 0, "order escrow payout base: the other classes outweigh the balance");
        assertEq(got.escrowExit, 0, "escrow exit payout base: every class outweighs the balance");

        _set(_debtFreeLedger(), 0);
        got = _bases();
        assertEq(got.fill + got.orderEscrow + got.escrowExit, 0, "an empty balance reads every base at zero");
    }

    function test_payoutBases_clampAtZeroExactlyWhereTheBalanceMeetsEachReservation() public {
        _set(_debtFreeLedger(), 1180e18);
        Bases memory got = _bases();
        assertEq(got.fill, 180e18, "fill base: the balance past the free reserve");
        assertEq(got.orderEscrow, 130e18, "order base: the balance past the free reserve and the fill claims");
        assertEq(got.escrowExit, 30e18, "exit base: the balance past every reserved class");

        _set(_debtFreeLedger(), 1150e18);
        got = _bases();
        assertEq(got.escrowExit, 0, "exit base: zero where the balance meets every reserved class");
        assertEq(got.orderEscrow, 100e18, "order base: the order floor still deliverable");

        _set(_debtFreeLedger(), 1050e18);
        got = _bases();
        assertEq(got.orderEscrow, 0, "order base: zero where the balance meets the other classes");
        assertEq(got.fill, 50e18, "fill base: the fill claims' own backing");

        _set(_debtFreeLedger(), 1000e18);
        got = _bases();
        assertEq(got.fill, 0, "fill base: zero where the balance meets the free reserve");

        _set(_debtFreeLedger(), 999e18);
        got = _bases();
        assertEq(got.fill + got.orderEscrow + got.escrowExit, 0, "one token under: every base clamps at zero");
    }

    function test_payoutBases_aFullyUtilizedSideShortOfItsSeniorClaimsReadsZero() public {
        _set(_utilizedLedger(), 60e18);
        assertEq(pair.freeReserve(), 0, "arrangement: the debt leaves no free reserve");
        Bases memory got = _bases();
        assertEq(got.fill, 20e18, "fill base: the balance past the realized fee reserve");
        assertEq(got.orderEscrow, 0, "order base: the fee, collateral and fill claims outweigh the balance");
        assertEq(got.escrowExit, 0, "exit base: every reserved class outweighs the balance");

        _set(_utilizedLedger(), 39e18);
        got = _bases();
        assertEq(got.fill, 0, "fill base: the realized fee reserve alone outweighs the balance");
        assertEq(got.orderEscrow + got.escrowExit, 0, "the escrow bases stay at zero");
    }
}
