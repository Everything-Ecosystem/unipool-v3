// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ExecBucket, LoanId, LoanInfo } from "../../src/UniPoolTypes.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { BucketKey, UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";

using LoanBook for IUniPoolPairViews;

contract UniPoolPairShareOwnersInvariantTest is UniPoolPairFillFixture {
    struct Owners {
        uint256 reserve;
        uint256 buckets;
        uint256 loans;
        uint256 suppliers;
    }

    UniPoolPairInvariantHandler internal handler;
    Owners internal most0;
    Owners internal most1;

    function setUp() public override {
        super.setUp();
        handler = new UniPoolPairInvariantHandler(pair, token0, token1);
        uint256 lpSeed = lpOf(address(pair)).balanceOf(lp) / 2;
        vm.startPrank(lp);
        lpOf(address(pair)).transfer(address(handler), lpSeed);
        vm.stopPrank();

        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](37);
        selectors[0] = UniPoolPairInvariantHandler.warpAndAccrue.selector;
        selectors[1] = UniPoolPairInvariantHandler.swapExactIn.selector;
        selectors[2] = UniPoolPairInvariantHandler.placeLimitOrder.selector;
        selectors[3] = UniPoolPairInvariantHandler.cancelLimitOrder.selector;
        selectors[4] = UniPoolPairInvariantHandler.collectLimitOrder.selector;
        selectors[5] = UniPoolPairInvariantHandler.fillWall.selector;
        selectors[6] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors[7] = UniPoolPairInvariantHandler.repayLoan.selector;
        selectors[8] = UniPoolPairInvariantHandler.toggleCollateralLend.selector;
        selectors[9] = UniPoolPairInvariantHandler.supplyLend.selector;
        selectors[10] = UniPoolPairInvariantHandler.supplyUnlend.selector;
        selectors[11] = UniPoolPairInvariantHandler.liquidateSome.selector;
        selectors[12] = UniPoolPairInvariantHandler.mintLiquidity.selector;
        selectors[13] = UniPoolPairInvariantHandler.burnLiquidity.selector;
        selectors[14] = UniPoolPairInvariantHandler.distributeFees.selector;
        selectors[15] = UniPoolPairInvariantHandler.transferLoanToDelegate.selector;
        selectors[16] = UniPoolPairInvariantHandler.transferLoanDelegated.selector;
        selectors[17] = UniPoolPairInvariantHandler.repayLoanDelegated.selector;
        selectors[18] = UniPoolPairInvariantHandler.supplyLendShares.selector;
        selectors[19] = UniPoolPairInvariantHandler.supplyUnlendAssets.selector;
        selectors[20] = UniPoolPairInvariantHandler.supplyUnlendAssets.selector;
        selectors[21] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors[22] = UniPoolPairInvariantHandler.burnLiquidityDelegated.selector;
        selectors[23] = UniPoolPairInvariantHandler.placeLimitOrderBatch.selector;
        selectors[24] = UniPoolPairInvariantHandler.exitLimitOrderBatch.selector;
        selectors[25] = UniPoolPairInvariantHandler.moveLoan.selector;
        selectors[26] = UniPoolPairInvariantHandler.moveLoanDelegated.selector;
        selectors[27] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors[28] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors[29] = UniPoolPairInvariantHandler.placeLiquidityPosition.selector;
        selectors[30] = UniPoolPairInvariantHandler.closeLiquidityPosition.selector;
        selectors[31] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors[32] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors[33] = UniPoolPairInvariantHandler.transferLiquidityPosition.selector;
        selectors[34] = UniPoolPairInvariantHandler.transferOrderToDelegate.selector;
        selectors[35] = UniPoolPairInvariantHandler.transferOrderDelegated.selector;
        selectors[36] = UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
    }

    function _views() internal view returns (IUniPoolPairViews views_) {
        views_ = IUniPoolPairViews(address(pair));
    }

    function _liveBucketShares() internal view returns (uint256 shares0_, uint256 shares1_) {
        IUniPoolPairViews views = _views();
        uint256 count = handler.bucketCount();
        for (uint256 i; i < count; ++i) {
            BucketKey memory key = handler.bucketAt(i);
            uint232 live = key.isLent
                ? views.getExecTickVersion(key.tick, key.inputIsToken0)
                : views.getExecTickVersionDead(key.tick, key.inputIsToken0);
            if (live != key.version) continue;
            ExecBucket memory bucket = key.isLent
                ? views.getExecBucket(key.tick, key.inputIsToken0)
                : views.getExecBucketDead(key.tick, key.inputIsToken0);
            if (key.inputIsToken0) shares0_ += bucket.restingShares;
            else shares1_ += bucket.restingShares;
        }
    }

    function _liveLentCollateralShares() internal view returns (uint256 shares0_, uint256 shares1_) {
        IUniPoolPairViews views = _views();
        uint256 next = LoanId.unwrap(views.getNextLoanId());
        for (uint256 id = 1; id < next; ++id) {
            LoanId loanId = LoanId.wrap(id);
            if (!views.getIsLoanActive(loanId)) continue;
            LoanInfo memory loan = views.getLoan(loanId);
            if (!loan.isLent) continue;
            if (loan.isToken0) shares1_ += loan.collateralShares;
            else shares0_ += loan.collateralShares;
        }
    }

    function _owners() internal view returns (Owners memory owners0_, Owners memory owners1_) {
        (owners0_.buckets, owners1_.buckets) = _liveBucketShares();
        (owners0_.loans, owners1_.loans) = _liveLentCollateralShares();
        owners0_.reserve = pair.ledger0().reserveShares;
        owners1_.reserve = pair.ledger1().reserveShares;
        owners0_.suppliers = _views().getSupplyPositionShares(true);
        owners1_.suppliers = _views().getSupplyPositionShares(false);
    }

    function _assertEveryShareHasAnOwner() internal view returns (Owners memory owners0_, Owners memory owners1_) {
        (owners0_, owners1_) = _owners();
        assertEq(
            pair.ledger0().totalSupplyShares,
            owners0_.reserve + owners0_.buckets + owners0_.loans + owners0_.suppliers,
            "token0 supply shares are not the sum of the reserve, the lent orders, the lent collateral and the suppliers"
        );
        assertEq(
            pair.ledger1().totalSupplyShares,
            owners1_.reserve + owners1_.buckets + owners1_.loans + owners1_.suppliers,
            "token1 supply shares are not the sum of the reserve, the lent orders, the lent collateral and the suppliers"
        );
    }

    function _most(Owners storage most, Owners memory current) internal {
        if (current.reserve > most.reserve) most.reserve = current.reserve;
        if (current.buckets > most.buckets) most.buckets = current.buckets;
        if (current.loans > most.loans) most.loans = current.loans;
        if (current.suppliers > most.suppliers) most.suppliers = current.suppliers;
    }

    function _check() internal {
        (Owners memory owners0, Owners memory owners1) = _assertEveryShareHasAnOwner();
        _most(most0, owners0);
        _most(most1, owners1);
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 48
    function invariant_totalSupplySharesIsTheSumOfItsOwners() public view {
        _assertEveryShareHasAnOwner();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_totalSupplyShares_isTheSumOfItsOwnersThroughEveryCoreFlow() public {
        _check();

        handler.supplyLend(true, 10_000e18);
        _check();
        handler.supplyLend(false, 10_000e18);
        _check();
        handler.openLoan(true, 500_000e18, 40);
        _check();
        handler.openLoan(false, 500_000e18, 40);
        _check();
        handler.openLoan(false, 200_000e18, 1);
        _check();
        handler.placeLimitOrder(true, true, 3, 40_000e18);
        _check();
        handler.placeLimitOrder(false, true, 3, 40_000e18);
        _check();
        handler.placeLimitOrder(false, false, 4, 40_000e18);
        _check();
        handler.warpAndAccrue(12 hours);
        _check();
        handler.repayLoan(0, 1e12);
        _check();
        handler.swapExactIn(true, type(uint128).max);
        _check();
        handler.swapExactIn(false, type(uint128).max);
        _check();
        handler.collectLimitOrder(0);
        _check();
        handler.fillWall(0, 50_000e18);
        _check();
        handler.fillWall(1, 50_000e18);
        _check();
        handler.supplyLendShares(true, 1000e18);
        _check();
        handler.supplyUnlendAssets(true, 1);
        _check();
        handler.supplyUnlend(true, type(uint128).max);
        _check();
        for (uint256 i; i < 4; ++i) {
            handler.swapExactIn(false, type(uint128).max);
            _check();
            handler.warpAndAccrue(1 days);
            _check();
        }

        (uint256 live0Before, uint256 live1Before) = LiveLoans.count(_views());
        handler.crashPastTheLowestLoan(false);
        _check();
        handler.liquidateSome(25);
        _check();
        (uint256 live0After, uint256 live1After) = LiveLoans.count(_views());
        assertLt(live0After + live1After, live0Before + live1Before, "the crash liquidated no loan");

        handler.cancelLimitOrder(0, 1);
        _check();
        handler.cancelLimitOrder(0, 0);
        _check();
        handler.toggleCollateralLend(0);
        _check();
        handler.toggleCollateralLend(1);
        _check();
        handler.mintLiquidity(1e20);
        _check();
        handler.burnLiquidity(type(uint128).max);
        _check();
        handler.distributeFees(0);
        _check();

        assertGt(most0.reserve, 0, "token0 reserve shares never counted");
        assertGt(most1.reserve, 0, "token1 reserve shares never counted");
        assertGt(most0.buckets, 0, "no lent order ever held token0 shares");
        assertGt(most1.buckets, 0, "no lent order ever held token1 shares");
        assertGt(most0.loans, 0, "no lent collateral ever held token0 shares");
        assertGt(most1.loans, 0, "no lent collateral ever held token1 shares");
        assertGt(most0.suppliers, 0, "no supplier ever held token0 shares");
        assertGt(most1.suppliers, 0, "no supplier ever held token1 shares");
        assertGt(handler.ordersCancelled() + handler.ordersSliced(), 0, "no cancel went through");
        assertGt(handler.wallFills(), 0, "no wall was filled");
    }
}
