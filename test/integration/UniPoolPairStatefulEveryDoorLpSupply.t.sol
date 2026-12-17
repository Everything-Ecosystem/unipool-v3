// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { InitPairParams, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { lpOf } from "../utils/LPToken.sol";
import { defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { FlashBorrowerMock } from "./UniPoolPairFlash.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { DoorsActions } from "./UniPoolPairStatefulDoors.t.sol";
import { GovernanceActions } from "./UniPoolPairStatefulGovernance.t.sol";
import { UniPoolPairInvariantHandler, UniPoolPairStatefulInvariantsBase } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract LpSupplyWatch is UniPoolPairInvariantHandler {
    address internal _watchGenesisHolder;
    uint256 internal _watchedSupply;
    uint256 internal _watchedLpMoves;

    uint256 public lpSupplyChecks;
    uint256 public lpSupplyHeldAcrossAnEntry;
    uint256 public lpSupplyMovedByMintOrBurn;

    function _initLpSupplyWatch(address genesisHolder) internal {
        _watchGenesisHolder = genesisHolder;
        _watchedSupply = pairViews.getLPSupply();
    }

    function _snap() internal virtual override {
        uint256 supply = pairViews.getLPSupply();
        IERC20 lpToken = lpOf(address(pair));
        assertEq(lpToken.totalSupply(), supply, "the LP token's supply is not the pair's LP supply");
        assertEq(
            lpToken.balanceOf(_watchGenesisHolder) + lpToken.balanceOf(address(this)) + lpToken.balanceOf(delegateOwner)
                + lpToken.balanceOf(address(0xdead)),
            supply,
            "the LP balances do not sum to the LP supply"
        );
        uint256 lpMoves = lpMints + lpBurns + delegatedBurns;
        if (lpMoves == _watchedLpMoves) {
            assertEq(supply, _watchedSupply, "an entry other than mint and burn moved the LP supply");
            lpSupplyHeldAcrossAnEntry++;
        } else {
            lpSupplyMovedByMintOrBurn++;
        }
        (_watchedSupply, _watchedLpMoves) = (supply, lpMoves);
        lpSupplyChecks++;
        super._snap();
    }
}

abstract contract LifecycleDoorsActions is UniPoolPairInvariantHandler {
    address public constant LIFECYCLE_STRANGER = address(0x5712A6E2);

    address internal _lifecycleFactory;

    uint256 public lifecycleReplaysRefused;
    uint256 public lifecycleAnnouncements;

    function replayLifecycleDoors(uint256 seed) external {
        (address supply0, address supply1) = pairViews.getSupplyTokens();
        address lpToken = pairViews.getLPToken();
        uint256 pickSeed = (seed >> 1) % 3;
        address pick = pickSeed == 0 ? address(0) : pickSeed == 1 ? lpToken : address(uint160(seed >> 8));

        _lifecycleRefused(
            seed % 2 == 0 ? _lifecycleFactory : LIFECYCLE_STRANGER,
            abi.encodeCall(IUniPoolPairCore.initialize, (_lifecycleInitParams())),
            Initializable.InvalidInitialization.selector
        );
        _lifecycleRefused(
            _lifecycleFactory,
            abi.encodeCall(IUniPoolPairCore.setSupplyTokens, (pick, supply1)),
            IUniPoolPairCore.UniPoolPairSupplyTokensSet.selector
        );
        _lifecycleRefused(
            LIFECYCLE_STRANGER,
            abi.encodeCall(IUniPoolPairCore.setSupplyTokens, (supply0, supply1)),
            IUniPoolPairCore.UniPoolPairUnauthorized.selector
        );
        _lifecycleRefused(
            _lifecycleFactory,
            abi.encodeCall(IUniPoolPairCore.setLPToken, (pick)),
            IUniPoolPairCore.UniPoolPairLPTokenSet.selector
        );
        _lifecycleRefused(
            LIFECYCLE_STRANGER,
            abi.encodeCall(IUniPoolPairCore.setLPToken, (lpToken)),
            IUniPoolPairCore.UniPoolPairUnauthorized.selector
        );
        _lifecycleRefused(
            LIFECYCLE_STRANGER,
            abi.encodeCall(IUniPoolPairCore.announceParams, ()),
            IUniPoolPairCore.UniPoolPairUnauthorized.selector
        );
        lifecycleReplaysRefused++;

        _lifecycleAnnounce();

        (address after0, address after1) = pairViews.getSupplyTokens();
        assertEq(after0, supply0, "a lifecycle replay re-pointed the token0 satellite");
        assertEq(after1, supply1, "a lifecycle replay re-pointed the token1 satellite");
        assertEq(pairViews.getLPToken(), lpToken, "a lifecycle replay re-pointed the LP token");
        _snap();
    }

    function _initLifecycle(address factory) internal {
        _lifecycleFactory = factory;
    }

    function _lifecycleInitParams() internal view returns (InitPairParams memory params_) {
        (IERC20 tokenA, IERC20 tokenB) = pairViews.getTokens();
        params_ = InitPairParams({
            token0: tokenA,
            token1: tokenB,
            factory: IUniPoolFactory(_lifecycleFactory),
            capacityModel: pairViews.getCapacityModel(),
            feeCollector: pairViews.getFeeCollector(),
            config: defaultPairCreationConfig(),
            tier: IUniPoolFactory(_lifecycleFactory).getPairTier(address(pair))
        });
    }

    function _lifecycleRefused(address caller, bytes memory data, bytes4 refusal) internal {
        vm.prank(caller);
        (bool ok, bytes memory ret) = address(pair).call(data);
        assertFalse(ok, "a lifecycle door ran again mid-walk");
        assertEq(ret, abi.encodeWithSelector(refusal), "a lifecycle door refused for another reason");
    }

    function _lifecycleAnnounce() internal {
        vm.record();
        vm.recordLogs();
        vm.prank(_lifecycleFactory);
        pair.announceParams();
        (, bytes32[] memory writes) = vm.accesses(address(pair));
        vm.stopRecord();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(writes.length, 0, "announceParams wrote the pair's storage");
        Vm.Log memory last = logs[logs.length - 1];
        assertEq(last.emitter, address(pair), "the replay's last event is the pair's");
        assertEq(last.topics[0], IUniPoolPairCore.PausedMaskUpdated.selector, "the replay ends on the pause mask");
        assertEq(last.data, abi.encode(pairViews.getPausedMask()), "the replay reports the live pause mask");
        assertEq(
            _lifecycleLog(logs, IUniPoolPairCore.FeeCollectorUpdated.selector).topics[1],
            bytes32(uint256(uint160(pairViews.getFeeCollector()))),
            "the replay reports the live fee collector"
        );
        (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = pairViews.getFeesPips();
        assertEq(
            _lifecycleLog(logs, IUniPoolPairCore.FeesUpdated.selector).data,
            abi.encode(lpFee, protocolFee, burnFee),
            "the replay reports the live fees"
        );
        lifecycleAnnouncements++;
    }

    function _lifecycleLog(Vm.Log[] memory logs, bytes32 topic) internal view returns (Vm.Log memory log_) {
        uint256 found;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == topic) {
                log_ = logs[i];
                ++found;
            }
        }
        assertEq(found, 1, "the replay emits each parameter event once");
    }
}

contract EveryDoorLpSupplyHandler is DoorsActions, LifecycleDoorsActions, LpSupplyWatch {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        UniPoolFactory factory,
        address genesisHolder
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initDoors(factory);
        _initLifecycle(address(factory));
        _initLpSupplyWatch(genesisHolder);
    }

    function _snap() internal override(UniPoolPairInvariantHandler, LpSupplyWatch) {
        super._snap();
    }
}

contract GovernanceLpSupplyHandler is GovernanceActions, LpSupplyWatch {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        UniPoolFactory factory,
        address admin,
        address genesisHolder
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initGovernance(factory, admin);
        _initLpSupplyWatch(genesisHolder);
    }

    function _snap() internal override(UniPoolPairInvariantHandler, LpSupplyWatch) {
        super._snap();
    }
}

contract UniPoolPairStatefulEveryDoorLpSupplyTest is UniPoolPairStatefulWalk {
    EveryDoorLpSupplyHandler internal watch;

    function setUp() public override {
        super.setUp();
        _register(DoorsActions.donateToTheRepeg.selector, "buu");
        _register(DoorsActions.forceRepegAfterDrift.selector, "buu");
        _register(DoorsActions.swapAfterDrift.selector, "buu");
        _register(DoorsActions.fillSeveralTicks.selector, "buuu");
        _register(DoorsActions.satelliteDeposit.selector, "buuu");
        _register(DoorsActions.satelliteTransfer.selector, "buuu");
        _register(DoorsActions.satelliteRedeem.selector, "buuu");
        _register(DoorsActions.satelliteWithdraw.selector, "buuu");
        _register(DoorsActions.invalidateDelegateNonces.selector, "u");
        _register(DoorsActions.rotateFeeCollector.selector, "");
        _register(LifecycleDoorsActions.replayLifecycleDoors.selector, "u");
    }

    function test_lifecycleDoors_refuseEveryReplayBetweenUserActions_andAnnounceParamsReplaysTheLiveState() public {
        watch.replayLifecycleDoors(0);
        watch.openLoan(true, 500_000e18, 40);
        watch.placeLimitOrder(true, false, 5, 40_000e18);
        watch.placeLiquidityPosition(0, 1, 50_000e18);
        watch.replayLifecycleDoors(1);
        watch.swapExactIn(true, 100_000e18);
        watch.swapExactIn(false, 200_000e18);
        watch.rotateFeeCollector();
        watch.replayLifecycleDoors(2);
        watch.satelliteDeposit(true, 0, 1, 50_000e18);
        watch.warpAndAccrue(1 days);
        watch.crashPastTheLowestLoan(false);
        watch.liquidateSome(25);
        watch.replayLifecycleDoors(3 | (uint256(0xBEEF) << 8));

        assertEq(watch.lifecycleReplaysRefused(), 4, "every replay refused every lifecycle door");
        assertEq(watch.lifecycleAnnouncements(), 4, "every replay announced the live parameters");
        assertEq(watch.doorsCollectorRotations(), 1, "setup: the fee collector rotated between two replays");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_tour_everyDoorButMintAndBurn_leavesTheLpSupplyUnchanged() public {
        _tourTheUserDoors();
        _tourTheSatelliteAndRepegDoors();
        _tourTheExits();

        assertGt(watch.loansOpened(), 0, "the tour opened no loan");
        assertGt(watch.loanRepays(), 0, "the tour repaid no loan");
        assertGt(watch.ordersPlaced(), 0, "the tour placed no order");
        assertGt(watch.liquidityDeposits(), 0, "the tour placed no liquidity");
        assertGt(watch.doorsSatelliteDeposits(), 0, "the tour deposited through no satellite");
        assertGt(watch.doorsNonceInvalidations(), 0, "the tour invalidated no nonce");
        assertGt(watch.doorsCollectorRotations(), 0, "the tour rotated no collector");
        assertGt(watch.lifecycleReplaysRefused(), 0, "the tour replayed no lifecycle door");
        assertGt(watch.lpMints(), 0, "the tour minted no LP");
        assertGt(watch.lpBurns(), 0, "the tour burned no LP");
        assertGe(watch.lpSupplyMovedByMintOrBurn(), 2, "the mint and the burn moved the supply");
        assertGe(watch.lpSupplyHeldAcrossAnEntry(), 40, "every other door of the tour held the supply");
        _assertEveryStatefulIdentity();
    }

    function test_flashSkimHintedSwapAndKeeperDoors_leaveTheLpSupplyUnchanged() public {
        watch.openLoan(true, 500_000e18, 40);
        watch.swapExactIn(true, 100_000e18);
        watch.warpAndAccrue(1 days);
        uint256 supply = _pairViews().getLPSupply();

        FlashBorrowerMock borrower = new FlashBorrowerMock();
        token0.mint(address(borrower), _pairViews().flashFee(address(token0), 1000e18));
        borrower.flash(_pairViews(), address(token0), 1000e18);
        _assertLpSupplyIs(supply, "flashLoan");
        factory.skimSurplus(_pairViews(), true, feeCollector, type(uint256).max);
        _assertLpSupplyIs(supply, "skimSurplus");
        token1.mint(taker, 20_000e18);
        vm.startPrank(taker);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 10_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }), 1);
        _assertLpSupplyIs(supply, "the capped swap");
        pair.swapWithHint(
            SwapParams({ amountIn: 10_000e18, amountOut: 0, isToken0Out: true, to: taker, callBackData: "" }), 0
        );
        _assertLpSupplyIs(supply, "swapWithHint");
        vm.stopPrank();
        pair.updateState();
        pair.stabilize();
        pair.liquidate();
        _assertLpSupplyIs(supply, "updateState, stabilize and liquidate");

        watch.warpAndAccrue(1);
        assertEq(watch.lpMints() + watch.lpBurns(), 0, "setup: no mint or burn ran");
    }

    function _assertLpSupplyIs(uint256 supply, string memory door) internal view {
        assertEq(_pairViews().getLPSupply(), supply, string.concat(door, " moved the LP supply"));
        assertEq(lpOf(address(pair)).totalSupply(), supply, string.concat(door, " moved the LP token's supply"));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyDoorButMintAndBurnLeavesTheLpSupplyUnchanged() public {
        _walk(43, 160, 32);

        assertGe(watch.lpSupplyChecks(), 100, "the walk checked the supply after its actions");
        assertGt(watch.lpSupplyHeldAcrossAnEntry(), 0, "no action held the supply");
    }

    /// forge-config: default.invariant.runs = 32
    /// forge-config: default.invariant.depth = 64
    /// forge-config: ci.invariant.runs = 32
    /// forge-config: ci.invariant.depth = 64
    function invariant_lpSupplyMovesOnlyThroughMintAndBurn_andTheLifecycleDoorsStayShut() public view {
        _assertEveryStatefulIdentity();
    }

    function _tourTheUserDoors() internal {
        watch.supplyLend(true, 10_000e18);
        watch.supplyLend(false, 10_000e18);
        watch.openLoan(true, 500_000e18, 40);
        watch.openLoan(false, 200_000e18, 12);
        watch.openLoanBatch(false, 200_000e18, 10, 4);
        watch.placeLimitOrder(true, true, 3, 40_000e18);
        watch.placeLimitOrder(false, false, 3, 40_000e18);
        watch.placeLimitOrder(true, false, 5, 40_000e18);
        watch.placeLimitOrderBatch(7);
        watch.placeLiquidityPosition(0, 1, 50_000e18);
        watch.placeLiquidityPosition(1, 2, 50_000e18);
        watch.transferLiquidityPosition(0, 1, 0, 5);
        watch.warpAndAccrue(12 hours);
        watch.repayLoan(0, 1e12);
        watch.swapExactIn(true, 100_000e18);
        watch.swapExactIn(false, 200_000e18);
        watch.collectLimitOrder(0);
        watch.fillWall(1, 50_000e18);
        watch.fillSeveralTicks(true, 0, 3, 1);
        watch.toggleCollateralLend(0);
        watch.moveLoan(1, 3);
        watch.transferLoanToDelegate(1);
        watch.moveLoanDelegated(0, -2);
        watch.repayLoanDelegated(0, 1e12);
        watch.transferLoanDelegated(0);
        watch.transferOrderToDelegate(0);
        watch.transferOrderDelegated(0);
        watch.invalidateDelegateNonces(2);
    }

    function _tourTheSatelliteAndRepegDoors() internal {
        watch.satelliteDeposit(true, 0, 1, 50_000e18);
        watch.satelliteDeposit(false, 1, 2, 50_000e18);
        watch.satelliteTransfer(true, 1, 2, 5);
        watch.satelliteTransfer(false, 2, 0, 1 << 8 | 4);
        watch.satelliteRedeem(true, 2, 0, 5);
        watch.satelliteWithdraw(false, 0, 1, 5);
        watch.supplyLendShares(true, 1000e18);
        watch.supplyUnlendAssets(true, 1);
        watch.supplyUnlend(true, type(uint128).max);
        watch.rotateFeeCollector();
        watch.replayLifecycleDoors(1);
        watch.donateToTheRepeg(true, 0, 1 hours + 1);
        watch.forceRepegAfterDrift(true, 200_000e18, 1 hours);
        watch.swapAfterDrift(false, 50_000e18, 1 hours);
    }

    function _tourTheExits() internal {
        watch.exitLimitOrderBatch(3);
        watch.cancelLimitOrder(0, 1);
        watch.cancelLimitOrder(0, 0);
        watch.closeLiquidityPosition(0, 0, 5e17);
        watch.distributeFees(0);
        watch.crashPastTheLowestLoan(false);
        watch.liquidateSome(25);
        watch.repayLoan(0, type(uint256).max);
        watch.warpAndAccrue(1 days);
        watch.mintLiquidity(1e20);
        watch.warpAndAccrue(1 days);
        watch.burnLiquidity(type(uint128).max);
        watch.burnLiquidityDelegated(1e18);
        watch.replayLifecycleDoors(2);
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        watch = new EveryDoorLpSupplyHandler(pair, token0, token1, factory, lp);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(watch));
        handler_ = watch;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        bytes4[11] memory doors = [
            DoorsActions.donateToTheRepeg.selector,
            DoorsActions.forceRepegAfterDrift.selector,
            DoorsActions.swapAfterDrift.selector,
            DoorsActions.fillSeveralTicks.selector,
            DoorsActions.satelliteDeposit.selector,
            DoorsActions.satelliteTransfer.selector,
            DoorsActions.satelliteRedeem.selector,
            DoorsActions.satelliteWithdraw.selector,
            DoorsActions.invalidateDelegateNonces.selector,
            DoorsActions.rotateFeeCollector.selector,
            LifecycleDoorsActions.replayLifecycleDoors.selector
        ];
        selectors_ = new bytes4[](base.length + doors.length);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        for (uint256 i; i < doors.length; ++i) {
            selectors_[base.length + i] = doors[i];
        }
    }
}

contract UniPoolPairStatefulGovernanceLpSupplyTest is UniPoolPairStatefulInvariantsBase {
    GovernanceLpSupplyHandler internal gov;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_everySetterPauseAndRamp_leavesTheLpSupplyUnchanged() public {
        _tour();
        uint256 held = gov.lpSupplyHeldAcrossAnEntry();

        gov.govSetTickBuffer(30);
        gov.govSetFees(_word(30_000, 5000, 1000));
        gov.govSetDynamicFee(1 | (uint256(20_000) << 8) | (uint256(1e15) << 40));
        gov.govSetMakerFees(_word(100_000, 50_000, 0));
        gov.govSetUtilizationFee(1 | (uint256(10_000) << 8) | (uint256(10_000) << 40));
        gov.govSetProtocolLoanFee(true, 500);
        gov.govSetProtocolLoanFee(false, 500);
        gov.govSetInterestRates(true, _rates(100_000, 8000, 100, 2000, 20_000));
        gov.govSetInterestRates(false, _rates(100_000, 8000, 100, 2000, 20_000));
        gov.govSetLendFactor(true, 20_000);
        gov.govSetLendFactor(false, 20_000);
        gov.govSetBorrowLimit(9000);
        gov.govSetLendBorrow(8000);
        gov.govSetLiquidationPenalty(2000);
        gov.govSetMaxBorrowPerTickAndRange(150_000 | (uint256(80_000) << 32));
        gov.govSetCorrectionDelay(12);
        gov.govSetTickRangeSize(12);
        gov.govSetSwapPriceTolerance(1 | (uint256(1000) << 8));
        gov.govSetRepegParams(1e12 | (uint256(1e15) << 64) | (uint256(600) << 128));
        gov.govSetPriceDecay(240);
        gov.govSetMinTokenAmount(true, 1e16);
        gov.govSetMinTokenAmount(false, 1e16);
        gov.govSetLentOrderFactor(1 | (uint256(50_000) << 8));
        gov.govSetFillTicks(2 | (uint256(16) << 16));
        gov.govSetCapacityModel(1);
        gov.govSetFeeCollector(1);
        gov.govForceRepeg();
        gov.govPauseEntries();
        gov.govPause(7);
        gov.govPauseEverythingBriefly(10);
        gov.govUnpause();
        gov.warpAndAccrue(1 days);
        gov.govRamp(_ramp(8_000_000, 2e16, 8 days));
        gov.warpAndAccrue(1 days);
        gov.govStopRamp();
        gov.govDistributeFees();

        assertGe(gov.govCommitted(), 30, "the setters, pauses and ramp committed");
        assertEq(gov.lpSupplyMovedByMintOrBurn(), 1, "only the tour's mint moved the supply");
        assertGe(gov.lpSupplyHeldAcrossAnEntry() - held, 36, "every governance action held the supply");
        _settledTour();
        assertEq(gov.lpSupplyMovedByMintOrBurn(), 2, "the settled tour's burn moved it once more");
        _assertEveryStatefulIdentity();
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        gov = new GovernanceLpSupplyHandler(pair, token0, token1, factory, owner, lp);
        handler_ = gov;
    }

    function _tour() internal {
        gov.swapExactIn(true, 30_000e18);
        gov.placeLimitOrder(true, false, 5, 10_000e18);
        gov.placeLimitOrder(false, true, 7, 10_000e18);
        gov.supplyLend(true, 50_000e18);
        gov.supplyLend(false, 50_000e18);
        gov.openLoan(false, 200_001e18, 40);
        gov.openLoan(true, 200_000e18, 40);
        gov.placeLiquidityPosition(0, 1, 10_000e18);
        gov.mintLiquidity(100_000e18);
        gov.warpAndAccrue(1 days);
        gov.swapExactIn(false, 60_000e18);
        assertEq(gov.lpMints(), 1, "setup: the tour minted shares");
    }

    function _settledTour() internal {
        gov.warpAndAccrue(1 days);
        gov.swapExactIn(true, 25_000e18);
        gov.swapExactIn(false, 25_000e18);
        gov.placeLimitOrder(true, false, 11, 30_000e18);
        gov.supplyLend(true, 20_000e18);
        gov.repayLoan(0, type(uint256).max);
        gov.liquidateSome(25);
        gov.burnLiquidity(type(uint256).max / 5);
        gov.govDistributeFees();
        assertEq(gov.lpBurns(), 1, "setup: the settled tour burned shares");
    }

    function _word(uint256 low, uint256 middle, uint256 high) internal pure returns (uint256 word_) {
        word_ = low | (middle << 24) | (high << 48);
    }

    function _rates(uint256 fee, uint256 optimalPoint, uint256 base, uint256 optimal, uint256 add)
        internal
        pure
        returns (uint256 word_)
    {
        word_ = fee | (optimalPoint << 24) | (base << 48) | (optimal << 72) | (add << 96);
    }

    function _ramp(uint256 ann, uint256 gamma, uint256 duration) internal pure returns (uint256 word_) {
        word_ = ann | (gamma << 64) | (duration << 128);
    }
}
