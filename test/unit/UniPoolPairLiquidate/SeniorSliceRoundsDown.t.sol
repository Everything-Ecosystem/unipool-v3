// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { RAY } from "../../../src/libraries/UniPoolConstants.sol";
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

contract SeniorSliceRoundsDownTest is Test {
    WriteDownHarness pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        WriteDownHarness impl = deployWriteDownHarness();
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
        pair = WriteDownHarness(address(p));
    }

    function _seniorBook(uint256 rs, uint256 tss, uint256 pR, uint256 L)
        internal
        pure
        returns (BorrowedState memory st_)
    {
        st_.reserveShares = uint128(rs);
        st_.pricingReserve = uint128(pR);
        st_.supplyIndex = L;
        st_.interestMultiplier = RAY;
        st_.totalSupplyShares = tss;
    }

    function test_writeDown_seniorSliceRoundsDownWhenTheLiveSplitBinds() public {
        BorrowedState memory st = _seniorBook(1000, 1100, 500, RAY);

        pair.seedAndWriteDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));
        BorrowedState memory post = pair.read();

        assertEq(post.pricingReserve, 500 - 18, "the reserve falls by floor(200 * 100 / 1100) = 18, not 19");
        assertEq(post.frontedYield, -18, "the held reserve is the floored slice");
        assertEq(post.reserveShares, 700, "the junior claim drops by the whole loss, above the curve reserve");
    }

    function test_writeDown_supplierNetSeniorSliceRoundsDownWhenTheLiveSplitBinds() public {
        BorrowedState memory st = _seniorBook(1000, 1100, 500, 125 * RAY / 100);
        st.unrealizedInterestCut = 30;

        pair.seedAndWriteDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));
        BorrowedState memory post = pair.read();

        assertEq(post.pricingReserve, 500 - 15, "the reserve falls by floor((200 - 30) * 100 / 1100) = 15, not 16");
        assertEq(post.frontedYield, -15, "the held reserve is the floored supplier-net slice");
        assertEq(post.unrealizedInterestCut, 0, "the dead cut is written off with the pass");
        assertEq(post.reserveShares, 1000 - 216, "the junior claim drops by the supplier-net loss of 270");
    }
}
