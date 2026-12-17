// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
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

contract WriteDownJuniorSliceTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;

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

    function _writeDown(BorrowedState memory st, PassSeed memory pass) internal returns (BorrowedState memory post_) {
        pair.seedAndWriteDown(st, pass);
        post_ = pair.read();
    }

    function _claim(BorrowedState memory st) internal pure returns (uint256) {
        return SupplyIndex._lpPricingBasis(st.reserveShares, st.supplyIndex, st.reserveDust, st.reserveDustFraction);
    }

    function _ledgerOnly(uint256 rs, uint256 dust, uint256 pR, uint256 L)
        internal
        pure
        returns (BorrowedState memory st)
    {
        st.reserveShares = uint128(rs);
        st.reserveDust = uint128(dust);
        st.pricingReserve = uint128(pR);
        st.supplyIndex = L;
        st.interestMultiplier = RAY;
        st.totalSupplyShares = rs;
    }

    function testFuzz_writeDown_cutsTheReserveClaimByExactlyTheLoss(
        uint96 reserveShares,
        uint64 lMul,
        uint256 dustSeed,
        uint256 reserveSeed,
        uint96 seniorShares,
        uint96 principal,
        uint96 deadInterest
    ) public {
        BorrowedState memory st = _fuzzedLedger(reserveShares, lMul, dustSeed, reserveSeed, seniorShares);

        BorrowedState memory post =
            _writeDown(st, PassSeed({ debtBefore: uint256(principal) + deadInterest, principalRemoved: principal }));

        _assertLossBurn(st, post, uint256(principal) + deadInterest, _seniorCharge(st, deadInterest));
    }

    function test_writeDown_keepsTheClaimWhenThePassLosesNothing() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 100, 2 * RAY);

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 0, principalRemoved: 0 }));

        assertEq(post.reserveShares, 1000, "a claim the receivable does not explain is not a loss");
        assertEq(post.pricingReserve, 100, "the curve reserve is untouched");
    }

    function test_writeDown_keepsThePrepaidCreditAndItsClaim() public {
        BorrowedState memory st = _ledgerOnly(1000e18, 0, 900e18, 108 * RAY / 100);
        st.frontedYield = -50e18;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 130e18, principalRemoved: 100e18 }));

        assertEq(_claim(post), 950e18, "the claim drops by the dead principal and interest only");
        assertEq(post.frontedYield, -50e18, "the credit survives the pass");
        assertEq(post.pricingReserve, 900e18, "the curve reserve keeps its principal legs");
    }

    function test_writeDown_zeroesTheClaimOfAFullyDefaultedSide() public {
        BorrowedState memory st = _ledgerOnly(uint256(1e6).fullMulDiv(RAY, 2 * RAY), 0, 0, 2 * RAY);

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 2e6, principalRemoved: 1e6 }));

        assertEq(post.reserveShares, 0, "the loss consumes every reserve share");
        assertEq(post.reserveDust, 0, "and the banked dust");
        assertEq(post.totalSupplyShares, 0, "in lockstep with the total supply");
        assertEq(post.pricingReserve, 0, "the curve reserve follows the claim to zero");
    }

    function test_writeDown_capsTheCurveReserveAtAnExhaustedClaimWithASeniorBook() public {
        BorrowedState memory st = _ledgerOnly(100, 0, 60, RAY);
        st.totalSupplyShares = 110;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 140, principalRemoved: 40 }));

        assertEq(post.reserveShares, 0, "the loss exceeds the claim");
        assertEq(post.pricingReserve, 0, "no curve reserve outlives the claim");
        assertEq(post.frontedYield, -60, "the reserve kept for the seniors is a prepaid credit");
    }

    function test_writeDown_capsTheCurveReserveAtAPartiallyConsumedClaimWithASeniorBook() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 900, RAY);
        st.totalSupplyShares = 1100;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));

        assertEq(post.reserveShares, 700, "the claim drops by the loss");
        assertEq(post.pricingReserve, 700, "the seniors' unbacked interest leaves the curve reserve");
        assertEq(post.frontedYield, -200, "the reserve kept for the seniors is a prepaid credit");
    }

    function test_writeDown_floorsASeniorLessClaimAtTheCurveReserve() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 900, RAY);

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));

        assertEq(post.reserveShares, 900, "interest no claim was credited is no loss to the claim");
        assertEq(post.pricingReserve, 900, "the curve reserve keeps its principal legs");
    }

    function test_writeDown_aSideOneShareUnderItsReserveSliceWritesDownLikeASeniorLessOne() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 900, 125 * RAY / 100);
        PassSeed memory pass = PassSeed({ debtBefore: 300, principalRemoved: 100 });
        uint256 snapshot = vm.snapshotState();
        BorrowedState memory seniorLess = _writeDown(st, pass);
        vm.revertToState(snapshot);
        st.totalSupplyShares = 999;

        BorrowedState memory post = _writeDown(st, pass);

        assertEq(_claim(post), _claim(seniorLess), "a short side reads no senior book");
        assertEq(post.totalSupplyShares + 1, post.reserveShares, "the write-down neither heals nor widens the gap");
    }

    function test_writeDown_netsTheDeadProtocolCutOutOfTheLoss() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 900, 125 * RAY / 100);
        st.unrealizedInterestCut = 30;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));

        assertEq(_claim(post), 1250 - 100 - (200 - 30), "the fee pot writes its own cut off");
        assertEq(post.unrealizedInterestCut, 0, "an unwound side carries no cut");
    }

    function test_writeDown_countsTheScaledDustOfAnUnwoundSideAsDead() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 900, 125 * RAY / 100);
        st.scaledBorrow = 5;
        st.interestMultiplier = 2 * RAY;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 310, principalRemoved: 100 }));

        assertEq(_claim(post), 1250 - 310, "the unwound side's residual debt dies with the pass");
    }

    function test_writeDown_keepsTheSurvivingReceivableOutOfTheLoss() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 800, 125 * RAY / 100);
        st.totalBorrowed = 100;
        st.scaledBorrow = 60;
        st.interestMultiplier = 2 * RAY;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 400, principalRemoved: 100 }));

        assertEq(_claim(post), 1250 - 100 - (400 - 120 - 100), "the survivors' debt is not a loss");
    }

    function test_writeDown_spendsTheBankedDustFirst() public {
        BorrowedState memory st = _ledgerOnly(1000, 1, 900, 2 * RAY);

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 1, principalRemoved: 1 }));

        assertEq(post.reserveShares, 1000, "no share burns while the dust covers the loss");
        assertEq(post.reserveDust, 0, "the dust is spent");
    }

    function test_writeDown_writesOffTheFrontTheSurvivorsNoLongerBack() public {
        BorrowedState memory st = _ledgerOnly(1000, 0, 1100, 125 * RAY / 100);
        st.frontedYield = 150;

        BorrowedState memory post = _writeDown(st, PassSeed({ debtBefore: 300, principalRemoved: 100 }));

        assertEq(post.frontedYield, 0, "a fully unwound side retains no front");
        assertEq(_claim(post), 950, "the front loss is inside the dead interest, not on top of it");
        assertEq(post.pricingReserve, 950, "the curve lost the advance");
    }

    function _fuzzedLedger(
        uint96 reserveShares,
        uint64 lMul,
        uint256 dustSeed,
        uint256 reserveSeed,
        uint96 seniorShares
    ) internal pure returns (BorrowedState memory st_) {
        uint256 L = bound(lMul, RAY, 8 * RAY);
        st_ = _ledgerOnly(reserveShares, dustSeed % (L / RAY + 1), 0, L);
        st_.pricingReserve = uint128(reserveSeed % (_claim(st_) + 1));
        st_.totalSupplyShares = uint256(reserveShares) + seniorShares;
    }

    function _seniorCharge(BorrowedState memory st, uint256 deadInterest) internal pure returns (uint256 charge_) {
        if (st.totalSupplyShares == 0) return 0;
        charge_ = deadInterest.fullMulDiv(st.totalSupplyShares - st.reserveShares, st.totalSupplyShares);
    }

    function _assertLossBurn(BorrowedState memory st, BorrowedState memory post, uint256 loss, uint256 charge)
        internal
        pure
    {
        uint256 claimAfter = _claim(post);
        uint256 legs = uint256(st.pricingReserve).zeroFloorSub(charge);
        uint256 absorbable = st.totalSupplyShares <= st.reserveShares
            ? FixedPointMathLib.min(loss, _claim(st).zeroFloorSub(legs))
            : loss;
        assertEq(claimAfter, _claim(st).zeroFloorSub(absorbable), "the claim drops by exactly the loss");
        assertLe(post.reserveDust, st.supplyIndex / RAY + 1, "the re-banked dust stays under one share price");
        assertEq(
            st.totalSupplyShares - post.totalSupplyShares,
            uint256(st.reserveShares) - post.reserveShares,
            "burned reserve shares leave the total supply in lockstep"
        );
        assertEq(post.supplyIndex, st.supplyIndex, "the index never moves");
        assertEq(
            post.pricingReserve,
            FixedPointMathLib.min(legs, claimAfter),
            "the curve reserve keeps its legs, capped at the claim"
        );
        assertGe(claimAfter, post.pricingReserve, "the claim covers the curve reserve");
    }

    function testFuzz_writeDown_neverRaisesTheClaimOrTheCurveReserve(
        uint96 reserveShares,
        uint64 lMul,
        uint96 pricingReserve,
        uint96 principal,
        uint96 deadInterest,
        int96 front
    ) public {
        uint256 L = bound(lMul, RAY, 8 * RAY);
        BorrowedState memory st = _ledgerOnly(reserveShares, 0, pricingReserve, L);
        st.frontedYield = front;
        uint256 claimBefore = _claim(st);

        BorrowedState memory post =
            _writeDown(st, PassSeed({ debtBefore: uint256(principal) + deadInterest, principalRemoved: principal }));

        assertLe(_claim(post), claimBefore, "a write-down never credits the claim");
        assertLe(post.pricingReserve, st.pricingReserve, "a write-down never credits the curve reserve");
        assertLe(post.reserveShares, st.reserveShares, "reserve shares only burn");
        assertGe(_claim(post), post.pricingReserve, "no curve reserve above the claim");
        assertEq(post.supplyIndex, L, "the index never moves");
    }
}
