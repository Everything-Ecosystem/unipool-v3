// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanParams,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    MAX_A,
    MAX_A_CHANGE,
    MAX_GAMMA,
    MAX_GAMMA_CHANGE,
    MAX_X,
    MIN_A,
    MIN_GAMMA,
    MIN_RAMP_TIME,
    MIN_X
} from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

contract ColdSolveHarness {
    function tryGetD(uint256 ann, uint256 gamma, uint256 x0, uint256 x1) external pure returns (uint256 d_, bool ok_) {
        (d_, ok_) = CryptoSwapMath._tryGetD(ann, gamma, x0, x1);
    }
}

contract UniPoolPairSolvedCheckpointTest is Test {
    using FixedPointMathLib for uint256;

    bytes32 internal constant STORAGE_MAIN = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;
    uint64 internal constant CHECKPOINT_UNSOLVED = 1 << 63;

    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal trader = address(0x7A4D);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    ColdSolveHarness internal solver;

    LoanId internal loan;
    uint256 internal lastRampStart;
    uint256 internal repegs;
    uint256 internal ramps;

    function setUp() public {
        solver = new ColdSolveHarness();
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), address(this));
        factory = UniPoolFactory(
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
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(6);
        token1.setDecimals(18);
        token0.mint(address(this), 3_000_000e6 + 7);
        token1.mint(address(this), 1000e18 + 11);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, 3_000_000e6 + 7, 1000e18 + 11, lp);
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        _fivePercent(true);
        _fivePercent(false);
        _fund(borrower);
        _fund(trader);
        _fund(lp);
        loan = _borrow(true, 40_000e6 + 3, 300);
        _borrow(false, 12e18 + 5, 300);
        lastRampStart = vm.getBlockTimestamp();
        _assertSolvedCheckpointIsTheColdSolve();
    }

    function test_sequence_coversRampStartsAndRepegCommits() public {
        for (uint256 seed = 1; seed <= 40; ++seed) {
            uint256 snapshot = vm.snapshotState();
            for (uint256 i; i < 24; ++i) {
                _act(uint256(keccak256(abi.encode(seed, i))));
                _assertSolvedCheckpointIsTheColdSolve();
            }
            (uint256 rampsSeen, uint256 repegsSeen) = (ramps, repegs);
            vm.revertToState(snapshot);
            if (rampsSeen != 0 && repegsSeen != 0) return;
        }
        fail("no 24-step sequence started a ramp and committed a repeg");
    }

    function test_repeg_commitCheckpointsTheColdSolveAtTheNewScale() public {
        vm.warp(vm.getBlockTimestamp() + 13);
        _swap(false, 900_000e6);
        vm.warp(vm.getBlockTimestamp() + 2 hours);
        pair.updateState();
        (,, uint256 scaleBefore,,,) = pair.getCurveParams();
        assertTrue(_forceRepeg(), "the drifted oracle lets the repeg commit");
        (,, uint256 scaleAfter,,,) = pair.getCurveParams();
        assertTrue(scaleAfter != scaleBefore);
        assertFalse(_flagged());
        _assertSolvedCheckpointIsTheColdSolve();
    }

    function test_ramp_midRampCheckpointIsOnlyACandidateAtItsOwnParameters() public {
        vm.warp(lastRampStart + MIN_RAMP_TIME + 1);
        _ramp(2, 3);
        _swap(true, 2e18);
        (uint64 ann0, uint64 gamma0,) = _stamps();
        _assertSolvedCheckpointIsTheColdSolve();
        vm.warp(vm.getBlockTimestamp() + 1);
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        assertTrue(ann != ann0 || gamma != gamma0, "one second of ramp moves the live parameters off the stamp");
        _assertSolvedCheckpointIsTheColdSolve();
        vm.warp(vm.getBlockTimestamp() + 3 days);
        _swap(false, 2000e6);
        (ann0, gamma0,) = _stamps();
        (ann, gamma,,,,) = pair.getCurveParams();
        assertEq(ann, ann0);
        assertEq(gamma, gamma0);
        _assertSolvedCheckpointIsTheColdSolve();
    }

    function testFuzz_checkpoint_isTheColdSolveOfTheCommittedReservesWheneverUnflagged(uint256 seed) public {
        for (uint256 i; i < 12; ++i) {
            uint256 roll = uint256(keccak256(abi.encode(seed, i)));
            _act(roll);
            _assertSolvedCheckpointIsTheColdSolve();
        }
    }

    function test_burn_checkpointsTheColdSolveOfTheReservesItLeaves() public {
        vm.warp(vm.getBlockTimestamp() + 13);
        uint256 lpBalance = IERC20(pair.getLPToken()).balanceOf(lp);
        vm.prank(lp);
        pair.burn(lpBalance / 50, lp);
        assertFalse(_flagged(), "a burn that leaves a priceable curve checkpoints its solve");
        _assertSolvedCheckpointIsTheColdSolve();
        vm.warp(vm.getBlockTimestamp() + 13);
        _swap(true, 3e18);
        assertFalse(_flagged(), "a swap commit keeps the checkpoint solved");
        _assertSolvedCheckpointIsTheColdSolve();
    }

    function test_mint_solvesTheCheckpointOnTheGrownReserves() public {
        vm.warp(vm.getBlockTimestamp() + 13);
        vm.prank(lp);
        pair.mint(30_000e6, 10e18, lp, "");
        assertFalse(_flagged());
        _assertSolvedCheckpointIsTheColdSolve();
    }

    function _act(uint256 roll) internal {
        vm.warp(vm.getBlockTimestamp() + 1 + roll % 7200);
        uint256 kind = roll % 8;
        uint256 size = roll % 5 == 0 ? 20 : 1;
        if (kind == 0) {
            _swap(true, uint128((1e18 + roll % 15e18) * size));
        } else if (kind == 1) {
            _swap(false, uint128((1000e6 + roll % 50_000e6) * size));
        } else if (kind == 2) {
            pair.updateState();
            (uint256 basis0, uint256 basis1) = pair.getMintBasis();
            uint128 amount0 = uint128(1000e6 + roll % 20_000e6);
            vm.prank(lp);
            pair.mint(amount0, uint128(uint256(amount0) * basis1 / basis0), lp, "");
        } else if (kind == 3) {
            uint256 lpBalance = IERC20(pair.getLPToken()).balanceOf(lp);
            vm.prank(lp);
            pair.burn(lpBalance / (20 + roll % 80), lp);
        } else if (kind == 4) {
            vm.prank(borrower);
            pair.repay(
                RepayParams({
                    loanId: loan,
                    amount: uint128(1e6 + roll % 500e6),
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                    requireCash: false,
                    callbackData: ""
                })
            );
        } else if (kind == 5) {
            vm.warp(vm.getBlockTimestamp() + 1 days);
            pair.updateState();
        } else if (kind == 6 && vm.getBlockTimestamp() > lastRampStart + MIN_RAMP_TIME) {
            _ramp(1 + roll % 10, 1 + (roll >> 8) % 10);
        } else {
            if (_forceRepeg()) ++repegs;
        }
    }

    function _ramp(uint256 annFactor, uint256 gammaFactor) internal {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        uint256 targetAnn =
            _clamp(annFactor % 2 == 0 ? uint256(ann) * annFactor : uint256(ann) / annFactor, MIN_A, MAX_A);
        uint256 targetGamma = _clamp(
            gammaFactor % 2 == 0 ? uint256(gamma) * gammaFactor : uint256(gamma) / gammaFactor, MIN_GAMMA, MAX_GAMMA
        );
        targetAnn = _clamp(targetAnn, uint256(ann) / MAX_A_CHANGE, uint256(ann) * MAX_A_CHANGE);
        targetGamma = _clamp(targetGamma, uint256(gamma) / MAX_GAMMA_CHANGE, uint256(gamma) * MAX_GAMMA_CHANGE);
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.rampAGamma(
            uint64(targetAnn),
            uint64(targetGamma),
            uint64(vm.getBlockTimestamp() + MIN_RAMP_TIME + 1 + annFactor * 1 days),
            one
        );
        lastRampStart = vm.getBlockTimestamp();
        ++ramps;
    }

    function _forceRepeg() internal returns (bool committed_) {
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        committed_ = factory.forceRepeg(one)[0];
    }

    function _clamp(uint256 v, uint256 lo, uint256 hi) internal pure returns (uint256) {
        return v < lo ? lo : v > hi ? hi : v;
    }

    function _assertSolvedCheckpointIsTheColdSolve() internal view {
        (uint64 stampAnn, uint64 stampGamma, uint24 lpSwapFeePips) = _stamps();
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 invariantD, uint64 p0, uint64 p1) = pair.getCurveParams();
        (uint24 lpFeePips,,) = pair.getFeesPips();
        assertEq(lpSwapFeePips, lpFeePips, "the stamp slot is read at the right offset");
        if (stampAnn != ann || stampGamma != gamma) return;
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        uint256 value0 = reserve0 * p0;
        uint256 value1 = (reserve1 * p1).fullMulDiv(priceScale, WAD);
        uint256 hi = FixedPointMathLib.max(value0, value1);
        if (hi < MIN_X || hi > MAX_X) return;
        (uint256 dCold, bool ok) = solver.tryGetD(ann, gamma, value0, value1);
        assertTrue(ok, "an unflagged checkpoint describes a priceable state");
        assertEq(invariantD, dCold, "an unflagged checkpoint is the cold solve of the committed reserves");
    }

    function _stamps() internal view returns (uint64 ann_, uint64 gamma_, uint24 lpSwapFeePips_) {
        uint256 word = uint256(vm.load(address(pair), bytes32(uint256(STORAGE_MAIN) + 4)));
        ann_ = uint64(word);
        gamma_ = uint64(word >> 64);
        lpSwapFeePips_ = uint24(word >> 128);
    }

    function _flagged() internal view returns (bool flagged_) {
        (, uint64 gamma,) = _stamps();
        flagged_ = gamma & CHECKPOINT_UNSOLVED != 0;
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal {
        vm.prank(trader);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
    }

    function _fund(address who) internal {
        token0.mint(who, 1e40);
        token1.mint(who, 1e40);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _fivePercent(bool isToken0) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: pair, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 500,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            sides
        );
    }

    function _tick(bool isToken0, int16 offset) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        tick_ = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        tick_ += pair.getTickBuffer() + offset;
    }

    function _borrow(bool isToken0, uint128 amount, int16 offset) internal returns (LoanId id_) {
        int24 tick = _tick(isToken0, offset);
        vm.prank(borrower);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }
}
