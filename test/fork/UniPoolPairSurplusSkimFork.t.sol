// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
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
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "../integration/UniPoolPairSwapFill.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract SurplusRecipientVault {
    function balance(IERC20 token) external view returns (uint256 balance_) {
        balance_ = token.balanceOf(address(this));
    }
}

contract UniPoolPairSurplusSkimForkTest is Test {
    uint256 internal constant ARBITRUM_CHAIN_ID = 42_161;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;

    address internal lp = makeAddr("lp");
    address internal borrower = makeAddr("borrower");
    address internal lender = makeAddr("lender");
    address internal trader = makeAddr("trader");

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolPairFillHarness internal harness;
    IERC20 internal token0;
    IERC20 internal token1;
    SurplusRecipientVault internal vault;

    function setUp() public {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum");
        assertEq(block.chainid, ARBITRUM_CHAIN_ID, "URL_ARBITRUM_MAINNET is not an Arbitrum RPC");
        vault = new SurplusRecipientVault();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            makeAddr("collector"),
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

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_usdcSide_workedFlowBothTokensAndTheFullWindDown() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        bool usdcIs0 = address(token0) == USDC;
        _rates(usdcIs0, 2000);
        _lend(usdcIs0, 100_000e6 + 7);
        LoanId id = _borrow(usdcIs0, 500_000e6 + 3, 60);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.stabilize();
        uint256 snap = vm.snapshotState();
        (int256 crumbs,) = pair.getRoundingSurplus(usdcIs0);
        vm.revertToState(snap);
        deal(address(_token(usdcIs0)), address(pair), _token(usdcIs0).balanceOf(address(pair)) + 3);
        (int256 ownerless,) = pair.getRoundingSurplus(usdcIs0);
        assertEq(ownerless - crumbs, 3, "a donation is ownerless to the raw unit");
        _repay(id);
        _skimChecked(usdcIs0);
        _skimChecked(!usdcIs0);
        _windDown();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_usdcSide_hourlyCadenceForAMonthLeavesOnlyCrumbsUntilTheRepay() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        bool usdcIs0 = address(token0) == USDC;
        _rates(usdcIs0, 1000);
        _lend(usdcIs0, 250_000e6 + 11);
        LoanId id = _borrow(usdcIs0, 700_000e6 + 13, 60);
        for (uint256 h; h < 720; ++h) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            pair.updateState();
        }
        (int256 ownerless, uint256 skimmable) = pair.getRoundingSurplus(usdcIs0);
        assertLe(ownerless, 64, "a month of hourly accrual leaves only crumbs ownerless");
        assertLe(skimmable, uint256(ownerless > 0 ? ownerless : int256(0)));
        _repay(id);
        (int256 ownerlessAfter, uint256 skimmableAfter) = pair.getRoundingSurplus(usdcIs0);
        assertGe(ownerlessAfter, ownerless, "the repay's ceil only adds crumbs");
        if (ownerlessAfter > 0) {
            assertLe(skimmableAfter, uint256(ownerlessAfter), "the skim never takes past the ownerless surplus");
            assertApproxEqAbs(
                skimmableAfter,
                uint256(ownerlessAfter),
                64,
                "after the repay the base covers it, less the credit's crumbs"
            );
        }
        console2.log("ownerless before the repay", ownerless);
        console2.log("ownerless after the repay", ownerlessAfter);
        _skimChecked(usdcIs0);
        _windDown();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_lastLpExit_afterASkimOfEachToken() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        bool usdcIs0 = address(token0) == USDC;
        _rates(usdcIs0, 1500);
        LoanId id = _borrow(usdcIs0, 300_000e6 + 1, 60);
        vm.warp(vm.getBlockTimestamp() + 90 days);
        _repay(id);
        _swap(true, uint128(_token(false).balanceOf(address(pair)) / 1000));
        _swap(false, uint128(_token(true).balanceOf(address(pair)) / 1000));
        _skimChecked(usdcIs0);
        _skimChecked(!usdcIs0);
        _windDown();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_wbtcLentCollateral_liquidationThenSkim() public {
        _createPair(WBTC, 50e8, USDC, 5_000_000e6);
        bool wbtcIs0 = address(token0) == WBTC;
        _rates(wbtcIs0, 100_000);
        LoanId seasonId = _borrow(wbtcIs0, 5e8 + 3, 400);
        vm.warp(vm.getBlockTimestamp() + 30 days + 17);
        _repay(seasonId);
        _rates(wbtcIs0, 500);
        LoanId id = _borrow(!wbtcIs0, 200_000e6 + 7, 2);
        vm.prank(borrower);
        pair.lendCollateral(id);
        assertTrue(pair.getLoan(id).isLent, "setup: the WBTC collateral is lent");
        _skimChecked(wbtcIs0);
        _swap(!wbtcIs0, uint128(_token(wbtcIs0).balanceOf(address(pair)) * 3));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.stabilize();
        (int256 before,) = pair.getRoundingSurplus(wbtcIs0);
        pair.liquidate(100);
        assertFalse(pair.getIsLoanActive(id), "COVERAGE: the lent-collateral loan was liquidated");
        (int256 afterLiq,) = pair.getRoundingSurplus(wbtcIs0);
        assertLe(afterLiq, before + 1, "the seizure creates no ownerless value");
        assertGe(afterLiq, before - 2, "it only folds the pool's crumbs into the LP claim");
        _skimChecked(wbtcIs0);
        assertEq(_skimChecked(wbtcIs0), 0, "a second skim finds nothing");
        _windDown();
    }

    function test_skim_paysARealContractRecipientWithTheEventFirst() public {
        _createPair(WETH, 1000e18, USDC, 2_400_000e6);
        bool usdcIs0 = address(token0) == USDC;
        _rates(usdcIs0, 2000);
        LoanId id = _borrow(usdcIs0, 400_000e6 + 3, 60);
        vm.warp(vm.getBlockTimestamp() + 60 days);
        _repay(id);
        deal(address(_token(usdcIs0)), address(pair), _token(usdcIs0).balanceOf(address(pair)) + 1_000_003);
        uint256 vaultBefore = vault.balance(_token(usdcIs0));
        (uint256 potBefore0, uint256 potBefore1) = pair.getAccumulatedProtocolFees();
        vm.recordLogs();
        uint256 skimmed = factory.skimSurplus(pair, usdcIs0, address(vault), type(uint256).max);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertGe(skimmed, 1_000_000, "the donation is skimmed");
        assertEq(vault.balance(_token(usdcIs0)) - vaultBefore, skimmed, "the contract recipient is paid the skim");
        (uint256 potAfter0, uint256 potAfter1) = pair.getAccumulatedProtocolFees();
        assertEq(potAfter0, potBefore0, "the fee pot is untouched");
        assertEq(potAfter1, potBefore1, "the fee pot is untouched");
        (uint256 skimmedAt, uint256 transferAt) = (type(uint256).max, type(uint256).max);
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IUniPoolPairCore.SurplusSkimmed.selector && logs[i].emitter == address(pair)) {
                skimmedAt = i;
            }
            if (logs[i].topics[0] == IERC20.Transfer.selector && logs[i].emitter == address(_token(usdcIs0))) {
                transferAt = i;
            }
        }
        assertLt(skimmedAt, transferAt, "SurplusSkimmed precedes the transfer");
        assertLt(transferAt, logs.length, "the transfer ran");
        _assertNotShort("after the skim");
    }

    function _token(bool isToken0) internal view returns (IERC20 token_) {
        token_ = isToken0 ? token0 : token1;
    }

    function _createPair(address a, uint128 amountA, address b, uint128 amountB) internal {
        (address t0, address t1, uint128 g0, uint128 g1) = a < b ? (a, b, amountA, amountB) : (b, a, amountB, amountA);
        deal(t0, address(this), g0);
        deal(t1, address(this), g1);
        IERC20(t0).approve(address(factory), g0);
        IERC20(t1).approve(address(factory), g1);
        (pair,) = createOpenPair(factory, t0, t1, 10_000, g0, g1, lp);
        harness = UniPoolPairFillHarness(address(pair));
        (token0, token1) = (IERC20(t0), IERC20(t1));
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = pair;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, one);
        factory.setSwapPriceToleranceBps(type(uint16).max, one);
        address[3] memory actors = [borrower, lender, trader];
        for (uint256 i; i < 3; ++i) {
            deal(t0, actors[i], type(uint128).max / 4);
            deal(t1, actors[i], type(uint128).max / 4);
            vm.startPrank(actors[i]);
            IERC20(t0).approve(address(pair), type(uint256).max);
            IERC20(t1).approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _rates(bool isToken0, uint32 baseBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: pair, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 100_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _borrow(bool isToken0, uint128 want, int16 offset) internal returns (LoanId id_) {
        (uint256 priceBuy, uint256 priceSell) = pair.getPriceBand();
        int24 tick = isToken0
            ? pair.calcTickAtPrice(WAD * WAD / priceSell, pair.getInterestMultiplier0(), RAY, true)
            : pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        tick += pair.getTickBuffer() + offset;
        (uint256 onTick, uint256 inRange) = pair.getAvailableBorrow(tick, isToken0);
        uint256 room = (onTick < inRange ? onTick : inRange) / 2;
        uint128 amount = uint128(want < room ? want : room);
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
        _assertNotShort("after a borrow");
    }

    function _repay(LoanId id) internal {
        uint128 amount = pair.getLoan(id).amount;
        vm.prank(borrower);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1 hours),
                requireCash: false,
                callbackData: ""
            })
        );
        _assertNotShort("after a repay");
    }

    function _lend(bool isToken0, uint128 assets) internal {
        vm.prank(lender);
        pair.lendAssets(isToken0, assets, address(0));
        _assertNotShort("after a lend");
    }

    function _swap(bool isToken0Out, uint128 amountIn) internal {
        vm.prank(trader);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
    }

    function _skimChecked(bool isToken0) internal returns (uint256 skimmed_) {
        pair.stabilize();
        (int256 ownerless, uint256 skimmable) = pair.getRoundingSurplus(isToken0);
        uint256 vaultBefore = vault.balance(_token(isToken0));
        skimmed_ = factory.skimSurplus(pair, isToken0, address(vault), type(uint256).max);
        assertEq(skimmed_, skimmable, "the skim takes the view's quote");
        assertEq(vault.balance(_token(isToken0)) - vaultBefore, skimmed_, "the recipient receives exactly the skim");
        (int256 ownerlessAfter,) = pair.getRoundingSurplus(isToken0);
        assertEq(ownerlessAfter, ownerless - int256(skimmed_), "the surplus drops by exactly the skim");
        _assertNotShort("after a skim");
        console2.log("skimmed", skimmed_);
    }

    function _windDown() internal {
        LoanId[] memory owned = OwnedLoans.ids(pair, borrower);
        for (uint256 n = owned.length; n > 0; --n) {
            if (pair.getIsLoanActive(owned[n - 1])) _repay(owned[n - 1]);
        }
        for (uint256 side; side < 2; ++side) {
            (, uint128 shares,) = pair.getSupplyPosition(lender, side == 0);
            if (shares == 0) continue;
            vm.prank(lender);
            pair.unlendShares(side == 0, shares, address(0));
            _assertNotShort("after an unlend");
        }
        uint256 held = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        pair.burn(held, lp);
        _assertNotShort("after the last LP exit");
        for (uint256 side; side < 2; ++side) {
            (int256 ownerless,) = pair.getRoundingSurplus(side == 0);
            assertGe(ownerless, -2, "the wound-down side owes nothing its balance cannot pay");
        }
    }

    function _assertNotShort(string memory where) internal view {
        for (uint256 side; side < 2; ++side) {
            bool isToken0 = side == 0;
            (uint256 order, uint256 collateral, uint256 supply) = harness.committedEscrowAvailability(isToken0);
            (,,,,, uint256 fillClaims) = pair.getSideLedger(isToken0);
            uint256 reserved = harness.committedFreeReserve(isToken0) + pair.getRealizedFeeReserve(isToken0) + order
                + collateral + supply + fillClaims;
            assertGe(_token(isToken0).balanceOf(address(pair)), reserved, string.concat("pool short ", where));
        }
    }
}
