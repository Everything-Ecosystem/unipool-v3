// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FlipCell } from "../../src/UniPoolTypes.sol";
import { UniPoolPairLiquidityPositionFixture } from "./UniPoolPairLiquidityPositionFixture.t.sol";

contract UniPoolPairLiquidityTransferFuzzTest is UniPoolPairLiquidityPositionFixture {
    uint128 internal constant BID = 10_000e18 + 123_456_789_123;
    uint128 internal constant ASK = 4000e18 + 987_654_321_987;
    uint128 internal constant FILL = 3000e18 + 7_777_777;
    uint128 internal constant MAX_DEPOSIT = 50_000e18;

    address internal dana = address(0xDA4A);

    struct CellMark {
        uint256 totalShares;
        uint64 generation;
        uint256 idle0;
        uint256 idle1;
        uint256 pot0;
        uint256 pot1;
    }

    struct ClaimMark {
        uint256 fromShares;
        uint256 toShares;
        uint256[2] from;
        uint256[2] to;
        uint256[2] carol;
    }

    function setUp() public override {
        super.setUp();
        holders.push(dana);
    }

    function _claims(address who, int24 tick) internal view returns (uint256[2] memory claims_) {
        (claims_[0], claims_[1]) = _views().previewLiquidityClose(who, tick, 1e18);
    }

    function _markCell(int24 tick) internal view returns (CellMark memory m_) {
        FlipCell memory c = _cell(tick);
        m_ = CellMark({
            totalShares: c.totalShares,
            generation: c.generation,
            idle0: c.idle0,
            idle1: c.idle1,
            pot0: _dead(true, tick).potNorm,
            pot1: _dead(false, tick).potNorm
        });
    }

    function _markClaims(address to, int24 tick) internal view returns (ClaimMark memory m_) {
        m_.fromShares = _liveShares(alice, tick);
        m_.toShares = _liveShares(to, tick);
        m_.from = _claims(alice, tick);
        m_.to = _claims(to, tick);
        m_.carol = _claims(carol, tick);
    }

    function _assertCellUntouched(int24 tick, CellMark memory before) internal view {
        CellMark memory afterMove = _markCell(tick);
        assertEq(afterMove.totalShares, before.totalShares, "the cell's supply is unchanged");
        assertEq(afterMove.generation, before.generation, "the cell's generation is unchanged");
        assertEq(afterMove.idle0, before.idle0, "the cell's token0 idle is unchanged");
        assertEq(afterMove.idle1, before.idle1, "the cell's token1 idle is unchanged");
        assertEq(afterMove.pot0, before.pot0, "the cell's token0 pot is unchanged");
        assertEq(afterMove.pot1, before.pot1, "the cell's token1 pot is unchanged");
    }

    function _assertTheClaimsStayInTheCell(address to, int24 tick, ClaimMark memory before) internal view {
        uint256[2] memory fromAfter = _claims(alice, tick);
        uint256[2] memory toAfter = _claims(to, tick);
        uint256[2] memory carolAfter = _claims(carol, tick);
        uint256[2] memory legs;
        (legs[0], legs[1]) = _legs(tick);
        for (uint256 i; i < 2; ++i) {
            if (before.toShares == 0) {
                assertLe(
                    fromAfter[i] + toAfter[i],
                    before.from[i] + before.to[i],
                    "a fresh recipient and the sender claim no more after the move than the sender did"
                );
            }
            assertLe(
                fromAfter[i] + toAfter[i] + (to == carol ? 0 : carolAfter[i]),
                legs[i],
                "the positions never claim more than the cell holds"
            );
        }
        if (to != carol) {
            uint256[2] memory carolAfter = _claims(carol, tick);
            assertEq(carolAfter[0], before.carol[0], "a third position's token0 claim is untouched");
            assertEq(carolAfter[1], before.carol[1], "a third position's token1 claim is untouched");
        }
    }

    function _closeEveryone(int24 tick) internal {
        address[3] memory who = [alice, carol, dana];
        for (uint256 i; i < who.length; ++i) {
            if (_liveShares(who[i], tick) != 0) _close(who[i], tick, 1e18);
        }
        (uint256 x0, uint256 x1) = _legs(tick);
        assertEq(x0 + x1, 0, "the last redeemer empties the cell");
    }

    function _moveAndCheck(int24 tick, uint128 moved, address to) internal {
        CellMark memory cellBefore = _markCell(tick);
        ClaimMark memory claimsBefore = _markClaims(to, tick);

        vm.prank(alice);
        pair.transferLiquidity(tick, moved, to, "");
        _ok("transfer");

        _assertCellUntouched(tick, cellBefore);
        assertEq(_liveShares(alice, tick), claimsBefore.fromShares - moved, "the sender keeps the rest");
        assertEq(_liveShares(to, tick), claimsBefore.toShares + moved, "the recipient gains the moved shares");
        _assertTheClaimsStayInTheCell(to, tick, claimsBefore);
        _closeEveryone(tick);
    }

    /// forge-config: default.fuzz.runs = 48
    /// forge-config: ci.fuzz.runs = 48
    function testFuzz_transferLiquidity_movesSharesOnly_andNoClaimOutgrowsTheCell(
        uint256 bidSeed,
        uint256 askSeed,
        uint256 fillSeed,
        uint256 movedSeed,
        bool toAHolder
    ) public {
        int24 tick = _spotTick();
        (uint128 min0,) = _views().getMinTokenAmounts();
        uint128 bid = uint128(bound(bidSeed, min0, MAX_DEPOSIT));
        uint128 ask = uint128(bound(askSeed, min0, MAX_DEPOSIT));
        _deposit(alice, tick, bid, 0);
        _deposit(carol, tick, ask, 0);
        if (fillSeed % 2 == 1) _fill(true, tick, _upToAFullFlip(tick, fillSeed >> 1, uint256(bid) + ask));
        uint128 moved = uint128(bound(movedSeed, 1, _liveShares(alice, tick)));

        _moveAndCheck(tick, moved, toAHolder ? carol : dana);
    }

    function _upToAFullFlip(int24 tick, uint256 seed, uint256 resting) internal view returns (uint128 amountIn_) {
        (, uint128 min1) = _views().getMinTokenAmounts();
        uint128 offer = uint128(4 * resting);
        (, uint128 fullFlip) = _views().quoteFillTick(true, tick, offer);
        assertLt(fullFlip, offer, "premise: the offer outlasts the wall, so the quote is a full flip");
        amountIn_ = uint128(bound(seed, min1 < fullFlip ? min1 : fullFlip, fullFlip));
    }

    function test_transferLiquidity_oneShareOfATwoSidedCell_movesSharesOnlyAndGainsNothing() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, BID, 0);
        _deposit(carol, tick, ASK, 0);
        _fill(true, tick, FILL);

        _moveAndCheck(tick, 1, dana);
    }

    function test_transferLiquidity_allButOneShareToAHolderOfTheSameCell_keepsBothClaims() public {
        int24 tick = _spotTick();
        _deposit(alice, tick, BID, 0);
        _deposit(carol, tick, ASK, 0);
        _fill(true, tick, FILL);

        _moveAndCheck(tick, uint128(_liveShares(alice, tick) - 1), carol);
    }
}
