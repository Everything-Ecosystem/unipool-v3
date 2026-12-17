// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { LiquidationResult } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
import { ClampLedgers, CommitClampHarness, deployCommitClampHarness } from "../../harness/CommitClampHarness.t.sol";
import { SideSeed } from "../../harness/UpdateLiquidationStorageHarness.t.sol";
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
import { WalkLedgerOnceHarness } from "./LiquidationPlanWalk.t.sol";

contract CommitClampsBindTest is Test {
    uint128 internal constant RESERVE = 1000;

    CommitClampHarness pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        CommitClampHarness impl = deployCommitClampHarness();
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
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = CommitClampHarness(address(p));
    }

    function _seedSide(bool isToken0, uint128 totalBorrowed, uint256 totalSupplyShares) internal {
        pair.seedSide(
            isToken0,
            SideSeed({
                pricingReserve: RESERVE,
                totalBorrowed: totalBorrowed,
                reserveShares: RESERVE,
                frontedYield: 0,
                totalSupplyShares: totalSupplyShares
            })
        );
    }

    function _settleBothSides(uint128 totalBorrowed, uint128 totalAmount) internal {
        _seedSide(true, totalBorrowed, RESERVE);
        _seedSide(false, totalBorrowed, RESERVE);
        LiquidationResult memory r;
        r.totalPositions0 = 1;
        r.totalPositions1 = 1;
        r.totalAmount0 = totalAmount;
        r.totalAmount1 = totalAmount;
        r.reserve0 = RESERVE - totalAmount;
        r.reserve1 = RESERVE - totalAmount;
        pair.commit(0, 0, r);
    }

    function _seizeLentCollateral(uint128 lentCollatTotal, uint128 seized, uint128 lentSeized) internal {
        _seedSide(true, 100, RESERVE);
        _seedSide(false, 0, 2 * RESERVE);
        pair.seedLentCollateral(false, lentCollatTotal);
        LiquidationResult memory r;
        r.totalPositions0 = 1;
        r.totalAmount0 = 100;
        r.totalCollateral1 = seized;
        r.totalLentCollateral1 = lentSeized;
        r.collateralShares1 = lentSeized;
        r.reserve0 = RESERVE - 100;
        r.reserve1 = RESERVE + seized;
        pair.commit(0, type(int24).max, r);
    }

    function test_updateLiquidationStorage_floorsTotalBorrowedWhenTheTicksOverclaimItByOne() public {
        uint256 snapshot = vm.snapshotState();
        _settleBothSides(500, 499);
        assertEq(pair.ledgers(true).totalBorrowed, 1, "one unit short of the mirror leaves one unit");
        assertEq(pair.ledgers(false).totalBorrowed, 1);
        vm.revertToState(snapshot);

        _settleBothSides(500, 501);

        ClampLedgers memory l0 = pair.ledgers(true);
        ClampLedgers memory l1 = pair.ledgers(false);
        assertEq(l0.totalBorrowed, 0, "token0 mirror floors at zero instead of reverting");
        assertEq(l1.totalBorrowed, 0, "token1 mirror floors at zero instead of reverting");
        assertEq(l0.pricingReserve, RESERVE - 501, "token0 reserve still drops by the whole tick principal");
        assertEq(l0.reserveShares, RESERVE - 501, "token0 claim drops by the whole tick principal");
        assertEq(l1.pricingReserve, RESERVE - 501, "token1 reserve still drops by the whole tick principal");
        assertEq(l1.reserveShares, RESERVE - 501, "token1 claim drops by the whole tick principal");
    }

    function test_updateLiquidationStorage_floorsLentCollatTotalWhenTheLentSeizureOverclaimsIt() public {
        uint256 snapshot = vm.snapshotState();
        _seizeLentCollateral(102, 250, 101);
        assertEq(pair.ledgers(false).lentCollatTotal, 1, "a lent seizure one under the ledger leaves one unit");
        vm.revertToState(snapshot);

        _seizeLentCollateral(100, 250, 101);

        ClampLedgers memory l1 = pair.ledgers(false);
        assertEq(l1.lentCollatTotal, 0, "the lent ledger floors at zero instead of reverting");
        assertEq(l1.pricingReserve, RESERVE + 250, "the whole seizure lands in the collateral reserve");
        assertEq(l1.reserveShares, RESERVE + 149 + 101, "the non-lent part is minted, the lent shares re-home");
        assertEq(l1.totalSupplyShares, 2 * RESERVE + 149, "only the non-lent part enters the total supply");
    }

    function test_updateLiquidationStorage_floorsTheNonLentSplitWhenTheLentSubsetExceedsTheSeizure() public {
        uint256 snapshot = vm.snapshotState();
        _seizeLentCollateral(200, 102, 101);
        assertEq(pair.ledgers(false).totalSupplyShares, 2 * RESERVE + 1, "one non-lent unit is minted");
        vm.revertToState(snapshot);

        _seizeLentCollateral(200, 100, 101);

        ClampLedgers memory l1 = pair.ledgers(false);
        assertEq(l1.lentCollatTotal, 99, "the lent ledger drops by the lent seizure");
        assertEq(l1.pricingReserve, RESERVE + 100, "the reserve takes the seizure as committed");
        assertEq(l1.reserveShares, RESERVE + 101, "the lent shares re-home, no non-lent share is minted");
        assertEq(l1.totalSupplyShares, 2 * RESERVE, "the non-lent split floors at zero instead of reverting");
    }

    function test_updateLiquidationStorage_saturatesTheHeldReserveCreditAtInt128Min() public {
        uint256 snapshot = vm.snapshotState();
        pair.commit(0, type(int24).max, _seedHeldReserve(type(int128).min + 200));
        assertEq(pair.ledgers(true).frontedYield, type(int128).min, "a credit landing exactly on the bound");
        vm.revertToState(snapshot);
        LiquidationResult memory r = _seedHeldReserve(type(int128).min + 199);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.FrontingUnwound(true, 200, type(int128).min, false);
        pair.commit(0, type(int24).max, r);

        ClampLedgers memory l0 = pair.ledgers(true);
        assertEq(l0.frontedYield, type(int128).min, "the prepaid credit saturates instead of reverting");
        assertEq(l0.pricingReserve, 700, "the curve reserve is capped at the junior claim");
        assertEq(l0.reserveShares, 700, "the junior claim drops by the whole loss");
    }

    function _seedHeldReserve(int128 credit) internal returns (LiquidationResult memory r_) {
        _seedSide(true, 100, RESERVE + 100);
        _seedSide(false, 0, RESERVE);
        pair.seedFront(true, credit);
        r_.totalPositions0 = 1;
        r_.totalAmount0 = 100;
        r_.debtBefore0 = 300;
        r_.reserve0 = RESERVE - 100;
        r_.reserve1 = RESERVE;
    }

    function test_processLiquidation_floorsTheWalkLedgerWhenTheAggregatesRunOneShort() public {
        WalkLedgerOnceHarness.Due[] memory dues = _walkDues();
        WalkLedgerOnceHarness over = _walkWith(dues, 1);
        WalkLedgerOnceHarness short = _walkWith(dues, -1);

        (uint256 overScaled,, uint128 overCollateral) = over.ledger(true);
        assertEq(overScaled, 1, "a scaled ledger one over the ticks keeps one unit");
        assertEq(overCollateral, 1, "an escrow one over the ticks keeps one unit");
        (uint256 shortScaled, uint128 shortFees, uint128 shortCollateral) = short.ledger(true);
        assertEq(shortScaled, 0, "scaledBorrow floors at zero instead of reverting");
        assertEq(shortCollateral, 0, "the collateral escrow floors at zero instead of reverting");
        assertEq(shortFees, 0, "no fee pot is created");
        (, bool populated) = short.tickState(true, dues[2].tick);
        assertFalse(populated, "the last tick settles despite the short ledgers");
    }

    function _walkDues() internal pure returns (WalkLedgerOnceHarness.Due[] memory dues_) {
        dues_ = new WalkLedgerOnceHarness.Due[](3);
        for (uint256 i; i < 3; ++i) {
            dues_[i] = WalkLedgerOnceHarness.Due({
                tick: int24(int256(10 * (i + 1))),
                loans: 1,
                scaledDebt: 1e18,
                amount: 1e18,
                collateral: 2e18,
                lentCollateral: 0,
                collateralShares: 0
            });
        }
    }

    function _walkWith(WalkLedgerOnceHarness.Due[] memory dues, int256 delta)
        internal
        returns (WalkLedgerOnceHarness harness_)
    {
        harness_ = new WalkLedgerOnceHarness();
        harness_.seed(
            WalkLedgerOnceHarness.Side({
                isToken0: true,
                multiplier: RAY,
                protocolFees: 0,
                unrealizedCut: 0,
                scaledBorrow: uint256(int256(3e18) + delta),
                totalBorrowed: uint128(uint256(int256(3e18) + delta)),
                collateralBalance: uint128(uint256(int256(6e18) + delta)),
                reserve: 1e24
            }),
            dues
        );
        (int24 last,) = harness_.walk(true, 3, dues[2].tick, true);
        assertEq(last, dues[2].tick, "the walk settles every tick");
    }
}
