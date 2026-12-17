// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { BorrowParams, LiquidationResult, LoanId, LoanParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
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
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolPairBurnFenceArmsTest is Test {
    enum Status {
        Priced,
        OutOfRatio,
        OutOfBounds
    }

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0110);
    address internal borrower = address(0xB0B0);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function _deployPair(uint8 decimals0, uint8 decimals1, uint256 whole0, uint256 whole1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        token0.setDecimals(decimals0);
        token1.setDecimals(decimals1);
        uint128 genesis0 = uint128(whole0 * 10 ** decimals0);
        uint128 genesis1 = uint128(whole1 * 10 ** decimals1);
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);

        _fund(trader);
        _fund(borrower);
    }

    function _fund(address who) internal {
        token0.mint(who, 1e36);
        token1.mint(who, 1e36);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _status() internal view returns (Status status_) {
        status_ = Status(pair.getCurveStatus());
    }

    function _trySwapToken1In(uint128 amountIn) internal returns (bool ok_) {
        vm.prank(trader);
        try pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" })
        ) {
            ok_ = true;
        } catch { }
    }

    function _tryBurn(uint256 lpAmount) internal returns (bool ok_, bytes4 selector_) {
        vm.prank(lp);
        try pair.burn(lpAmount, lp) returns (uint128, uint128) {
            ok_ = true;
        } catch (bytes memory reason) {
            selector_ = bytes4(reason);
        }
    }

    function _largestAcceptedToken1In(uint128 accepted, uint128 refused) internal returns (uint128 accepted_) {
        while (refused - accepted > 1) {
            uint128 mid = accepted + (refused - accepted) / 2;
            uint256 probe = vm.snapshotState();
            bool ok = _trySwapToken1In(mid);
            vm.revertToStateAndDelete(probe);
            if (ok) accepted = mid;
            else refused = mid;
        }
        accepted_ = accepted;
    }

    function _lastLpExitLandsOutOfRatio(uint128 swapIn) internal returns (bool outOfRatio_) {
        uint256 probe = vm.snapshotState();
        if (_trySwapToken1In(swapIn)) {
            (bool ok,) = _tryBurn(lpOf(address(pair)).balanceOf(lp));
            outOfRatio_ = ok && _status() == Status.OutOfRatio;
        }
        vm.revertToStateAndDelete(probe);
    }

    function _edgeSwapWhoseLastLpExitLandsOutOfRatio() internal returns (uint128 swapIn_) {
        uint128 edge = _largestAcceptedToken1In(1e3, 1e30);
        uint128 step = edge / 1e9 + 1;
        for (uint128 k; k < 200; ++k) {
            if (_lastLpExitLandsOutOfRatio(edge - k * step)) return edge - k * step;
        }
        fail("non-vacuity: no edge state whose last-LP exit commits OutOfRatio (re-tune the probe)");
    }

    function _openToken1Loan(uint128 amountOut) internal returns (LoanId loanId_) {
        (uint256 priceBuy,) = pair.getPriceBand();
        int24 tick = pair.calcTickAtPrice(priceBuy, pair.getInterestMultiplier1(), RAY, true);
        int24 liquidationTick = tick + pair.getTickBuffer() + 100;
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: amountOut, liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
    }

    function _burnEvent(Vm.Log[] memory logs) internal view returns (bool feeExempt_) {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Burn.selector) continue;
            (,,,,, feeExempt_) = abi.decode(logs[i].data, (uint256, uint128, uint128, uint128, uint128, bool));
            ++seen;
        }
        assertEq(seen, 1, "one Burn event");
    }

    function test_burn_loanFreeLastLpExitIntoOutOfRatioIsAdmitted() public {
        _deployPair(18, 6, 270_000, 2700);
        uint128 swapIn = _edgeSwapWhoseLastLpExitLandsOutOfRatio();

        assertTrue(_trySwapToken1In(swapIn), "the edge swap lands");
        assertEq(uint256(_status()), uint256(Status.Priced), "the edge state is priced");
        uint256 balance = lpOf(address(pair)).balanceOf(lp);
        assertEq(balance, pair.getLPSupply() - pair.getLockedLiquidity(), "lp holds everything but the lock");

        vm.recordLogs();
        (bool ok, bytes4 selector) = _tryBurn(balance);
        assertTrue(ok, "the loan-free last LP exits whatever terminal it leaves");
        assertEq(selector, bytes4(0), "no refusal");
        assertTrue(_burnEvent(vm.getRecordedLogs()), "the exit is the fee-exempt last-LP burn");
        assertEq(uint256(_status()), uint256(Status.OutOfRatio), "the committed lock slice classifies OutOfRatio");
        assertEq(pair.getLPSupply(), pair.getLockedLiquidity(), "only the genesis lock stays outstanding");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_loansOpenAndAShrinkThatClassifiesOutOfRatioRevertsUnpriceable() public {
        _deployPair(18, 6, 270_000, 2700);
        uint128 swapIn = _edgeSwapWhoseLastLpExitLandsOutOfRatio();

        uint256 genesis = vm.snapshotState();
        assertTrue(_trySwapToken1In(swapIn), "the loan-free twin reaches the edge state");
        (uint256 freeReserve0, uint256 freeReserve1) = pair.getReserves();
        vm.revertToStateAndDelete(genesis);

        LoanId loanId = _openToken1Loan(1e4);
        assertTrue(_trySwapToken1In(swapIn), "the same edge swap lands with the loan open");
        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        assertEq(reserve0, freeReserve0, "the loan leaves the token0 pricing reserve the loan-free twin reached");
        assertEq(reserve1, freeReserve1, "the loan leaves the token1 pricing reserve the loan-free twin reached");

        uint256 probe = vm.snapshotState();
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertEq(res.liquidatedTicks0 + res.liquidatedTicks1, 0, "nothing is due");
        assertTrue(pair.getIsLoanActive(loanId), "the healthy loan stays open");
        vm.revertToStateAndDelete(probe);

        (bool ok, bytes4 selector) = _tryBurn(lpOf(address(pair)).balanceOf(lp));
        assertFalse(ok, "with a loan open no burn may commit OutOfRatio, the last LP's included");
        assertEq(selector, IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector, "refused by the post-burn fence");
        assertEq(uint256(_status()), uint256(Status.Priced), "the curve stays priced");
        assertTrue(pair.getIsLoanActive(loanId), "and the healthy loan is never swept");
    }

    function test_burn_loanFreeNonLastLpCommittingOutOfBoundsIsAdmitted() public {
        _deployPair(18, 18, 2700, 2700);
        (uint24 lpFee, uint24 protocolFee,) = pair.getFeesPips();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.setFees(lpFee, protocolFee, 0, 0, 0, 0, 0, pairs);

        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(address(0xdead), 1);
        uint256 balance = lpToken.balanceOf(lp);
        assertLt(balance, pair.getLPSupply() - pair.getLockedLiquidity(), "one LP wei elsewhere: not the last LP");

        vm.recordLogs();
        (bool ok, bytes4 selector) = _tryBurn(balance);
        assertTrue(ok, "a loan-free burn into OutOfBounds stays admitted: the dust-scale curve is exit-live");
        assertEq(selector, bytes4(0), "no refusal");
        assertFalse(_burnEvent(vm.getRecordedLogs()), "a fee-bearing burn, not the last-LP exit");
        assertEq(uint256(_status()), uint256(Status.OutOfBounds), "the committed curve is below the scale floor");
        assertEq(pair.getLPSupply(), pair.getLockedLiquidity() + 1, "the lock and the parked wei stay outstanding");
    }
}
