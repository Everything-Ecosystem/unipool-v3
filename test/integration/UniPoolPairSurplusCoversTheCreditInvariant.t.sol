// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm, console } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    Order,
    OrderFilledData,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { UniPoolPairLentFillInvariantBase } from "./UniPoolPairLentFillInvariant.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract SurplusCreditFenceBundler {
    uint128 internal constant FILL_IN = 1e27;

    IUniPoolPair internal immutable PAIR;
    uint256[] internal ordersOf0;
    uint256[] internal ordersOf1;

    constructor(IUniPoolPair pair, MockERC20 token0, MockERC20 token1) {
        PAIR = pair;
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function place(bool isToken0, int24 tick, uint128 amount) external returns (bool placed_, uint256 id_) {
        try PAIR.placeOrder(isToken0, tick, amount, true, address(0)) returns (
            uint256 id, uint128, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), batch);
            (placed_, id_) = (true, id);
            if (isToken0) ordersOf0.push(id);
            else ordersOf1.push(id);
        } catch { }
    }

    function lend(bool isToken0, uint128 amount) external {
        try PAIR.lendAssets(isToken0, amount, address(0)) { } catch { }
    }

    function borrowThenExit(BorrowParams calldata params, uint256 seed, bool fill, int24 lentTick, address sink)
        external
        returns (bool borrowed_, LoanId id_)
    {
        try PAIR.borrow(params) returns (LoanId id, uint128, bytes memory batch) {
            LoanBook.keep(LoanBook.BOOK, address(PAIR), batch);
            (borrowed_, id_) = (true, id);
        } catch {
            return (false, id_);
        }
        _cancelOne(params.isToken0, seed);
        _unlendHalf(params.isToken0);
        if (fill) _fill(params.isToken0, lentTick, sink);
    }

    function _cancelOne(bool side, uint256 seed) internal {
        uint256[] storage orders = ordersOf1;
        if (side) orders = ordersOf0;
        if (orders.length == 0) return;
        uint256 orderId = orders[seed % orders.length];
        try PAIR.cancelOrder(
            orderId, 0, (seed >> 8) & 1 == 0, address(this), OrderBook.batchOf(address(PAIR), orderId)
        ) returns (
            uint256, bytes memory batch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(PAIR), batch);
        } catch { }
    }

    function _unlendHalf(bool side) internal {
        (, uint128 shares,) = PAIR.getSupplyPosition(address(this), side);
        if (shares < 2) return;
        try PAIR.unlendShares(side, shares / 2, address(this)) { } catch { }
    }

    function _fill(bool side, int24 lentTick, address sink) internal {
        try PAIR.fillTick(
            FillTickParams({ isToken0Out: side, tick: lentTick, amountIn: FILL_IN, amountOut: 0, to: sink })
        ) { }
            catch { }
    }
}

contract SurplusCreditInvariantHandler {
    SurplusCreditInvariantBase internal immutable SUITE;

    constructor(SurplusCreditInvariantBase suite) {
        SUITE = suite;
    }

    function swap(uint256 seed) external {
        SUITE.actSwap(seed);
    }

    function fillTick(uint256 seed) external {
        SUITE.actFillTick(seed);
    }

    function placeLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actPlace(seed, true);
        SUITE.assertAdvanceNeverRose(advance, "placeLent");
    }

    function placeNonLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actPlace(seed, false);
        SUITE.assertAdvanceNeverRose(advance, "placeNonLent");
    }

    function cancelLent(uint256 seed) external {
        SUITE.actCancel(seed, true);
    }

    function cancelNonLent(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actCancel(seed, false);
        SUITE.assertAdvanceNeverRose(advance, "cancelNonLent");
    }

    function collect(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actCollect(seed);
        SUITE.assertAdvanceNeverRose(advance, "collect");
    }

    function lend(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actLend(seed);
        SUITE.assertAdvanceNeverRose(advance, "lend");
    }

    function unlend(uint256 seed) external {
        SUITE.actUnlend(seed);
    }

    function borrow(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actBorrow(seed);
        SUITE.assertAdvanceNeverRose(advance, "borrow");
    }

    function borrowLadder(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actBorrowLadder(seed);
        SUITE.assertAdvanceNeverRose(advance, "borrowLadder");
    }

    function repay(uint256 seed) external {
        SUITE.actRepay(seed);
    }

    function repayTheBook(uint256 seed) external {
        SUITE.actRepayTheBook(seed);
    }

    function unlendCollateral(uint256 seed) external {
        SUITE.actUnlendCollateral(seed);
    }

    function warp(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actWarp(seed);
        SUITE.assertAdvanceNeverRose(advance, "warp");
    }

    function liquidate(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actLiquidate(seed);
        SUITE.assertAdvanceNeverRose(advance, "liquidate");
    }

    function crash(uint256 seed) external {
        SUITE.actCrash(seed);
    }

    function mint(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actMint(seed);
        SUITE.assertAdvanceNeverRose(advance, "mint");
    }

    function burn(uint256 seed) external {
        SUITE.actBurn(seed);
    }

    function donate(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actDonate(seed);
        SUITE.assertAdvanceNeverRose(advance, "donate");
    }

    function drainSurplus(uint256 seed) external {
        SUITE.actDrainSurplus(seed);
    }

    function setLendKnobs(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actSetKnobs(seed);
        SUITE.assertAdvanceNeverRose(advance, "setLendKnobs");
    }

    function setInterestCut(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actSetInterestCut(seed);
        SUITE.assertAdvanceNeverRose(advance, "setInterestCut");
    }

    function armBundler(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actArmBundler(seed);
        SUITE.assertAdvanceNeverRose(advance, "armBundler");
    }

    function fenceBundle(uint256 seed) external {
        SUITE.actFenceBundle(seed);
    }

    function skim(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actSkim(seed);
        SUITE.assertAdvanceNeverRose(advance, "skim");
    }

    function distributeFees(uint256 seed) external {
        uint256 advance = SUITE.advancesNow();
        SUITE.actDistributeFees(seed);
        SUITE.assertAdvanceNeverRose(advance, "distributeFees");
    }
}

abstract contract SurplusCreditInvariantBase is UniPoolPairLentFillInvariantBase {
    struct Bundle {
        bool isToken0;
        bool fill;
        bool fenced;
        int24 liqTick;
        int24 tick;
        uint256 amount;
        uint256 before;
    }

    address internal constant SINK = address(0x51A4);

    SurplusCreditInvariantHandler internal creditHandler;
    SurplusCreditFenceBundler internal bundler;

    uint256 public donations;
    uint256 public cutChanges;
    uint256 public bookRepays;
    uint256 public crashes;
    uint256 public drains;
    uint256 public fenceBundles;
    uint256 public fenceBundlesUnderTheFence;
    uint256 public fenceBreaches;
    string internal firstFenceBreach;

    function _target() internal override {
        IUniPoolPair[] memory pairs = _pairs();
        factory.setSwapPriceToleranceBps(type(uint16).max, pairs);
        bundler = new SurplusCreditFenceBundler(_views(), token0, token1);
        creditHandler = new SurplusCreditInvariantHandler(this);
        targetContract(address(creditHandler));
        targetSelector(FuzzSelector({ addr: address(creditHandler), selectors: _creditSelectors() }));
    }

    function _campaign() internal view override returns (string memory name_) {
        name_ = string.concat("UNIPOOL_SURPLUS_CREDIT_", super._campaign());
    }

    function _creditSelectors() internal pure returns (bytes4[] memory s_) {
        s_ = new bytes4[](39);
        s_[0] = SurplusCreditInvariantHandler.swap.selector;
        s_[1] = SurplusCreditInvariantHandler.swap.selector;
        s_[2] = SurplusCreditInvariantHandler.fillTick.selector;
        s_[3] = SurplusCreditInvariantHandler.fillTick.selector;
        s_[4] = SurplusCreditInvariantHandler.fillTick.selector;
        s_[5] = SurplusCreditInvariantHandler.placeLent.selector;
        s_[6] = SurplusCreditInvariantHandler.placeLent.selector;
        s_[7] = SurplusCreditInvariantHandler.placeNonLent.selector;
        s_[8] = SurplusCreditInvariantHandler.cancelLent.selector;
        s_[9] = SurplusCreditInvariantHandler.cancelLent.selector;
        s_[10] = SurplusCreditInvariantHandler.cancelNonLent.selector;
        s_[11] = SurplusCreditInvariantHandler.collect.selector;
        s_[12] = SurplusCreditInvariantHandler.lend.selector;
        s_[13] = SurplusCreditInvariantHandler.unlend.selector;
        s_[14] = SurplusCreditInvariantHandler.unlend.selector;
        s_[15] = SurplusCreditInvariantHandler.borrow.selector;
        s_[16] = SurplusCreditInvariantHandler.borrowLadder.selector;
        s_[17] = SurplusCreditInvariantHandler.repay.selector;
        s_[18] = SurplusCreditInvariantHandler.repay.selector;
        s_[19] = SurplusCreditInvariantHandler.repayTheBook.selector;
        s_[20] = SurplusCreditInvariantHandler.unlendCollateral.selector;
        s_[21] = SurplusCreditInvariantHandler.warp.selector;
        s_[22] = SurplusCreditInvariantHandler.warp.selector;
        s_[23] = SurplusCreditInvariantHandler.liquidate.selector;
        s_[24] = SurplusCreditInvariantHandler.crash.selector;
        s_[25] = SurplusCreditInvariantHandler.mint.selector;
        s_[26] = SurplusCreditInvariantHandler.burn.selector;
        s_[27] = SurplusCreditInvariantHandler.donate.selector;
        s_[28] = SurplusCreditInvariantHandler.drainSurplus.selector;
        s_[29] = SurplusCreditInvariantHandler.drainSurplus.selector;
        s_[30] = SurplusCreditInvariantHandler.setLendKnobs.selector;
        s_[31] = SurplusCreditInvariantHandler.setInterestCut.selector;
        s_[32] = SurplusCreditInvariantHandler.armBundler.selector;
        s_[33] = SurplusCreditInvariantHandler.fenceBundle.selector;
        s_[34] = SurplusCreditInvariantHandler.fenceBundle.selector;
        s_[35] = SurplusCreditInvariantHandler.liquidate.selector;
        s_[36] = SurplusCreditInvariantHandler.skim.selector;
        s_[37] = SurplusCreditInvariantHandler.skim.selector;
        s_[38] = SurplusCreditInvariantHandler.distributeFees.selector;
    }

    function actDonate(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        (isToken0 ? token0 : token1).mint(address(pair), _logUniform(seed >> 8, 1, isToken0 ? 50e18 : 25e18));
        ++donations;
        _check("after a donation");
    }

    function actSetInterestCut(uint256 seed) external {
        uint24[4] memory cuts = [uint24(0), 150_000, 450_000, 900_000];
        uint32[3] memory bases = [uint32(0), 2000, 20_000];
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _views(), isToken0: seed & 1 == 0 });
        try factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: cuts[(seed >> 8) % 4],
                optimalPointBps: DefaultPairConfig.OPTIMAL_POINT_BPS,
                interestRateBaseBps: bases[(seed >> 16) % 3],
                interestRateOptimalBps: DefaultPairConfig.INTEREST_RATE_OPTIMAL_BPS,
                interestRateAddBps: DefaultPairConfig.INTEREST_RATE_ADD_BPS
            }),
            tokens
        ) {
            ++cutChanges;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after an interest cut change");
    }

    function actRepayTheBook(uint256 seed) external {
        for (uint256 i; i < loanIds.length; ++i) {
            if ((seed >> 1) & 1 == 0 && i % 2 == 1) continue;
            _repayWhole(loanIds[i], seed & 1 == 0);
        }
        _check("after repaying the book");
    }

    function _repayWhole(LoanId id, bool requireCash) internal {
        (bool alive, LoanInfo memory l) = _loan(id);
        if (!alive) return;
        MockERC20 t = l.isToken0 ? token0 : token1;
        t.mint(borrower, FUNDS);
        RepayParams memory params;
        params.loanId = id;
        params.amount = l.amount;
        params.deadline = uint40(vm.getBlockTimestamp() + 1);
        params.requireCash = requireCash;
        bytes memory batch = LoanBook.batchOf(address(pair), id);
        vm.startPrank(borrower);
        t.approve(address(pair), type(uint256).max);
        try pair.repay(params, batch) returns (bool, uint256, bytes memory kept) {
            LoanBook.keep(LoanBook.BOOK, address(pair), kept);
            ++bookRepays;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
    }

    function actCrash(uint256 seed) external {
        bool isToken0Out = seed & 1 == 0;
        (uint256 r0, uint256 r1) = _views().getReserves();
        uint256 amountIn = (isToken0Out ? r1 : r0) * bound(seed >> 8, 2000, 40_000) / 10_000;
        if (amountIn == 0 || amountIn > type(uint128).max) return;
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        SwapParams memory params;
        params.amountIn = uint128(amountIn);
        params.isToken0Out = isToken0Out;
        params.to = taker;
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        try pair.swap(params) {
            ++crashes;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        vm.stopPrank();
        _check("after a crash");
        try pair.liquidate(bound(seed >> 64, 1, 40)) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after the liquidations a crash leaves due");
    }

    function actDrainSurplus(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        uint256 mode = (seed >> 8) % 3;
        if (mode == 0) {
            for (uint256 i; i < 8; ++i) {
                _unlendMax(i < 7 ? _supplier(i) : address(bundler), isToken0);
            }
        } else if (mode == 1) {
            _cancelEveryLent(isToken0, (seed >> 16) & 1 == 0);
        } else {
            uint256 held = lpOf(address(pair)).balanceOf(lp);
            uint256 amount = held * bound(seed >> 16, 1000, 9000) / 10_000;
            if (amount != 0) {
                vm.prank(lp);
                try pair.burn(amount, lp) { }
                catch (bytes memory err) {
                    _rethrowPanic(err);
                }
            }
        }
        ++drains;
        _check("after a surplus drain");
    }

    function _unlendMax(address who, bool isToken0) internal {
        uint128 shares;
        try _views().getMaxUnlendShares(who, isToken0) returns (uint128 max) {
            shares = max;
        } catch (bytes memory err) {
            _rethrowPanic(err);
        }
        if (shares == 0) return;
        vm.prank(who);
        try pair.unlendShares(isToken0, shares, address(0)) { }
        catch (bytes memory err) {
            _rethrowPanic(err);
        }
        _check("after a max unlend");
    }

    function _cancelEveryLent(bool isToken0, bool requireCash) internal {
        for (uint256 i; i < orderIds.length; ++i) {
            Order memory o = _order(orderIds[i]);
            if (o.owner == address(0) || !o.isLent || o.inputIsToken0 != isToken0) continue;
            vm.prank(o.owner);
            try pair.cancelOrder(
                orderIds[i], 0, requireCash, o.owner, OrderBook.batchOf(address(pair), orderIds[i])
            ) returns (
                uint256, bytes memory batch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), batch);
            } catch (bytes memory err) {
                _rethrowPanic(err);
            }
            _check("after a lent cancel of the drain");
        }
    }

    function actArmBundler(uint256 seed) external {
        bool isToken0 = seed & 1 == 0;
        MockERC20 t = isToken0 ? token0 : token1;
        uint256 size = _logUniform(seed >> 8, 1e16, isToken0 ? 100e18 : 50e18);
        t.mint(address(bundler), 2 * size);
        bundler.lend(isToken0, uint128(size));
        (bool ok, int24 tick) = _makerTick(isToken0, seed >> 64);
        if (ok) {
            uint256 lent = FixedPointMathLib.min(size, _lentRoom(tick, isToken0));
            if (lent != 0) {
                (bool placed, uint256 id) = bundler.place(isToken0, tick, uint128(lent));
                if (placed) orderIds.push(id);
            }
        }
        _check("after the bundler armed");
    }

    function actFenceBundle(uint256 seed) external {
        Bundle memory b;
        b.isToken0 = seed & 1 == 0;
        bool ok;
        (ok, b.liqTick) = _liqTick(b.isToken0, int16(int256(bound(seed >> 8, 6, 40))));
        if (!ok) return;
        uint256 room = _borrowRoom(b.liqTick, b.isToken0);
        if (room < 1e15) return;
        b.amount = _logUniform(seed >> 32, 1e15, room);
        (b.fill, b.tick) = _restingLentTick(b.isToken0, seed >> 64);
        (b.isToken0 ? token1 : token0).mint(address(bundler), FUNDS);
        b.before = (b.isToken0 ? token0 : token1).balanceOf(address(bundler));
        b.fenced = _views().getLendBorrowBps() != 0;
        vm.recordLogs();
        (bool borrowed, LoanId id) = bundler.borrowThenExit(_bundleBorrow(b), seed >> 96, b.fill, b.tick, SINK);
        ++fenceBundles;
        if (borrowed) {
            loanIds.push(id);
            if (b.fenced) _judgeBundle(b, vm.getRecordedLogs());
        }
        _check("after a fence bundle");
    }

    function _bundleBorrow(Bundle memory b) internal view returns (BorrowParams memory params_) {
        params_.isToken0 = b.isToken0;
        params_.loanParams = LoanParams({
            amountOut: uint128(b.amount), liquidationTick: b.liqTick, maxCollateralIn: type(uint128).max
        });
        params_.owner = address(bundler);
        params_.to = address(bundler);
    }

    function _judgeBundle(Bundle memory b, Vm.Log[] memory logs) internal {
        ++fenceBundlesUnderTheFence;
        uint256 received = (b.isToken0 ? token0 : token1).balanceOf(address(bundler)) - b.before;
        bool lentFilled = _lentFilledIn(logs, b.isToken0);
        if (received == b.amount && !lentFilled) return;
        ++fenceBreaches;
        if (bytes(firstFenceBreach).length != 0) return;
        firstFenceBreach = string.concat(
            "borrowed ",
            vm.toString(b.amount),
            " received ",
            vm.toString(received),
            " lent fill in the same transaction ",
            vm.toString(lentFilled)
        );
    }

    function _lentFilledIn(Vm.Log[] memory logs, bool inputIsToken0) internal view returns (bool filled_) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter != address(pair) || logs[i].topics.length < 2
                    || logs[i].topics[0] != IUniPoolPairCore.OrderFilled.selector
            ) continue;
            OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
            if (d.isLent && d.inputIsToken0 == inputIsToken0 && d.filledInput != 0) return true;
        }
    }

    function invariant_noLentCashExitLandsAfterADebtInTheSameTransaction() public view {
        assertEq(fenceBreaches, 0, firstFenceBreach);
    }

    function afterInvariant() public override {
        super.afterInvariant();
        console.log("donations:", donations);
        console.log("interest cut changes:", cutChanges);
        console.log("loans repaid by a book repay:", bookRepays);
        console.log("crashes:", crashes);
        console.log("surplus drains:", drains);
        console.log("fence bundles:", fenceBundles);
        console.log("  under the fence:", fenceBundlesUnderTheFence);
    }

    function _logCover(string memory tag) internal {
        emit log(tag);
        emit log_named_uint("  side checks with a prepaid credit standing", checksUnderCredit);
        emit log_named_uint("  largest prepaid credit token0", maxCredit[0]);
        emit log_named_uint("  largest prepaid credit token1", maxCredit[1]);
        emit log_named_int("  smallest X - credit under a credit, token0", minCreditCoverUnderCredit[0]);
        emit log_named_int("  smallest X - credit under a credit, token1", minCreditCoverUnderCredit[1]);
        emit log_named_int("  smallest X - credit, token0", minCreditCover[0]);
        emit log_named_int("  smallest X - credit, token1", minCreditCover[1]);
    }

    function _assertACreditStood() internal view {
        assertGt(checksUnderCredit, 0, "no prepaid credit ever stood");
    }

    function _drainEverything(uint256 seed) internal {
        creditHandler.drainSurplus(seed << 9);
        creditHandler.drainSurplus(1 + (seed << 9));
        creditHandler.drainSurplus((1 << 8) + (seed << 9));
        creditHandler.drainSurplus(1 + (1 << 8) + (seed << 9));
        creditHandler.drainSurplus((2 << 8) + (seed << 9));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditFromRepaidInterest_staysUnderTheSurplusWhileEveryExitDrainsIt() public {
        creditHandler.warp(15 days);
        creditHandler.repayTheBook(2);
        assertGt(_credit(true) + _credit(false), 0, "the repaid interest built no prepaid credit");
        _drainEverything(0);
        creditHandler.warp(3 days);
        _drainEverything(1);
        _check("after every exit");
        _assertACreditStood();
        _logCover("credit from repaid interest, then every exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditThenCrashesAndLiquidations_keepTheSurplusOverTheCredit() public {
        creditHandler.warp(10 days);
        creditHandler.repayTheBook(0);
        assertGt(_credit(true) + _credit(false), 0, "the repaid interest built no prepaid credit");
        creditHandler.borrowLadder(10_000 << 8);
        creditHandler.borrowLadder(1 + (10_000 << 8));
        for (uint256 i; i < 6; ++i) {
            creditHandler.crash(i + (uint256(30_000 + i * 1000) << 8) + (uint256(40) << 64));
            creditHandler.warp(5 days);
            creditHandler.liquidate(1 + (20 << 8));
            creditHandler.liquidate(0);
        }
        _drainEverything(2);
        _check("after the crashes and every exit");
        _assertACreditStood();
        _logCover("credit, then crashes and liquidations, then every exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditFromMintsThenBurnsAndExits_keepTheSurplusOverTheCredit() public {
        creditHandler.warp(20 days);
        for (uint256 i; i < 4; ++i) {
            creditHandler.mint(uint256(keccak256(abi.encode("mint", i))));
            creditHandler.warp(4 days);
        }
        creditHandler.repayTheBook(1);
        for (uint256 i; i < 4; ++i) {
            creditHandler.burn(uint256(5000 + i * 1000) << 8);
        }
        _drainEverything(3);
        _check("after the mints, burns and every exit");
        _assertACreditStood();
        _logCover("credit from mints, then burns and every exit");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditThenFenceBundles_payNoLentExitInCashAfterTheDebt() public {
        for (uint256 i; i < 6; ++i) {
            creditHandler.armBundler(uint256(keccak256(abi.encode("arm", i))));
        }
        creditHandler.warp(10 days);
        creditHandler.repayTheBook(0);
        for (uint256 i; i < 12; ++i) {
            creditHandler.fenceBundle(uint256(keccak256(abi.encode("bundle", i))));
        }
        invariant_noLentCashExitLandsAfterADebtInTheSameTransaction();
        if (_lendBorrowBps() != 0) assertGt(fenceBundlesUnderTheFence, 0, "no bundle borrowed under the fence");
        _drainEverything(4);
        _check("after the bundles and every exit");
        _assertACreditStood();
        _logCover("credit, then same-transaction borrow-and-exit bundles");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditFromRepaidInterestThenDonationsAndSkims_leavesEveryExitPaid() public {
        creditHandler.warp(15 days);
        creditHandler.repayTheBook(2);
        assertGt(_credit(true) + _credit(false), 0, "the repaid interest built no prepaid credit");
        creditHandler.donate(0);
        creditHandler.donate(1);
        creditHandler.skim(0);
        creditHandler.skim(1);
        _drainEverything(6);
        creditHandler.skim(0);
        creditHandler.skim(1);
        creditHandler.distributeFees(0);
        creditHandler.warp(3 days);
        _drainEverything(7);
        creditHandler.skim(0);
        creditHandler.skim(1);
        _check("after the skims and every exit");
        assertGt(skimCensus.nonZero, 0, "no skim took anything");
        assertGt(skimCensus.underCredit, 0, "no skim ran under a prepaid credit");
        assertGe(skimCensus.deepestCoverAfter, 0, "a skim left X under the prepaid credit");
        _assertACreditStood();
        _logCover("credit from repaid interest, donations and skims, then every exit");
        _logSkimCensus(skimCensus);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_creditUnderEveryKnobAndCut_keepsTheSurplusOverTheCredit() public {
        for (uint256 i; i < 24; ++i) {
            uint256 seed = uint256(keccak256(abi.encode("knob", i)));
            creditHandler.setLendKnobs(seed);
            creditHandler.setInterestCut(seed >> 3);
            creditHandler.borrow(seed >> 7);
            creditHandler.warp(seed >> 11);
            creditHandler.repay(seed >> 13);
            creditHandler.donate(seed >> 17);
            creditHandler.unlend(seed >> 19);
            creditHandler.cancelLent(seed >> 23);
            creditHandler.fillTick(seed >> 29);
            creditHandler.skim(seed >> 31);
        }
        _drainEverything(5);
        _check("after the knob walk and every exit");
        _assertACreditStood();
        _logCover("credit under every knob and interest cut");
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 100
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 100
contract UniPoolPairSurplusCoversTheCreditFlattestCurveModelInvariantTest is SurplusCreditInvariantBase {
    function _curve() internal pure override returns (uint256 index_) { }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 9000;
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 100
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 100
contract UniPoolPairSurplusCoversTheCreditDefaultCurveModelInvariantTest is SurplusCreditInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 4;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 10_000;
    }

    function _filledMembers(bool isToken0) internal returns (Members memory m_, uint256 filled_) {
        m_ = _members(isToken0);
        uint256 snap = vm.snapshotState();
        creditHandler.fillTick(12_319_842_484_008_853_365_193_390_818_679_191_692_169_462_486_989_058_949);
        for (uint256 k; k < m_.ids.length; ++k) {
            m_.afterFill[k] = _value(m_.ids[k]);
            if (m_.afterFill[k] < m_.before[k]) ++filled_;
        }
        vm.revertToStateAndDelete(snap);
    }

    function _handsOneAfterTheOther(Members memory m) internal returns (uint256 passed_, bytes4 refusal_) {
        uint256 snap = vm.snapshotState();
        for (uint256 k; k < m.ids.length && refusal_ == 0; ++k) {
            if (m.afterFill[k] >= m.before[k]) continue;
            (bool ok, bytes4 err) =
                _cashCancel(m.ids[k], m.owners[k], m.afterFill[k] == 0 ? 0 : m.before[k] - m.afterFill[k]);
            if (ok) ++passed_;
            else refusal_ = err;
        }
        vm.revertToStateAndDelete(snap);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_fillTick_twoLentOrdersOfATickWithFreeSurplus_exitNoMoreThanEachHandCancelFirstOnTheTick() public {
        creditHandler.borrowLadder(
            83_036_025_905_730_421_428_985_866_544_469_805_852_163_017_023_504_978_128_988_937_757_883_486_414_526
        );
        creditHandler.drainSurplus(10_431);
        creditHandler.drainSurplus(
            62_248_363_289_611_409_758_911_000_399_472_830_040_588_258_047_663_395_488_056_716_707_934_837_531_487
        );
        creditHandler.donate(256);
        creditHandler.warp(27_004_983);
        bool isToken0 = _order(2).inputIsToken0;
        assertGt(_X(isToken0), int256(_credit(isToken0)), "regime: free surplus past the prepaid credit");
        (Members memory m, uint256 filled) = _filledMembers(isToken0);
        assertEq(filled, 2, "regime: the fill takes two lent orders of one tick");
        (uint256 passed, bytes4 refusal) = _handsOneAfterTheOther(m);
        assertEq(passed, 1, "by hand, the first order's slice leaves");
        assertEq(
            refusal,
            IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector,
            "the interest the first exit advanced leaves the second short of room"
        );
        creditHandler.fillTick(12_319_842_484_008_853_365_193_390_818_679_191_692_169_462_486_989_058_949);
        assertEq(membersCompared, 2, "both orders were compared with their hand cancel first on the tick");
        assertEq(membersMatched, 2, "each order's slice leaves by hand as the first exit of the tick");
        invariant_noLentFillExitsMoreThanItsHandCancelFirstOnItsTick();
        invariant_neitherSideIsShortOfBacking();
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 100
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 100
contract UniPoolPairSurplusCoversTheCreditConcentratedCurveModelInvariantTest is SurplusCreditInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 7;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) {
        bps_ = 1;
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 100
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 100
contract UniPoolPairSurplusCoversTheCreditMaxAmplificationCurveModelInvariantTest is SurplusCreditInvariantBase {
    function _curve() internal pure override returns (uint256 index_) {
        index_ = 8;
    }

    function _lendBorrowBps() internal pure override returns (uint16 bps_) { }
}
