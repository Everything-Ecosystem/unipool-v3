// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { BorrowParams, InterestParams, LoanId, LoanParams, PairToken, RepayParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { PIPS, RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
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

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

contract UniPoolPairInterestRayPrecisionForkTest is Test {
    struct Run {
        uint256 updates;
        uint256 interestPaid;
        uint256 lpCredit;
        uint256 protocolCut;
        int256 uncredited;
    }

    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant FEE_COLLECTOR = address(0xFEE);
    uint256 internal constant HOUR = 3600;
    uint24 internal constant PROTOCOL_FEE_PIPS = 150_000;

    address internal lp = makeAddr("lp");
    address internal trader = makeAddr("trader");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    IERC20 internal borrowed;
    bool internal side0;

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum");
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum RPC");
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
                            FEE_COLLECTOR,
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function test_usdc_everyCadenceCreditsTheInterestTheBorrowerPays() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        _fivePercent(USDC);
        uint256 snap = vm.snapshotState();
        Run[4] memory hundred = _measure("WETH/USDC 5%, borrow 100 USDC", USDC, 100e6);
        vm.revertToState(snap);
        Run[4] memory thousand = _measure("WETH/USDC 5%, borrow 1,000 USDC", USDC, 1000e6);
        vm.revertToState(snap);
        _measure("WETH/USDC 5%, borrow 10,000 USDC", USDC, 10_000e6);

        assertGt(thousand[3].lpCredit, 4800, "1,000 USDC updated every second credits the LPs their 85%");
        assertGt(thousand[3].protocolCut, 840, "and books the protocol its 15%");
        assertGt(hundred[3].lpCredit, 480, "100 USDC updated every second credits the LPs their 85%");
        assertGt(hundred[3].protocolCut, 80, "and books the protocol its 15%");
    }

    function test_wbtc_everyCadenceCreditsTheInterestTheBorrowerPays() public {
        _createPair(WBTC, 50e8, USDC, 5_000_000e6);
        _fivePercent(WBTC);
        uint256 snap = vm.snapshotState();
        _measure("WBTC/USDC 5%, borrow 0.01 WBTC", WBTC, 0.01e8);
        vm.revertToState(snap);
        Run[4] memory tenth = _measure("WBTC/USDC 5%, borrow 0.1 WBTC", WBTC, 0.1e8);
        vm.revertToState(snap);
        _measure("WBTC/USDC 5%, borrow 0.2 WBTC", WBTC, 0.2e8);

        assertGt(tenth[1].lpCredit, 45, "0.1 WBTC updated every minute credits the LPs their 85%");
        assertGe(tenth[1].protocolCut, 8, "and books the protocol its 15%");
    }

    function _createPair(address a, uint128 amountA, address b, uint128 amountB) internal {
        (address t0, address t1, uint128 g0, uint128 g1) = a < b ? (a, b, amountA, amountB) : (b, a, amountB, amountA);
        deal(t0, address(this), g0);
        deal(t1, address(this), g1);
        IERC20(t0).approve(address(factory), g0);
        IERC20(t1).approve(address(factory), g1);
        (pair,) = createOpenPair(factory, t0, t1, 10_000, g0, g1, lp);
        deal(t0, trader, type(uint128).max);
        deal(t1, trader, type(uint128).max);
        vm.startPrank(trader);
        IERC20(t0).approve(address(pair), type(uint256).max);
        IERC20(t1).approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _fivePercent(address token) internal {
        (IERC20 t0,) = pair.getTokens();
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: pair, isToken0: address(t0) == token });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: PROTOCOL_FEE_PIPS,
                optimalPointBps: 9000,
                interestRateBaseBps: 500,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            sides
        );
    }

    function _borrow(address token, uint128 amountOut) internal returns (LoanId id_) {
        (IERC20 t0,) = pair.getTokens();
        side0 = address(t0) == token;
        borrowed = IERC20(token);
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        int24 tick = side0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        tick += pair.getTickBuffer() + 100;
        vm.prank(trader);
        (id_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: side0,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: trader,
                to: trader,
                callbackData: ""
            })
        );
    }

    function _side() internal view returns (uint256 basis_, uint256 fee_) {
        (uint256 b0, uint256 b1) = pair.getMintBasis();
        (uint256 f0, uint256 f1) = pair.getAccumulatedProtocolFees();
        (basis_, fee_) = side0 ? (b0, f0) : (b1, f1);
    }

    function _uncredited() internal view returns (int256 uncredited_) {
        (uint256 basis, uint256 fee) = _side();
        uncredited_ = int256(borrowed.balanceOf(address(pair))) - int256(basis) - int256(fee);
    }

    function _run(LoanId id, uint256 step) internal returns (Run memory r_) {
        uint256 start = vm.getBlockTimestamp();
        (uint256 basis0, uint256 fee0) = _side();
        for (uint256 t = step; t <= HOUR; t += step) {
            vm.warp(start + t);
            pair.updateState();
            ++r_.updates;
        }
        (uint256 basis1, uint256 fee1) = _side();
        r_.lpCredit = basis1 - basis0;
        r_.protocolCut = fee1 - fee0;
        r_.interestPaid = _repayAll(id);
        pair.updateState();
        r_.uncredited = _uncredited();
    }

    function _repayAll(LoanId id) internal returns (uint256 interest_) {
        uint128 principal = pair.getLoan(id).amount;
        uint256 before = borrowed.balanceOf(trader);
        vm.prank(trader);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: principal,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        interest_ = before - borrowed.balanceOf(trader) - principal;
    }

    function _measure(string memory label, address token, uint128 amountOut) internal returns (Run[4] memory runs_) {
        borrowed = IERC20(token);
        (IERC20 t0,) = pair.getTokens();
        side0 = address(t0) == token;
        int256 uncreditedBefore = _uncredited();
        LoanId id = _borrow(token, amountOut);
        console2.log("=== %s | borrowed raw %s", label, amountOut);
        uint256[4] memory steps = [HOUR, uint256(60), uint256(12), uint256(1)];
        for (uint256 i; i < 4; ++i) {
            uint256 snap = vm.snapshotState();
            runs_[i] = _run(id, steps[i]);
            vm.revertToState(snap);
            Run memory r = runs_[i];
            int256 left = int256(r.interestPaid) - int256(r.lpCredit) - int256(r.protocolCut);
            console2.log("step s %s | updates %s | borrower interest paid %s", steps[i], r.updates, r.interestPaid);
            console2.log(
                "    LP credit %s | protocol cut %s | uncredited %s", r.lpCredit, r.protocolCut, vm.toString(left)
            );
            console2.log("    15 percent of the interest paid %s", r.interestPaid * PROTOCOL_FEE_PIPS / PIPS);
            assertApproxEqAbs(
                r.protocolCut,
                r.interestPaid * PROTOCOL_FEE_PIPS / PIPS,
                2,
                "the protocol books its 15% of what the borrower pays at every cadence"
            );
            assertLe(left, 3, "the LPs and the protocol are credited what the borrower pays, to the dust");
            assertGe(left, -2, "never more than the borrower pays");
            assertLe(r.uncredited - uncreditedBefore, 3, "the repaid cycle leaves no ownerless interest");
            assertGe(r.uncredited, 0, "the pool is never short of the LP claim and the fee pot");
        }
        for (uint256 i; i < 3; ++i) {
            assertApproxEqAbs(
                runs_[i].lpCredit + runs_[i].protocolCut,
                runs_[3].lpCredit + runs_[3].protocolCut,
                4,
                "the cadence does not change what the hour credits"
            );
        }
    }
}
