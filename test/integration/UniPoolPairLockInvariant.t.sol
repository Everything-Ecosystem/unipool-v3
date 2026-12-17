// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdCheats } from "forge-std/StdCheats.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    FillTickParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    RepayParams,
    SwapParams,
    TickGrid
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { lpHeldBy, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LoanLists, LoanListsLib } from "../utils/LoanLists.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { OrderLists, OrderListsLib } from "../utils/OrderLists.sol";
import {
    ceilingCurvePairCreationConfig,
    unguardedCeilingCurvePairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

contract UniPoolPairLockHandler is CommonBase, StdCheats, StdUtils {
    using FixedPointMathLib for uint256;
    using OrderListsLib for OrderLists;
    using LoanListsLib for LoanLists;

    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;
    OrderLists internal orderLists;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    TickGrid internal grid;

    uint256 public mints;
    uint256 public burns;
    uint256 public swaps;
    uint256 public loans;
    uint256 public orders;
    uint256 public fills;

    int24[] internal ticks;
    bool[] internal inputs;
    LoanLists internal loanLists;

    constructor(UniPoolPairFillHarness harness, DecimalMockERC20 mock0, DecimalMockERC20 mock1) {
        pair = harness;
        views = IUniPoolPair(address(harness));
        token0 = mock0;
        token1 = mock1;
        (uint64 lnBase,,, uint16 rangeSize) = views.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
    }

    function swap(bool token0In, uint256 seed) external {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 amountIn = (token0In ? r0 : r1) * bound(seed, 1, 2000) / 1e4 + 1;
        (token0In ? token0 : token1).mint(address(this), amountIn);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !token0In, to: address(this), callBackData: ""
            })
        ) {
            ++swaps;
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function mint(uint256 seed) external {
        uint256 b0;
        uint256 b1;
        try views.previewMintBasis() returns (uint256 basis0, uint256 basis1) {
            (b0, b1) = (basis0, basis1);
        } catch {
            return;
        }
        if (b0 == 0 || b1 == 0) return;
        uint256 a0 = b0 * bound(seed, 1, 5000) / 1e4 + 1;
        uint256 a1 = a0.fullMulDiv(b1, b0);
        if (a1 == 0) return;
        token0.mint(address(this), a0);
        token1.mint(address(this), a1);
        try pair.mint(uint128(a0), uint128(a1), address(this), "") {
            ++mints;
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function burn(uint256 seed) external {
        uint256 balance = lpOf(address(pair)).balanceOf(address(this));
        if (balance == 0) return;
        try pair.burn(bound(seed, 1, balance), address(this)) {
            ++burns;
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function borrow(bool isToken0, uint256 seed) external {
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        if (priceSell == 0) return;
        int24 tick;
        try views.calcTickAtPrice(
            isToken0 ? WAD * WAD / priceSell : priceBuy,
            isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1(),
            views.previewYieldAccumulator(isToken0),
            true
        ) returns (
            int24 t
        ) {
            tick = t;
        } catch {
            return;
        }
        int256 wide = int256(tick) + views.getTickBuffer() + int256(bound(seed, 1, 120));
        if (wide >= TickMath._maxTick(grid) - 1) return;
        int24 liquidationTick = int24(wide);
        uint256 amount;
        try views.getAvailableBorrow(liquidationTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            amount = FixedPointMathLib.min(onTick, inRange) * bound(seed >> 8, 1, 10_000) / 1e4;
        } catch {
            return;
        }
        (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
        if (amount < (isToken0 ? min0 : min1)) return;
        (isToken0 ? token1 : token0).mint(address(this), type(uint128).max);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: address(this),
                to: address(this),
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            loanLists.add(address(this), id);
            ++loans;
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function repay(uint256 seed) external {
        uint256 count = loanLists.count(address(this));
        if (count == 0) return;
        LoanId id = loanLists.at(address(this), bound(seed, 0, count - 1));
        LoanInfo memory loan = views.getLoan(id);
        if (loan.amount == 0 || !views.getIsLoanActive(id)) return;
        uint256 multiplierNow = loan.isToken0
            ? views.previewInterestMultiplier0(vm.getBlockTimestamp())
            : views.previewInterestMultiplier1(vm.getBlockTimestamp());
        (loan.isToken0 ? token0 : token1)
        .mint(address(this), Repay._calcAmountToRepay(loan.scaledDebt, multiplierNow) + 2);
        RepayParams memory lbRepay2 = RepayParams({
            loanId: id,
            amount: loan.amount,
            to: address(0),
            deadline: uint40(vm.getBlockTimestamp()),
            requireCash: false,
            callbackData: ""
        });
        try pair.repay(lbRepay2, LoanBook.batchOf(address(pair), lbRepay2.loanId)) returns (
            bool, uint256, bytes memory lbBatch2
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
            loanLists.sync(views, address(this), id);
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function warp(uint256 seed) external {
        vm.warp(vm.getBlockTimestamp() + bound(seed, 1, 7 days));
        views.updateState();
    }

    function placeOrder(bool inputIsToken0, bool isLent, uint256 seed) external {
        uint256 spot;
        try pair.spotWad() returns (uint256 s) {
            spot = s;
        } catch {
            return;
        }
        if (spot < TickMath._minPrice(grid) * 2 || spot > TickMath.MAX_PRICE / 2) return;
        int24 spotTick = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, grid);
        int256 wide = inputIsToken0
            ? int256(spotTick) - int256(bound(seed, 1, 40))
            : int256(spotTick) + int256(bound(seed, 1, 40));
        if (wide <= TickMath._minTick(grid) || wide >= TickMath._maxTick(grid)) return;
        uint256 amount;
        {
            (uint256 r0, uint256 r1) = views.getReserves();
            (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
            amount = FixedPointMathLib.max(
                (inputIsToken0 ? r0 : r1) * bound(seed >> 8, 10, 1000) / 1e4 + 1, inputIsToken0 ? min0 : min1
            );
        }
        (inputIsToken0 ? token0 : token1).mint(address(this), amount);
        try pair.placeOrder(inputIsToken0, int24(wide), uint128(amount), isLent, address(this)) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.add(address(this), id);
            ++orders;
            ticks.push(int24(wide));
            inputs.push(inputIsToken0);
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function fill(uint256 seed) external {
        uint256 count = ticks.length;
        if (count == 0) return;
        uint256 i = seed % count;
        uint256 amountIn;
        try views.quoteFillTick(inputs[i], ticks[i], type(uint128).max / 2) returns (uint128, uint128 fullIn) {
            amountIn = uint256(fullIn) * bound(seed >> 8, 100, 10_000) / 1e4 + 1;
        } catch {
            return;
        }
        (inputs[i] ? token1 : token0).mint(address(this), amountIn);
        try pair.fillTick(
            FillTickParams({
                isToken0Out: inputs[i], tick: ticks[i], amountIn: uint128(amountIn), amountOut: 0, to: address(this)
            })
        ) {
            ++fills;
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function cancel(uint256 seed) external {
        uint256 count = orderLists.count(address(this));
        if (count == 0) return;
        uint256 orderId = orderLists.at(address(this), bound(seed, 0, count - 1));
        try pair.cancelOrder(orderId, 0, false, address(this), OrderBook.batchOf(address(pair), orderId)) returns (
            uint256, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            orderLists.sync(views, address(this), orderId);
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function liquidate(uint256 seed) external {
        views.liquidate(bound(seed, 1, 25));
    }

    function lend(bool isToken0, uint256 seed) external {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 amount = (isToken0 ? r0 : r1) * bound(seed, 10, 3000) / 1e4 + 1;
        (isToken0 ? token0 : token1).mint(address(this), amount);
        try pair.lendAssets(isToken0, uint128(amount), address(this)) { }
        catch (bytes memory err) {
            _accept(err);
        }
    }

    function unlend(bool isToken0, uint256 seed) external {
        (, uint128 held,) = views.getSupplyPosition(address(this), isToken0);
        if (held == 0) return;
        try pair.unlendShares(isToken0, uint128(bound(seed, 1, held)), address(this)) { }
        catch (bytes memory err) {
            _accept(err);
        }
    }

    function _accept(bytes memory err) internal pure {
        if (err.length >= 4 && bytes4(err) == bytes4(0x4e487b71)) {
            assembly ("memory-safe") {
                revert(add(err, 0x20), mload(err))
            }
        }
    }
}

abstract contract UniPoolPairLockInvariantBase is UniPoolPairLockFixture {
    UniPoolPairLockHandler internal handler;
    uint256 internal genesisLock;

    function _genesis() internal view virtual returns (uint8 d0_, uint8 d1_, uint256 raw0_, uint256 raw1_);

    function setUp() public virtual override {
        super.setUp();
        (uint8 d0, uint8 d1, uint256 raw0, uint256 raw1) = _genesis();
        uint256 lpMinted = _deployPair(d0, d1, raw0, raw1);
        _assertGenesisLock(raw0, raw1, lpMinted);
        genesisLock = _lock();
        handler = new UniPoolPairLockHandler(pair, token0, token1);
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(address(handler), lpMinted / 2);
        borrower = address(handler);
        _trackHolder(address(handler));
        targetContract(address(handler));
    }

    function test_lockCampaign_handlerDrivesEveryActionAndTheRitualReenters() public virtual {
        _driveTheCampaign();
        assertGt(handler.loans(), 0, "loans ran");
        _assertTheCampaignRanAndTheRitualReenters();
    }

    function invariant_lockedLiquidityImmutable() public view {
        assertEq(_lock(), genesisLock, "the stored lock never moves");
    }

    function invariant_lockNeverBurned() public view {
        assertGe(_lpBalance(address(0xdead)), genesisLock, "the dead address keeps the lock");
        assertGe(_supply(), genesisLock, "the supply never drops below the lock");
    }

    function invariant_poolNeverShort() public view {
        _assertNotShort();
    }

    function invariant_lpBalancesSumToTheSupply() public view {
        _assertBalancesSumToTheSupply();
        _assertNotShort();
    }

    function afterInvariant() public {
        uint256 snapshot = vm.snapshotState();
        _closeAndReenter();
        _assertBalancesSumToTheSupply();
        vm.revertToStateAndDelete(snapshot);
    }

    function _driveTheCampaign() internal {
        handler.swap(true, 500);
        handler.swap(false, 500);
        handler.mint(1000);
        handler.lend(true, 2000);
        handler.lend(false, 2000);
        handler.borrow(true, 30);
        handler.borrow(false, 30);
        handler.placeOrder(true, false, 5);
        handler.placeOrder(false, true, 5);
        handler.fill(0);
        handler.warp(3 days);
        handler.repay(0);
        handler.liquidate(5);
        handler.cancel(0);
        handler.burn(1e30);
        handler.unlend(true, 1e30);
    }

    function _assertTheCampaignRanAndTheRitualReenters() internal {
        assertGt(handler.swaps(), 0, "swaps ran");
        assertGt(handler.mints(), 0, "mints ran");
        assertGt(handler.orders(), 0, "orders ran");
        assertGt(handler.fills(), 0, "fills ran");
        assertGt(handler.burns(), 0, "burns ran");
        _assertBalancesSumToTheSupply();
        Exit memory e = this.ritual();
        _assertBalancesSumToTheSupply();
        _assertLeftover(e);
        Entry memory n = _reenter(newcomer, e);
        _assertBalancesSumToTheSupply();
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
        _assertBalancesSumToTheSupply();
    }

    function _assertBalancesSumToTheSupply() internal view {
        assertEq(
            lpHeldBy(address(pair), holders) + _lpBalance(address(0xdead)),
            _supply(),
            "the LP balances sum to the pair's LP supply"
        );
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLockInvariant6x18Test is UniPoolPairLockInvariantBase {
    function _genesis() internal view virtual override returns (uint8 d0_, uint8 d1_, uint256 raw0_, uint256 raw1_) {
        (d0_, d1_, raw0_, raw1_) = (6, 18, 2_400_000e6 + 3, 1000e18 + 7);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLockInvariant8x6Test is UniPoolPairLockInvariantBase {
    function _genesis() internal pure override returns (uint8 d0_, uint8 d1_, uint256 raw0_, uint256 raw1_) {
        (d0_, d1_, raw0_, raw1_) = (8, 6, 50e8 + 11, 5_000_000e6 + 13);
    }
}

contract UniPoolPairLockInvariantCeilingCurve6x18Test is UniPoolPairLockInvariant6x18Test {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = ceilingCurvePairCreationConfig();
    }

    function test_lockCampaign_handlerDrivesEveryActionAndTheRitualReenters() public override {
        _driveTheCampaign();
        assertEq(handler.loans(), 0, "the ceiling curve lends at no tick past the 1 % tick buffer");
        _assertTheCampaignRanAndTheRitualReenters();
    }

    function test_reentryAtTheBandEdge_refusesOnlyTheSwapTheCurveRefusedBeforeTheExit() public {
        handler.swap(false, 19_049);
        for (uint256 i; i < 5; ++i) {
            handler.swap(false, 1_655_123_639_770_615_206);
        }
        Exit memory e = this.ritual();
        assertFalse(e.unpricedBeforeExit[0], "token0 in was priced before the exit");
        assertTrue(e.unpricedBeforeExit[1], "token1 in was refused before the exit, at the band's edge");
        _assertLeftover(e);
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLockInvariantCeilingCurveBasisPoint6x18Test is UniPoolPairLockInvariant6x18Test {
    function _tier() internal pure override returns (uint24 tier_) {
        tier_ = 100;
    }

    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}
