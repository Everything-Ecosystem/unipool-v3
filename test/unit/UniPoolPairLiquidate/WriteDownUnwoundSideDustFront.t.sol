// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairLiquidate as Liquidate } from "../../../src/libraries/UniPoolPairLiquidate.sol";
import { UniPoolPairSupplyIndex as SupplyIndex } from "../../../src/libraries/UniPoolPairSupplyIndex.sol";
import {
    BorrowedState,
    PassSeed,
    WriteDownHarness,
    deployWriteDownHarness
} from "../../harness/WriteDownHarness.t.sol";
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

contract WriteDownUnwoundSideDustFrontTest is Test {
    uint256 constant RAY = 1e27;

    WriteDownHarness pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployWriteDownHarness()), address(this));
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
        (MockERC20 token0, MockERC20 token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.mint(address(this), 1000e18);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1000e18, 1000e18, address(0xA11CE));
        pair = WriteDownHarness(address(p));
    }

    function test_survivingSupplierInterest_isZeroOnAnUnwoundSideWhateverItsScaledDust() public pure {
        assertEq(Liquidate._survivingSupplierInterest(10, 0, 0), 0, "no principal left, no surviving receivable");
        assertEq(Liquidate._survivingSupplierInterest(110, 100, 0), 10, "with principal left the interest survives");
    }

    function test_writeDown_writesOffTheWholeFrontOfAnUnwoundSideCarryingScaledDust() public {
        BorrowedState memory st = _ledgerOnly(1000, 1100, 125 * RAY / 100);
        st.frontedYield = 150;
        st.scaledBorrow = 5;
        st.interestMultiplier = 2 * RAY;
        assertEq(
            SupplyIndex._supplierUnpaidInterest(st.scaledBorrow, st.interestMultiplier, 0, 0, 0),
            10,
            "the dust alone would back a 10-unit front"
        );

        pair.seedAndWriteDown(st, PassSeed({ debtBefore: 310, principalRemoved: 100 }));
        BorrowedState memory post = pair.read();

        assertEq(post.frontedYield, 0, "an unwound side retains no front, dust or not");
        assertEq(post.pricingReserve, 1100 - 150, "the curve loses the whole advance");
        assertEq(
            SupplyIndex._lpPricingBasis(
                post.reserveShares, post.supplyIndex, post.reserveDust, post.reserveDustFraction
            ),
            1100 - 150,
            "a senior-less claim floors at the curve reserve the whole front loss left"
        );
    }

    function _ledgerOnly(uint256 rs, uint256 pR, uint256 L) internal pure returns (BorrowedState memory st_) {
        st_.reserveShares = uint128(rs);
        st_.pricingReserve = uint128(pR);
        st_.supplyIndex = L;
        st_.interestMultiplier = RAY;
        st_.totalSupplyShares = rs;
    }
}
