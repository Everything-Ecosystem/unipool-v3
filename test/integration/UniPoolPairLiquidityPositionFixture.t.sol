// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, FillTickParams, FlipCell, LiquidityPosition, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairLiquidityPositionFixture is UniPoolPairFillFixture, BackingSurplusOracle {
    address internal alice = address(0xA1);
    address internal bob = address(0xB2);
    address internal carol = address(0xC3);

    address[] internal holders;
    int24[] internal cellTicks;

    function setUp() public virtual override {
        super.setUp();
        factory.setMakerFees(100_000, 900_000, _pairs());
        holders.push(alice);
        holders.push(bob);
        holders.push(carol);
        holders.push(maker);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _pairs() internal view returns (IUniPoolPair[] memory list) {
        list = new IUniPoolPair[](1);
        list[0] = IUniPoolPair(address(pair));
    }

    function _views() internal view returns (IUniPoolPair v) {
        v = IUniPoolPair(address(pair));
    }

    function _track(int24 tick) internal {
        for (uint256 i; i < cellTicks.length; i++) {
            if (cellTicks[i] == tick) return;
        }
        cellTicks.push(tick);
    }

    function _deposit(address who, int24 tick, uint128 a0, uint128 a1)
        internal
        returns (uint128 shares, uint128 used0, uint128 used1)
    {
        _track(tick);
        token0.mint(who, a0);
        token1.mint(who, a1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        (shares, used0, used1) = pair.placeLiquidity(tick, a0, a1, 0, address(0));
        vm.stopPrank();
        _ok("deposit");
    }

    function _close(address who, int24 tick, uint256 fractionWad) internal returns (uint256 paid0, uint256 paid1) {
        vm.prank(who);
        (paid0, paid1) = pair.closeLiquidity(tick, fractionWad, address(0));
        _ok("close");
    }

    function _fill(bool isToken0Out, int24 tick, uint128 amountIn) internal returns (uint128 out) {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        (out,) = pair.fillTick(
            FillTickParams({ isToken0Out: isToken0Out, tick: tick, amountIn: amountIn, amountOut: 0, to: taker })
        );
        vm.stopPrank();
        _ok("fill");
    }

    function _swapDir(bool isToken0Out, uint128 amountIn) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(taker, amountIn);
        vm.startPrank(taker);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        );
        vm.stopPrank();
        _ok("swap");
    }

    function _setFeesZero() internal {
        vm.prank(address(factory));
        _views().setFees(0, 0, 0, 0);
        factory.setDynamicFee(0, 1e16, _pairs());
    }

    function _cell(int24 tick) internal view returns (FlipCell memory c) {
        c = _views().getFlipCell(tick);
    }

    function _position(address who, int24 tick) internal view returns (LiquidityPosition memory p) {
        p = _views().getLiquidityPosition(who, tick);
    }

    function _liveShares(address who, int24 tick) internal view returns (uint256 shares) {
        LiquidityPosition memory p = _position(who, tick);
        if (p.generation == _cell(tick).generation) shares = p.shares;
    }

    function _dead(bool isToken0, int24 tick) internal view returns (ExecBucket memory b) {
        b = _views().getExecBucketDead(tick, isToken0);
    }

    function _legs(int24 tick) internal view returns (uint256 x0, uint256 x1) {
        FlipCell memory c = _cell(tick);
        ExecBucket memory b0 = _dead(true, tick);
        ExecBucket memory b1 = _dead(false, tick);
        x0 = ExecMath._bucketResting(b0.potNorm, b0.remainingFactor) + c.idle0;
        x1 = ExecMath._bucketResting(b1.potNorm, b1.remainingFactor) + c.idle1;
    }

    function _ok(string memory where) internal {
        _check(where);
        for (uint256 t; t < cellTicks.length; t++) {
            uint256 sum;
            for (uint256 h; h < holders.length; h++) {
                sum += _liveShares(holders[h], cellTicks[t]);
            }
            assertEq(sum, _cell(cellTicks[t]).totalShares, string.concat("sum of positions != supply @", where));
            if (sum == 0) {
                (uint256 x0, uint256 x1) = _legs(cellTicks[t]);
                assertEq(x0 + x1, 0, string.concat("a cell without shares holds value @", where));
            }
            assertLe(
                _dead(true, cellTicks[t]).potNorm, _dead(true, cellTicks[t]).orderFixedNorm, "pot0 within its bucket"
            );
            assertLe(
                _dead(false, cellTicks[t]).potNorm, _dead(false, cellTicks[t]).orderFixedNorm, "pot1 within its bucket"
            );
        }
        (int256 ownerless0,) = _views().getRoundingSurplus(true);
        (int256 ownerless1,) = _views().getRoundingSurplus(false);
        assertGe(
            ownerless0,
            _roundedTermsFloor(true),
            string.concat("token0 claims exceed assets past the rounded terms @", where)
        );
        assertGe(
            ownerless1,
            _roundedTermsFloor(false),
            string.concat("token1 claims exceed assets past the rounded terms @", where)
        );
    }

    function _roundedTermsFloor(bool isToken0) internal view returns (int256 floor_) {
        Ledger memory side = isToken0 ? pair.ledger0() : pair.ledger1();
        floor_ = side.interestCutFraction == 0 ? int256(-2) : int256(-3);
        if (side.totalBorrowed == 0) return floor_;
        bool otherShares =
            side.totalSupplyShares > side.reserveShares || _views().getSupplyPositionShares(isToken0) != 0;
        floor_ -= otherShares ? int256(2) : int256(1);
    }
}
