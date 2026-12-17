// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import {
    BookInterestLegHarness,
    LedgerSeed,
    deployBookInterestLegHarness
} from "../../harness/BookInterestLegHarness.t.sol";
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

contract BookInterestLegTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

    BookInterestLegHarness pair;
    MockERC20 token0;
    MockERC20 token1;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        BookInterestLegHarness impl = deployBookInterestLegHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), address(this));
        UniPoolFactory fi = deployUniPoolFactory();
        UniPoolFactory factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = BookInterestLegHarness(address(p));
    }

    function _envelope() internal view returns (uint256) {
        return IUniPoolPair(address(pair)).getSideCap(true).zeroFloorSub(pair.read0TotalBorrowed());
    }

    function _seedWithReceivable(int128 fronted, uint128 totalBorrowed, uint256 interest) internal {
        pair.seed(
            LedgerSeed({
                frontedYield: fronted,
                totalBorrowed: totalBorrowed,
                scaledBorrow: (uint256(totalBorrowed) + interest),
                interestMultiplier: RAY,
                unrealizedInterestCut: 0
            })
        );
        assertEq(pair.receivable(), interest, "seed: supplier-net receivable");
    }

    function test_book_creditAbsorbsTheWholeLegBelowZero() public {
        _seedWithReceivable(-100e18, 100e18, 1e18);
        (uint128 booked, int128 ledgerAfter) = pair.book(40e18);
        assertEq(booked, 40e18, "the whole leg is booked");
        assertEq(ledgerAfter, -60e18, "the credit shrinks by the leg, no receivable or envelope cap below zero");
    }

    function test_book_positiveExcursionCappedAtTheReceivable() public {
        _seedWithReceivable(-10e18, 100e18, 5e18);
        assertGt(_envelope(), 5e18, "setup: the receivable binds before the envelope");
        (uint128 booked, int128 ledgerAfter) = pair.book(50e18);
        assertEq(ledgerAfter, 5e18, "the positive tab stops at the supplier-net receivable");
        assertEq(booked, 15e18, "the booking is the credit consumed plus the receivable-backed front");
    }

    function test_book_positiveExcursionCappedAtTheCapacityEnvelope() public {
        uint128 totalBorrowed = uint128(IUniPoolPair(address(pair)).getSideCap(true)) - 20e18;
        _seedWithReceivable(0, totalBorrowed, 1000e18);
        uint256 envelope = _envelope();
        assertEq(envelope, 20e18, "setup: 20 of headroom under the two-bucket cap");
        (uint128 booked, int128 ledgerAfter) = pair.book(500e18);
        assertEq(uint256(uint128(ledgerAfter)), envelope, "the positive tab never pushes the side past sideCap");
        assertEq(booked, envelope, "only the headroom is booked");
        assertLe(
            uint256(totalBorrowed) + uint256(uint128(ledgerAfter)),
            IUniPoolPair(address(pair)).getSideCap(true),
            "totalBorrowed + max(fronted, 0) <= sideCap"
        );
    }

    function test_book_alreadyAboveTheCapsBooksNothingAndNeverLowersTheLedger() public {
        _seedWithReceivable(30e18, 100e18, 5e18);
        (uint128 booked, int128 ledgerAfter) = pair.book(7e18);
        assertEq(booked, 0, "a leg the caps cannot back books nothing");
        assertEq(ledgerAfter, 30e18, "a booking never lowers a tab that already sits above the caps");
    }

    function test_book_zeroLegIsANoOp() public {
        _seedWithReceivable(-3e18, 100e18, 5e18);
        (uint128 booked, int128 ledgerAfter) = pair.book(0);
        assertEq(booked, 0, "nothing booked");
        assertEq(ledgerAfter, -3e18, "ledger untouched");
    }

    function test_book_saturatesAtTheInt128EdgeInsteadOfReverting() public {
        pair.seed(
            LedgerSeed({
                frontedYield: type(int128).min,
                totalBorrowed: 0,
                scaledBorrow: 0,
                interestMultiplier: RAY,
                unrealizedInterestCut: 0
            })
        );
        (uint128 booked, int128 ledgerAfter) = pair.book(type(uint256).max);
        assertEq(booked, uint128(type(int128).max), "the leg is clamped to the ledger domain");
        assertEq(ledgerAfter, -1, "min + int128.max == -1, still a credit");
    }

    function testFuzz_book_positiveTabNeverExceedsReceivableOrEnvelope(
        int128 fronted,
        uint96 totalBorrowed,
        uint96 interest,
        uint256 leg
    ) public {
        _seedWithReceivable(fronted, totalBorrowed, interest);
        uint256 envelope = _envelope();
        uint256 posBefore = fronted > 0 ? uint256(uint128(fronted)) : 0;
        (uint128 booked, int128 ledgerAfter) = pair.book(leg);
        int256 delta = int256(ledgerAfter) - int256(fronted);
        assertGe(delta, 0, "a booking never lowers the ledger");
        assertEq(uint256(delta), uint256(booked), "the disclosed booking is the ledger delta");
        assertLe(uint256(booked), leg, "never books more than the leg");
        uint256 posAfter = ledgerAfter > 0 ? uint256(uint128(ledgerAfter)) : 0;
        assertLe(posAfter, FixedPointMathLib.max(posBefore, FixedPointMathLib.min(interest, envelope)), "cap");
    }
}
