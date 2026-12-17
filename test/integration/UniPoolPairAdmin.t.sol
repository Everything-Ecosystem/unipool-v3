// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC5267 } from "@openzeppelin-contracts-5/interfaces/IERC5267.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    MoveLoanTickParams,
    OrderExit,
    OrderPlacement,
    PairToken,
    RepayParams,
    SwapParams,
    TickFill
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_FEE_GAMMA, MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { BPS, PIPS, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    UniPoolPairConstants as PairConstants,
    UniPoolPairConstants as Constants
} from "../../src/libraries/UniPoolPairConstants.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { ModelStub } from "./UniPoolPairConfigSlotBounds.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairAdminTest is UniPoolPairFillFixture {
    struct GatedCall {
        string name;
        bytes data;
        uint64 flag;
    }

    address internal stranger = address(0x5712);

    uint256 internal constant V_CAPACITY_MODEL = 0;

    uint256 internal constant V_FEE_COLLECTOR = 1;

    uint256 internal constant V_FEES = 2;

    uint256 internal constant V_DYNAMIC_FEE = 3;

    uint256 internal constant V_MAKER_FEES = 4;

    uint256 internal constant V_UTILIZATION_FEE = 5;

    uint256 internal constant V_LOAN_FEES = 6;

    uint256 internal constant V_INTEREST = 7;

    uint256 internal constant V_LEND_FACTOR0 = 8;

    uint256 internal constant V_LEND_FACTOR1 = 9;

    uint256 internal constant V_BORROW_LIMIT = 10;

    uint256 internal constant V_LEND_BORROW = 11;

    uint256 internal constant V_PENALTY = 12;

    uint256 internal constant V_MAX_BORROW = 13;

    uint256 internal constant V_TICK_BUFFER = 14;

    uint256 internal constant V_TOLERANCE = 15;

    uint256 internal constant V_RAMP = 16;

    uint256 internal constant V_CURVE = 17;

    uint256 internal constant V_REPEG = 18;

    uint256 internal constant V_PRICE_DECAY = 19;

    uint256 internal constant V_MIN_TOKEN = 20;

    uint256 internal constant V_LENT_ORDER_FACTOR = 21;

    uint256 internal constant V_FILL_TICKS = 22;

    uint256 internal constant V_PROTOCOL_FEE_THRESHOLDS = 30;

    uint256 internal constant V_COUNT = 31;

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _mask() internal view returns (uint64) {
        return IUniPoolPair(address(pair)).getPausedMask();
    }

    function _pause(uint64 flags) internal {
        factory.pause(flags, _pairs());
    }

    function _expectPaused(uint64 flag) internal {
        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag));
    }

    function _mintProportional(address to) internal {
        (uint256 reserve0, uint256 reserve1) = IUniPoolPair(address(pair)).getReserves();
        uint128 amount0 = uint128(reserve0 / 1000);
        uint128 amount1 = uint128(reserve1 / 1000);
        token0.mint(to, amount0);
        token1.mint(to, amount1);
        vm.startPrank(to);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        pair.mint(amount0, amount1, to, "");
        vm.stopPrank();
    }

    function _isPausedRevert(bool ok, bytes memory ret) internal pure returns (bool) {
        return !ok && ret.length >= 4 && bytes4(ret) == IUniPoolPairCore.UniPoolPairPaused.selector;
    }

    function _inAbi(string[] memory signatures, bytes4 selector) internal pure returns (bool) {
        for (uint256 i; i < signatures.length; ++i) {
            if (bytes4(keccak256(bytes(signatures[i]))) == selector) return true;
        }
        return false;
    }

    function _gatedCalls() internal view returns (GatedCall[] memory calls_) {
        SwapParams memory swapParams;
        FillTickParams memory fill;
        BorrowParams memory single;
        BorrowMultipleParams memory multiple;
        RepayParams memory repayParams;
        Delegation memory delegation;
        LoanId loan = LoanId.wrap(0);
        TickFill[] memory fills = new TickFill[](1);

        calls_ = new GatedCall[](37);
        calls_[0] = GatedCall({
            name: "swap",
            data: abi.encodeWithSignature("swap((uint128,uint128,bool,address,bytes))", swapParams),
            flag: Constants.PAUSE_SWAP
        });
        calls_[1] = GatedCall({
            name: "swap capped",
            data: abi.encodeWithSignature("swap((uint128,uint128,bool,address,bytes),uint16)", swapParams, uint16(1)),
            flag: Constants.PAUSE_SWAP
        });
        calls_[2] = GatedCall({
            name: "swapWithHint",
            data: abi.encodeCall(IUniPoolPairCore.swapWithHint, (swapParams, uint16(1))),
            flag: Constants.PAUSE_SWAP
        });
        calls_[3] = GatedCall({
            name: "fillTick", data: abi.encodeCall(IUniPoolPairCore.fillTick, (fill)), flag: Constants.PAUSE_FILL_TICK
        });
        calls_[4] = GatedCall({
            name: "mint", data: abi.encodeCall(IUniPoolPairCore.mint, (1, 1, lp, "")), flag: Constants.PAUSE_MINT
        });
        calls_[5] = GatedCall({
            name: "borrow",
            data: abi.encodeWithSignature("borrow((bool,(uint128,int24,uint128),address,address,bytes))", single),
            flag: Constants.PAUSE_BORROW
        });
        calls_[6] = GatedCall({
            name: "borrow multiple",
            data: abi.encodeWithSignature("borrow((bool,(uint128,int24,uint128)[],address,address,bytes))", multiple),
            flag: Constants.PAUSE_BORROW_MULTIPLE
        });
        calls_[7] = GatedCall({
            name: "lendAssets",
            data: abi.encodeCall(IUniPoolPairCore.lendAssets, (true, 1, lp)),
            flag: Constants.PAUSE_LEND_ASSETS
        });
        calls_[8] = GatedCall({
            name: "lendShares",
            data: abi.encodeCall(IUniPoolPairCore.lendShares, (true, 1, lp)),
            flag: Constants.PAUSE_LEND_SHARES
        });
        calls_[9] = GatedCall({
            name: "lendCollateral",
            data: abi.encodeCall(IUniPoolPairCore.lendCollateral, (loan, LoanBook.batchOf(address(pair), loan))),
            flag: Constants.PAUSE_LEND_COLLATERAL
        });
        calls_[10] = GatedCall({
            name: "placeOrder",
            data: abi.encodeCall(IUniPoolPairCore.placeOrder, (true, 0, 1, false, maker)),
            flag: Constants.PAUSE_PLACE_ORDER
        });
        calls_[11] = GatedCall({
            name: "placeLiquidity",
            data: abi.encodeCall(IUniPoolPairCore.placeLiquidity, (0, 1, 0, 0, maker)),
            flag: Constants.PAUSE_PLACE_LIQUIDITY
        });
        calls_[12] = GatedCall({
            name: "flashLoan",
            data: abi.encodeCall(IUniPoolPairCore.flashLoan, (address(token0), 1, "")),
            flag: Constants.PAUSE_FLASH_LOAN
        });
        calls_[13] = GatedCall({
            name: "burn", data: abi.encodeCall(IUniPoolPairCore.burn, (1, lp)), flag: Constants.PAUSE_BURN
        });
        calls_[14] = GatedCall({
            name: "unlendAssets",
            data: abi.encodeCall(IUniPoolPairCore.unlendAssets, (true, 1, lp)),
            flag: Constants.PAUSE_UNLEND_ASSETS
        });
        calls_[15] = GatedCall({
            name: "unlendShares",
            data: abi.encodeCall(IUniPoolPairCore.unlendShares, (true, 1, lp)),
            flag: Constants.PAUSE_UNLEND_SHARES
        });
        calls_[16] = GatedCall({
            name: "unlendCollateral",
            data: abi.encodeCall(IUniPoolPairCore.unlendCollateral, (loan, LoanBook.batchOf(address(pair), loan))),
            flag: Constants.PAUSE_UNLEND_COLLATERAL
        });
        calls_[17] = GatedCall({
            name: "cancelOrder",
            data: abi.encodeCall(IUniPoolPairCore.cancelOrder, (0, 0, false, address(0), "")),
            flag: Constants.PAUSE_CANCEL_ORDER
        });
        calls_[18] = GatedCall({
            name: "collectOrder",
            data: abi.encodeCall(IUniPoolPairCore.collectOrder, (0, address(0), "")),
            flag: Constants.PAUSE_COLLECT_ORDER
        });
        calls_[19] = GatedCall({
            name: "repay",
            data: abi.encodeCall(IUniPoolPairCore.repay, (repayParams, LoanBook.batchOf(address(pair), loan))),
            flag: Constants.PAUSE_REPAY
        });
        calls_[20] = GatedCall({
            name: "transferLoan",
            data: abi.encodeCall(IUniPoolPairCore.transferLoan, (loan, taker, LoanBook.batchOf(address(pair), loan))),
            flag: Constants.PAUSE_TRANSFER_LOAN
        });
        calls_[21] = GatedCall({
            name: "executeFor",
            data: abi.encodeCall(
                IUniPoolPairCore.executeFor,
                (address(this), delegation, "", LoanBook.batchesFor(address(pair), delegation))
            ),
            flag: Constants.PAUSE_EXECUTE_FOR
        });
        calls_[22] = GatedCall({
            name: "liquidate", data: abi.encodeWithSignature("liquidate()"), flag: Constants.PAUSE_LIQUIDATE
        });
        calls_[23] = GatedCall({
            name: "liquidate iter",
            data: abi.encodeWithSignature("liquidate(uint256)", uint256(1)),
            flag: Constants.PAUSE_LIQUIDATE
        });
        calls_[24] = GatedCall({
            name: "stabilize", data: abi.encodeCall(IUniPoolPairCore.stabilize, ()), flag: Constants.PAUSE_STABILIZE
        });
        calls_[25] = GatedCall({
            name: "distributeProtocolFees",
            data: abi.encodeCall(IUniPoolPairCore.distributeProtocolFees, ()),
            flag: Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES
        });
        calls_[26] = GatedCall({
            name: "closeLiquidity",
            data: abi.encodeCall(IUniPoolPairCore.closeLiquidity, (0, 1, address(0))),
            flag: Constants.PAUSE_CLOSE_LIQUIDITY
        });
        calls_[27] = GatedCall({
            name: "placeOrders",
            data: abi.encodeCall(IUniPoolPairCore.placeOrders, (new OrderPlacement[](0), maker)),
            flag: Constants.PAUSE_PLACE_ORDERS
        });
        calls_[28] = GatedCall({
            name: "exitOrders",
            data: abi.encodeCall(IUniPoolPairCore.exitOrders, (new OrderExit[](0), address(0), new bytes[](0))),
            flag: Constants.PAUSE_EXIT_ORDERS
        });
        calls_[29] = GatedCall({
            name: "moveLoanTick up",
            data: abi.encodeCall(
                IUniPoolPairCore.moveLoanTick,
                (
                    MoveLoanTickParams({ loanId: loan, tick: 1, maxCollateralIn: 0, to: address(0), callbackData: "" }),
                    bytes("")
                )
            ),
            flag: Constants.PAUSE_MOVE_LOAN_UP
        });
        calls_[30] = GatedCall({
            name: "moveLoanTick down",
            data: abi.encodeCall(
                IUniPoolPairCore.moveLoanTick,
                (
                    MoveLoanTickParams({
                        loanId: loan, tick: -1, maxCollateralIn: 0, to: address(0), callbackData: ""
                    }),
                    bytes("")
                )
            ),
            flag: Constants.PAUSE_MOVE_LOAN_DOWN
        });
        calls_[31] = GatedCall({
            name: "repegDonate",
            data: abi.encodeCall(IUniPoolPairCore.repegDonate, (0, 0)),
            flag: Constants.PAUSE_REPEG_DONATE
        });
        calls_[32] = GatedCall({
            name: "unlendSharesFrom",
            data: abi.encodeCall(IUniPoolPairCore.unlendSharesFrom, (true, lp, 1, lp)),
            flag: Constants.PAUSE_UNLEND_SHARES
        });
        calls_[33] = GatedCall({
            name: "unlendAssetsFrom",
            data: abi.encodeCall(IUniPoolPairCore.unlendAssetsFrom, (true, lp, 1, lp)),
            flag: Constants.PAUSE_UNLEND_ASSETS
        });
        calls_[34] = GatedCall({
            name: "transferLiquidity",
            data: abi.encodeCall(IUniPoolPairCore.transferLiquidity, (0, 1, taker, "")),
            flag: Constants.PAUSE_TRANSFER_LIQUIDITY
        });
        calls_[35] = GatedCall({
            name: "transferOrder",
            data: abi.encodeCall(IUniPoolPairCore.transferOrder, (0, taker, "", "")),
            flag: Constants.PAUSE_TRANSFER_ORDER
        });
        calls_[36] = GatedCall({
            name: "fillTicks",
            data: abi.encodeCall(IUniPoolPairCore.fillTicks, (true, 0, fills, address(0))),
            flag: Constants.PAUSE_FILL_TICK
        });
    }

    function _everyGatedCall() internal view returns (GatedCall[] memory calls_) {
        GatedCall[] memory own = _gatedCalls();
        calls_ = new GatedCall[](own.length + 1);
        for (uint256 i; i < own.length; ++i) {
            calls_[i] = own[i];
        }
        calls_[own.length] = GatedCall({
            name: "transferSupply",
            data: abi.encodeCall(IUniPoolPairCore.transferSupply, (true, lp, taker, 1)),
            flag: Constants.PAUSE_UNLEND_SHARES | Constants.PAUSE_LEND_SHARES
        });
    }

    function _neverPausedCalls() internal view returns (bytes[] memory calls_) {
        Delegation memory delegation;
        calls_ = new bytes[](7);
        calls_[0] = abi.encodeCall(IUniPoolPairCore.updateState, ());
        calls_[1] = abi.encodeCall(IUniPoolPairCore.invalidateNonces, (0, 1));
        calls_[2] = abi.encodeCall(IUniPoolPairCore.hashDelegation, (taker, delegation));
        calls_[3] = abi.encodeCall(IUniPoolPairCore.maxFlashLoan, (address(token0)));
        calls_[4] = abi.encodeCall(IUniPoolPairCore.flashFee, (address(token0), 1));
        calls_[5] = abi.encodeCall(IUniPoolPairCore.DOMAIN_SEPARATOR, ());
        calls_[6] = abi.encodeCall(IERC5267.eip712Domain, ());
    }

    function _adminSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](30);
        selectors_[0] = IUniPoolPairCore.initialize.selector;
        selectors_[1] = IUniPoolPairCore.announceParams.selector;
        selectors_[2] = IUniPoolPairCore.setSupplyTokens.selector;
        selectors_[3] = IUniPoolPairCore.setLPToken.selector;
        selectors_[4] = IUniPoolPairCore.setCapacityModel.selector;
        selectors_[5] = IUniPoolPairCore.setFeeCollector.selector;
        selectors_[6] = IUniPoolPairCore.setFees.selector;
        selectors_[7] = IUniPoolPairCore.setDynamicFee.selector;
        selectors_[8] = IUniPoolPairCore.setMakerFees.selector;
        selectors_[9] = IUniPoolPairCore.setUtilizationFee.selector;
        selectors_[10] = IUniPoolPairCore.setProtocolLoanFeePips.selector;
        selectors_[11] = IUniPoolPairCore.setInterestRates.selector;
        selectors_[12] = IUniPoolPairCore.setLendFactor.selector;
        selectors_[13] = IUniPoolPairCore.setBorrowLimitBps.selector;
        selectors_[14] = IUniPoolPairCore.setLendBorrowBps.selector;
        selectors_[15] = IUniPoolPairCore.setLiquidationPenaltyBps.selector;
        selectors_[16] = IUniPoolPairCore.setMaxBorrowPerTickAndRange.selector;
        selectors_[17] = IUniPoolPairCore.setTickBuffer.selector;
        selectors_[18] = IUniPoolPairCore.setTickRangeSize.selector;
        selectors_[19] = IUniPoolPairCore.setSwapPriceToleranceBps.selector;
        selectors_[20] = IUniPoolPairCore.rampAGamma.selector;
        selectors_[21] = IUniPoolPairCore.stopRampAGamma.selector;
        selectors_[22] = IUniPoolPairCore.setRepegParams.selector;
        selectors_[23] = IUniPoolPairCore.setPriceDecay.selector;
        selectors_[24] = IUniPoolPairCore.setMinTokenAmount.selector;
        selectors_[25] = IUniPoolPairCore.setLentOrderFactor.selector;
        selectors_[26] = IUniPoolPairCore.setFillTicks.selector;
        selectors_[27] = IUniPoolPairCore.setPaused.selector;
        selectors_[28] = IUniPoolPairCore.skimSurplus.selector;
        selectors_[29] = IUniPoolPairCore.forceRepeg.selector;
    }

    function test_setPaused_revertsWhenNotFactory() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setPaused(Constants.PAUSE_SWAP, true);
    }

    function test_setPaused_setsAndClearsOnlyTheGivenBits() public {
        _pause(Constants.PAUSE_SWAP | Constants.PAUSE_MINT);
        assertEq(_mask(), Constants.PAUSE_SWAP | Constants.PAUSE_MINT);

        _pause(Constants.PAUSE_SWAP);
        assertEq(_mask(), Constants.PAUSE_SWAP | Constants.PAUSE_MINT);

        factory.unpause(Constants.PAUSE_MINT, _pairs());
        assertEq(_mask(), Constants.PAUSE_SWAP);

        factory.unpause(Constants.PAUSE_MINT, _pairs());
        assertEq(_mask(), Constants.PAUSE_SWAP);
    }

    function test_setPaused_emitsTheResultingMask() public {
        _pause(Constants.PAUSE_SWAP);
        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.PausedMaskUpdated(Constants.PAUSE_SWAP | Constants.PAUSE_BURN);
        _pause(Constants.PAUSE_BURN);
    }

    function test_setPaused_revertsWhenALiquidationBitIsPausedWithoutEveryOtherBit() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
        _pause(Constants.PAUSE_LIQUIDATE);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
        _pause(Constants.PAUSE_STABILIZE);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
        _pause(Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT | Constants.PAUSE_LIQUIDATION_GROUP);

        _pause(Constants.PAUSE_ALL);
        assertEq(_mask(), Constants.PAUSE_ALL);

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
        factory.unpause(Constants.PAUSE_ENTRY, _pairs());

        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
        factory.unpause(Constants.PAUSE_LIQUIDATE, _pairs());

        factory.unpause(Constants.PAUSE_LIQUIDATION_GROUP, _pairs());
        assertEq(_mask(), Constants.PAUSE_ALL & ~Constants.PAUSE_LIQUIDATION_GROUP);

        factory.unpause(Constants.PAUSE_EXIT, _pairs());
        factory.unpause(Constants.PAUSE_ENTRY, _pairs());
        factory.unpause(Constants.PAUSE_ALL, _pairs());
        assertEq(_mask(), 0);
    }

    function test_distributeProtocolFees_pausesWithoutFreezingLiquidation() public {
        _pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);

        _expectPaused(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);
        pair.distributeProtocolFees();
        pair.stabilize();
        pair.liquidate(1);
        assertEq(_mask(), Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);
    }

    function test_distributeProtocolFees_pauseHoldsThePotThroughMintAndBurn() public {
        _swapToken0Out(50_000e18);
        _crashToken0In(50_000e18);
        uint128 pot0 = pair.ledger0().protocolFeesAccumulated;
        uint128 pot1 = pair.ledger1().protocolFeesAccumulated;
        assertGt(pot0, 0);
        assertGt(pot1, 0);
        _pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);

        _mintProportional(stranger);
        vm.startPrank(lp);
        pair.burn(lpOf(address(pair)).balanceOf(lp) / 100, lp);
        vm.stopPrank();

        assertEq(token0.balanceOf(feeCollector), 0);
        assertEq(token1.balanceOf(feeCollector), 0);
        assertEq(pair.ledger0().protocolFeesAccumulated, pot0);
        assertEq(pair.ledger1().protocolFeesAccumulated, pot1);

        factory.unpause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _pairs());
        pair.distributeProtocolFees();
        assertEq(token0.balanceOf(feeCollector), pot0);
        assertEq(token1.balanceOf(feeCollector), pot1);
    }

    function test_distributeProtocolFees_pauseReopensBurnBlockedByTheCollector() public {
        _swapToken0Out(50_000e18);
        vm.mockCallRevert(
            address(token1), abi.encodeWithSelector(IERC20.transfer.selector, feeCollector), bytes("BLOCKLISTED")
        );
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.prank(lp);
        vm.expectRevert(bytes("BLOCKLISTED"));
        pair.burn(lpAmount, lp);

        _pause(Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES);
        vm.prank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpAmount, lp);
        assertGt(amount0, 0);
        assertGt(amount1, 0);
    }

    function test_flags_areSingleBitsPartitionedByThePresets() public view {
        GatedCall[] memory calls = _gatedCalls();
        uint64 assigned;
        for (uint256 i; i < calls.length; ++i) {
            uint64 flag = calls[i].flag;
            assertTrue(flag != 0 && flag & (flag - 1) == 0, calls[i].name);
            assigned |= flag;
        }
        assertEq(assigned, (uint64(1) << 31) - 1);

        uint64 entry = Constants.PAUSE_ENTRY;
        uint64 exit = Constants.PAUSE_EXIT;
        uint64 liquidation = Constants.PAUSE_LIQUIDATION_GROUP;
        uint64 fees = Constants.PAUSE_DISTRIBUTE_PROTOCOL_FEES;
        assertEq(entry & exit, 0);
        assertEq((entry | exit) & (liquidation | fees), 0);
        assertEq(liquidation & fees, 0);
        assertEq(entry | exit | liquidation | fees, assigned);
        assertEq(
            Constants.PAUSE_TRADE_GROUP | Constants.PAUSE_MINT | Constants.PAUSE_BORROW_GROUP
                | Constants.PAUSE_LEND_GROUP | Constants.PAUSE_ORDER_PLACE_GROUP | Constants.PAUSE_FLASH_LOAN
                | Constants.PAUSE_PLACE_ORDERS | Constants.PAUSE_MOVE_LOAN_DOWN,
            entry
        );
        assertEq(
            Constants.PAUSE_BURN | Constants.PAUSE_UNLEND_GROUP | Constants.PAUSE_ORDER_EXIT_GROUP
                | Constants.PAUSE_REPAY | Constants.PAUSE_TRANSFER_LOAN | Constants.PAUSE_EXECUTE_FOR
                | Constants.PAUSE_EXIT_ORDERS | Constants.PAUSE_MOVE_LOAN_UP,
            exit
        );
    }

    function test_setPaused_worksWithoutAccruing() public {
        vm.warp(vm.getBlockTimestamp() + 30 days);
        uint256 before = IUniPoolPair(address(pair)).getLastUpdateTimestamp();
        _pause(Constants.PAUSE_ALL);
        assertEq(IUniPoolPair(address(pair)).getLastUpdateTimestamp(), before);
    }

    function test_pairSelectors_areEachClassifiedExactlyOnce() public {
        // the pair's ABI as this build compiled it, checked against a freshly deployed pair
        string[] memory signatures = BuildArtifact.signatures(
            type(UniPoolPair).creationCode, address(new UniPoolPair(address(new UniPoolPairViews()))).code
        );
        GatedCall[] memory gated = _everyGatedCall();
        bytes[] memory open = _neverPausedCalls();
        bytes4[] memory admin = _adminSelectors();

        for (uint256 i; i < signatures.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(signatures[i])));
            uint256 classes;
            for (uint256 j; j < gated.length; ++j) {
                if (bytes4(gated[j].data) == selector) {
                    ++classes;
                    break;
                }
            }
            for (uint256 j; j < open.length; ++j) {
                if (bytes4(open[j]) == selector) ++classes;
            }
            for (uint256 j; j < admin.length; ++j) {
                if (admin[j] == selector) ++classes;
            }
            assertEq(classes, 1, signatures[i]);
        }

        for (uint256 j; j < gated.length; ++j) {
            assertTrue(_inAbi(signatures, bytes4(gated[j].data)), gated[j].name);
        }
        for (uint256 j; j < open.length; ++j) {
            assertTrue(_inAbi(signatures, bytes4(open[j])), vm.toString(bytes4(open[j])));
        }
        for (uint256 j; j < admin.length; ++j) {
            assertTrue(_inAbi(signatures, admin[j]), vm.toString(admin[j]));
        }
    }

    function test_gatedCalls_revertWithTheirOwnFlagOnly() public {
        GatedCall[] memory calls = _everyGatedCall();
        for (uint256 i; i < calls.length; ++i) {
            uint64 flag = calls[i].flag;
            uint256 snapshot = vm.snapshotState();

            _pause(flag & Constants.PAUSE_LIQUIDATION_GROUP != 0 ? Constants.PAUSE_ALL : flag);
            (bool ok, bytes memory ret) = address(pair).call(calls[i].data);
            assertFalse(ok, calls[i].name);
            assertEq(ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, flag), calls[i].name);
            vm.revertToState(snapshot);

            _pause(Constants.PAUSE_ALL & ~Constants.PAUSE_LIQUIDATION_GROUP & ~flag);
            (ok, ret) = address(pair).call(calls[i].data);
            assertFalse(_isPausedRevert(ok, ret), calls[i].name);
            vm.revertToState(snapshot);
        }
    }

    function _assertTheMaskRefusesExactlyItsDoors(uint64 mask) internal {
        _pause(mask);
        assertEq(_mask(), mask, "the pair holds the mask");
        GatedCall[] memory calls = _everyGatedCall();
        for (uint256 i; i < calls.length; ++i) {
            uint256 snapshot = vm.snapshotState();
            (bool ok, bytes memory ret) = address(pair).call(calls[i].data);
            if (mask & calls[i].flag != 0) {
                assertFalse(ok, calls[i].name);
                assertEq(
                    ret,
                    abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, calls[i].flag),
                    calls[i].name
                );
            } else {
                assertFalse(_isPausedRevert(ok, ret), calls[i].name);
            }
            vm.revertToState(snapshot);
        }
        bytes[] memory open = _neverPausedCalls();
        for (uint256 i; i < open.length; ++i) {
            (bool ok, bytes memory ret) = address(pair).call(open[i]);
            assertFalse(_isPausedRevert(ok, ret), vm.toString(bytes4(open[i])));
        }
    }

    function test_gatedCalls_underAMultiBitMask_refuseExactlyTheDoorsItHolds() public {
        _assertTheMaskRefusesExactlyItsDoors(
            Constants.PAUSE_TRADE_GROUP | Constants.PAUSE_BURN | Constants.PAUSE_REPAY | Constants.PAUSE_LEND_SHARES
                | Constants.PAUSE_TRANSFER_LIQUIDITY | (uint64(1) << 40)
        );
    }

    /// forge-config: default.fuzz.runs = 64
    /// forge-config: ci.fuzz.runs = 64
    function testFuzz_gatedCalls_underAnyMask_refuseExactlyWhenTheMaskHoldsTheirBit(uint64 mask) public {
        if (mask & Constants.PAUSE_LIQUIDATION_GROUP != 0 && mask != Constants.PAUSE_ALL) {
            vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPauseMask.selector);
            _pause(mask);
            mask &= ~Constants.PAUSE_LIQUIDATION_GROUP;
        }
        _assertTheMaskRefusesExactlyItsDoors(mask);
    }

    function test_gatedCalls_revertWithTheirOwnFlagOnAPairItsCreationLeftPaused() public {
        token0.mint(owner, 1_000_000e18);
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        tokenC.mint(owner, 1_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        (IUniPoolPair born,) = factory.createPairWithConfig(
            address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, defaultPairCreationConfig()
        );
        assertEq(born.getPausedMask(), Constants.PAUSE_ALL);

        GatedCall[] memory calls = _everyGatedCall();
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(born).call(calls[i].data);
            assertFalse(ok, calls[i].name);
            assertEq(
                ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, calls[i].flag), calls[i].name
            );
        }

        bytes[] memory open = _neverPausedCalls();
        for (uint256 i; i < open.length; ++i) {
            (bool ok, bytes memory ret) = address(born).call(open[i]);
            assertFalse(_isPausedRevert(ok, ret), vm.toString(bytes4(open[i])));
        }
    }

    function test_neverPausedCalls_neverRevertPausedUnderPauseAll() public {
        _pause(Constants.PAUSE_ALL);
        bytes[] memory calls = _neverPausedCalls();
        for (uint256 i; i < calls.length; ++i) {
            (bool ok, bytes memory ret) = address(pair).call(calls[i]);
            assertFalse(_isPausedRevert(ok, ret), vm.toString(bytes4(calls[i])));
        }
    }

    function test_maxFlashLoan_isZeroWhileFlashIsPaused() public {
        uint256 balance0 = token0.balanceOf(address(pair));
        assertEq(pair.maxFlashLoan(address(token0)), balance0);

        _pause(Constants.PAUSE_FLASH_LOAN);
        assertEq(pair.maxFlashLoan(address(token0)), 0);
        assertEq(pair.maxFlashLoan(address(token1)), 0);

        factory.unpause(Constants.PAUSE_FLASH_LOAN, _pairs());
        assertEq(pair.maxFlashLoan(address(token0)), balance0);
    }

    function test_placeLiquidity_revertsUnderItsOwnBitOnly() public {
        bytes memory liquidity = abi.encodeCall(IUniPoolPairCore.placeLiquidity, (0, 1, 0, 0, maker));
        bytes memory order = abi.encodeCall(IUniPoolPairCore.placeOrder, (true, 0, 1, false, maker));

        _pause(Constants.PAUSE_PLACE_ORDER);
        (bool ok, bytes memory ret) = address(pair).call(liquidity);
        assertFalse(_isPausedRevert(ok, ret));

        factory.unpause(Constants.PAUSE_PLACE_ORDER, _pairs());
        _pause(Constants.PAUSE_PLACE_LIQUIDITY);
        (ok, ret) = address(pair).call(liquidity);
        assertEq(
            ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_PLACE_LIQUIDITY)
        );
        (ok, ret) = address(pair).call(order);
        assertFalse(_isPausedRevert(ok, ret));
    }

    function test_placeOrders_eachEntryRevertsUnderItsOwnDoorBitOnly() public {
        OrderPlacement[] memory orders = new OrderPlacement[](1);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: 0,
            inputAmount: 1,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        OrderPlacement[] memory deposits = new OrderPlacement[](1);
        deposits[0] = OrderPlacement({
            isLiquidity: true,
            inputIsToken0: false,
            isLent: false,
            tick: 0,
            inputAmount: 0,
            amount0Max: 1,
            amount1Max: 1,
            minShares: 0
        });
        bytes memory order = abi.encodeCall(IUniPoolPairCore.placeOrders, (orders, maker));
        bytes memory deposit = abi.encodeCall(IUniPoolPairCore.placeOrders, (deposits, maker));

        _pause(Constants.PAUSE_PLACE_ORDER);
        (bool ok, bytes memory ret) = address(pair).call(order);
        assertFalse(ok);
        assertEq(ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_PLACE_ORDER));
        (ok, ret) = address(pair).call(deposit);
        assertFalse(_isPausedRevert(ok, ret));

        factory.unpause(Constants.PAUSE_PLACE_ORDER, _pairs());
        _pause(Constants.PAUSE_PLACE_LIQUIDITY);
        (ok, ret) = address(pair).call(deposit);
        assertFalse(ok);
        assertEq(
            ret, abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, Constants.PAUSE_PLACE_LIQUIDITY)
        );
        (ok, ret) = address(pair).call(order);
        assertFalse(_isPausedRevert(ok, ret));
    }

    function test_exitOrders_revertsWithTheDoorBitOfEachExit() public {
        uint8[3] memory kinds = [
            uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            uint8(IUniPoolPairCore.ActionKind.COLLECT_ORDER),
            uint8(IUniPoolPairCore.ActionKind.CLOSE_LIQUIDITY)
        ];
        uint64[3] memory flags =
            [Constants.PAUSE_CANCEL_ORDER, Constants.PAUSE_COLLECT_ORDER, Constants.PAUSE_CLOSE_LIQUIDITY];
        for (uint256 i; i < kinds.length; ++i) {
            OrderExit[] memory exits = new OrderExit[](1);
            exits[0] = OrderExit({ kind: kinds[i], orderId: 0, amount: 1, requireCash: false, tick: 0 });
            uint256 snapshot = vm.snapshotState();
            _pause(flags[i]);

            _expectPaused(flags[i]);
            pair.exitOrders(exits, address(0));

            Delegation memory delegation;
            delegation.actions = new Action[](1);
            delegation.actions[0] =
                Action({ kind: uint8(IUniPoolPairCore.ActionKind.EXIT_ORDERS), data: abi.encode(exits, address(0)) });
            _expectPaused(flags[i]);
            pair.executeFor(address(this), delegation, "");
            vm.revertToState(snapshot);
        }
    }

    function test_executeFor_revertsWithTheDoorBitOfAPausedAction() public {
        RepayParams memory repayParams;
        Delegation memory delegation;
        delegation.actions = new Action[](1);
        delegation.actions[0] =
            Action({ kind: uint8(IUniPoolPairCore.ActionKind.REPAY), data: abi.encode(repayParams) });
        _pause(Constants.PAUSE_REPAY);

        _expectPaused(Constants.PAUSE_REPAY);
        pair.executeFor(address(this), delegation, "");
    }

    function test_liquidate_settlesLoansWhileEntriesAndExitsArePaused() public {
        _openToken1Loan(borrower, 5000e18, 6, false);
        _crashToken0In(2_800_000e18);
        _pause(Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        LiquidationResult memory result = pair.liquidate(100);

        assertGt(result.liquidatedTicks0 + result.liquidatedTicks1, 0);
        assertEq(_mask(), Constants.PAUSE_ENTRY | Constants.PAUSE_EXIT);
    }

    function test_pauseAll_keepsUpdateStateNoncesLpTransfersAndViewsOpen() public {
        _pause(Constants.PAUSE_ALL);
        vm.warp(vm.getBlockTimestamp() + 1 days);

        pair.updateState();
        vm.prank(borrower);
        pair.invalidateNonces(0, 1);
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(taker, 1);

        assertEq(lpToken.balanceOf(taker), 1);
        (uint256 reserve0,) = IUniPoolPair(address(pair)).getReserves();
        assertGt(reserve0, 0);
    }

    function test_pauseEntry_keepsExitsOpen() public {
        _pause(Constants.PAUSE_ENTRY);

        vm.startPrank(lp);
        (uint128 amount0, uint128 amount1) = pair.burn(lpOf(address(pair)).balanceOf(lp) / 10, lp);
        vm.stopPrank();

        assertGt(amount0, 0);
        assertGt(amount1, 0);

        token1.mint(taker, 1e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        _expectPaused(Constants.PAUSE_SWAP);
        pair.swap(SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }));
        vm.stopPrank();
    }

    function test_factoryPause_updatesEveryListedPairOnly() public {
        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        tokenC.mint(owner, 1_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        (IUniPoolPair other,) =
            createOpenPair(factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp);
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        tokenD.mint(owner, 1_000_000e18);
        tokenD.approve(address(factory), type(uint256).max);
        (IUniPoolPair untouched,) =
            createOpenPair(factory, address(token1), address(tokenD), 10_000, 1_000_000e18, 1_000_000e18, lp);

        IUniPoolPair[] memory both = new IUniPoolPair[](2);
        both[0] = IUniPoolPair(address(pair));
        both[1] = other;
        factory.pause(Constants.PAUSE_ALL, both);

        assertEq(_mask(), Constants.PAUSE_ALL);
        assertEq(other.getPausedMask(), Constants.PAUSE_ALL);
        assertEq(untouched.getPausedMask(), 0);

        factory.unpause(Constants.PAUSE_ALL, _pairs());
        assertEq(_mask(), 0);
        assertEq(other.getPausedMask(), Constants.PAUSE_ALL);
    }

    function test_factoryPause_revertsOnAnEmptyList() public {
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.pause(Constants.PAUSE_ALL, new IUniPoolPair[](0));
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryEmptyPairs.selector);
        factory.unpause(Constants.PAUSE_ALL, new IUniPoolPair[](0));
    }

    function _views() internal view returns (bytes[] memory out_) {
        IUniPoolPair v = _v();
        bytes[V_COUNT] memory calls = [
            abi.encodeCall(v.getCapacityModel, ()),
            abi.encodeCall(v.getFeeCollector, ()),
            abi.encodeCall(v.getFeesPips, ()),
            abi.encodeCall(v.getDynamicFeeParams, ()),
            abi.encodeCall(v.getMakerFeesPips, ()),
            abi.encodeCall(v.getUtilizationFee, ()),
            abi.encodeCall(v.getProtocolLoanFeesPips, ()),
            abi.encodeCall(v.getInterestParams, ()),
            abi.encodeCall(v.getLendFactor, (true)),
            abi.encodeCall(v.getLendFactor, (false)),
            abi.encodeCall(v.getBorrowLimitBps, ()),
            abi.encodeCall(v.getLendBorrowBps, ()),
            abi.encodeCall(v.getLiquidationPenaltyBps, ()),
            abi.encodeCall(v.getMaxBorrowPerTickAndRange, ()),
            abi.encodeCall(v.getTickBuffer, ()),
            abi.encodeCall(v.getSwapPriceToleranceBps, ()),
            abi.encodeCall(v.getAGammaRampState, ()),
            abi.encodeCall(v.getCurveParams, ()),
            abi.encodeCall(v.getRepegParams, ()),
            abi.encodeCall(v.getPriceDecay, ()),
            abi.encodeCall(v.getMinTokenAmounts, ()),
            abi.encodeCall(v.getLentOrderFactor, ()),
            abi.encodeCall(v.getFillTicks, ()),
            abi.encodeCall(v.getFactory, ()),
            abi.encodeCall(v.getPausedMask, ()),
            abi.encodeCall(v.getTickGrid, ()),
            abi.encodeCall(v.getLastUpdateTimestamp, ()),
            abi.encodeCall(v.getOracleState, ()),
            abi.encodeCall(v.getPriceBand, ()),
            abi.encodeCall(v.getReserves, ()),
            abi.encodeCall(v.getProtocolFeeThresholds, ())
        ];
        out_ = new bytes[](V_COUNT);
        for (uint256 i; i < V_COUNT; ++i) {
            (bool ok, bytes memory ret) = address(pair).staticcall(calls[i]);
            assertTrue(ok, "a config view reverted");
            out_[i] = ret;
        }
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _pairList() internal view returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = IUniPoolPair(address(pair));
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory list_) {
        list_ = new PairToken[](1);
        list_[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: isToken0 });
    }

    function _assertOnly(bytes[] memory before, uint256 changed, bytes memory expected) internal view {
        bytes[] memory afterViews = _views();
        for (uint256 i; i < V_COUNT; ++i) {
            if (i == changed) {
                assertEq(afterViews[i], expected, "the set field does not read back");
            } else {
                assertEq(afterViews[i], before[i], "a field sharing the configuration moved");
            }
        }
    }

    function _assertUnchanged(bytes[] memory before) internal view {
        bytes[] memory afterViews = _views();
        for (uint256 i; i < V_COUNT; ++i) {
            assertEq(afterViews[i], before[i], "a refused setter moved the configuration");
        }
    }

    function _interest(uint24 fee, uint16 optimal, uint32 base, uint32 atOptimal, uint32 add)
        internal
        pure
        returns (InterestParams memory params_)
    {
        params_ = InterestParams({
            protocolInterestFeePips: fee,
            optimalPointBps: optimal,
            interestRateBaseBps: base,
            interestRateOptimalBps: atOptimal,
            interestRateAddBps: add
        });
    }

    function test_setFees_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setFees(
            FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, FactoryConstants.MAX_BURN_FEE_PIPS, 0, 0, 0, 0, _pairList()
        );
        _assertOnly(
            before,
            V_FEES,
            abi.encode(FactoryConstants.MIN_LP_SWAP_FEE_PIPS, uint24(0), FactoryConstants.MAX_BURN_FEE_PIPS)
        );
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryLpSwapFeeBelowFloor.selector);
        factory.setFees(FactoryConstants.MIN_LP_SWAP_FEE_PIPS - 1, 0, 0, 0, 0, 0, 0, _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setFees(
            FactoryConstants.MIN_LP_SWAP_FEE_PIPS, 0, FactoryConstants.MAX_BURN_FEE_PIPS + 1, 0, 0, 0, 0, _pairList()
        );
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxFees.selector);
        factory.setFees(FactoryConstants.MAX_COMBINED_SWAP_FEES_PIPS, 1, 0, 0, 0, 0, 0, _pairList());
        _assertUnchanged(before);
    }

    function test_setFees_protocolFeeThresholdsBoundsAndNeighbours() public {
        (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = _v().getFeesPips();
        uint8 maxDigit = PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT;
        uint8 maxExponent = PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT;
        bytes[] memory before = _views();
        factory.setFees(lpFee, protocolFee, burnFee, maxDigit, maxExponent, maxDigit, maxExponent, _pairList());
        _assertOnly(before, V_PROTOCOL_FEE_THRESHOLDS, abi.encode(uint256(127e31), uint256(127e31)));
        before = _views();
        factory.setFees(lpFee, protocolFee, burnFee, 1, 0, maxDigit, 0, _pairList());
        _assertOnly(before, V_PROTOCOL_FEE_THRESHOLDS, abi.encode(uint256(1), uint256(127)));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.setFees(lpFee, protocolFee, burnFee, maxDigit + 1, 0, 0, 0, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.setFees(lpFee, protocolFee, burnFee, 0, maxExponent + 1, 0, 0, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.setFees(lpFee, protocolFee, burnFee, 0, 0, maxDigit + 1, 0, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.setFees(lpFee, protocolFee, burnFee, 0, 0, 0, maxExponent + 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setDynamicFee_boundsAndNeighbours() public {
        (uint24 lpFee,,) = _v().getFeesPips();
        bytes[] memory before = _views();
        factory.setDynamicFee(lpFee, uint64(MAX_FEE_GAMMA), _pairList());
        _assertOnly(before, V_DYNAMIC_FEE, abi.encode(lpFee, uint64(MAX_FEE_GAMMA)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(lpFee, uint64(MAX_FEE_GAMMA) + 1, _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidDynamicFee.selector);
        factory.setDynamicFee(lpFee - 1, 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setMakerFees_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setMakerFees(uint24(PIPS), uint24(PIPS), _pairList());
        _assertOnly(before, V_MAKER_FEES, abi.encode(uint24(PIPS), uint24(PIPS)));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        factory.setMakerFees(uint24(PIPS) + 1, 0, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMakerFeeShareExceedsMax.selector);
        factory.setMakerFees(0, uint24(PIPS) + 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setUtilizationFee_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setUtilizationFee(1, type(uint16).max, _pairList());
        _assertOnly(before, V_UTILIZATION_FEE, abi.encode(uint24(1), type(uint16).max));
        before = _views();
        factory.setUtilizationFee(0, uint16(BPS), _pairList());
        _assertOnly(before, V_UTILIZATION_FEE, abi.encode(uint24(0), uint16(BPS)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryUtilizationKinkBelowCap.selector);
        factory.setUtilizationFee(0, uint16(BPS) - 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setProtocolLoanFeePips_boundsAndNeighbours() public {
        (, uint24 fee1) = _v().getProtocolLoanFeesPips();
        bytes[] memory before = _views();
        factory.setProtocolLoanFeePips(FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS, _side(true));
        _assertOnly(before, V_LOAN_FEES, abi.encode(FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS, fee1));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setProtocolLoanFeePips(FactoryConstants.MAX_PROTOCOL_LOAN_FEE_PIPS + 1, _side(false));
        _assertUnchanged(before);
    }

    function test_setInterestRates_boundsAndNeighbours() public {
        uint32 maxRate = FactoryConstants.MAX_INTEREST_RATE_BPS;
        InterestParams memory top =
            _interest(FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS, uint16(BPS) - 1, maxRate - 2, 1, 1);
        (, InterestParams memory params1) = _v().getInterestParams();
        bytes[] memory before = _views();
        factory.setInterestRates(top, _side(true));
        _assertOnly(before, V_INTEREST, abi.encode(top, params1));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setInterestRates(
            _interest(FactoryConstants.MAX_PROTOCOL_INTEREST_FEE_PIPS + 1, 1, 0, 0, 0), _side(true)
        );
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setInterestRates(_interest(0, uint16(BPS), 0, 0, 0), _side(true));
        vm.expectRevert(IUniPoolFactory.UniPoolZeroOptimalPoint.selector);
        factory.setInterestRates(_interest(0, 0, 0, 0, 0), _side(true));
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMaxInterest.selector);
        factory.setInterestRates(_interest(0, 1, maxRate - 1, 1, 1), _side(true));
        _assertUnchanged(before);
    }

    function test_setLendFactor_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS, _side(false));
        _assertOnly(before, V_LEND_FACTOR1, abi.encode(PairConstants.MAX_LEND_FACTOR_BPS));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendFactorExceedsMax.selector);
        factory.setLendFactor(PairConstants.MAX_LEND_FACTOR_BPS + 1, _side(true));
        _assertUnchanged(before);
    }

    function test_setBorrowLimitBps_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setBorrowLimitBps(uint16(BPS) - 1, _pairList());
        _assertOnly(before, V_BORROW_LIMIT, abi.encode(uint16(BPS) - 1));
        before = _views();
        factory.setBorrowLimitBps(0, _pairList());
        _assertOnly(before, V_BORROW_LIMIT, abi.encode(uint16(0)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setBorrowLimitBps(uint16(BPS), _pairList());
        _assertUnchanged(before);
    }

    function test_setLendBorrowBps_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setLendBorrowBps(uint16(BPS), _pairList());
        _assertOnly(before, V_LEND_BORROW, abi.encode(uint16(BPS)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setLendBorrowBps(uint16(BPS) + 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setLiquidationPenaltyBps_boundsAndNeighbours() public {
        factory.setFees(3000, 1000, 0, 0, 0, 0, 0, _pairList());
        bytes[] memory before = _views();
        factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS, _pairList());
        _assertOnly(before, V_PENALTY, abi.encode(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS));
        before = _views();
        factory.setLiquidationPenaltyBps(41, _pairList());
        _assertOnly(before, V_PENALTY, abi.encode(uint16(41)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolMaxPenaltyExceeded.selector);
        factory.setLiquidationPenaltyBps(FactoryConstants.MAX_LIQUIDATION_PENALTY_BPS + 1, _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolFactorySwapFeeExceedsPenalty.selector);
        factory.setLiquidationPenaltyBps(40, _pairList());
        _assertUnchanged(before);
    }

    function test_setMaxBorrowPerTickAndRange_boundsAndNeighbours() public {
        uint32 maxTick = FactoryConstants.MAX_BORROW_PER_TICK_BPS;
        uint32 maxRange = FactoryConstants.MAX_BORROW_PER_TICK_RANGE_BPS;
        factory.setMaxBorrowPerTickAndRange(0, 0, _pairList());
        bytes[] memory before = _views();
        factory.setMaxBorrowPerTickAndRange(maxTick, maxRange, _pairList());
        _assertOnly(before, V_MAX_BORROW, abi.encode(maxTick, maxRange));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setMaxBorrowPerTickAndRange(maxTick + 1, maxRange, _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolExceedMax.selector);
        factory.setMaxBorrowPerTickAndRange(maxTick, maxRange + 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setTickBuffer_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setTickBuffer(type(int16).max, _pairList());
        _assertOnly(before, V_TICK_BUFFER, abi.encode(type(int16).max));
        before = _views();
        factory.setTickBuffer(0, _pairList());
        _assertOnly(before, V_TICK_BUFFER, abi.encode(int16(0)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidTickBuffer.selector);
        factory.setTickBuffer(-1, _pairList());
        _assertUnchanged(before);
    }

    function test_setSwapPriceToleranceBps_boundsAndNeighbours() public {
        factory.setTickBuffer(DefaultPairConfig.TICK_BUFFER, _pairList());
        bytes[] memory before = _views();
        factory.setSwapPriceToleranceBps(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS, _pairList());
        _assertOnly(before, V_TOLERANCE, abi.encode(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidSwapPriceTolerance.selector);
        factory.setSwapPriceToleranceBps(FactoryConstants.MIN_SWAP_PRICE_TOLERANCE_BPS - 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setRepegParams_boundsAndNeighbours() public {
        uint64 top = uint64(WAD) - 1;
        uint64 maxMa = uint64(FactoryConstants.MAX_MA_TIME);
        bytes[] memory before = _views();
        factory.setRepegParams(top, top, maxMa, _pairList());
        _assertOnly(before, V_REPEG, abi.encode(top, top, maxMa));
        before = _views();
        factory.setRepegParams(0, 0, uint64(FactoryConstants.MIN_MA_TIME), _pairList());
        _assertOnly(before, V_REPEG, abi.encode(uint64(0), uint64(0), uint64(FactoryConstants.MIN_MA_TIME)));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(top + 1, 0, maxMa, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(0, top + 1, maxMa, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(0, 0, maxMa + 1, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidRepegParams.selector);
        factory.setRepegParams(0, 0, uint64(FactoryConstants.MIN_MA_TIME) - 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setPriceDecay_boundsAndNeighbours() public {
        bytes[] memory before = _views();
        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY, _pairList());
        _assertOnly(before, V_PRICE_DECAY, abi.encode(FactoryConstants.MAX_PRICE_DECAY));
        before = _views();
        factory.setPriceDecay(1, _pairList());
        _assertOnly(before, V_PRICE_DECAY, abi.encode(uint64(1)));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(FactoryConstants.MAX_PRICE_DECAY + 1, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidPriceDecay.selector);
        factory.setPriceDecay(0, _pairList());
        _assertUnchanged(before);
    }

    function test_setMinTokenAmount_boundsAndNeighbours() public {
        uint128 floor = FactoryConstants.MIN_TOKEN_AMOUNT_VALUE_FLOOR;
        (uint128 min0,) = _v().getMinTokenAmounts();
        bytes[] memory before = _views();
        factory.setMinTokenAmount(false, type(uint128).max, _pairList());
        _assertOnly(before, V_MIN_TOKEN, abi.encode(min0, type(uint128).max));
        before = _views();
        factory.setMinTokenAmount(false, floor, _pairList());
        _assertOnly(before, V_MIN_TOKEN, abi.encode(min0, floor));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairMinTokenAmountBelowFloor.selector);
        factory.setMinTokenAmount(true, floor - 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setLentOrderFactor_boundsAndNeighbours() public {
        factory.setLentOrderFactor(0, _pairList());
        bytes[] memory before = _views();
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS, _pairList());
        _assertOnly(before, V_LENT_ORDER_FACTOR, abi.encode(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidLentOrderFactor.selector);
        factory.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS + 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setFillTicks_boundsAndNeighbours() public {
        uint16 hardMax = PairConstants.HARD_MAX_FILL_TICKS;
        bytes[] memory before = _views();
        factory.setFillTicks(hardMax, hardMax, _pairList());
        _assertOnly(before, V_FILL_TICKS, abi.encode(hardMax, hardMax));
        before = _views();
        factory.setFillTicks(0, 1, _pairList());
        _assertOnly(before, V_FILL_TICKS, abi.encode(uint16(0), uint16(1)));
        before = _views();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(0, hardMax + 1, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(0, 0, _pairList());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidFillTicks.selector);
        factory.setFillTicks(2, 1, _pairList());
        _assertUnchanged(before);
    }

    function test_setCapacityModelAndFeeCollector_neighbours() public {
        address model = address(new ModelStub());
        bytes[] memory before = _views();
        factory.setCapacityModel(model, _pairList());
        _assertOnly(before, V_CAPACITY_MODEL, abi.encode(model));
        before = _views();
        factory.setFeeCollector(address(type(uint160).max), _pairList());
        _assertOnly(before, V_FEE_COLLECTOR, abi.encode(address(type(uint160).max)));
        before = _views();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.setCapacityModel(address(0), _pairList());
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.setFeeCollector(address(0), _pairList());
        _assertUnchanged(before);
    }

    function test_rampAGamma_boundsAndNeighbours() public {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        pair.updateState();
        (uint64 ann, uint64 gamma,,,,) = _v().getCurveParams();
        bytes[] memory before = _views();
        uint64 start = uint64(vm.getBlockTimestamp());
        vm.expectRevert(IUniPoolPairCore.UniPoolPairRampTimeTooShort.selector);
        factory.rampAGamma(ann, gamma, start + uint64(MIN_RAMP_TIME) - 1, _pairList());
        _assertUnchanged(before);
        factory.rampAGamma(ann * 10, gamma, start + uint64(MIN_RAMP_TIME), _pairList());
        _assertOnly(before, V_RAMP, abi.encode(ann, gamma, ann * 10, gamma, start, start + uint64(MIN_RAMP_TIME)));
    }
}
