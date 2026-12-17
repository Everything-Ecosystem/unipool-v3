// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairAvailabilityFixture } from "./UniPoolPairAvailability.t.sol";
import { FlashBorrowerMock } from "./UniPoolPairFlash.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract UniPoolPairParkedFenceRemainderTest is UniPoolPairAvailabilityFixture {
    uint128 internal constant SUPPLIED1 = 10e18;
    uint128 internal constant CELL = 10e18;

    address internal supplier = address(0x5EED);
    address internal entrant = address(0xE47E);

    function _parkWithAToken1Supplier() internal {
        _scenarioSetup();
        token1.mint(supplier, SUPPLIED1);
        vm.startPrank(supplier);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, SUPPLIED1, address(0));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 730 days);
        LiquidationResult memory res = pair.liquidate(type(uint256).max);
        assertTrue(res.parked0, "setup: the keeper pass parks token0");
    }

    function _liveLoans0() internal view returns (uint256 live0_) {
        (live0_,) = LiveLoans.count(IUniPoolPair(address(pair)));
    }

    function _liveAfterTheEntryPreamble() internal returns (uint256 live0_) {
        uint256 snap = vm.snapshotState();
        pair.stabilize();
        live0_ = _liveLoans0();
        vm.revertToState(snap);
    }

    function _expectLendSharesParked(bool isToken0) internal {
        MockERC20 token = isToken0 ? token0 : token1;
        token.mint(entrant, 100e18);
        vm.startPrank(entrant);
        token.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.lendShares(isToken0, 1e18, address(0));
        vm.stopPrank();
    }

    function _assertStillParked(uint256 expectedLive0, string memory where) internal {
        assertEq(_liveLoans0(), expectedLive0, string.concat("the door settled other ticks than its preamble @", where));
        assertGt(expectedLive0, 0, string.concat("the backlog drained @", where));
        _expectLendSharesParked(true);
    }

    function test_lendShares_revertsOnEitherSideWhileParked() public {
        _parkWithAToken1Supplier();
        _expectLendSharesParked(true);
        _expectLendSharesParked(false);
    }

    function test_placeLiquidityAndCloseLiquidity_stayOpenWhileParked() public {
        _parkWithAToken1Supplier();
        uint256 live0 = _liveAfterTheEntryPreamble();
        int24 tick = _spotTick() - 200;
        token0.mint(maker, CELL);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint128 shares, uint128 used0, uint128 used1) = pair.placeLiquidity(tick, CELL, 0, 0, address(0));
        vm.stopPrank();
        assertGt(shares, 0, "placeLiquidity minted the cell's shares");
        assertEq(used0, CELL, "placeLiquidity pulled the whole token0 deposit");
        assertEq(used1, 0, "placeLiquidity pulled no token1");
        _assertStillParked(live0, "placeLiquidity");

        live0 = _liveAfterTheEntryPreamble();
        vm.prank(maker);
        (uint256 paid0, uint256 paid1) = pair.closeLiquidity(tick, WAD, address(0));
        assertEq(paid0, CELL, "closeLiquidity paid the resting token0 leg back");
        assertEq(paid1, 0, "closeLiquidity paid no token1");
        assertEq(token0.balanceOf(maker), CELL, "the maker holds its deposit again");
        _assertStillParked(live0, "closeLiquidity");
    }

    function test_unlendAssets_staysOpenWhileParked() public {
        _parkWithAToken1Supplier();
        uint256 live0 = _liveAfterTheEntryPreamble();
        uint128 assets = SUPPLIED1 / 2;
        vm.prank(supplier);
        (uint128 burned,) = pair.unlendAssets(false, assets, address(0));
        assertGt(burned, 0, "unlendAssets burned the covering shares");
        assertEq(token1.balanceOf(supplier), assets, "unlendAssets paid the requested assets");
        _assertStillParked(live0, "unlendAssets");
    }

    function test_flashLoan_staysOpenWhileParked() public {
        _parkWithAToken1Supplier();
        uint256 live0 = _liveLoans0();
        FlashBorrowerMock borrowerMock = new FlashBorrowerMock();
        uint256 amount = token0.balanceOf(address(pair)) / 2;
        uint256 before0 = token0.balanceOf(address(pair));
        borrowerMock.flash(IUniPoolPair(address(pair)), address(token0), amount);
        assertEq(token0.balanceOf(address(pair)), before0, "the flash was repaid in full");
        assertEq(token0.balanceOf(address(borrowerMock)), 0, "the borrower kept nothing");
        _assertStillParked(live0, "flashLoan");
    }
}
