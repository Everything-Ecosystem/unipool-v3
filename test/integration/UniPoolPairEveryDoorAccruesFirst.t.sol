// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { Vm, VmSafe } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    OrderExit,
    OrderPlacement,
    RepayParams,
    SwapParams,
    TickFill
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairEveryDoorAccruesFirstTest is Test {
    bytes4 internal constant UPDATE_STATE = bytes4(keccak256("updateState()"));
    bytes4 internal constant UPDATE_STATE_EXTERNAL = bytes4(keccak256("updateStateExternal()"));
    uint256 internal constant ELAPSED = 1 days;

    address internal owner = address(this);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x3A3E5);
    address internal filler = address(0xF111);
    address internal lender = address(0x1E4D);

    MockERC20 internal token0;
    MockERC20 internal token1;
    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;

    LoanId internal loan0;
    LoanId internal loan1;
    LoanId internal lentLoan;
    uint256 internal wallId;
    int24 internal wallTick;
    uint256 internal lentOrderId;
    int24 internal liquidityTick;

    int24 internal doorTick;
    uint16 internal doorPlan;
    uint128 internal doorAmount;
    uint128 internal doorAmount1;
    bytes internal lastReturn;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(deployUniPoolPairFillHarness()), owner);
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
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPairFillHarness(address(p));
        views = p;

        _fund();
        _setRates(true);
        _setRates(false);
        _lend(true);
        _lend(false);
        _placeBook();
        _openLoans();
        _trade();
        pair.updateState();
    }

    function test_mint_aBlockAfterTheLastAccrualAccruesFirst() public {
        _aBlockLater();
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (doorAmount, doorAmount1) = (uint128(basis0 / 100), uint128(basis1 / 100));
        _assertAccruesFirstNow(_mint);
    }

    function test_burn_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_burn);
    }

    function test_swap_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_swap);
    }

    function test_swapCapped_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_swapCapped);
    }

    function test_swapWithHint_aBlockAfterTheLastAccrualAccruesFirst() public {
        _aBlockLater();
        doorPlan = views.quoteSwapPlan(true, 1000e18);
        _assertAccruesFirstNow(_swapWithHint);
    }

    function test_borrow_aBlockAfterTheLastAccrualAccruesFirst() public {
        _aBlockLater();
        doorTick = _liquidationTick(true, 6);
        _assertAccruesFirstNow(_borrow);
    }

    function test_borrowMultiple_aBlockAfterTheLastAccrualAccruesFirst() public {
        _aBlockLater();
        doorTick = _liquidationTick(false, 6);
        _assertAccruesFirstNow(_borrowMultiple);
    }

    function test_repay_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_repay);
    }

    function test_lendCollateral_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_lendCollateral);
    }

    function test_unlendCollateral_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_unlendCollateral);
    }

    function test_transferLoan_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_transferLoan);
    }

    function test_moveLoanTick_aBlockAfterTheLastAccrualAccruesFirst() public {
        doorTick = views.getLoan(loan0).tick + 2;
        _assertAccruesFirst(_moveLoanTick);
    }

    function test_lendAssets_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_lendAssets);
    }

    function test_lendShares_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_lendShares);
    }

    function test_unlendShares_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_unlendShares);
    }

    function test_unlendAssets_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_unlendAssets);
    }

    function test_unlendSharesFrom_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_redeem);
    }

    function test_unlendAssetsFrom_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_withdraw);
    }

    function test_transferSupply_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_transferSupply);
    }

    function test_placeOrder_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_placeOrder);
    }

    function test_placeOrderLent_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_placeOrderLent);
    }

    function test_placeOrders_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_placeOrders);
    }

    function test_fillTick_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_fillTick);
    }

    function test_fillTicks_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_fillTicks);
    }

    function test_cancelOrder_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_cancelOrder);
    }

    function test_cancelOrderLent_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_cancelLentOrder);
    }

    function test_collectOrder_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_collectOrder);
    }

    function test_exitOrders_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_exitOrders);
    }

    function test_placeLiquidity_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_placeLiquidity);
    }

    function test_closeLiquidity_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_closeLiquidity);
    }

    function test_liquidate_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_liquidate);
    }

    function test_liquidateBounded_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_liquidateBounded);
    }

    function test_stabilize_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_stabilize);
    }

    function test_updateState_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_updateState);
    }

    function test_distributeProtocolFees_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_distributeProtocolFees);
    }

    function test_repegDonate_aBlockAfterTheLastAccrualAccruesFirst() public {
        _drift();
        pair.updateState();
        _aBlockLater();
        (,,,,, uint256 amount0,) = views.previewRepeg();
        assertGt(amount0, 0, "the drift leaves a donation-funded repeg");
        doorAmount = uint128(amount0);
        _assertAccruesFirstNow(_repegDonate);
        assertTrue(abi.decode(lastReturn, (bool)), "the donation committed a repeg");
    }

    function test_forceRepeg_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_forceRepeg);
    }

    function test_skimSurplus_aBlockAfterTheLastAccrualAccruesFirst() public {
        token0.mint(address(pair), 1e18);
        _assertAccruesFirst(_skimSurplus);
    }

    function test_setInterestRates_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_setInterestRates);
    }

    function test_setBorrowLimitBps_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_setBorrowLimitBps);
    }

    function test_setLendBorrowBps_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_setLendBorrowBps);
    }

    function test_setLendFactor_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_setLendFactor);
    }

    function test_setPriceDecay_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_setPriceDecay);
    }

    function test_rampAGamma_aBlockAfterTheLastAccrualAccruesFirst() public {
        _assertAccruesFirst(_rampAGamma);
    }

    function test_doorList_classifiesEverySelectorOfThePair() public {
        bytes4[] memory accruing = _accruingDoors();
        bytes4[] memory other = _otherSelectors();
        string[] memory signatures = BuildArtifact.signatures(
            type(UniPoolPair).creationCode, address(new UniPoolPair(address(new UniPoolPairViews()))).code
        );
        for (uint256 i; i < signatures.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(signatures[i])));
            uint256 hits = _count(accruing, selector) + _count(other, selector);
            assertEq(hits, 1, string.concat(signatures[i], ": classified exactly once"));
        }
        assertEq(signatures.length, accruing.length + other.length, "every classified selector is the pair's");
    }

    function _assertAccruesFirst(function() internal returns (bytes memory) door) internal {
        _aBlockLater();
        _assertAccruesFirstNow(door);
    }

    function _assertAccruesFirstNow(function() internal returns (bytes memory) door) internal {
        uint256 root = vm.snapshotState();
        uint256 lastUpdate = views.getLastUpdateTimestamp();
        assertLt(lastUpdate, block.timestamp, "the door runs a block after the last accrual");
        uint256 m0 = views.previewInterestMultiplier0(block.timestamp);
        uint256 m1 = views.previewInterestMultiplier1(block.timestamp);
        uint256 l0 = views.previewYieldAccumulator(false);
        uint256 l1 = views.previewYieldAccumulator(true);
        _assertAccrualOwed(m0, m1, l0, l1);

        vm.startStateDiffRecording();
        bytes memory ret = door();
        uint256 preambles = _accruals(vm.stopAndReturnStateDiff());
        bytes32 state = _fingerprint();
        assertGe(preambles, 1, "the door runs the accrual");
        assertEq(views.getLastUpdateTimestamp(), block.timestamp, "the door accrued to this block");
        assertEq(views.getInterestMultiplier0(), m0, "M0 is the preview taken before the door");
        assertEq(views.getInterestMultiplier1(), m1, "M1 is the preview taken before the door");
        (uint256 supplyIndex0, uint256 supplyIndex1) = views.getLastYieldAccumulator();
        assertEq(supplyIndex0, l0, "L0 is the preview taken before the door");
        assertEq(supplyIndex1, l1, "L1 is the preview taken before the door");

        vm.revertToState(root);
        pair.updateState();
        bytes memory settledRet = door();
        assertEq(keccak256(ret), keccak256(settledRet), "the door returns what it returns on an accrued state");
        assertEq(state, _fingerprint(), "the door leaves what it leaves on an accrued state");
        lastReturn = ret;
    }

    function _assertAccrualOwed(uint256 m0, uint256 m1, uint256 l0, uint256 l1) internal view {
        assertGt(m0, views.getInterestMultiplier0(), "token0 interest is owed");
        assertGt(m1, views.getInterestMultiplier1(), "token1 interest is owed");
        (uint256 supplyIndex0, uint256 supplyIndex1) = views.getLastYieldAccumulator();
        assertGt(l0, supplyIndex0, "token0 suppliers are owed yield");
        assertGt(l1, supplyIndex1, "token1 suppliers are owed yield");
    }

    function _accruals(Vm.AccountAccess[] memory accesses) internal pure returns (uint256 count_) {
        for (uint256 i; i < accesses.length; ++i) {
            if (accesses[i].kind != VmSafe.AccountAccessKind.DelegateCall || accesses[i].data.length < 4) continue;
            bytes4 selector = bytes4(accesses[i].data);
            if (selector == UPDATE_STATE || selector == UPDATE_STATE_EXTERNAL) ++count_;
        }
    }

    function _fingerprint() internal view returns (bytes32 hash_) {
        hash_ = keccak256(
            abi.encode(
                pair.ledger0(),
                pair.ledger1(),
                _view(abi.encodeCall(IUniPoolPairViews.getReserves, ())),
                _view(abi.encodeCall(IUniPoolPairViews.getCurveParams, ())),
                _view(abi.encodeCall(IUniPoolPairViews.getOracleState, ())),
                _view(abi.encodeCall(IUniPoolPairViews.getPriceBand, ())),
                _view(abi.encodeCall(IUniPoolPairViews.getAccumulatedProtocolFees, ())),
                token0.balanceOf(address(pair)),
                token1.balanceOf(address(pair))
            )
        );
    }

    function _view(bytes memory data) internal view returns (bytes32 hash_) {
        (bool ok, bytes memory ret) = address(pair).staticcall(data);
        assertTrue(ok, "view");
        hash_ = keccak256(ret);
    }

    function _aBlockLater() internal {
        vm.warp(vm.getBlockTimestamp() + ELAPSED);
        vm.roll(vm.getBlockNumber() + 1);
    }

    function _count(bytes4[] memory list, bytes4 selector) internal pure returns (uint256 n_) {
        for (uint256 i; i < list.length; ++i) {
            if (list[i] == selector) ++n_;
        }
    }

    function _accruingDoors() internal pure returns (bytes4[] memory s_) {
        s_ = new bytes4[](42);
        s_[0] = IUniPoolPairCore.mint.selector;
        s_[1] = IUniPoolPairCore.burn.selector;
        s_[2] = bytes4(keccak256("swap((uint128,uint128,bool,address,bytes))"));
        s_[3] = bytes4(keccak256("swap((uint128,uint128,bool,address,bytes),uint16)"));
        s_[4] = IUniPoolPairCore.swapWithHint.selector;
        s_[5] = IUniPoolPairCore.fillTick.selector;
        s_[6] = IUniPoolPairCore.fillTicks.selector;
        s_[7] = bytes4(keccak256("borrow((bool,(uint128,int24,uint128),address,address,bytes))"));
        s_[8] = bytes4(keccak256("borrow((bool,(uint128,int24,uint128)[],address,address,bytes))"));
        s_[9] = IUniPoolPairCore.repay.selector;
        s_[10] = IUniPoolPairCore.lendCollateral.selector;
        s_[11] = IUniPoolPairCore.unlendCollateral.selector;
        s_[12] = IUniPoolPairCore.lendAssets.selector;
        s_[13] = IUniPoolPairCore.lendShares.selector;
        s_[14] = IUniPoolPairCore.unlendShares.selector;
        s_[15] = IUniPoolPairCore.unlendAssets.selector;
        s_[16] = IUniPoolPairCore.unlendSharesFrom.selector;
        s_[17] = IUniPoolPairCore.unlendAssetsFrom.selector;
        s_[18] = IUniPoolPairCore.transferLoan.selector;
        s_[19] = IUniPoolPairCore.moveLoanTick.selector;
        s_[20] = IUniPoolPairCore.placeOrder.selector;
        s_[21] = IUniPoolPairCore.cancelOrder.selector;
        s_[22] = IUniPoolPairCore.collectOrder.selector;
        s_[23] = IUniPoolPairCore.placeLiquidity.selector;
        s_[24] = IUniPoolPairCore.closeLiquidity.selector;
        s_[25] = IUniPoolPairCore.placeOrders.selector;
        s_[26] = IUniPoolPairCore.exitOrders.selector;
        s_[27] = bytes4(keccak256("liquidate()"));
        s_[28] = bytes4(keccak256("liquidate(uint256)"));
        s_[29] = IUniPoolPairCore.updateState.selector;
        s_[30] = IUniPoolPairCore.stabilize.selector;
        s_[31] = IUniPoolPairCore.distributeProtocolFees.selector;
        s_[32] = IUniPoolPairCore.repegDonate.selector;
        s_[33] = IUniPoolPairCore.forceRepeg.selector;
        s_[34] = IUniPoolPairCore.skimSurplus.selector;
        s_[35] = IUniPoolPairCore.setInterestRates.selector;
        s_[36] = IUniPoolPairCore.setLendFactor.selector;
        s_[37] = IUniPoolPairCore.setBorrowLimitBps.selector;
        s_[38] = IUniPoolPairCore.setLendBorrowBps.selector;
        s_[39] = IUniPoolPairCore.rampAGamma.selector;
        s_[40] = IUniPoolPairCore.setPriceDecay.selector;
        s_[41] = IUniPoolPairCore.transferSupply.selector;
    }

    function _otherSelectors() internal pure returns (bytes4[] memory s_) {
        s_ = new bytes4[](32);
        s_[0] = IUniPoolPairCore.initialize.selector;
        s_[1] = IUniPoolPairCore.announceParams.selector;
        s_[2] = IUniPoolPairCore.setSupplyTokens.selector;
        s_[3] = IUniPoolPairCore.setLPToken.selector;
        s_[4] = bytes4(keccak256("eip712Domain()"));
        s_[5] = IUniPoolPairCore.executeFor.selector;
        s_[6] = IUniPoolPairCore.invalidateNonces.selector;
        s_[7] = IUniPoolPairCore.hashDelegation.selector;
        s_[8] = IUniPoolPairCore.transferOrder.selector;
        s_[9] = IUniPoolPairCore.transferLiquidity.selector;
        s_[10] = IUniPoolPairCore.maxFlashLoan.selector;
        s_[11] = IUniPoolPairCore.flashFee.selector;
        s_[12] = IUniPoolPairCore.flashLoan.selector;
        s_[13] = IUniPoolPairCore.DOMAIN_SEPARATOR.selector;
        s_[14] = IUniPoolPairCore.setCapacityModel.selector;
        s_[15] = IUniPoolPairCore.setFeeCollector.selector;
        s_[16] = IUniPoolPairCore.setFees.selector;
        s_[17] = IUniPoolPairCore.setDynamicFee.selector;
        s_[18] = IUniPoolPairCore.setMakerFees.selector;
        s_[19] = IUniPoolPairCore.setUtilizationFee.selector;
        s_[20] = IUniPoolPairCore.setProtocolLoanFeePips.selector;
        s_[21] = IUniPoolPairCore.setLiquidationPenaltyBps.selector;
        s_[22] = IUniPoolPairCore.setMaxBorrowPerTickAndRange.selector;
        s_[23] = IUniPoolPairCore.setTickBuffer.selector;
        s_[24] = IUniPoolPairCore.setTickRangeSize.selector;
        s_[25] = IUniPoolPairCore.setSwapPriceToleranceBps.selector;
        s_[26] = IUniPoolPairCore.stopRampAGamma.selector;
        s_[27] = IUniPoolPairCore.setRepegParams.selector;
        s_[28] = IUniPoolPairCore.setMinTokenAmount.selector;
        s_[29] = IUniPoolPairCore.setLentOrderFactor.selector;
        s_[30] = IUniPoolPairCore.setFillTicks.selector;
        s_[31] = IUniPoolPairCore.setPaused.selector;
    }

    function _fund() internal {
        address[6] memory actors = [lp, trader, borrower, maker, filler, lender];
        for (uint256 i; i < actors.length; ++i) {
            token0.mint(actors[i], 10_000_000e18);
            token1.mint(actors[i], 10_000_000e18);
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
        (address supply0, address supply1) = views.getSupplyTokens();
        vm.startPrank(lender);
        token0.approve(supply0, type(uint256).max);
        token1.approve(supply1, type(uint256).max);
        vm.stopPrank();
    }

    function _setRates(bool isToken0) internal {
        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 2000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            isToken0
        );
    }

    function _lend(bool isToken0) internal {
        vm.prank(lender);
        pair.lendAssets(isToken0, 10_000e18, address(0));
    }

    function _placeBook() internal {
        int24 spotTick = _spotTick0();
        wallTick = spotTick - 4;
        liquidityTick = spotTick - 6;
        vm.startPrank(maker);
        (wallId,) = pair.placeOrderTracked(true, wallTick, 10_000e18, false, address(0));
        (lentOrderId,) = pair.placeOrderTracked(true, spotTick - 5, 1000e18, true, address(0));
        pair.placeLiquidity(liquidityTick, 10_000e18, 0, 0, address(0));
        vm.stopPrank();
        vm.prank(filler);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 100e18, amountOut: 0, to: filler }));
    }

    function _openLoans() internal {
        loan0 = _borrowAt(true, 1e21, _liquidationTick(true, 4));
        loan1 = _borrowAt(false, 1e21, _liquidationTick(false, 4));
        lentLoan = _borrowAt(true, 1e20, _liquidationTick(true, 5));
        vm.prank(borrower);
        pair.lendCollateral(lentLoan);
    }

    function _trade() internal {
        vm.startPrank(trader);
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function _drift() internal {
        vm.startPrank(address(factory));
        pair.setSwapPriceToleranceBps(type(uint16).max);
        pair.setFees(2000, 500, 0, 0);
        vm.stopPrank();
        vm.startPrank(trader);
        pair.swap(SwapParams({ amountIn: 300_000e18, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            pair.swap(SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        }
        vm.stopPrank();
    }

    function _borrowAt(bool isToken0, uint128 amount, int24 tick) internal returns (LoanId loanId_) {
        vm.prank(borrower);
        (loanId_,) = pair.borrowTracked(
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

    function _liquidationTick(bool isToken0, int24 offset) internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 price = isToken0 ? (r1 * 1e18) / r0 : (r0 * 1e18) / r1;
        uint256 multiplier = isToken0
            ? views.previewInterestMultiplier0(block.timestamp)
            : views.previewInterestMultiplier1(block.timestamp);
        tick_ = views.calcTickAtPrice(price, multiplier, views.previewYieldAccumulator(isToken0), true)
            + views.getTickBuffer() + offset;
    }

    function _spotTick0() internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = views.getReserves();
        tick_ = views.calcTickAtPrice((r0 * 1e18) / r1, 1e27, 1e27, false);
    }

    function _mint() internal returns (bytes memory ret_) {
        vm.prank(lp);
        ret_ = abi.encode(pair.mint(doorAmount, doorAmount1, lp, ""));
    }

    function _burn() internal returns (bytes memory ret_) {
        uint256 balance = lpOf(address(pair)).balanceOf(lp);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(balance / 10, lp);
        ret_ = abi.encode(amount0, amount1);
    }

    function _swapParams(bool isToken0Out) internal view returns (SwapParams memory params_) {
        params_ =
            SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" });
    }

    function _swap() internal returns (bytes memory ret_) {
        uint256 before = token0.balanceOf(trader);
        vm.prank(trader);
        pair.swap(_swapParams(true));
        ret_ = abi.encode(token0.balanceOf(trader) - before);
    }

    function _swapCapped() internal returns (bytes memory ret_) {
        uint256 before = token1.balanceOf(trader);
        vm.prank(trader);
        pair.swap(_swapParams(false), 4);
        ret_ = abi.encode(token1.balanceOf(trader) - before);
    }

    function _swapWithHint() internal returns (bytes memory ret_) {
        vm.prank(trader);
        ret_ = abi.encode(pair.swapWithHint(_swapParams(true), doorPlan));
    }

    function _borrow() internal returns (bytes memory ret_) {
        LoanId id = _borrowAt(true, 1e20, doorTick);
        ret_ = abi.encode(id, views.getLoan(id));
    }

    function _borrowMultiple() internal returns (bytes memory ret_) {
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = LoanParams({ amountOut: 5e19, liquidationTick: doorTick, maxCollateralIn: type(uint128).max });
        loans[1] = LoanParams({ amountOut: 5e19, liquidationTick: doorTick + 1, maxCollateralIn: type(uint128).max });
        vm.prank(borrower);
        (LoanId[] memory ids, uint128 collateral) = pair.borrowTracked(
            BorrowMultipleParams({
                isToken0: false, loanParams: loans, owner: borrower, to: borrower, callbackData: ""
            })
        );
        ret_ = abi.encode(ids, collateral);
    }

    function _repay() internal returns (bytes memory ret_) {
        vm.prank(borrower);
        (bool success, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loan0,
                amount: 1e20,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        ret_ = abi.encode(success, remaining, views.getLoan(loan0));
    }

    function _lendCollateral() internal returns (bytes memory ret_) {
        vm.prank(borrower);
        pair.lendCollateral(loan1);
        ret_ = abi.encode(views.getLoan(loan1));
    }

    function _unlendCollateral() internal returns (bytes memory ret_) {
        vm.prank(borrower);
        pair.unlendCollateral(lentLoan);
        ret_ = abi.encode(views.getLoan(lentLoan));
    }

    function _transferLoan() internal returns (bytes memory ret_) {
        vm.prank(borrower);
        pair.transferLoan(loan0, trader);
        ret_ = abi.encode(views.getLoan(loan0));
    }

    function _moveLoanTick() internal returns (bytes memory ret_) {
        vm.prank(borrower);
        uint128 collateral = pair.moveLoanTick(
            MoveLoanTickParams({
                loanId: loan0, tick: doorTick, maxCollateralIn: type(uint128).max, to: borrower, callbackData: ""
            })
        );
        ret_ = abi.encode(collateral, views.getLoan(loan0));
    }

    function _lendAssets() internal returns (bytes memory ret_) {
        vm.prank(lender);
        (uint128 shares, uint128 amount) = pair.lendAssets(true, 1000e18, address(0));
        ret_ = abi.encode(shares, amount);
    }

    function _lendShares() internal returns (bytes memory ret_) {
        vm.prank(lender);
        (uint128 assets, uint128 amount) = pair.lendShares(false, 1000e18, address(0));
        ret_ = abi.encode(assets, amount);
    }

    function _unlendShares() internal returns (bytes memory ret_) {
        vm.prank(lender);
        (uint256 withdrawn, uint128 amount) = pair.unlendShares(true, 1000e18, address(0));
        ret_ = abi.encode(withdrawn, amount);
    }

    function _unlendAssets() internal returns (bytes memory ret_) {
        vm.prank(lender);
        (uint128 shares, uint128 amount) = pair.unlendAssets(false, 1000e18, address(0));
        ret_ = abi.encode(shares, amount);
    }

    function _transferSupply() internal returns (bytes memory ret_) {
        (address supply0,) = views.getSupplyTokens();
        vm.prank(lender);
        ret_ = abi.encode(IERC4626(supply0).transfer(trader, 1));
    }

    function _redeem() internal returns (bytes memory ret_) {
        (address supply0,) = views.getSupplyTokens();
        vm.prank(lender);
        ret_ = abi.encode(IERC4626(supply0).redeem(1000e18, lender, lender));
    }

    function _withdraw() internal returns (bytes memory ret_) {
        (, address supply1) = views.getSupplyTokens();
        vm.prank(lender);
        ret_ = abi.encode(IERC4626(supply1).withdraw(1000e18, lender, lender));
    }

    function _placeOrder() internal returns (bytes memory ret_) {
        vm.prank(maker);
        (uint256 id, uint128 input) = pair.placeOrderTracked(true, wallTick - 3, 1000e18, false, address(0));
        ret_ = abi.encode(id, input);
    }

    function _placeOrderLent() internal returns (bytes memory ret_) {
        vm.prank(maker);
        (uint256 id, uint128 input) = pair.placeOrderTracked(true, wallTick - 3, 1000e18, true, address(0));
        ret_ = abi.encode(id, input, views.getOrderValue(id));
    }

    function _placeOrders() internal returns (bytes memory ret_) {
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: wallTick - 3,
            inputAmount: 1000e18,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        orders[1] = orders[0];
        orders[1].isLent = true;
        orders[1].tick = wallTick - 4;
        vm.prank(maker);
        uint256 first = pair.placeOrdersTracked(orders, address(0));
        ret_ = abi.encode(first, views.getOrderValue(first + 1));
    }

    function _fillTick() internal returns (bytes memory ret_) {
        vm.prank(filler);
        (uint128 out, uint128 used) = pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: wallTick, amountIn: 100e18, amountOut: 0, to: filler })
        );
        ret_ = abi.encode(out, used);
    }

    function _fillTicks() internal returns (bytes memory ret_) {
        TickFill[] memory fills = new TickFill[](1);
        fills[0] = TickFill({ tick: wallTick, amountOut: 0 });
        vm.prank(filler);
        (uint256 out, uint128 used) = pair.fillTicks(true, 100e18, fills, filler);
        ret_ = abi.encode(out, used);
    }

    function _cancelOrder() internal returns (bytes memory ret_) {
        vm.prank(maker);
        ret_ = abi.encode(pair.cancelOrder(wallId, 0, false, address(0)));
    }

    function _cancelLentOrder() internal returns (bytes memory ret_) {
        vm.prank(maker);
        ret_ = abi.encode(pair.cancelOrder(lentOrderId, 0, true, address(0)));
    }

    function _collectOrder() internal returns (bytes memory ret_) {
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(wallId, address(0));
        ret_ = abi.encode(collected, claimed);
    }

    function _exitOrders() internal returns (bytes memory ret_) {
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: wallId,
            amount: 0,
            requireCash: false,
            tick: 0
        });
        exits[1] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: lentOrderId,
            amount: 0,
            requireCash: true,
            tick: 0
        });
        vm.prank(maker);
        pair.exitOrders(exits, address(0));
        ret_ = abi.encode(token0.balanceOf(maker), token1.balanceOf(maker));
    }

    function _placeLiquidity() internal returns (bytes memory ret_) {
        vm.prank(maker);
        (uint128 shares, uint128 amount0, uint128 amount1) =
            pair.placeLiquidity(liquidityTick - 1, 10_000e18, 0, 0, address(0));
        ret_ = abi.encode(shares, amount0, amount1);
    }

    function _closeLiquidity() internal returns (bytes memory ret_) {
        vm.prank(maker);
        (uint256 amount0, uint256 amount1) = pair.closeLiquidity(liquidityTick, 0.5e18, address(0));
        ret_ = abi.encode(amount0, amount1);
    }

    function _liquidate() internal returns (bytes memory ret_) {
        ret_ = abi.encode(pair.liquidate());
    }

    function _liquidateBounded() internal returns (bytes memory ret_) {
        ret_ = abi.encode(pair.liquidate(3));
    }

    function _stabilize() internal returns (bytes memory ret_) {
        pair.stabilize();
        ret_ = "";
    }

    function _updateState() internal returns (bytes memory ret_) {
        pair.updateState();
        ret_ = "";
    }

    function _distributeProtocolFees() internal returns (bytes memory ret_) {
        pair.distributeProtocolFees();
        ret_ = abi.encode(token0.balanceOf(address(0xFEE)), token1.balanceOf(address(0xFEE)));
    }

    function _repegDonate() internal returns (bytes memory ret_) {
        vm.prank(trader);
        ret_ = abi.encode(pair.repegDonate(doorAmount, 0));
    }

    function _forceRepeg() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        ret_ = abi.encode(pair.forceRepeg());
    }

    function _skimSurplus() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        ret_ = abi.encode(pair.skimSurplus(true, owner, type(uint256).max));
    }

    function _setInterestRates() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        pair.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 300_000,
                optimalPointBps: 5000,
                interestRateBaseBps: 9000,
                interestRateOptimalBps: 3000,
                interestRateAddBps: 40_000
            }),
            true
        );
        ret_ = "";
    }

    function _setBorrowLimitBps() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        pair.setBorrowLimitBps(4000);
        ret_ = "";
    }

    function _setLendBorrowBps() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        pair.setLendBorrowBps(1000);
        ret_ = "";
    }

    function _setLendFactor() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        pair.setLendFactor(true, 0);
        ret_ = "";
    }

    function _setPriceDecay() internal returns (bytes memory ret_) {
        vm.prank(address(factory));
        pair.setPriceDecay(3600);
        ret_ = "";
    }

    function _rampAGamma() internal returns (bytes memory ret_) {
        (uint64 ann, uint64 gamma,,,,) = views.getCurveParams();
        vm.prank(address(factory));
        pair.rampAGamma(ann + ann / 10, gamma, uint64(vm.getBlockTimestamp() + 7 days));
        ret_ = "";
    }
}
