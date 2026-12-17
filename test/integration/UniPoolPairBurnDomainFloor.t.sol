// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanParams,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_X, MIN_D, MIN_X } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;
using LoanBook for IUniPoolPairCore;

contract UniPoolPairBurnDomainFloorTest is Test {
    using FixedPointMathLib for uint256;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        uint128 genesis0 = 2_000_000e18;
        uint128 genesis1 = 1_000_000e18;
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPair(address(p));
        vm.prank(address(factory));
        pair.setLendFactor(true, PairConstants.MAX_LEND_FACTOR_BPS);

        token0.mint(owner, 5e18);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 5e18, address(0));
    }

    function _valueUnits() internal view returns (uint256 value0_, uint256 value1_) {
        (,, uint256 priceScale,, uint256 prec0, uint256 prec1) = IUniPoolPair(address(pair)).getCurveParams();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        value0_ = r0 * prec0;
        value1_ = (r1 * prec1).fullMulDiv(priceScale, 1e18);
    }

    function _openToken0Loan(uint128 borrowAmount) internal returns (LoanId loanId_) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + 1;

        BorrowParams memory bp = BorrowParams({
            isToken0: true,
            loanParams: LoanParams({
                amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
            }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _highInterest() internal {
        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            true
        );
    }

    function _burn(uint256 lpAmount) internal {
        vm.prank(lp);
        pair.burn(lpAmount, lp);
    }

    function _burnAllButDust() internal {
        _burn(lpOf(address(pair)).totalSupply() - IUniPoolPair(address(pair)).getLockedLiquidity());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenDustingActiveLoanPairBelowAbsoluteScale() public {
        _openToken0Loan(1e18);

        uint256 all = lpOf(address(pair)).totalSupply() - IUniPoolPair(address(pair)).getLockedLiquidity();

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairStateBorrowedExceedsMax.selector);
        pair.burn(all, lp);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_revertsWhenChainedBurnsReachTheSubMinDWindow() public {
        _openToken0Loan(1e18);

        uint256 rounds;
        while (true) {
            uint256 bal = lpOf(address(pair)).balanceOf(lp);
            uint256 amount = bal - bal / 1000;
            vm.prank(lp);
            try pair.burn(amount, lp) {
                rounds++;
            } catch (bytes memory reason) {
                assertEq(bytes4(reason), IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector);
                break;
            }
            assertLt(rounds, 10, "the chained burns must hit the gate, not run forever");
        }
        assertGt(rounds, 0, "ordinary partial burns stay allowed up to the gate");

        (uint256 value0, uint256 value1) = _valueUnits();
        uint256 hi = FixedPointMathLib.max(value0, value1);
        assertGe(hi, MIN_X, "the committed state never left the absolute-scale domain");
        assertGe(200 * hi, MIN_D, "and never entered the sub-MIN_D window either");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_underwaterLoanParksAliveAfterTheLargestAllowedBurn() public {
        LoanId loanId = _openToken0Loan(1e18);
        _highInterest();

        uint256 rounds;
        while (rounds < 10) {
            uint256 bal = lpOf(address(pair)).balanceOf(lp);
            uint256 amount = bal - bal / 1000;
            vm.prank(lp);
            try pair.burn(amount, lp) {
                rounds++;
            } catch {
                break;
            }
        }

        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
        LiquidationResult memory res;
        uint256 guard;
        do {
            res = pair.liquidate(type(uint256).max);
            guard++;
        } while (res.liquidatedTicks0 + res.liquidatedTicks1 > 0 && guard < 20);
        assertLt(guard, 20, "liquidation stays live on the burned-down reserve");

        assertTrue(res.parked0, "the underwater loan's tick parks on the burned-down reserve");
        assertTrue(IUniPoolPair(address(pair)).getIsLoanActive(loanId), "the parked loan stays open");
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 1, "the parked loan survives until inflows return");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_dustingAllowedOnceTheLoanIsClosed() public {
        LoanId loanId = _openToken0Loan(1e18);

        token0.mint(borrower, 5e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: IUniPoolPair(address(pair)).getLoan(loanId).amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();

        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 0, "the loan is closed");

        _burnAllButDust();

        (uint256 value0, uint256 value1) = _valueUnits();
        assertLt(FixedPointMathLib.max(value0, value1), MIN_X, "the loan-free full exit still reaches dust");
    }

    function test_borrow_revertsOnAPairAlreadyDustedWhileLoanFree() public {
        _burnAllButDust();

        (uint256 value0, uint256 value1) = _valueUnits();
        assertLt(FixedPointMathLib.max(value0, value1), MIN_X, "the loan-free exit reached the dust terminal");

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert();
        pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({ amountOut: 1, liquidationTick: 100, maxCollateralIn: type(uint128).max }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function test_createPairWithConfig_revertsBelowTheAbsoluteScaleFloor() public {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        (MockERC20 a, MockERC20 b) = address(tokenC) < address(tokenD) ? (tokenC, tokenD) : (tokenD, tokenC);

        a.mint(owner, 1e18);
        b.mint(owner, 1e18);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);

        vm.expectRevert();
        factory.createPairWithConfig(address(a), address(b), 10_000, 1000, 500, lp, defaultPairCreationConfig());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_partialBurnUnaffectedByTheGate() public {
        _openToken0Loan(1e18);

        (uint256 r0Before,) = IUniPoolPair(address(pair)).getReserves();
        _burn(lpOf(address(pair)).totalSupply() / 2);
        (uint256 r0After,) = IUniPoolPair(address(pair)).getReserves();

        assertLt(r0After, r0Before, "an ordinary half burn still withdraws");
        assertGt(r0After, r0Before / 4, "and withdraws roughly its share");
    }

    function _burnFraction(uint256 lpAmount) internal view returns (uint256 numerator_, uint256 denominator_) {
        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        if (lpAmount < totalSupply - IUniPoolPair(address(pair)).getLockedLiquidity()) {
            numerator_ = lpAmount * (PIPS - burnFeePips);
            denominator_ = totalSupply * PIPS;
        } else {
            numerator_ = lpAmount;
            denominator_ = totalSupply;
        }
    }

    function _postBurnReserves(uint256 numerator, uint256 denominator)
        internal
        view
        returns (uint256 reserve0_, uint256 reserve1_)
    {
        (reserve0_, reserve1_) = IUniPoolPair(address(pair)).getReserves();
        reserve0_ -= reserve0_.fullMulDiv(numerator, denominator);
        reserve1_ -= reserve1_.fullMulDiv(numerator, denominator);
    }

    function _reSolvedOutOfBounds(uint256 reserve0, uint256 reserve1) internal view returns (bool outOfBounds_) {
        (outOfBounds_,) = _reSolve(reserve0, reserve1);
    }

    function _reSolve(uint256 reserve0, uint256 reserve1) internal view returns (bool outOfBounds_, uint256 d_) {
        (uint64 ann, uint64 gamma, uint256 priceScale,, uint64 prec0, uint64 prec1) =
            IUniPoolPair(address(pair)).getCurveParams();
        uint256 value0 = reserve0 * prec0;
        uint256 value1 = (reserve1 * prec1).fullMulDiv(priceScale, 1e18);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return (true, 0);
        bool ok;
        (d_, ok) = CryptoSwapMath._tryGetD(ann, gamma, value0, value1);
        outOfBounds_ = !ok && d_ != 0;
    }

    function _lpAmountForScaledD(uint256 targetD) internal view returns (uint256 lpAmount_) {
        (,,, uint256 preBurnD,,) = IUniPoolPair(address(pair)).getCurveParams();
        uint256 totalSupply = lpOf(address(pair)).totalSupply();
        (,, uint24 burnFeePips) = IUniPoolPair(address(pair)).getFeesPips();
        lpAmount_ = (totalSupply * PIPS).fullMulDiv(preBurnD - targetD, preBurnD) / (PIPS - burnFeePips);
    }

    function _burnMostTwice() internal {
        for (uint256 i; i < 2; ++i) {
            uint256 balance = lpOf(address(pair)).balanceOf(lp);
            _burn(balance - balance / 1000);
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_burn_gateMatchesTheReSolvedPostBurnState(uint8[4] calldata shifts, uint64[4] calldata jitters)
        public
    {
        _openToken0Loan(1e18);
        for (uint256 round; round < 4; ++round) {
            uint256 balance = lpOf(address(pair)).balanceOf(lp);
            uint256 keepWad = bound(jitters[round], 1e18, 2e18) >> bound(shifts[round], 0, 30);
            uint256 lpAmount = bound(balance.zeroFloorSub(balance.fullMulDiv(keepWad, 1e18)), 1, balance);
            (uint256 numerator, uint256 denominator) = _burnFraction(lpAmount);
            (uint256 post0, uint256 post1) = _postBurnReserves(numerator, denominator);
            (bool reSolvedOutOfBounds, uint256 reSolvedD) = _reSolve(post0, post1);

            vm.prank(lp);
            try pair.burn(lpAmount, lp) {
                assertFalse(
                    reSolvedOutOfBounds, "an admitted burn never commits a state the re-solve classifies OutOfBounds"
                );
                (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
                assertEq(r0, post0, "token0 pricing reserve loses exactly the floored principal leg");
                assertEq(r1, post1, "token1 pricing reserve loses exactly the floored principal leg");
                (,,, uint256 d,,) = IUniPoolPair(address(pair)).getCurveParams();
                assertEq(d, reSolvedD, "invariantD is the cold solve of the post-burn reserves");
            } catch (bytes memory reason) {
                assertNotEq(
                    bytes4(reason),
                    IUniPoolPairCore.UniPoolPairBurnAfterDebt.selector,
                    "the loan is an earlier transaction's"
                );
                if (bytes4(reason) == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector) {
                    assertTrue(reSolvedOutOfBounds, "the gate refuses only a state the re-solve classifies OutOfBounds");
                }
                break;
            }
        }
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_scaledDJustAboveMinDCommitsAReSolvablePool() public {
        _openToken0Loan(1e18);
        _burnMostTwice();

        _burn(_lpAmountForScaledD(MIN_D + 1e12));

        (,,, uint256 d,,) = IUniPoolPair(address(pair)).getCurveParams();
        assertGe(d, MIN_D, "the scaled checkpoint sits at or above MIN_D");
        assertLt(d, MIN_D + 2e12, "and lands where the burn was sized to land");
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        assertFalse(_reSolvedOutOfBounds(r0, r1), "the committed state re-solves inside the absolute-scale domain");
        (uint256 loans0,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertEq(loans0, 1, "with the loan still open");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_scaledDJustBelowMinDIsRefused() public {
        _openToken0Loan(1e18);
        _burnMostTwice();

        uint256 lpAmount = _lpAmountForScaledD(MIN_D - 1e12);
        (uint256 numerator, uint256 denominator) = _burnFraction(lpAmount);
        (uint256 post0, uint256 post1) = _postBurnReserves(numerator, denominator);
        assertTrue(_reSolvedOutOfBounds(post0, post1), "the would-be state re-solves below MIN_D");

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector);
        pair.burn(lpAmount, lp);
    }
}
