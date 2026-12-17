// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, FillTickParams, Order } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { BPS, RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairExecMath as ExecMath } from "../../src/libraries/UniPoolPairExecMath.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { RoundingAttackFixture } from "./UniPoolPairRoundingAttackInvariants.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for IUniPoolPair;
using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairLentShareLedgerTest is RoundingAttackFixture {
    address[3] internal makers = [address(0xA1), address(0xB2), address(0xC3)];
    address internal supplier = address(0x5EED);
    address internal filler = address(0xF111);
    uint256[3] internal ids;
    bool[3] internal live;
    uint256 internal foreignShares;
    uint256 internal checks;

    function setUp() public {
        _deploy(false);
        token0.mint(supplier, 1000e18);
        vm.startPrank(supplier);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 1000e18, supplier);
        vm.stopPrank();
        foreignShares = _foreign();
    }

    function testFuzz_slices_keepTheNormPoolsInLockstep(
        uint96[3] memory a,
        uint16[4] memory f,
        uint256 sliceSeed,
        uint8 order
    ) public {
        checks = 1;
        _scenario(a, f, sliceSeed, order);
    }

    function testFuzz_slices_keepThePoolReadingUnderTheLedger(
        uint96[3] memory a,
        uint16[4] memory f,
        uint256 sliceSeed,
        uint8 order
    ) public {
        checks = 2;
        _scenario(a, f, sliceSeed, order);
    }

    function testFuzz_slices_keepTheMembersClaimsUnderTheLedger(
        uint96[3] memory a,
        uint16[4] memory f,
        uint256 sliceSeed,
        uint8 order
    ) public {
        checks = 4;
        _scenario(a, f, sliceSeed, order);
    }

    function testFuzz_slices_conserveTheShares(uint96[3] memory a, uint16[4] memory f, uint256 sliceSeed, uint8 order)
        public
    {
        checks = 8;
        _scenario(a, f, sliceSeed, order);
    }

    function testFuzz_slices_leaveTheWallFillable(
        uint96[3] memory a,
        uint16[4] memory f,
        uint256 sliceSeed,
        uint8 order
    ) public {
        checks = 16;
        _scenario(a, f, sliceSeed, order);
    }

    struct Tally {
        uint256 done;
        uint256 poolsApart;
        uint256 reconOverLedger;
        uint256 claimsOverLedger;
        uint256 overBurned;
        uint256 phantomLeft;
        uint256 deadWall;
        uint256 maxReconOver;
        uint256 maxClaimsOver;
        uint256 maxForeignGap;
    }

    uint256 internal mPoolsApart;
    uint256 internal mReconOver;
    uint256 internal mClaimsOver;
    uint256 internal mDeadWall;

    function _tally(uint256 salt) internal {
        Tally memory t;
        for (uint256 i; i < 250; ++i) {
            uint256 snap = vm.snapshotState();
            (bool done, uint256[5] memory m) = _measure(uint256(keccak256(abi.encode(salt, i))));
            vm.revertToState(snap);
            if (!done) continue;
            t.done++;
            if (m[0] != 0) t.poolsApart++;
            if (m[1] != 0) t.reconOverLedger++;
            if (m[2] != 0) t.claimsOverLedger++;
            if (m[3] != 0) t.deadWall++;
            if (m[1] > t.maxReconOver) t.maxReconOver = m[1];
            if (m[2] > t.maxClaimsOver) t.maxClaimsOver = m[2];
            if (m[4] < 1e30) {
                t.overBurned++;
                if (1e30 - m[4] > t.maxForeignGap) t.maxForeignGap = 1e30 - m[4];
            } else if (m[4] > 1e30) {
                t.phantomLeft++;
                if (m[4] - 1e30 > t.maxForeignGap) t.maxForeignGap = m[4] - 1e30;
            }
        }
    }

    function _measure(uint256 seed) internal returns (bool done_, uint256[5] memory m_) {
        mPoolsApart = 0;
        mReconOver = 0;
        mClaimsOver = 0;
        mDeadWall = 0;
        for (uint256 i; i < 3; ++i) {
            ids[i] = _place(makers[i], uint128(_bound(uint256(keccak256(abi.encode(seed, "a", i))), 4e18, 50_000e18)));
            live[i] = true;
            _gauge();
            _fill(uint16(_bound(uint256(keccak256(abi.encode(seed, "f", i))), 300, 6000)));
            if (_version() != 0) return (false, m_);
            _gauge();
        }
        uint256 resting = _restingOf(ids[0]);
        if (resting > 2e15) {
            vm.prank(makers[0]);
            try pair.cancelOrder(
                ids[0],
                _bound(uint256(keccak256(abi.encode(seed, "s"))), 1e15, resting / 2),
                false,
                address(0),
                OrderBook.batchOf(address(pair), ids[0])
            ) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                _gauge();
            } catch { }
        }
        uint256 first = seed % 3;
        _exit(first);
        _gauge();
        _fill(uint16(_bound(uint256(keccak256(abi.encode(seed, "f", uint256(3)))), 300, 6000)));
        if (_version() != 0) return (false, m_);
        _gauge();
        _exit((first + 1) % 3);
        _gauge();
        _exit((first + 2) % 3);
        done_ = true;
        m_[0] = mPoolsApart;
        m_[1] = mReconOver;
        m_[2] = mClaimsOver;
        m_[3] = mDeadWall;
        m_[4] = 1e30 + _foreign() - foreignShares;
    }

    function _gauge() internal {
        ExecBucket memory b = _bucket();
        if (b.orderNormShares != b.orderYieldPrincipalNorm) mPoolsApart = 1;
        uint256 recon = ExecMath._bucketResting(b.orderNormShares, b.remainingFactor);
        if (recon > b.restingShares && recon - b.restingShares > mReconOver) mReconOver = recon - b.restingShares;
        uint256 claims;
        for (uint256 i; i < 3; ++i) {
            if (live[i]) claims += _restingOf(ids[i]);
        }
        if (claims > b.restingShares && claims - b.restingShares > mClaimsOver) mClaimsOver = claims - b.restingShares;
        if (b.count != 0) {
            (uint128 minAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
            if (ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor) >= uint256(minAmount) * 4) {
                uint128 out;
                try IUniPoolPair(address(pair))
                    .quoteFillTick(true, handler.tick(), uint128(handler.wallCost() / 10)) returns (
                    uint128 quoted, uint128
                ) {
                    out = quoted;
                } catch { }
                if (out == 0) mDeadWall = 1;
            }
        }
    }

    function _scenario(uint96[3] memory a, uint16[4] memory f, uint256 sliceSeed, uint8 order) internal {
        for (uint256 i; i < 3; ++i) {
            ids[i] = _place(makers[i], uint128(bound(a[i], 4e18, 50_000e18)));
            live[i] = true;
            _check("after a join");
            _fill(uint16(bound(f[i], 300, 6000)));
            vm.assume(_version() == 0);
            _check("after a fill");
        }
        uint256 resting = _restingOf(ids[0]);
        if (resting > 2e15) {
            vm.prank(makers[0]);
            try pair.cancelOrder(
                ids[0], bound(sliceSeed, 1e15, resting / 2), false, address(0), OrderBook.batchOf(address(pair), ids[0])
            ) returns (
                uint256, bytes memory bookBatch
            ) {
                OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
                _check("after a slice");
            } catch { }
        }
        uint256 first = order % 3;
        _exit(first);
        _check("after the first whole exit");
        _fill(uint16(bound(f[3], 300, 6000)));
        vm.assume(_version() == 0);
        _check("after the fill that follows an exit");
        _exit((first + 1) % 3);
        _check("after the second whole exit");
        _exit((first + 2) % 3);
        if (checks & 8 != 0) {
            assertEq(_bucket().restingShares, 0, "the emptied bucket still holds shares");
            assertEq(_foreign(), foreignShares, "the side's other shares moved across the bucket's whole life");
        }
    }

    function _check(string memory when) internal {
        ExecBucket memory b = _bucket();
        if (checks & 1 != 0) {
            assertEq(pair.ledger0().supplyIndex, RAY, "the index moved");
            assertEq(b.orderNormShares, b.orderYieldPrincipalNorm, string.concat(when, ": norm pools apart"));
        }
        if (checks & 2 != 0) {
            assertLe(
                ExecMath._bucketResting(b.orderNormShares, b.remainingFactor),
                b.restingShares,
                string.concat(when, ": the pool reconstructs above the share ledger")
            );
        }
        if (checks & 4 != 0) {
            uint256 claims;
            for (uint256 i; i < 3; ++i) {
                if (live[i]) claims += _restingOf(ids[i]);
            }
            assertLe(claims, b.restingShares, string.concat(when, ": members claim more shares than the ledger"));
        }
        if (checks & 8 != 0) {
            assertEq(_foreign(), foreignShares, string.concat(when, ": shares outside the bucket moved"));
        }
        if (checks & 16 != 0 && b.count != 0) {
            (uint128 minAmount,) = IUniPoolPair(address(pair)).getMinTokenAmounts();
            if (ExecMath._bucketResting(b.orderYieldPrincipalNorm, b.remainingFactor) >= uint256(minAmount) * 4) {
                uint128 out;
                try IUniPoolPair(address(pair))
                    .quoteFillTick(true, handler.tick(), uint128(handler.wallCost() / 10)) returns (
                    uint128 quoted, uint128
                ) {
                    out = quoted;
                } catch { }
                assertGt(out, 0, string.concat(when, ": the lent wall is unfillable"));
            }
        }
    }

    function _foreign() internal view returns (uint256 shares_) {
        shares_ = pair.ledger0().totalSupplyShares - _bucket().restingShares;
        for (uint256 i; i < 3; ++i) {
            shares_ -= IUniPoolPair(address(pair)).getSupplyPositionSharesOf(makers[i], true);
        }
    }

    function _bucket() internal view returns (ExecBucket memory b_) {
        b_ = IUniPoolPair(address(pair)).getExecBucket(handler.tick(), true);
    }

    function _version() internal view returns (uint256 v_) {
        v_ = IUniPoolPair(address(pair)).getExecTickVersion(handler.tick(), true);
    }

    function _restingOf(uint256 id) internal view returns (uint256 resting_) {
        Order memory o = IUniPoolPair(address(pair)).getOrder(id);
        ExecBucket memory b = _bucket();
        resting_ = ExecMath._memberResting(o.inputShares, o.entryFactor, b.scale - o.entryScale, b.remainingFactor);
    }

    function _exit(uint256 i) internal {
        vm.prank(makers[i]);
        pair.cancelOrder(ids[i], 0, false, address(0));
        live[i] = false;
    }

    function _place(address who, uint128 amount) internal returns (uint256 id_) {
        token0.mint(who, amount);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(true, handler.tick(), amount, true, address(0));
        vm.stopPrank();
    }

    function _fill(uint16 bps) internal {
        uint128 amountIn = uint128(handler.wallCost() * bps / BPS);
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        try pair.fillTick(
            FillTickParams({ isToken0Out: true, tick: handler.tick(), amountIn: amountIn, amountOut: 0, to: filler })
        ) { }
            catch { }
        vm.stopPrank();
    }
}
