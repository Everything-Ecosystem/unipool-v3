// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { IUniPoolModule } from "../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { MockAggregator, MockPermit2 } from "./UniPoolRouter/utils/Mocks.sol";

contract UniPoolPairLockScenarioTwinsTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant RAW0 = 2_400_000e6 + 3;
    uint256 internal constant RAW1 = 1000e18 + 7;

    function setUp() public override {
        super.setUp();
        uint256 lpMinted = _deployPair(6, 18, RAW0, RAW1);
        _assertGenesisLock(RAW0, RAW1, lpMinted);
    }

    function _reenterAndRecover(Exit memory e) internal returns (Entry memory n_) {
        _assertLeftover(e);
        assertEq(uint256(e.status), uint256(OUT_OF_BOUNDS), "the lock slice of this cell is below the scale floor");
        n_ = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n_);
        assertFalse(_assertTradesAndBandRecover(e), "no virtual-price deficit on this cell");
    }

    function test_burn_lastLpExitsUnderARestingLentOrder_theMakerStaysWholeAcrossTheExitAndTheReentry() public {
        (bool placed, int24 tick) = _placeOrder(true, true, 500);
        assertTrue(placed, "a lent token0 order rests below the spot");
        assertTrue(_fillPart(true, tick, 3000), "a partial fill of the lent order");
        uint256 control = vm.snapshotState();
        (uint256 c0, uint256 c1) = _makerExit();
        vm.revertToStateAndDelete(control);
        assertGt(c0 + c1, 0, "the maker's control exit pays");

        Exit memory e = _exitEveryone();
        uint256 beforeEntry = vm.snapshotState();
        (uint256 a0, uint256 a1) = _makerExit();
        assertGe(a0 + 1, c0, "the maker's token0 is whole after the last LP left");
        assertGe(a1 + 1, c1, "the maker's token1 is whole after the last LP left");
        vm.revertToStateAndDelete(beforeEntry);

        _reenterAndRecover(e);
        (uint256 b0, uint256 b1) = _makerExit();
        assertGe(b0 + 1, c0, "the maker's token0 is whole after the re-entry");
        assertGe(b1 + 1, c1, "the maker's token1 is whole after the re-entry");
    }

    function test_fillTick_wallHarvestedAfterTheLastLpExit_keepsItsFeeOffTheCurveAndTheReentryBooksTheWedge() public {
        (bool placed, int24 tick) = _placeOrder(false, false, 500);
        assertTrue(placed, "a token1 wall rests above the spot");
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        assertEq(uint256(e.status), uint256(OUT_OF_BOUNDS), "the lock slice of this cell is below the scale floor");

        (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 10_000);
        assertTrue(harvested, string.concat("an unpriced leftover harvests off-curve: ", vm.toString(selector)));
        _assertNotShort();
        (uint256 left0, uint256 left1) = views.getReserves();
        assertEq(left0, e.left0, "the harvest's LP fee stays off the token0 curve");
        assertEq(left1, e.left1, "the harvest's LP fee stays off the token1 curve");

        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        (e.basis0, e.basis1) = (e.leftBasis0, e.leftBasis1);
        (e.reserve0, e.reserve1) = (left0, left1);
        int256 fronted0 = views.getFrontedYield(true);
        int256 fronted1 = views.getFrontedYield(false);
        Entry memory n = _reenter(newcomer, e);
        assertEq(
            fronted0 - views.getFrontedYield(true),
            int256(n.deposit0) - int256(n.reserve0 - left0),
            "token0 deposit beyond the curve credit is booked as wedge cash"
        );
        assertEq(
            fronted1 - views.getFrontedYield(false),
            int256(n.deposit1) - int256(n.reserve1 - left1),
            "token1 deposit beyond the curve credit is booked as wedge cash"
        );
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }

    function test_burn_oneLpWeiParkedOnAnotherHolder_paysTheFeeAndLeavesTheLockAndTheDustInRatio() public {
        address[3] memory sinks = [address(0xdead), address(pair), address(0xD057)];
        for (uint256 j; j < 3; ++j) {
            uint256 snapshot = vm.snapshotState();
            IERC20 lpToken = lpOf(address(pair));
            vm.prank(lp);
            lpToken.transfer(sinks[j], 1);
            Exit memory e;
            e.lock = _lock();
            e.supply = _supply();
            (e.reserve0, e.reserve1) = views.getReserves();
            (e.basis0, e.basis1) = views.getMintBasis();
            (e.index0, e.index1) = (RAY, RAY);
            (uint256 paid0, uint256 paid1, bool feeExempt) = _burnAll(lp);
            assertFalse(feeExempt, "another holder voids the exemption");
            assertGt(paid0, 0, "the exit pays token0");
            assertGt(paid1, 0, "the exit pays token1");
            assertEq(_supply(), e.lock + 1, "the lock and the dust remain");
            (e.left0, e.left1) = views.getReserves();
            (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
            e.status = _status();
            assertTrue(e.status != OUT_OF_RATIO, "the dust-parked shrink lands in ratio");
            assertGe(e.left0 * e.supply, e.reserve0 * (e.lock + 1), "token0 leftover covers lock and dust");
            assertGe(e.left1 * e.supply, e.reserve1 * (e.lock + 1), "token1 leftover covers lock and dust");

            (uint256 basis0, uint256 basis1) = views.previewMintBasis();
            (uint256 deposit0, uint256 deposit1) = _entryAmounts();
            _mintAs(newcomer, deposit0, deposit1);
            assertEq(uint256(_status()), uint256(PRICED), "the re-entry prices the pair");
            assertLe(
                _ppm(e.basis0, e.basis1, basis0, basis1),
                1e6 * 2 / basis0 + 1e6 * 2 / basis1 + 1,
                "the deposit ratio is the pre-exit ratio"
            );
            _assertNotShort();
            _assertTradesAndBandRecover(e);
            vm.revertToStateAndDelete(snapshot);
        }
    }

    function test_burn_lastLpExitsMidRamp_theLockSliceStaysInRatioAndTheReentryPrices() public {
        vm.warp(vm.getBlockTimestamp() + 1 days + 1);
        (uint64 annBefore, uint64 gammaBefore,,,,) = views.getCurveParams();
        factory.rampAGamma(annBefore * 2, gammaBefore * 2, uint64(vm.getBlockTimestamp() + 2 days), _pairs());
        vm.warp(vm.getBlockTimestamp() + 1 days);
        pair.updateState();
        (uint64 annMid, uint64 gammaMid,,,,) = views.getCurveParams();
        assertGt(annMid, annBefore, "A is ramping up");
        assertLt(annMid, annBefore * 2, "A has not reached its target");
        assertGt(gammaMid, gammaBefore, "gamma is ramping up");
        assertLt(gammaMid, gammaBefore * 2, "gamma has not reached its target");

        Exit memory e = _exitEveryone();
        assertTrue(e.status != OUT_OF_RATIO, "the lock slice stays in ratio");
        (uint64 annExit,,,,,) = views.getCurveParams();
        assertLt(annExit, annBefore * 2, "the exit lands while the ramp is still in progress");
        _reenterAndRecover(e);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_burn_lastLpExitsAfterBothIndexesDoubled_theLockKeepsItsShareAndTheNewcomerRedeems() public {
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        for (uint256 side; side < 2; ++side) {
            _setInterest(side == 0, 100_000);
            _lend(side == 0, 9000);
            for (uint256 k; k < 12; ++k) {
                if ((side == 0 ? pair.ledger0().supplyIndex : pair.ledger1().supplyIndex) >= 2 * RAY) break;
                for (uint256 m = 60; m < 90; m += 2) {
                    _openLoan(side == 0, m, 50_000);
                }
                vm.warp(vm.getBlockTimestamp() + 20 days);
                _repayAll(borrower);
            }
        }
        _assertNotShort();
        assertGe(pair.ledger0().supplyIndex, 2 * RAY, "the token0 supply index doubled");
        assertGe(pair.ledger1().supplyIndex, 2 * RAY, "the token1 supply index doubled");

        Exit memory e = _exitEveryone();
        assertTrue(e.status != OUT_OF_RATIO, "the lock slice stays in ratio");
        _reenterAndRecover(e);
    }

    function test_mint_reentryAtAStalePrice_theSeededRecipeCostsAtMostItsRebalancingFees() public {
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        factory.setSwapPriceToleranceBps(1000, _pairs());
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        uint256 market = _scale() * 12 / 10;
        (uint256 unit0, uint256 unit1) = _entryAmounts();
        uint256 snapshot = vm.snapshotState();
        uint256 lossBulk = _staleBulk(unit0, unit1, market);
        vm.revertToStateAndDelete(snapshot);
        uint256 lossSeeded = _staleSeeded(unit0, unit1, market);
        assertGt(lossBulk, lossSeeded, "a bulk deposit at the stale ratio loses to the arbitrage");
        assertLe(lossSeeded, 10, "the seeded recipe costs at most the seed's rebalancing fees");
        _assertNotShort();
    }

    function test_addLiquidity_reentryThroughTheRouter_depositsTheBindingSideInFullAtThePreExitRatio() public {
        UniPoolRouter router = deployRouter(
            owner,
            address(factory),
            address(new MockPermit2()),
            address(new WETH9()),
            address(new MockAggregator()),
            address(0),
            address(0)
        );
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        assertEq(uint256(e.status), uint256(OUT_OF_BOUNDS), "the lock slice of this cell is below the scale floor");

        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (uint256 want0, uint256 want1) = _entryAmounts();
        _give(token0, newcomer, want0);
        _give(token1, newcomer, want1 + want1 / 10);
        uint256 before0 = token0.balanceOf(newcomer);
        uint256 before1 = token1.balanceOf(newcomer);
        vm.startPrank(newcomer);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: want0,
            amountBDesired: want1 + want1 / 10,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: type(uint128).max,
            vrBMaxDelta: type(uint128).max,
            to: newcomer
        });
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
        vm.prank(newcomer);
        LoanBook.routerExecute(router, abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))), inputs);

        Entry memory n;
        n.deposit0 = before0 - token0.balanceOf(newcomer);
        n.deposit1 = before1 - token1.balanceOf(newcomer);
        n.lpMinted = _lpBalance(newcomer);
        _trackHolder(newcomer);
        assertEq(n.deposit0, want0, "the router deposits the binding side in full");
        assertLe(n.deposit1, want1 + 1, "and the other side only at the basis ratio");
        assertGt(n.lpMinted, 0, "the newcomer holds LP");
        assertEq(token0.balanceOf(address(router)), 0, "the router keeps no token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps no token1");
        _checkEntry(e, n, basis0, basis1);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }

    function test_swapPlaceOrderAndBorrow_onANearEmptyLeftover_refuseTypedAndTheWallStillHarvests() public {
        (bool placed, int24 tick) = _placeOrder(false, false, 500);
        assertTrue(placed, "a token1 wall rests above the spot");
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        assertEq(uint256(e.status), uint256(OUT_OF_BOUNDS), "the lock slice of this cell is below the scale floor");

        (uint256 r0,) = views.getReserves();
        (bool swapped, bytes4 sel) = _swapOrRevertData(true, r0 / 100 + 1);
        assertFalse(swapped, "an out-of-bounds leftover does not swap");
        assertEq(sel, IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector, "typed swap refusal");

        (bool harvested, bytes4 selector) = _tryFillPart(false, tick, 5000);
        assertTrue(harvested, string.concat("an unpriced leftover harvests off-curve: ", vm.toString(selector)));

        uint256 snapshot = vm.snapshotState();
        (, uint128 min1) = views.getMinTokenAmounts();
        _give(token1, maker, uint256(min1) * 10);
        int24 orderTick = _spotTickOrZero() + 3;
        vm.prank(maker);
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        pair.placeOrder(false, orderTick, min1 * 10, false, maker);
        (bool priced, int24 loanTick) = _loanTick(true, 100);
        assertTrue(priced, "the stale band still names a loan tick");
        vm.expectRevert(CryptoSwapMath.CryptoSwapInvalidInput.selector);
        views.getAvailableBorrow(loanTick, true);
        vm.revertToStateAndDelete(snapshot);

        (e.left0, e.left1) = views.getReserves();
        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        (e.basis0, e.basis1) = (e.leftBasis0, e.leftBasis1);
        (e.reserve0, e.reserve1) = (e.left0, e.left1);
        _reenterAndRecover(e);
    }

    function _spotTickOrZero() internal view returns (int24 tick_) {
        try pair.spotWad() returns (uint256 spot) {
            if (spot >= OnePercentGrid.MIN_PRICE * 2 && spot <= TickMath.MAX_PRICE / 2) {
                tick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, OnePercentGrid.GRID);
            }
        } catch { }
    }
}
