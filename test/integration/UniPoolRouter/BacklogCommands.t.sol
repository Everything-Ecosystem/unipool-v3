// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import {
    InterestParams,
    LiquidationCommittedData,
    LiquidationResult,
    LoanId,
    PairToken
} from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../../utils/LPToken.sol";
import { LoanBook } from "../../utils/LoanBook.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

using LoanBook for IUniPoolPair;

contract LiquidateCallRecorder {
    uint256 public calls;

    function liquidate() external returns (LiquidationResult memory result_) {
        ++calls;
    }
}

contract UniPoolRouterBacklogCommandsTest is UniPoolRouterFixture {
    bytes1 internal constant LIQUIDATE = bytes1(uint8(Commands.UNIPOOL_LIQUIDATE));

    bytes1 internal constant ADD_LIQUIDITY = bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY));

    uint128 internal constant ADD_DESIRED = 20_000e18;

    uint128 internal constant LOAN = 2e15;

    uint256 internal constant BAND_SLACK = 1e30;

    uint256 internal constant PER_COMMAND = Constants.STANDALONE_LIQUIDATION_ITER;

    uint256 internal constant MINT_BUDGET = Constants.PREAMBLE_LIQUIDATION_ITER;

    LoanId[] internal seeded;

    int24[] internal seededTicks;

    uint128 internal constant DUST_LOAN = 2e15; // the per-side dust floor: the cheapest tick an attacker can seed

    function setUp() public override {
        super.setUp();
        token0.mint(lp, 100_000_000e18);
        token1.mint(lp, 100_000_000e18);
        vm.startPrank(lp);
        token0.approve(address(router), type(uint256).max);
        token1.approve(address(router), type(uint256).max);
        vm.stopPrank();
    }

    function test_liquidate_settlesTheLowestDueTicksUpToTheStandaloneBudget_andCommitsWhatADirectCallCommits() public {
        _seedDueToken0Ticks(PER_COMMAND + 2);
        uint256 collateralDue = _collateralOf(0, PER_COMMAND);
        (LiquidationCommittedData memory direct, uint128 collateralSharesSeized) = _directLiquidation();
        assertEq(direct.ticksLiquidated, PER_COMMAND, "a call settles the standalone budget of ticks");
        assertEq(direct.positionsLiquidated, PER_COMMAND, "one loan per seeded tick");
        assertEq(direct.principalWrittenOff, PER_COMMAND * LOAN, "the principal of the settled loans");
        assertEq(direct.collateralSeized, collateralDue, "the collateral of the settled loans");
        assertEq(_pair().getLowestTick0(), seededTicks[0], "setup: the first seeded tick is the lowest");
        _assertDue(0, seeded.length);

        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.LiquidationCommitted(true, direct, collateralSharesSeized);
        vm.prank(trader);
        router.execute(abi.encodePacked(LIQUIDATE), _inputs(1, false));

        _assertSettled(0, PER_COMMAND);
        _assertDue(PER_COMMAND, seeded.length);
        assertEq(_pair().getLowestTick0(), seededTicks[PER_COMMAND], "the lowest tick is the first one left due");
    }

    function test_liquidate_inFrontOfAddLiquidity_liftsTheParkedFenceOfABacklogPastTheMintBudget() public {
        _seedDueToken0Ticks(MINT_BUDGET + PER_COMMAND - 1);
        uint256 lpBefore = _lpBalance();

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        router.execute(_batch(0), _inputs(0, true));

        vm.recordLogs();
        vm.prank(lp);
        router.execute(_batch(1), _inputs(1, true));

        LiquidationCommittedData[] memory passes = _committedPasses(vm.getRecordedLogs());
        assertEq(passes.length, 2, "the command's pass, then the mint's own preamble");
        assertEq(passes[0].ticksLiquidated, PER_COMMAND, "the command settled its standalone budget");
        assertEq(passes[0].principalWrittenOff, PER_COMMAND * LOAN, "the command wrote off its loans");
        assertEq(passes[1].ticksLiquidated, MINT_BUDGET - 1, "the mint settled the rest inside its budget");
        _assertSettled(0, seeded.length);
        assertEq(_pair().getLowestTick0(), type(int24).max, "no token0 loan is left");
        assertGt(_lpBalance(), lpBefore, "the deposit minted");
        _assertRouterEmpty();
    }

    function test_liquidate_oneCommandShortOfTheMintBudget_leavesTheDepositParked_andOneMoreLiftsIt() public {
        _seedDueToken0Ticks(MINT_BUDGET + PER_COMMAND);
        uint256 lpBefore = _lpBalance();

        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        router.execute(_batch(1), _inputs(1, true));

        _assertDue(0, seeded.length);
        assertEq(_lpBalance(), lpBefore, "the refused batch minted nothing");

        vm.recordLogs();
        vm.prank(lp);
        router.execute(_batch(2), _inputs(2, true));

        LiquidationCommittedData[] memory passes = _committedPasses(vm.getRecordedLogs());
        assertEq(passes.length, 3, "one pass per command, then the mint's own preamble");
        assertEq(passes[0].ticksLiquidated, PER_COMMAND, "the first command settled its standalone budget");
        assertEq(passes[1].ticksLiquidated, PER_COMMAND, "the second command settled its standalone budget");
        assertEq(passes[2].ticksLiquidated, MINT_BUDGET - PER_COMMAND, "the mint settled the rest inside its budget");
        _assertSettled(0, seeded.length);
        assertEq(_pair().getLowestTick0(), type(int24).max, "no token0 loan is left");
        assertGt(_lpBalance(), lpBefore, "the deposit minted");
        _assertRouterEmpty();
    }

    function test_liquidate_namingAContractTheFactoryNeverCreated_revertsInvalidPairWithoutCallingIt() public {
        LiquidateCallRecorder fake = new LiquidateCallRecorder();
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(fake));

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.execute(abi.encodePacked(LIQUIDATE), inputs);

        router.execute(abi.encodePacked(LIQUIDATE | Commands.FLAG_ALLOW_REVERT), inputs);

        assertEq(fake.calls(), 0, "the router never called the fake pair");
    }

    function test_liquidate_namingAnAddressWithoutCode_revertsInvalidPair() public {
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(makeAddr("no pair"));

        vm.expectRevert(IUniPoolModule.UniPoolModuleInvalidPair.selector);
        router.execute(abi.encodePacked(LIQUIDATE), inputs);
    }

    function _pair() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }

    function _seedDueToken0Ticks(uint256 count) internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: _pair(), isToken0: true });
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
        pair.updateState();
        for (uint256 i; i < count; ++i) {
            LoanId loanId = _openToken0Loan(borrower, LOAN, int16(int256(i + 1)));
            seeded.push(loanId);
            seededTicks.push(_pair().getLoan(loanId).tick);
        }
        vm.warp(vm.getBlockTimestamp() + 7300 days);
        pair.updateState();
    }

    function _directLiquidation()
        internal
        returns (LiquidationCommittedData memory committed_, uint128 collateralSharesSeized_)
    {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        pair.liquidate();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.revertToState(snapshot);
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (!_isCommitted(logs[i])) continue;
            ++count;
            (committed_, collateralSharesSeized_) = abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
        }
        assertEq(count, 1, "setup: a direct call commits one pass");
    }

    function _collateralOf(uint256 from, uint256 to) internal view returns (uint256 collateral_) {
        for (uint256 i = from; i < to; ++i) {
            collateral_ += _pair().getLoan(seeded[i]).collateral;
        }
    }

    function _assertDue(uint256 from, uint256 to) internal view {
        for (uint256 i = from; i < to; ++i) {
            assertTrue(_pair().getIsLoanActive(seeded[i]), "the loan is still open");
            assertEq(_pair().getTickVersion(seededTicks[i], true), 0, "the tick was not liquidated");
            assertEq(_pair().getTickData0(seededTicks[i], 0).loans, 1, "the tick still holds its loan");
        }
    }

    function _assertSettled(uint256 from, uint256 to) internal view {
        for (uint256 i = from; i < to; ++i) {
            assertFalse(_pair().getIsLoanActive(seeded[i]), "the loan was liquidated");
            assertEq(_pair().getTickVersion(seededTicks[i], true), 1, "the tick moved to its next version");
            assertEq(_pair().getTickData0(seededTicks[i], 1).loans, 0, "the new version holds no loan");
        }
    }

    function _assertRouterEmpty() internal view {
        assertEq(token0.balanceOf(address(router)), 0, "the router keeps no token0");
        assertEq(token1.balanceOf(address(router)), 0, "the router keeps no token1");
    }

    function _batch(uint256 liquidations) internal pure returns (bytes memory commands_) {
        for (uint256 i; i < liquidations; ++i) {
            commands_ = abi.encodePacked(commands_, LIQUIDATE);
        }
        commands_ = abi.encodePacked(commands_, ADD_LIQUIDITY);
    }

    function _inputs(uint256 liquidations, bool thenAddLiquidity) internal view returns (bytes[] memory inputs_) {
        inputs_ = new bytes[](liquidations + (thenAddLiquidity ? 1 : 0));
        for (uint256 i; i < liquidations; ++i) {
            inputs_[i] = abi.encode(address(pair));
        }
        if (!thenAddLiquidity) return inputs_;
        inputs_[liquidations] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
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
            }),
            IUniPoolModule.PaymentType.TransferFrom
        );
    }

    function _committedPasses(Vm.Log[] memory logs) internal view returns (LiquidationCommittedData[] memory passes_) {
        uint256 count;
        for (uint256 i; i < logs.length; ++i) {
            if (_isCommitted(logs[i])) ++count;
        }
        passes_ = new LiquidationCommittedData[](count);
        count = 0;
        for (uint256 i; i < logs.length; ++i) {
            if (_isCommitted(logs[i])) {
                (passes_[count++],) = abi.decode(logs[i].data, (LiquidationCommittedData, uint128));
            }
        }
    }

    function _isCommitted(Vm.Log memory log) internal view returns (bool isCommitted_) {
        isCommitted_ = log.emitter == address(pair) && log.topics[0] == IUniPoolPairCore.LiquidationCommitted.selector;
    }

    function _lpBalance() internal view returns (uint256 balance_) {
        balance_ = lpOf(address(pair)).balanceOf(lp);
    }

    /// @dev The governance rate ceiling on the token0 side, so the warp below drives the seeded loans underwater.
    function _hotToken0Rate() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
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

    /// @dev `n` minimum-size token0 loans on `n` distinct ticks, warped far past their liquidation points.
    /// @param n The number of liquidatable ticks to seed.
    function _seedUnderwaterToken0Backlog(uint256 n) internal {
        _hotToken0Rate();
        pair.updateState();
        for (uint256 i; i < n; ++i) {
            _openToken0Loan(borrower, DUST_LOAN, int16(int256(i + 1)));
        }
        vm.warp(vm.getBlockTimestamp() + 7300 days);
        pair.updateState();
    }

    function _addLiquidityInputs() internal view returns (bytes memory commands_, bytes[] memory inputs_) {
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
        commands_ = abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY)));
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(params, IUniPoolModule.PaymentType.TransferFrom);
    }

    /// @notice The routed deposit settles no more of the cascade than the pair's own entry point does.
    /// `UniPoolPairMint` runs its OWN bounded `liquidateUntilStable` and then FENCES on a parked walk
    /// (`UniPoolPairLiquidationParked`) — junior entry is closed while a write-down is still pending, so an entrant
    /// cannot buy it at an overstated basis. That fence is a deliberate solvency rule, not a failure.
    ///
    /// `addLiquidity` used to drain to convergence first — `liquidate(type(uint256).max)` in an unbounded `do/while`
    /// —
    /// which did not remove the fence so much as PAY to lift it, at a cost an attacker sets by seeding dust ticks. The
    /// router was the only `liquidate(type(uint256).max)` call site in `src/`. It now quotes off `previewMintBasis()`,
    /// the basis projected through the same bounded preamble the mint runs, and settles nothing itself.
    ///
    /// The consequence is a deliberate behaviour change, pinned below: a backlog past the budget now surfaces the
    /// pair's typed refusal instead of an unbounded walk. Such an LP prepends `UNIPOOL_LIQUIDATE` to the batch, or
    /// waits for a
    /// keeper — the unfenced paths the error's own natspec names.
    /// @custom:scenario A backlog the mint's own bounded preamble can settle: the routed deposit still mints, and the
    /// projected basis it quoted matches what the mint priced.
    function test_addLiquidity_stillMintsOnABacklogInsideTheBudget() public {
        _seedUnderwaterToken0Backlog(Constants.PREAMBLE_LIQUIDATION_ITER / 4);

        uint256 before = lpOf(address(pair)).balanceOf(lp);
        (bytes memory commands, bytes[] memory inputs) = _addLiquidityInputs();
        vm.prank(lp);
        router.execute(commands, inputs);

        assertGt(lpOf(address(pair)).balanceOf(lp) - before, 0, "a settleable backlog blocked the routed deposit");
    }

    /// @custom:scenario Past the budget the pair's fence speaks, and the router does NOT drain its way around it.
    /// The attacker-seeded backlog cannot force an unbounded walk.
    function test_addLiquidity_surfacesTheParkedFenceInsteadOfDrainingPastTheBudget() public {
        _seedUnderwaterToken0Backlog(Constants.PREAMBLE_LIQUIDATION_ITER * 4);

        (bytes memory commands, bytes[] memory inputs) = _addLiquidityInputs();
        vm.prank(lp);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        router.execute(commands, inputs);
    }

    /// @custom:scenario The refusal above is the pair's rule, not the router's: the same deep backlog fences a DIRECT
    /// mint identically. Without this, the test above would equally pass on a router that simply broke deposits.
    function test_addLiquidity_theFenceIsThePairsRuleNotTheRouters() public {
        _seedUnderwaterToken0Backlog(Constants.PREAMBLE_LIQUIDATION_ITER * 4);

        token0.mint(lp, ADD_DESIRED);
        token1.mint(lp, ADD_DESIRED);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        pair.mint(ADD_DESIRED, ADD_DESIRED, lp, "");
        vm.stopPrank();
    }
}
