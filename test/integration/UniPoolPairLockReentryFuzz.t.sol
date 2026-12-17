// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { WAD } from "../../src/libraries/UniPoolConstants.sol";
import { WipeSideHarness, deployWipeSideHarness } from "../harness/WipeSideHarness.t.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";

contract UniPoolPairLockReentryFuzzTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    bytes4 internal constant PANIC = 0x4e487b71;

    function _genesis(uint256 dSel0, uint256 dSel1, uint256 priceSeed, uint256 sizeSeed) internal {
        (uint8 d0, uint8 d1) = (uint8(bound(dSel0, 6, 18)), uint8(bound(dSel1, 6, 18)));
        (uint256 raw0, uint256 raw1) = _feasibleGenesis(d0, d1, priceSeed, sizeSeed, priceSeed >> 128, 1e9, 1e27);
        uint256 lpMinted = _deployPair(d0, d1, raw0, raw1);
        _assertGenesisLock(raw0, raw1, lpMinted);
    }

    function _accept(bytes memory err) internal pure {
        assertTrue(err.length < 4 || bytes4(err) != PANIC, "an action panicked");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_reentry_randomHistory(uint256 seed) public {
        _genesis(seed, seed >> 8, seed >> 16, seed >> 96);
        for (uint256 i; i < 12; ++i) {
            seed = uint256(keccak256(abi.encode(seed, i)));
            _act(seed % 12, seed >> 8);
            _assertNotShort();
        }
        _closeAndReenter();
    }

    function testFuzz_reentry_drift(uint8 dSel0, uint8 dSel1, uint256 priceSeed, uint256 driftSeed) public {
        _genesis(dSel0, dSel1, priceSeed, 0);
        uint256 f = bound(driftSeed, 2, 10_000);
        bool up = _scale() < WAD;
        uint256 achieved = _drift(up, f);
        uint256 share = up ? WAD - _valueShareWad() : _valueShareWad();
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        uint256 appreciating = up ? e.leftBasis1 : e.leftBasis0;
        assertGe(
            appreciating * FixedPointMathLib.sqrt(achieved * WAD),
            K * share,
            "the appreciating side keeps at least K x (its value share) / sqrt f"
        );
        _reenterOrClassify(e);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_reentry_writeOff(uint8 dSel0, uint8 dSel1, uint256 wSeed) public {
        _genesis(dSel0, dSel1, wSeed, 0);
        uint256 loss = _writeOff(wSeed % 2 == 0, bound(wSeed >> 8, 100, 9000), bound(wSeed >> 40, 1 days, 3650 days));
        emit log_named_decimal_uint("write-off", loss, 18);
        _closeAndReenter();
    }

    function _act(uint256 action, uint256 seed) internal {
        (uint256 r0, uint256 r1) = views.getReserves();
        if (action == 0) {
            _swap(true, r0 * bound(seed, 1, 3000) / 1e4 + 1);
        } else if (action == 1) {
            _swap(false, r1 * bound(seed, 1, 3000) / 1e4 + 1);
        } else if (action == 2) {
            _tryMint(seed);
        } else if (action == 3) {
            _tryBurn(lp, seed);
        } else if (action == 4) {
            _openLoan(seed % 2 == 0, bound(seed >> 8, 1, 200), bound(seed >> 16, 100, 5000));
        } else if (action == 5) {
            try this.repayAllExt() { }
            catch (bytes memory err) {
                _accept(err);
            }
        } else if (action == 6) {
            vm.warp(vm.getBlockTimestamp() + bound(seed, 1 hours, 30 days));
            pair.updateState();
        } else if (action == 7 || action == 8) {
            _placeOrder(seed % 2 == 0, action == 7, bound(seed >> 8, 10, 1000));
        } else if (action == 9) {
            _fillRecorded(seed);
        } else if (action == 10) {
            pair.liquidate(bound(seed, 1, 25));
        } else {
            _lendOrUnlend(seed);
        }
    }

    function repayAllExt() external {
        _repayAll(borrower);
    }

    function _tryMint(uint256 seed) internal {
        (uint256 b0, uint256 b1) = views.previewMintBasis();
        if (b0 == 0 || b1 == 0) return;
        uint256 a0 = b0 * bound(seed, 1, 5000) / 1e4 + 1;
        uint256 a1 = a0.fullMulDiv(b1, b0);
        if (a1 == 0) return;
        _give(token0, trader, a0);
        _give(token1, trader, a1);
        vm.prank(trader);
        try pair.mint(uint128(a0), uint128(a1), trader, "") {
            _trackHolder(trader);
        } catch (bytes memory err) {
            _accept(err);
        }
    }

    function _tryBurn(address who, uint256 seed) internal {
        uint256 balance = _lpBalance(who);
        if (balance == 0) return;
        uint256 amount = balance * bound(seed, 1, 9000) / 1e4 + 1;
        vm.prank(who);
        try pair.burn(amount, who) { }
        catch (bytes memory err) {
            _accept(err);
        }
    }

    function _fillRecorded(uint256 seed) internal {
        uint256 count = orderTicks.length;
        if (count == 0) return;
        uint256 i = seed % count;
        _fillPart(orderInputIsToken0[i], orderTicks[i], bound(seed >> 8, 100, 10_000));
    }

    function _lendOrUnlend(uint256 seed) internal {
        bool isToken0 = seed % 2 == 0;
        (, uint128 shares,) = views.getSupplyPosition(lender, isToken0);
        if (shares > 0 && (seed >> 8) % 2 == 0) {
            vm.prank(lender);
            try pair.unlendShares(isToken0, shares, lender) { }
            catch (bytes memory err) {
                _accept(err);
            }
        } else {
            try this.lendExt(isToken0, bound(seed >> 16, 10, 3000)) { }
            catch (bytes memory err) {
                _accept(err);
            }
        }
    }

    function lendExt(bool isToken0, uint256 shareBps) external {
        _lend(isToken0, shareBps);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_reentry_aTenYearWriteOffHistoryLeavesNoVirtualPriceDeficit() public {
        _deployPair(6, 6, 1_000_044, 50_002_200_000_000_000_000);
        _setInterest(true, 100_000);
        for (uint256 i; i < 6; ++i) {
            _openLoan(true, 1 + i, 1416);
        }
        vm.warp(vm.getBlockTimestamp() + 3650 days);
        pair.updateState();
        _tryLiquidateUntilStable();
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        // the burn debits its payout in one exact fold and re-banks the over-burn, so the claim basis never ends
        // below the curve: the deposit at the basis ratio credits both sides of the curve in proportion
        assertGe(e.leftBasis0, e.left0, "the claim basis covers the leftover token0 curve");
        assertGe(e.leftBasis1, e.left1, "the claim basis covers the leftover token1 curve");
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        (uint256 r0, uint256 r1) = views.getReserves();
        (bool ok, bytes4 selector) = _swapOrRevertData(true, r0 / 1000 + 1);
        assertTrue(ok, string.concat("a small token0-in swap trades at once: ", vm.toString(selector)));
        (ok, selector) = _swapOrRevertData(false, r1 / 1000 + 1);
        assertTrue(ok, string.concat("a small token1-in swap trades at once: ", vm.toString(selector)));
        assertFalse(_assertTradesAndBandRecover(e), "no virtual-price deficit to clear");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_reentry_aMintPastTheReserveLedgersRefusesTyped() public {
        testFuzz_reentry_randomHistory(725_041_827_894_627_619_577_764_014_985_254_201_816_797_698_241);
    }

    function test_mint_pastTheUint128Reserve_revertsInvalidAmount() public {
        _deployPair(18, 18, 1000e18, 1000e18);
        (, uint256 reserve1) = views.getReserves();
        uint256 headroom = type(uint128).max - reserve1;
        _give(token0, newcomer, 1e18);
        _give(token1, newcomer, headroom + 1);

        vm.prank(newcomer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        pair.mint(1e18, uint128(headroom + 1), newcomer, "");
    }

    function test_reentry_deadSideRefusesTyped() public {
        _deployPair(18, 6, 1000e18 + 7, 2_400_000e6 + 3);
        WipeSideHarness(address(pair)).wipeSide(true);
        assertEq(uint256(_status()), uint256(OUT_OF_RATIO), "a dead side leaves the curve out of ratio");
        uint256 balance = _lpBalance(lp);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairImpairedBurn.selector);
        pair.burn(balance, lp);
        _assertDeadSideRefusesReentry();
        _assertNotShort();
    }

    function _pairImplementation() internal override returns (address impl_) {
        impl_ = address(deployWipeSideHarness());
    }
}

