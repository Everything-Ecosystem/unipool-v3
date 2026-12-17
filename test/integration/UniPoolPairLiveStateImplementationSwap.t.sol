// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { console } from "forge-std/console.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { deployUniPoolFactory } from "../utils/DeployArtifact.sol";
import { lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { ClosedSystemActions } from "./UniPoolPairStatefulClosedSystem.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

abstract contract ImplementationSwapActions is UniPoolPairInvariantHandler {
    UniPoolFactory internal swapFactory;
    address internal swapAdmin;

    uint256 public pairImplementationSwaps;
    uint256 public factoryImplementationSwaps;

    function swapPairImplementation() external {
        bytes32 state = pairStateDigest();
        UpgradeableBeacon beacon = UpgradeableBeacon(swapFactory.getPairBeacon());
        address previous = beacon.implementation();
        address next = address(deployUniPoolPairFillHarness());
        vm.prank(swapAdmin);
        beacon.upgradeTo(next);
        assertEq(beacon.implementation(), next, "the beacon does not name the new implementation");
        assertTrue(next != previous, "the implementation did not change");
        assertEq(pairStateDigest(), state, "a new pair implementation reads the pair's state differently");
        pairImplementationSwaps++;
        _snap();
    }

    function swapFactoryImplementation() external {
        bytes32 state = factoryStateDigest();
        bytes32 pairState = pairStateDigest();
        address next = address(deployUniPoolFactory());
        vm.prank(swapAdmin);
        swapFactory.upgradeToAndCall(next, "");
        assertEq(factoryStateDigest(), state, "a new factory implementation reads the factory's state differently");
        assertEq(pairStateDigest(), pairState, "a new factory implementation moved the pair's state");
        factoryImplementationSwaps++;
        _snap();
    }

    function pairStateDigest() public view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(_pairLedgersDigest(), _pairCurveDigest(), _pairSettingsDigest(), _pairPositionsDigest())
        );
    }

    function factoryStateDigest() public view returns (bytes32 digest_) {
        bytes32 registry = keccak256(
            abi.encode(
                swapFactory.getAllPairsLength(),
                swapFactory.getPairAtIndex(0),
                swapFactory.isPair(address(pair)),
                swapFactory.getPairTier(address(pair)),
                swapFactory.owner()
            )
        );
        bytes32 wiring = keccak256(
            abi.encode(
                swapFactory.getCapacityModel(),
                swapFactory.getFeeCollector(),
                swapFactory.getCorrectionDelay(),
                swapFactory.getPairBeacon(),
                swapFactory.getLPTokenBeacon(),
                swapFactory.getSupplyTokenBeacon()
            )
        );
        bytes32 roles = keccak256(
            abi.encode(
                swapFactory.hasRole(swapFactory.UPGRADER_ROLE(), swapAdmin),
                swapFactory.hasRole(swapFactory.CONFIGURATOR_ROLE(), swapAdmin),
                swapFactory.hasRole(swapFactory.PAUSER_ROLE(), swapAdmin)
            )
        );
        digest_ = keccak256(abi.encode(registry, wiring, roles));
    }

    function _initImplementationSwaps(UniPoolFactory factory, address admin) internal {
        swapFactory = factory;
        swapAdmin = admin;
    }

    function _pairLedgersDigest() internal view returns (bytes32 digest_) {
        bytes32 ledgers = keccak256(
            abi.encode(pair.ledger0(), pair.ledger1(), token0.balanceOf(address(pair)), token1.balanceOf(address(pair)))
        );
        digest_ = keccak256(
            abi.encode(
                ledgers,
                pairViews.getLPSupply(),
                pairViews.getLockedLiquidity(),
                lpOf(address(pair)).totalSupply(),
                pairViews.getNextOrderId(),
                pairViews.getNextLoanId()
            )
        );
    }

    function _pairCurveDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(abi.encode(_curveDigest(), _oracleDigest(), _bandDigest()));
    }

    function _curveDigest() internal view returns (bytes32 digest_) {
        (uint64 ann, uint64 gamma, uint256 priceScale, uint256 d,,) = pairViews.getCurveParams();
        digest_ = keccak256(abi.encode(ann, gamma, priceScale, d));
    }

    function _oracleDigest() internal view returns (bytes32 digest_) {
        (uint256 oracle, uint256 lastPrices, uint64 priceTimestamp, uint256 xcpProfit, uint256 virtualPrice) =
            pairViews.getOracleState();
        digest_ = keccak256(abi.encode(oracle, lastPrices, priceTimestamp, xcpProfit, virtualPrice));
    }

    function _bandDigest() internal view returns (bytes32 digest_) {
        (uint256 priceBuy, uint256 priceSell) = pairViews.getPriceBand();
        (,,,,, uint64 futureTime) = pairViews.getAGammaRampState();
        digest_ = keccak256(abi.encode(priceBuy, priceSell, futureTime));
    }

    function _pairSettingsDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(abi.encode(_feesDigest(), _gridDigest(), _riskDigest()));
    }

    function _feesDigest() internal view returns (bytes32 digest_) {
        (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = pairViews.getFeesPips();
        (uint128 min0, uint128 min1) = pairViews.getMinTokenAmounts();
        digest_ = keccak256(abi.encode(lpFee, protocolFee, burnFee, min0, min1));
    }

    function _gridDigest() internal view returns (bytes32 digest_) {
        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = pairViews.getTickGrid();
        digest_ = keccak256(abi.encode(lnBase, minTick, maxTick, rangeSize));
    }

    function _riskDigest() internal view returns (bytes32 digest_) {
        bytes32 limits = keccak256(
            abi.encode(
                pairViews.getPausedMask(),
                pairViews.getTickBuffer(),
                pairViews.getBorrowLimitBps(),
                pairViews.getLiquidationPenaltyBps()
            )
        );
        digest_ = keccak256(
            abi.encode(
                limits,
                pairViews.getSwapPriceToleranceBps(),
                address(pairViews.getCapacityModel()),
                pairViews.getFeeCollector()
            )
        );
    }

    function _pairPositionsDigest() internal view returns (bytes32 digest_) {
        digest_ = keccak256(
            abi.encode(
                _loansDigest(address(this)),
                _loansDigest(delegateOwner),
                _ordersDigest(address(this)),
                _ordersDigest(delegateOwner),
                _cellsDigest()
            )
        );
    }

    function _loansDigest(address owner) internal view returns (bytes32 digest_) {
        LoanId[] memory ids = loanLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            digest_ = keccak256(abi.encode(digest_, pairViews.getLoan(ids[i]), pairViews.getIsLoanActive(ids[i])));
        }
    }

    function _ordersDigest(address owner) internal view returns (bytes32 digest_) {
        uint256[] memory ids = orderLists.ids[owner];
        for (uint256 i; i < ids.length; ++i) {
            digest_ = keccak256(abi.encode(digest_, pairViews.getOrder(ids[i]), pairViews.getOrderValue(ids[i])));
        }
    }

    function _cellsDigest() internal view returns (bytes32 digest_) {
        uint256 count = liquidityCells.length;
        for (uint256 i; i < count; ++i) {
            int24 tick = liquidityCells[i];
            digest_ = keccak256(abi.encode(digest_, pairViews.getFlipCell(tick)));
            for (uint256 a; a < 3; ++a) {
                digest_ = keccak256(abi.encode(digest_, pairViews.getLiquidityPosition(liquidityActor(a), tick)));
            }
        }
        for (uint256 a; a < 3; ++a) {
            digest_ = keccak256(
                abi.encode(digest_, _supplyDigest(liquidityActor(a), true), _supplyDigest(liquidityActor(a), false))
            );
        }
    }

    function _supplyDigest(address actor, bool isToken0) internal view returns (bytes32 digest_) {
        (uint128 raw, uint128 shares, uint256 value) = pairViews.getSupplyPosition(actor, isToken0);
        digest_ = keccak256(abi.encode(raw, shares, value));
    }
}

contract LiveSwapHandler is ImplementationSwapActions, ClosedSystemActions {
    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        UniPoolFactory factory,
        address admin
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        _initImplementationSwaps(factory, admin);
    }

    function _snap() internal override(UniPoolPairInvariantHandler, ClosedSystemActions) {
        ClosedSystemActions._snap();
    }
}

/// forge-config: default.invariant.runs = 48
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 48
/// forge-config: ci.invariant.depth = 48
contract UniPoolPairLiveStateImplementationSwapTest is UniPoolPairStatefulWalk {
    uint256 internal constant FUNDING = 1e33;

    LiveSwapHandler internal live;

    function setUp() public override {
        super.setUp();
        _register(ClosedSystemActions.windDown.selector, "u");
        _register(ImplementationSwapActions.swapPairImplementation.selector, "");
        _register(ImplementationSwapActions.swapFactoryImplementation.selector, "");
        token0.mint(address(live), FUNDING);
        token1.mint(address(live), FUNDING);
    }

    function invariant_everyIdentityHoldsAcrossImplementationSwapsAtAnyPointOfAWalk() public view {
        _assertEveryStatefulIdentity();
        assertEq(live.closedResiduesAfterAWindDown(), 0, "a claim outlived a wind-down no exit of which was refused");
    }

    function afterInvariant() external view override {
        console.log(
            "pair / factory implementation swaps:", live.pairImplementationSwaps(), live.factoryImplementationSwaps()
        );
        console.log("wind-downs / incomplete:", live.closedRounds(), live.closedRoundsIncomplete());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapPairImplementation_withEveryPositionKindOpen_everyViewReadsTheSame() public {
        _tour();
        bytes32 state = live.pairStateDigest();
        address previous = UpgradeableBeacon(factory.getPairBeacon()).implementation();

        live.swapPairImplementation();

        assertTrue(UpgradeableBeacon(factory.getPairBeacon()).implementation() != previous, "the beacon moved");
        assertEq(live.pairStateDigest(), state, "the state reads differently behind the new implementation");
        assertEq(live.pairImplementationSwaps(), 1, "one swap");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapPairImplementation_thenEveryPositionExits_andNothingIsLeftOwed() public {
        _tour();
        live.swapPairImplementation();
        live.warpAndAccrue(1 days);

        live.windDown(0);

        assertEq(live.closedRoundsIncomplete(), 0, "an exit was refused behind the new implementation");
        assertEq(live.closedResiduesAfterAWindDown(), 0, "a claim outlived the wind-down");
        assertGt(live.closedLoansRepaid(), 0, "no loan was repaid");
        assertGt(live.closedOrdersExited(), 0, "no order was exited");
        assertGt(live.closedPositionsClosed(), 0, "no liquidity position was closed");
        assertGt(live.closedSuppliesWithdrawn(), 0, "no supply was withdrawn");
        assertEq(live.closedLpBurns(), 1, "the shares were not burned");
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        assertEq(l0.totalBorrowed + l1.totalBorrowed, 0, "a debt outlived the wind-down");
        assertEq(uint256(l0.collateralBalance) + l1.collateralBalance, 0, "collateral outlived the wind-down");
        assertEq(uint256(l0.orderBalance) + l1.orderBalance, 0, "order escrow outlived the wind-down");
        assertEq(uint256(l0.supplyBalance) + l1.supplyBalance, 0, "a lender's principal outlived the wind-down");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapPairImplementation_thenTheSameEntriesLandAgain() public {
        _tour();
        uint256 loans = live.loansOpened();
        uint256 orders = live.ordersPlaced();

        live.swapPairImplementation();
        live.warpAndAccrue(1 hours);
        live.placeLimitOrder(true, false, 9, 20_000e18);
        live.openLoan(false, 100_001e18, 30);
        live.swapExactIn(true, 10_000e18);
        live.mintLiquidity(50_000e18);

        assertEq(live.ordersPlaced(), orders + 1, "an order did not land behind the new implementation");
        assertEq(live.loansOpened(), loans + 1, "a loan did not open behind the new implementation");
        assertEq(live.lpMints(), 2, "a mint did not land behind the new implementation");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapFactoryImplementation_keepsTheRegistryAndTheRoles_andItsSettersStillReachThePair() public {
        _tour();
        bytes32 state = live.factoryStateDigest();

        live.swapFactoryImplementation();

        assertEq(live.factoryStateDigest(), state, "the factory's state reads differently");
        assertEq(live.factoryImplementationSwaps(), 1, "one swap");
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setBorrowLimitBps(8000, only);
        assertEq(_pairViews().getBorrowLimitBps(), 8000, "a setter of the new factory did not reach the pair");
        factory.pause(1, only);
        assertEq(_pairViews().getPausedMask(), 1, "a pause of the new factory did not reach the pair");
        factory.unpause(1, only);
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_swapBothImplementations_twiceEach_theStateNeverMoves() public {
        _tour();
        bytes32 pairState = live.pairStateDigest();
        bytes32 factoryState = live.factoryStateDigest();

        live.swapPairImplementation();
        live.swapFactoryImplementation();
        live.swapPairImplementation();
        live.swapFactoryImplementation();

        assertEq(live.pairStateDigest(), pairState, "the pair's state moved");
        assertEq(live.factoryStateDigest(), factoryState, "the factory's state moved");
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_everyIdentityHoldsAcrossImplementationSwaps() public {
        _walk(31, 96, 16);
        live.swapPairImplementation();
        live.swapFactoryImplementation();
        live.windDown(0);
        _assertAlongTheWalk();
        assertGt(live.pairImplementationSwaps(), 1, "the walk never swapped the pair's implementation");
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        live = new LiveSwapHandler(pair, token0, token1, factory, owner);
        handler_ = live;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        selectors_ = new bytes4[](base.length + 4);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        selectors_[base.length] = ClosedSystemActions.windDown.selector;
        selectors_[base.length + 1] = ImplementationSwapActions.swapPairImplementation.selector;
        selectors_[base.length + 2] = ImplementationSwapActions.swapPairImplementation.selector;
        selectors_[base.length + 3] = ImplementationSwapActions.swapFactoryImplementation.selector;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        assertEq(live.closedResiduesAfterAWindDown(), 0, "a claim outlived a wind-down no exit of which was refused");
    }

    function _tour() internal {
        live.swapExactIn(true, 30_000e18);
        live.placeLimitOrder(true, false, 5, 10_000e18);
        live.placeLimitOrder(false, true, 7, 10_000e18);
        live.supplyLend(true, 50_000e18);
        live.supplyLend(false, 50_000e18);
        live.openLoan(false, 200_001e18, 40);
        live.openLoan(true, 200_000e18, 40);
        live.placeLiquidityPosition(0, 1, 10_000e18);
        live.mintLiquidity(100_000e18);
        live.warpAndAccrue(1 days);
        live.swapExactIn(false, 60_000e18);
        live.transferLoanToDelegate(0);
        assertEq(live.loansOpened(), 2, "the tour opened a loan on either side");
        assertEq(live.ordersPlaced(), 2, "the tour placed both orders");
        assertEq(live.liquidityDeposits(), 1, "the tour placed a liquidity position");
        assertEq(live.lpMints(), 1, "the tour minted shares");
        assertEq(live.loanTransfers(), 1, "the tour moved a loan to the delegate");
    }
}
