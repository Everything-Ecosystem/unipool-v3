// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { FillTickParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { deployLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolPairLiquidityPreviewsSettleFirstTest is UniPoolPairSupplyExitDriver {
    uint128 internal constant DEPOSIT = 10_000e18 + 123_456_789;
    uint128 internal constant CELL = 20_000e18 + 987_654_321;
    uint256 internal constant LADDER_BPS = 1000;
    uint256 internal constant DUE_AFTER = 90 days;

    struct Verdict {
        bool ok;
        bytes4 err;
        uint256 shares;
        uint256 amount0;
        uint256 amount1;
    }

    address internal dave = address(0xDA7E);

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;

    function setUp() public virtual override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(owner, address(factory), address(permit2));
    }

    function _tickAt(uint256 spot) internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(spot, TickMath.Rounding.Down, tickGrid);
    }

    function _settledSpotTick() internal returns (int24 tick_) {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        tick_ = _tickAt(pair.spotWad());
        vm.revertToStateAndDelete(snap);
    }

    function _dueLiquidations() internal returns (int24 liveTick_, int24 settledTick_) {
        _ladderBorrowT0(borrower, LADDER_BPS);
        vm.warp(vm.getBlockTimestamp() + DUE_AFTER);
        pair.updateState();
        liveTick_ = _tickAt(pair.spotWad());
        settledTick_ = _settledSpotTick();
        assertLt(settledTick_ + 1, liveTick_, "arrangement: the due liquidations move the spot down by over a tick");
    }

    function _fund(address who, uint128 amount0, uint128 amount1) internal {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _previewDeposit(int24 tick, uint128 max0, uint128 max1) internal view returns (Verdict memory v_) {
        try _v().previewLiquidityDeposit(tick, max0, max1) returns (uint256 shares, uint256 amount0, uint256 amount1) {
            (v_.ok, v_.shares, v_.amount0, v_.amount1) = (true, shares, amount0, amount1);
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
    }

    function _deposit(address who, int24 tick, uint128 max0, uint128 max1) internal returns (Verdict memory v_) {
        _fund(who, max0, max1);
        vm.prank(who);
        try pair.placeLiquidity(tick, max0, max1, 0, address(0)) returns (
            uint128 shares, uint128 used0, uint128 used1
        ) {
            (v_.ok, v_.shares, v_.amount0, v_.amount1) = (true, shares, used0, used1);
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
    }

    function _assertDepositAsTheDoor(int24 tick, uint128 max0, uint128 max1, string memory what)
        internal
        returns (Verdict memory preview_)
    {
        preview_ = _previewDeposit(tick, max0, max1);
        uint256 snap = vm.snapshotState();
        Verdict memory door = _deposit(maker, tick, max0, max1);
        if (door.ok) _check(what);
        vm.revertToStateAndDelete(snap);
        assertEq(preview_.ok, door.ok, string.concat(what, ": the preview admits exactly what the deposit admits"));
        assertEq(preview_.err, door.err, string.concat(what, ": the preview refuses with the deposit's error"));
        assertEq(preview_.shares, door.shares, string.concat(what, ": the preview mints the deposit's shares"));
        assertEq(preview_.amount0, door.amount0, string.concat(what, ": the preview pulls the deposit's token0"));
        assertEq(preview_.amount1, door.amount1, string.concat(what, ": the preview pulls the deposit's token1"));
    }

    function _fillCell(bool isToken0Out, int24 tick, uint128 amountIn) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
    }

    function _twoSidedCell(address who, int24 tick) internal {
        assertTrue(_deposit(who, tick, CELL, 0).ok, "arrangement: the cell takes its token0");
        _fillCell(true, tick, CELL / 3);
        (uint256 leg0, uint256 leg1) = _v().previewLiquidityClose(who, tick, WAD);
        assertGt(leg0, 0, "arrangement: the cell keeps a token0 leg");
        assertGt(leg1, 0, "arrangement: the cell holds a token1 leg");
    }

    function _managerPosition(address who, int24 tick, uint128 amount0, uint128 amount1)
        internal
        returns (uint256 tokenId_)
    {
        token0.mint(who, amount0);
        token1.mint(who, amount1);
        vm.startPrank(who);
        token0.approve(address(permit2), type(uint256).max);
        token1.approve(address(permit2), type(uint256).max);
        permit2.approve(address(token0), address(manager), type(uint160).max, type(uint48).max);
        permit2.approve(address(token1), address(manager), type(uint160).max, type(uint48).max);
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits[0] = IUniPoolLiquidityPositionManager.LegDeposit({
            tick: tick, amount0Max: amount0, amount1Max: amount1, minShares: 0
        });
        (tokenId_,,) = manager.mint(address(pair), deposits, who, vm.getBlockTimestamp());
        vm.stopPrank();
    }

    function _legCloses(int24 tick, uint256 fractionWad)
        internal
        pure
        returns (IUniPoolLiquidityPositionManager.LegClose[] memory closes_)
    {
        closes_ = new IUniPoolLiquidityPositionManager.LegClose[](1);
        closes_[0] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: fractionWad });
    }

    function _pairClose(address who, int24 tick, uint256 fractionWad) internal returns (Verdict memory v_) {
        uint256 b0 = token0.balanceOf(who);
        uint256 b1 = token1.balanceOf(who);
        vm.prank(who);
        try pair.closeLiquidity(tick, fractionWad, address(0)) returns (uint256, uint256) {
            v_.ok = true;
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
        (v_.amount0, v_.amount1) = (token0.balanceOf(who) - b0, token1.balanceOf(who) - b1);
    }

    function _managerClose(uint256 tokenId, int24 tick, uint256 fractionWad) internal returns (Verdict memory v_) {
        uint256 b0 = token0.balanceOf(dave);
        uint256 b1 = token1.balanceOf(dave);
        vm.prank(dave);
        try manager.close(tokenId, _legCloses(tick, fractionWad), dave, vm.getBlockTimestamp()) returns (
            uint256, uint256
        ) {
            v_.ok = true;
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
        (v_.amount0, v_.amount1) = (token0.balanceOf(dave) - b0, token1.balanceOf(dave) - b1);
    }

    function _previewClose(address who, int24 tick, uint256 fractionWad) internal view returns (Verdict memory v_) {
        try _v().previewLiquidityClose(who, tick, fractionWad) returns (uint256 amount0, uint256 amount1) {
            (v_.ok, v_.amount0, v_.amount1) = (true, amount0, amount1);
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
    }

    function _previewManagerClose(uint256 tokenId, int24 tick, uint256 fractionWad)
        internal
        view
        returns (Verdict memory v_)
    {
        try manager.previewClose(tokenId, _legCloses(tick, fractionWad)) returns (uint256 amount0, uint256 amount1) {
            (v_.ok, v_.amount0, v_.amount1) = (true, amount0, amount1);
        } catch (bytes memory reason) {
            v_.err = bytes4(reason);
        }
    }

    function _assertCloseVerdict(Verdict memory preview, Verdict memory door, string memory what) internal pure {
        assertEq(preview.ok, door.ok, string.concat(what, ": the preview pays exactly where the close pays"));
        assertEq(preview.err, door.err, string.concat(what, ": the preview refuses with the close's error"));
        if (!door.ok) return;
        assertEq(preview.amount0, door.amount0, string.concat(what, ": the close pays the previewed token0"));
        assertEq(preview.amount1, door.amount1, string.concat(what, ": the close pays the previewed token1"));
    }

    function _assertPairCloseAsTheDoor(address who, int24 tick, uint256 fractionWad, string memory what, bool solvent)
        internal
        returns (Verdict memory preview_)
    {
        preview_ = _previewClose(who, tick, fractionWad);
        uint256 snap = vm.snapshotState();
        Verdict memory door = _pairClose(who, tick, fractionWad);
        if (door.ok && solvent) _check(what);
        if (door.ok && !solvent) _checkIdentity(what);
        vm.revertToStateAndDelete(snap);
        _assertCloseVerdict(preview_, door, what);
    }

    function _assertManagerCloseAsTheDoor(
        uint256 tokenId,
        int24 tick,
        uint256 fractionWad,
        string memory what,
        bool solvent
    ) internal returns (Verdict memory preview_) {
        preview_ = _previewManagerClose(tokenId, tick, fractionWad);
        uint256 snap = vm.snapshotState();
        Verdict memory door = _managerClose(tokenId, tick, fractionWad);
        if (door.ok && solvent) _check(what);
        if (door.ok && !solvent) _checkIdentity(what);
        vm.revertToStateAndDelete(snap);
        _assertCloseVerdict(preview_, door, what);
    }

    function _shortPairBy(bool isToken0, uint256 deficit) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        deal(address(token), address(pair), token.balanceOf(address(pair)) - deficit);
    }

    function _orderBase(bool isToken0) internal view returns (uint256 base_) {
        (base_,) = _v().getEscrowPayoutBase(isToken0);
    }

    function test_previewLiquidityDeposit_dueLiquidationsMoveTheSpotDown_refusesTheToken0DepositTheDepositRefuses()
        public
    {
        _seasonAndLend(400_000e18);
        (, int24 settledTick) = _dueLiquidations();
        Verdict memory p = _assertDepositAsTheDoor(settledTick + 1, DEPOSIT, 0, "token0 a tick above the settled spot");
        assertFalse(p.ok, "the preview refuses the deposit");
        assertEq(p.err, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector, "as the deposit, past the settled spot");
    }

    function test_previewLiquidityDeposit_dueLiquidationsMoveTheSpotDown_admitsTheToken1DepositTheDepositAdmits()
        public
    {
        _seasonAndLend(400_000e18);
        (int24 liveTick,) = _dueLiquidations();
        Verdict memory p = _assertDepositAsTheDoor(liveTick - 1, 0, DEPOSIT, "token1 a tick under the live spot");
        assertTrue(p.ok, "the preview admits the deposit");
        assertEq(p.amount1, DEPOSIT, "the whole token1, as the deposit pulls it");
    }

    function test_previewLiquidityDeposit_dueLiquidations_everyTickBetweenTheTwoSpots_bothTokens() public {
        _seasonAndLend(400_000e18);
        (int24 liveTick, int24 settledTick) = _dueLiquidations();
        uint256[4] memory seen;
        for (int24 tick = settledTick - 2; tick <= liveTick + 2; ++tick) {
            string memory at = vm.toString(int256(tick));
            if (_assertDepositAsTheDoor(tick, DEPOSIT, 0, string.concat("token0 at ", at)).ok) ++seen[0];
            else ++seen[1];
            if (_assertDepositAsTheDoor(tick, 0, DEPOSIT, string.concat("token1 at ", at)).ok) ++seen[2];
            else ++seen[3];
        }
        assertGt(seen[0], 0, "some token0 deposits land");
        assertGt(seen[1], 0, "some token0 deposits are refused");
        assertGt(seen[2], 0, "some token1 deposits land");
        assertGt(seen[3], 0, "some token1 deposits are refused");
    }

    function test_previewLiquidityDeposit_dueLiquidations_joinOfACellAtTheLiveSpot_refusedAsTheDepositRefusesIt()
        public
    {
        _seasonAndLend(400_000e18);
        int24 cellTick = _tickAt(pair.spotWad());
        _twoSidedCell(lp, cellTick);
        (int24 liveTick,) = _dueLiquidations();
        assertEq(liveTick, cellTick, "arrangement: the live spot sits in the cell's tick");
        Verdict memory p = _assertDepositAsTheDoor(cellTick, DEPOSIT, DEPOSIT, "a join of the cell at the live spot");
        assertFalse(p.ok, "the preview refuses the join");
        assertEq(p.err, IUniPoolPairCore.UniPoolPairOrderWouldCross.selector, "the cell is a tick deep past the spot");
    }

    function test_previewLiquidityDeposit_dueLiquidations_joinOfACellAtTheSettledSpot_admittedAsTheDepositAdmitsIt()
        public
    {
        _seasonAndLend(400_000e18);
        uint256 root = vm.snapshotState();
        (, int24 settledTick) = _dueLiquidations();
        vm.revertToState(root);
        _twoSidedCell(lp, settledTick);
        (, int24 settledAgain) = _dueLiquidations();
        assertEq(settledAgain, settledTick, "arrangement: the settled spot sits in the cell's tick");
        Verdict memory p =
            _assertDepositAsTheDoor(settledTick, DEPOSIT, DEPOSIT, "a join of the cell at the settled spot");
        assertTrue(p.ok, "the preview admits the join");
        assertGt(p.amount0, 0, "the join takes token0");
        assertGt(p.amount1, 0, "the join takes token1");
    }

    function test_previewLiquidityClose_dueLiquidations_paysWhatTheClosePays_throughThePairAndTheManager() public {
        _seasonAndLend(400_000e18);
        int24 tick = _tickAt(pair.spotWad());
        _twoSidedCell(lp, tick);
        uint256 tokenId = _managerPosition(dave, tick, CELL / 2, CELL / 2);
        _dueLiquidations();
        uint256[3] memory fractions = [uint256(1e18), 0.5e18, 0.37e18 + 12_345];
        for (uint256 i; i < fractions.length; ++i) {
            string memory share = string.concat(" closes ", vm.toString(fractions[i]));
            Verdict memory p = _assertPairCloseAsTheDoor(lp, tick, fractions[i], string.concat("the pair", share), true);
            assertTrue(p.ok && p.amount0 != 0 && p.amount1 != 0, "the pair's preview pays both legs");
            p = _assertManagerCloseAsTheDoor(tokenId, tick, fractions[i], string.concat("the manager", share), true);
            assertTrue(p.ok && p.amount0 != 0 && p.amount1 != 0, "the manager's preview pays both legs");
        }
    }

    function _underBackedBoundary(bool isToken0, bool past, bool viaManager) internal {
        _seasonAndLend(400_000e18);
        int24 spotTick = _tickAt(pair.spotWad());
        int24 tick = isToken0 ? spotTick - 1 : spotTick + 2;
        assertTrue(_deposit(lp, tick, isToken0 ? CELL : 0, isToken0 ? 0 : CELL).ok, "arrangement: the cell");
        uint256 tokenId = _managerPosition(dave, tick, isToken0 ? CELL / 2 : 0, isToken0 ? 0 : CELL / 2);
        Verdict memory whole = viaManager ? _previewManagerClose(tokenId, tick, WAD) : _previewClose(lp, tick, WAD);
        uint256 leg = isToken0 ? whole.amount0 : whole.amount1;
        _dueLiquidations();
        uint256 base = _orderBase(isToken0);
        assertGt(base, leg, "arrangement: the settled base covers the leg before the deficit");
        _shortPairBy(isToken0, base - leg + (past ? 1 : 0));
        assertEq(_orderBase(isToken0), past ? leg - 1 : leg, "arrangement: the deficit lands on the settled base");
        string memory what = string.concat(
            isToken0 ? "token0" : "token1",
            viaManager ? ", the manager" : ", the pair",
            past ? ", one wei short" : ", exactly covered"
        );
        Verdict memory p = viaManager
            ? _assertManagerCloseAsTheDoor(tokenId, tick, WAD, what, false)
            : _assertPairCloseAsTheDoor(lp, tick, WAD, what, false);
        assertEq(p.ok, !past, string.concat(what, ": the preview pays exactly while the settled base covers the leg"));
        if (past) {
            assertEq(
                p.err,
                IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector,
                string.concat(what, ": else it refuses as the close")
            );
        } else {
            assertEq(isToken0 ? p.amount0 : p.amount1, leg, string.concat(what, ": the whole leg"));
        }
    }

    function test_previewLiquidityClose_underBacked_token0_exactlyCovered_paysAsTheClose() public {
        _underBackedBoundary(true, false, false);
    }

    function test_previewLiquidityClose_underBacked_token0_oneWeiShort_refusesAsTheClose() public {
        _underBackedBoundary(true, true, false);
    }

    function test_previewLiquidityClose_underBacked_token1_exactlyCovered_paysAsTheClose() public {
        _underBackedBoundary(false, false, false);
    }

    function test_previewLiquidityClose_underBacked_token1_oneWeiShort_refusesAsTheClose() public {
        _underBackedBoundary(false, true, false);
    }

    function test_positionManagerPreviewClose_underBacked_token0_exactlyCovered_paysAsTheClose() public {
        _underBackedBoundary(true, false, true);
    }

    function test_positionManagerPreviewClose_underBacked_token0_oneWeiShort_refusesAsTheClose() public {
        _underBackedBoundary(true, true, true);
    }

    function test_positionManagerPreviewClose_underBacked_token1_exactlyCovered_paysAsTheClose() public {
        _underBackedBoundary(false, false, true);
    }

    function test_positionManagerPreviewClose_underBacked_token1_oneWeiShort_refusesAsTheClose() public {
        _underBackedBoundary(false, true, true);
    }

    function test_previewLiquidityClose_underBacked_theLiveBaseIsShort_theSettledBaseCovers_paysAsTheClose() public {
        _seasonAndLend(400_000e18);
        int24 tick = _tickAt(pair.spotWad()) - 1;
        assertTrue(_deposit(lp, tick, CELL, 0).ok, "arrangement: the cell");
        uint256 leg = _previewClose(lp, tick, WAD).amount0;
        _dueLiquidations();
        uint256 live = pair.flipOrderEscrowBase(true);
        uint256 settled = _orderBase(true);
        assertGt(settled, live, "arrangement: the due liquidations raise the order base");
        _shortPairBy(true, live - leg + 1);
        assertLt(pair.flipOrderEscrowBase(true), leg, "arrangement: the live base no longer covers the leg");
        assertGe(_orderBase(true), leg, "arrangement: the settled base still does");
        Verdict memory p = _assertPairCloseAsTheDoor(lp, tick, WAD, "the live base short, the settled one not", false);
        assertTrue(p.ok, "the preview pays, as the close does once its preamble has settled");
        assertEq(p.amount0, leg, "the whole leg");
    }
}
