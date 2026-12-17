// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { LiquidationResult } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import {
    SideSeed,
    SideState,
    UpdateLiquidationStorageHarness,
    deployUpdateLiquidationStorageHarness
} from "../../harness/UpdateLiquidationStorageHarness.t.sol";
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

contract UpdateLiquidationStorageTest is Test {
    UpdateLiquidationStorageHarness pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpdateLiquidationStorageHarness impl = deployUpdateLiquidationStorageHarness();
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
        MockERC20 token0;
        MockERC20 token1;
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = UpdateLiquidationStorageHarness(address(p));
    }

    function _assertWedgeExact(SideState memory st, string memory side) internal pure {
        assertEq(
            uint256(st.reserveShares) + st.reserveDust,
            st.pricingReserve,
            string.concat(side, ": reserveShares*L/RAY + reserveDust == pricingReserve (L == RAY)")
        );
    }

    function test_updateLiquidationStorage_twoSidedSeizureCreditedOnce() public {
        pair.seedSide(
            true,
            SideSeed({
                pricingReserve: 1000, totalBorrowed: 500, reserveShares: 1000, frontedYield: 0, totalSupplyShares: 1000
            })
        );
        pair.seedSide(
            false,
            SideSeed({
                pricingReserve: 1000, totalBorrowed: 400, reserveShares: 1000, frontedYield: 0, totalSupplyShares: 1000
            })
        );
        LiquidationResult memory r;
        r.totalPositions0 = 1;
        r.totalPositions1 = 1;
        r.totalAmount0 = 500;
        r.totalAmount1 = 400;
        r.totalCollateral0 = 250;
        r.totalCollateral1 = 300;
        r.reserve0 = 1000 - 500 + 250;
        r.reserve1 = 1000 - 400 + 300;

        pair.commit(0, 0, r);

        SideState memory st0 = pair.readSide(true);
        SideState memory st1 = pair.readSide(false);
        assertEq(st0.pricingReserve, 750, "token0 reserve: -500 defaulted, +250 seized");
        assertEq(st0.reserveShares, 750, "token0 shares back the reserve ONCE (no double seizure credit)");
        assertEq(st0.totalSupplyShares, 750, "token0 totalSupplyShares in lockstep");
        assertEq(st0.totalBorrowed, 0, "token0 debt settled");
        _assertWedgeExact(st0, "token0");
        assertEq(st1.pricingReserve, 900, "token1 reserve: -400 defaulted, +300 seized");
        assertEq(st1.reserveShares, 900, "token1 shares back the reserve exactly");
        assertEq(st1.totalSupplyShares, 900, "token1 totalSupplyShares in lockstep");
        _assertWedgeExact(st1, "token1");
    }

    function test_updateLiquidationStorage_twoSidedFrontLossWriteDownPersists() public {
        pair.seedSide(
            true,
            SideSeed({
                pricingReserve: 1000,
                totalBorrowed: 100,
                reserveShares: 1000,
                frontedYield: 200,
                totalSupplyShares: 1000
            })
        );
        pair.seedSide(
            false,
            SideSeed({
                pricingReserve: 1000, totalBorrowed: 100, reserveShares: 1000, frontedYield: 0, totalSupplyShares: 1000
            })
        );
        LiquidationResult memory r;
        r.totalPositions0 = 1;
        r.totalPositions1 = 1;
        r.totalAmount0 = 100;
        r.totalAmount1 = 100;
        r.totalCollateral0 = 80;
        r.totalCollateral1 = 50;
        r.reserve0 = 1000 - 100 + 80;
        r.reserve1 = 1000 - 100 + 50;
        r.debtBefore0 = 300;

        pair.commit(0, 0, r);

        SideState memory st0 = pair.readSide(true);
        SideState memory st1 = pair.readSide(false);
        assertEq(st0.pricingReserve, 780, "token0 frontLoss write-down survives the two-sided commit");
        assertEq(st0.reserveShares, 780, "token0 claim drops by the principal and the interest that backed the front");
        assertEq(st0.frontedYield, 0, "full default writes off the whole front");
        _assertWedgeExact(st0, "token0");
        assertEq(st1.pricingReserve, 950, "token1 reserve: -100 defaulted, +50 seized");
        assertEq(st1.reserveShares, 950, "token1 shares back the reserve exactly");
        _assertWedgeExact(st1, "token1");
    }

    function test_updateLiquidationStorage_singleSidedCommitsBothLegs() public {
        pair.seedSide(
            true,
            SideSeed({
                pricingReserve: 1000, totalBorrowed: 500, reserveShares: 1000, frontedYield: 0, totalSupplyShares: 1000
            })
        );
        pair.seedSide(
            false,
            SideSeed({
                pricingReserve: 1000, totalBorrowed: 0, reserveShares: 1000, frontedYield: 0, totalSupplyShares: 1000
            })
        );
        LiquidationResult memory r;
        r.totalPositions0 = 1;
        r.totalAmount0 = 500;
        r.totalCollateral1 = 300;
        r.reserve0 = 1000 - 500;
        r.reserve1 = 1000 + 300;

        pair.commit(0, type(int24).max, r);

        SideState memory st0 = pair.readSide(true);
        SideState memory st1 = pair.readSide(false);
        assertEq(st0.pricingReserve, 500, "token0 reserve: -500 defaulted");
        assertEq(st0.reserveShares, 500, "token0 write-down sizes the slice to the reserve");
        assertEq(st0.totalBorrowed, 0, "token0 debt settled");
        _assertWedgeExact(st0, "token0");
        assertEq(st1.pricingReserve, 1300, "token1 reserve: +300 seized");
        assertEq(st1.reserveShares, 1300, "token1 seizure credited");
        assertEq(st1.totalSupplyShares, 1300, "token1 totalSupplyShares in lockstep");
        _assertWedgeExact(st1, "token1");
    }
}
