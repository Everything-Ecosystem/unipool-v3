// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPair } from "../../../src/UniPoolPair.sol";
import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowParams, InterestParams, LiquidationResult, LoanParams, PairToken } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { LiveLoans } from "../../utils/LoanLists.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for UniPoolPair;

contract LiquidateCommandBudgetTest is UniPoolRouterFixture {
    uint128 internal constant DUST_LOAN = 2e15;
    uint128 internal constant ADD_DESIRED = 20_000e18;
    uint256 internal constant BAND_SLACK = 1e30;
    uint256 internal constant SPEC_BUDGET = 10;
    uint256 internal constant AGE = 7300 days;

    function setUp() public override {
        super.setUp();
        token0.mint(lp, 100_000_000e18);
        token1.mint(lp, 100_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
        token0.mint(borrower, 100_000_000e18);
        vm.prank(borrower);
        token0.approve(address(pair), type(uint256).max);
    }

    function _view() internal view returns (IUniPoolPair view_) {
        view_ = IUniPoolPair(address(pair));
    }

    function _setHotRate(bool isToken0) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _view(), isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
    }

    function _openToken1Loan(uint128 amount, int16 margin) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = _view().getReserves();
        int24 liqTick = _view()
            .calcTickAtPrice(
                (r0 * 1e18) / r1, _view().getInterestMultiplier1(), _view().previewYieldAccumulator(false), true
            ) + _view().getTickBuffer() + margin;
        BorrowParams memory bp = BorrowParams({
            isToken0: false,
            loanParams: LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max }),
            owner: borrower,
            to: borrower,
            callbackData: ""
        });
        vm.prank(borrower);
        pair.borrowTracked(bp);
    }

    function _seedDueBacklog(uint256 n0, uint256 n1) internal {
        if (n0 != 0) _setHotRate(true);
        if (n1 != 0) _setHotRate(false);
        for (uint256 i; i < n0; ++i) {
            _openToken0Loan(borrower, DUST_LOAN, int16(int256(i + 1)));
        }
        for (uint256 i; i < n1; ++i) {
            _openToken1Loan(DUST_LOAN, int16(int256(i + 1)));
        }
        vm.warp(vm.getBlockTimestamp() + AGE);
        pair.updateState();
        uint256 snap = vm.snapshotState();
        LiquidationResult memory all = pair.liquidate(type(uint256).max);
        vm.revertToState(snap);
        assertEq(all.liquidatedTicks0, n0, "every seeded token0 tick is due");
        assertEq(all.liquidatedTicks1, n1, "every seeded token1 tick is due");
    }

    function _liquidateInput() internal view returns (bytes memory input_) {
        input_ = abi.encode(address(pair));
    }

    function _addLiquidityInput() internal view returns (bytes memory input_) {
        IUniPoolModule.AddLiquidityParams memory params = IUniPoolModule.AddLiquidityParams({
            pair: address(pair),
            tokenA: address(token0),
            tokenB: address(token1),
            amountADesired: ADD_DESIRED,
            amountBDesired: ADD_DESIRED,
            amountAMin: 0,
            amountBMin: 0,
            vrAMaxDelta: BAND_SLACK,
            vrBMaxDelta: BAND_SLACK,
            to: lp
        });
        input_ = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
    }

    function _addLiquidityBatch(bool prependLiquidate)
        internal
        view
        returns (bytes memory commands_, bytes[] memory inputs_)
    {
        if (prependLiquidate) {
            commands_ = abi.encodePacked(
                bytes1(uint8(Commands.UNIPOOL_LIQUIDATE)), bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY))
            );
            inputs_ = new bytes[](2);
            inputs_[0] = _liquidateInput();
            inputs_[1] = _addLiquidityInput();
        } else {
            commands_ = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
            inputs_ = new bytes[](1);
            inputs_[0] = _addLiquidityInput();
        }
    }

    function test_execute_liquidateCommandSettlesTheStandaloneBudgetPerSide() public {
        _seedDueBacklog(SPEC_BUDGET + 1, SPEC_BUDGET + 1);
        uint256 snap = vm.snapshotState();
        LiquidationResult memory direct = pair.liquidate();
        (uint256 direct0, uint256 direct1) = LiveLoans.count(_view());
        vm.revertToState(snap);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = _liquidateInput();

        vm.prank(trader);
        router.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_LIQUIDATE))), inputs);

        assertEq(direct.liquidatedTicks0 + direct.liquidatedTicks1, 2 * SPEC_BUDGET, "a direct liquidate(): 10 a side");
        (uint256 live0, uint256 live1) = LiveLoans.count(_view());
        assertEq(live0, 1, "spec: the command settles STANDALONE_LIQUIDATION_ITER = 10 token0 ticks");
        assertEq(live1, 1, "spec: and 10 token1 ticks");
        assertEq(live0, direct0, "the command leaves the token0 loans a direct liquidate() leaves");
        assertEq(live1, direct1, "the command leaves the token1 loans a direct liquidate() leaves");
    }

    function test_execute_liquidatePrependedToAddLiquidityLiftsTheParkedFence() public {
        _seedDueBacklog(Constants.PREAMBLE_LIQUIDATION_ITER + SPEC_BUDGET - 1, 0);
        uint256 before = lpOf(address(pair)).balanceOf(lp);

        (bytes memory plainCommands, bytes[] memory plainInputs) = _addLiquidityBatch(false);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        router.execute(plainCommands, plainInputs);

        (bytes memory commands, bytes[] memory inputs) = _addLiquidityBatch(true);
        vm.prank(lp);
        router.execute(commands, inputs);

        assertGt(lpOf(address(pair)).balanceOf(lp) - before, 0, "the prepended command lifts the fence");
        (uint256 live0,) = LiveLoans.count(_view());
        assertEq(live0, 0, "the mint's preamble settles the 63 ticks the command left");
    }

    function test_execute_liquidatePrependedToAddLiquidityStaysFencedOnePastItsBudget() public {
        _seedDueBacklog(Constants.PREAMBLE_LIQUIDATION_ITER + SPEC_BUDGET, 0);

        (bytes memory commands, bytes[] memory inputs) = _addLiquidityBatch(true);
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        router.execute(commands, inputs);
    }
}
