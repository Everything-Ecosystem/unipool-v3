// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { BurnClaimSideHarness, deployBurnClaimSideHarness } from "../harness/BurnClaimSideHarness.t.sol";
import { lpOf } from "../utils/LPToken.sol";
import { openPair } from "../utils/OpenPair.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { ZeroTransferRevertingERC20 } from "./UniPoolPairBorrowZeroLoanFee.t.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairBurnClaimSideFixture is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    function _pairImplementation() internal override returns (address impl_) {
        impl_ = address(deployBurnClaimSideHarness());
    }

    function _harness() internal view returns (BurnClaimSideHarness harness_) {
        harness_ = BurnClaimSideHarness(address(pair));
    }

    function _ledger(bool isToken0) internal view returns (Ledger memory ledger_) {
        ledger_ = isToken0 ? pair.ledger0() : pair.ledger1();
    }

    function _lastExitPayout(bool isToken0, uint256 lpAmount)
        internal
        view
        returns (uint256 payout_, uint256 principal_)
    {
        Ledger memory l = _ledger(isToken0);
        uint256 supply = _supply();
        principal_ = uint256(l.pricingReserve).fullMulDiv(lpAmount, supply);
        uint256 claim = uint256(l.reserveShares).fullMulDiv(l.supplyIndex, RAY).fullMulDiv(lpAmount, supply);
        payout_ = FixedPointMathLib.max(claim, principal_);
    }
}

contract UniPoolPairBurnDeadSideExemptionTest is UniPoolPairBurnClaimSideFixture {
    uint256 internal constant SURVIVOR_LP = 1e8;

    ZeroTransferRevertingERC20 internal rejecting0;
    ZeroTransferRevertingERC20 internal rejecting1;

    function _deployRejectingPair() internal {
        ZeroTransferRevertingERC20 a = new ZeroTransferRevertingERC20();
        ZeroTransferRevertingERC20 b = new ZeroTransferRevertingERC20();
        (rejecting0, rejecting1) = address(a) < address(b) ? (a, b) : (b, a);
        rejecting0.mint(owner, 1e18);
        rejecting1.mint(owner, 1e18);
        rejecting0.approve(address(factory), type(uint256).max);
        rejecting1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.fees.burnFeePips = 0;
        (IUniPoolPair p,) =
            factory.createPairWithConfig(address(rejecting0), address(rejecting1), _tier(), 1e18, 1e18, lp, config);
        openPair(factory, p);
        pair = UniPoolPairFillHarness(address(p));
        views = p;
    }

    function _shrinkToDustScale() internal {
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(newcomer, SURVIVOR_LP);
        uint256 balance = _lpBalance(lp);
        vm.prank(lp);
        pair.burn(balance, lp);
        assertEq(uint256(_status()), uint256(OUT_OF_BOUNDS), "the loan-free shrink leaves a dust-scale curve");
        assertEq(_lpBalance(newcomer), _supply() - _lock(), "the newcomer is the last LP");
    }

    function _rejecting(bool isToken0) internal view returns (ZeroTransferRevertingERC20 token_) {
        token_ = isToken0 ? rejecting0 : rejecting1;
    }

    function _expectDeadSideBurn(bool deadIsToken0, uint256 balance, uint256 payout, uint256 principal) internal {
        uint128 paid = uint128(payout);
        uint128 fronted = uint128(payout - principal);
        vm.expectCall(address(_rejecting(deadIsToken0)), abi.encodeCall(IERC20.transfer, (newcomer, 0)), 0);
        vm.expectEmit(true, true, false, true, address(pair));
        emit IUniPoolPairCore.Burn(
            newcomer,
            newcomer,
            balance,
            deadIsToken0 ? 0 : paid,
            deadIsToken0 ? paid : 0,
            deadIsToken0 ? 0 : fronted,
            deadIsToken0 ? fronted : 0,
            true
        );
    }

    function _assertDeadSideExit(bool deadIsToken0) internal {
        _deployRejectingPair();
        _shrinkToDustScale();
        _harness().wipeSide(deadIsToken0);
        assertEq(
            uint256(_status()), uint256(OUT_OF_BOUNDS), "a dead side beside a dust-scale survivor reads OutOfBounds"
        );
        (uint256 basis0, uint256 basis1) = views.getMintBasis();
        assertEq(deadIsToken0 ? basis0 : basis1, 0, "the dead side's claim basis is empty");

        uint256 balance = _lpBalance(newcomer);
        (uint256 payout, uint256 principal) = _lastExitPayout(!deadIsToken0, balance);
        assertGt(payout, 0, "the surviving side pays the last LP");

        _expectDeadSideBurn(deadIsToken0, balance, payout, principal);
        vm.prank(newcomer);
        (uint128 amount0, uint128 amount1) = pair.burn(balance, newcomer);

        assertEq(deadIsToken0 ? amount0 : amount1, 0, "the dead side pays nothing");
        assertEq(deadIsToken0 ? amount1 : amount0, payout, "the surviving side pays the last LP's whole share");
        assertEq(_rejecting(deadIsToken0).balanceOf(newcomer), 0, "nothing of the dead side reaches the last LP");
        assertEq(_rejecting(!deadIsToken0).balanceOf(newcomer), payout, "the survivor's payout reaches the last LP");
        assertEq(_lpBalance(newcomer), 0, "the last LP's whole position is burned");
        assertEq(_supply(), _lock(), "only the lock remains");
    }

    function _assertSharesBackedZeroSideRefused(bool zeroIsToken0) internal {
        _deployRejectingPair();
        _shrinkToDustScale();
        _harness().setSideClaim(zeroIsToken0, 0, 1);
        assertEq(
            uint256(_status()), uint256(OUT_OF_BOUNDS), "a zero reserve beside a dust-scale survivor reads OutOfBounds"
        );
        uint256 balance = _lpBalance(newcomer);
        (uint256 zeroSidePayout,) = _lastExitPayout(zeroIsToken0, balance);
        (uint256 survivorPayout,) = _lastExitPayout(!zeroIsToken0, balance);
        assertEq(zeroSidePayout, 0, "the share-backed side floors to zero");
        assertGt(survivorPayout, 0, "the other side pays");

        vm.prank(newcomer);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector);
        pair.burn(balance, newcomer);

        _harness().setSideClaim(zeroIsToken0, 0, 0);
        vm.prank(newcomer);
        (uint128 amount0, uint128 amount1) = pair.burn(balance, newcomer);
        assertEq(zeroIsToken0 ? amount0 : amount1, 0, "once its shares are gone the side is exempt");
        assertEq(zeroIsToken0 ? amount1 : amount0, survivorPayout, "and the survivor pays");
    }

    function test_burn_lastExitOfADeadToken0SideOnADustScaleCurve_paysToken1AndSendsNoZeroTransfer() public {
        _assertDeadSideExit(true);
    }

    function test_burn_lastExitOfADeadToken1SideOnADustScaleCurve_paysToken0AndSendsNoZeroTransfer() public {
        _assertDeadSideExit(false);
    }

    function test_burn_aZeroReserveToken0SideThatStillCarriesShares_staysDustRefused() public {
        _assertSharesBackedZeroSideRefused(true);
    }

    function test_burn_aZeroReserveToken1SideThatStillCarriesShares_staysDustRefused() public {
        _assertSharesBackedZeroSideRefused(false);
    }
}
