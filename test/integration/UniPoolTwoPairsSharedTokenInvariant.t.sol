// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { CommonBase } from "forge-std/Base.sol";
import { StdAssertions } from "forge-std/StdAssertions.sol";
import { StdUtils } from "forge-std/StdUtils.sol";
import { console } from "forge-std/console.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

contract CrossPairWitness {
    mapping(address => bytes32) public digestOf;
    uint256 public crossTalk;
    address public firstPairMoved;
    bytes4 public firstMover;

    function store(address pair, bytes32 digest) external {
        digestOf[pair] = digest;
    }

    function report(address pair, bytes4 action) external {
        if (crossTalk == 0) (firstPairMoved, firstMover) = (pair, action);
        crossTalk++;
    }
}

contract PairSideDriver is UniPoolPairInvariantHandler {
    CrossPairWitness internal witness;
    PairSideDriver public other;

    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        CrossPairWitness crossWitness
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        witness = crossWitness;
    }

    function meet(PairSideDriver peer) external {
        other = peer;
        sync();
    }

    function sync() public {
        _judgeLedgers();
        witness.store(address(pair), stateDigest());
    }

    function pairAddress() external view returns (address pair_) {
        pair_ = address(pair);
    }

    function stateDigest() public view returns (bytes32 digest_) {
        bytes32 ledgers = keccak256(
            abi.encode(pair.ledger0(), pair.ledger1(), token0.balanceOf(address(pair)), token1.balanceOf(address(pair)))
        );
        bytes32 books = keccak256(
            abi.encode(
                pairViews.getLPSupply(),
                pairViews.getNextOrderId(),
                pairViews.getNextLoanId(),
                pairViews.getPausedMask()
            )
        );
        digest_ = keccak256(abi.encode(ledgers, books, _curveDigest(), _oracleDigest()));
    }

    function _curveDigest() internal view returns (bytes32 digest_) {
        (,, uint256 priceScale, uint256 d,,) = pairViews.getCurveParams();
        digest_ = keccak256(abi.encode(priceScale, d));
    }

    function _oracleDigest() internal view returns (bytes32 digest_) {
        (uint256 oracle, uint256 lastPrices, uint64 priceTimestamp, uint256 xcpProfit, uint256 virtualPrice) =
            pairViews.getOracleState();
        digest_ = keccak256(abi.encode(oracle, lastPrices, priceTimestamp, xcpProfit, virtualPrice));
    }

    function _snap() internal override {
        super._snap();
        sync();
        if (address(other) == address(0)) return;
        address otherPair = other.pairAddress();
        if (witness.digestOf(otherPair) != other.stateDigest()) witness.report(otherPair, msg.sig);
    }
}

contract CrossPairActions is CommonBase, StdAssertions, StdUtils {
    bytes4 internal constant PANIC = 0x4e487b71;
    uint160 internal constant FIRST_DEFAULT_COLLECTOR = 0xD0D0000;

    UniPoolFactory internal factory;
    address internal admin;
    CrossPairWitness internal witness;
    PairSideDriver internal first;
    PairSideDriver internal second;
    IUniPoolPair internal firstPair;
    IUniPoolPair internal secondPair;
    MockERC20 internal outer0;
    MockERC20 internal shared;
    MockERC20 internal outer1;

    uint256 public chainedSwaps;
    uint256 public chainedSwapsOfBothLegs;
    uint256 public settingsOnBothPairs;
    uint256 public settingsOnOnePair;
    uint256 public factoryDefaultsSet;

    constructor(
        UniPoolFactory pairFactory,
        address factoryAdmin,
        CrossPairWitness crossWitness,
        PairSideDriver firstDriver,
        PairSideDriver secondDriver,
        MockERC20[3] memory tokens
    ) {
        (factory, admin, witness, first, second) = (pairFactory, factoryAdmin, crossWitness, firstDriver, secondDriver);
        firstPair = IUniPoolPair(firstDriver.pairAddress());
        secondPair = IUniPoolPair(secondDriver.pairAddress());
        (outer0, shared, outer1) = (tokens[0], tokens[1], tokens[2]);
        for (uint256 i; i < 3; ++i) {
            tokens[i].approve(address(firstPair), type(uint256).max);
            tokens[i].approve(address(secondPair), type(uint256).max);
        }
    }

    function swapThroughBoth(bool forward, uint256 amountSeed) external {
        (IUniPoolPair entry, IUniPoolPair exit) = forward ? (firstPair, secondPair) : (secondPair, firstPair);
        MockERC20 tokenIn = forward ? outer0 : outer1;
        (uint256 r0, uint256 r1) = entry.getReserves();
        uint256 amountIn = bound(amountSeed, 1e15, (forward ? r0 : r1) / 20);
        tokenIn.mint(address(this), amountIn);
        uint256 sharedBefore = shared.balanceOf(address(this));
        chainedSwaps++;
        if (_swap(entry, !forward, amountIn)) {
            uint256 received = shared.balanceOf(address(this)) - sharedBefore;
            if (received != 0 && _swap(exit, !forward, received)) {
                assertEq(
                    shared.balanceOf(address(this)), sharedBefore, "the second leg took other than the first's output"
                );
                chainedSwapsOfBothLegs++;
            }
        }
        first.sync();
        second.sync();
    }

    function setOnBothPairs(uint256 seed) external {
        uint16 limit = uint16(bound(seed, 5000, 9500));
        IUniPoolPair[] memory both = new IUniPoolPair[](2);
        (both[0], both[1]) = (firstPair, secondPair);
        vm.prank(admin);
        factory.setBorrowLimitBps(limit, both);
        assertEq(firstPair.getBorrowLimitBps(), limit, "a setter on both pairs missed the first");
        assertEq(secondPair.getBorrowLimitBps(), limit, "a setter on both pairs missed the second");
        settingsOnBothPairs++;
        first.sync();
        second.sync();
    }

    function setOnOnePair(bool onFirst, uint256 seed) external {
        (IUniPoolPair target, IUniPoolPair bystander) = onFirst ? (firstPair, secondPair) : (secondPair, firstPair);
        (PairSideDriver targetDriver, PairSideDriver bystanderDriver) = onFirst ? (first, second) : (second, first);
        uint16 lendBorrow = uint16(bound(seed, 0, 10_000));
        uint16 bystanderHad = bystander.getLendBorrowBps();
        IUniPoolPair[] memory one = new IUniPoolPair[](1);
        one[0] = target;
        vm.prank(admin);
        factory.setLendBorrowBps(lendBorrow, one);
        assertEq(target.getLendBorrowBps(), lendBorrow, "a setter on one pair did not reach it");
        assertEq(bystander.getLendBorrowBps(), bystanderHad, "a setter on one pair reached the other");
        _expectUntouched(bystanderDriver);
        settingsOnOnePair++;
        targetDriver.sync();
    }

    function setFactoryDefaults(uint256 seed) external {
        address collectorOfFirst = firstPair.getFeeCollector();
        address collectorOfSecond = secondPair.getFeeCollector();
        address next = address(FIRST_DEFAULT_COLLECTOR + uint160(seed % 3));
        vm.prank(admin);
        factory.setFeeCollector(next, new IUniPoolPair[](0));
        assertEq(factory.getFeeCollector(), next, "the factory default did not change");
        assertEq(firstPair.getFeeCollector(), collectorOfFirst, "a factory default reached the first pair");
        assertEq(secondPair.getFeeCollector(), collectorOfSecond, "a factory default reached the second pair");
        _expectUntouched(first);
        _expectUntouched(second);
        factoryDefaultsSet++;
    }

    function _swap(IUniPoolPair target, bool isToken0Out, uint256 amountIn) internal returns (bool landed_) {
        try target.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        ) {
            landed_ = true;
        } catch (bytes memory err) {
            if (err.length >= 4 && bytes4(err) == PANIC) {
                assembly ("memory-safe") {
                    revert(add(err, 0x20), mload(err))
                }
            }
        }
    }

    function _expectUntouched(PairSideDriver driver) internal {
        address target = driver.pairAddress();
        if (witness.digestOf(target) != driver.stateDigest()) witness.report(target, msg.sig);
    }
}

struct PairSide {
    UniPoolPairFillHarness pair;
    PairSideDriver driver;
    MockERC20 token0;
    MockERC20 token1;
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 64
contract UniPoolTwoPairsSharedTokenInvariantTest is UniPoolPairStatefulWalk {
    CrossPairWitness internal witness;
    CrossPairActions internal cross;
    MockERC20 internal thirdToken;
    PairSide internal first;
    PairSide internal second;

    function setUp() public override {
        super.setUp();
        first = PairSide({ pair: pair, driver: PairSideDriver(address(handler)), token0: token0, token1: token1 });
        _createTheSecondPair();
        first.driver.meet(second.driver);
        second.driver.meet(first.driver);
        cross = new CrossPairActions(factory, owner, witness, first.driver, second.driver, [token0, token1, thirdToken]);
        targetContract(address(second.driver));
        targetSelector(FuzzSelector({ addr: address(second.driver), selectors: _handlerSelectors() }));
        targetContract(address(cross));
        targetSelector(FuzzSelector({ addr: address(cross), selectors: _crossSelectors() }));
        _register(CrossPairActions.swapThroughBoth.selector, "bu");
        _register(CrossPairActions.setOnBothPairs.selector, "u");
        _register(CrossPairActions.setOnOnePair.selector, "bu");
        _register(CrossPairActions.setFactoryDefaults.selector, "u");
    }

    function invariant_bothPairsStayBackedOnTheirSharedToken_andNoActionOnOneMovesTheOther() public {
        _assertBothPairs();
    }

    function afterInvariant() external view override {
        console.log("chained swaps / of both legs:", cross.chainedSwaps(), cross.chainedSwapsOfBothLegs());
        console.log("settings on both pairs / on one:", cross.settingsOnBothPairs(), cross.settingsOnOnePair());
        console.log("loans on the first / second pair:", first.driver.loansOpened(), second.driver.loansOpened());
        console.log("orders on the first / second pair:", first.driver.ordersPlaced(), second.driver.ordersPlaced());
    }

    function test_setUp_theSharedTokenIsToken1OfOnePairAndToken0OfTheOther() public view {
        (IERC20 a0, IERC20 a1) = IUniPoolPair(address(first.pair)).getTokens();
        (IERC20 b0, IERC20 b1) = IUniPoolPair(address(second.pair)).getTokens();
        assertEq(address(a1), address(b0), "the shared token is token1 of the first pair and token0 of the second");
        assertTrue(address(a0) != address(b1), "the outer tokens differ");
        assertTrue(factory.isPair(address(second.pair)), "the factory created the second pair");
        assertEq(factory.getAllPairsLength(), 2, "two pairs");
        assertEq(witness.crossTalk(), 0, "no cross talk at the start");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_tour_bothPairsTradeLendAndBorrowTheSharedToken_andEachStaysBacked() public {
        _tourOf(first.driver);
        _tourOf(second.driver);
        cross.swapThroughBoth(true, 20_000e18);
        cross.swapThroughBoth(false, 10_000e18);
        cross.setOnBothPairs(8000);
        cross.setOnOnePair(true, 7000);
        cross.setOnOnePair(false, 6000);
        cross.setFactoryDefaults(1);
        first.driver.warpAndAccrue(1 days);
        second.driver.repayLoan(0, type(uint256).max);
        first.driver.repayLoan(0, type(uint256).max);

        assertEq(cross.chainedSwapsOfBothLegs(), 2, "a chained swap lost a leg");
        assertEq(first.driver.loansOpened(), 2, "the first pair lent on both sides");
        assertEq(second.driver.loansOpened(), 2, "the second pair lent on both sides");
        assertEq(first.driver.loanRepays() + second.driver.loanRepays(), 2, "a repay was refused");
        _assertBothPairs();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_actions_onOnePair_leaveTheOthersStateWhereItWas() public {
        _tourOf(second.driver);
        bytes32 untouched = second.driver.stateDigest();
        uint256 sharedHeld = token1.balanceOf(address(second.pair));

        _tourOf(first.driver);
        first.driver.warpAndAccrue(1 days);
        first.driver.crashPastTheLowestLoan(false);
        first.driver.liquidateSome(25);

        assertEq(second.driver.stateDigest(), untouched, "the first pair's actions moved the second pair's state");
        assertEq(token1.balanceOf(address(second.pair)), sharedHeld, "or its balance of the shared token");
        assertEq(witness.crossTalk(), 0, "the witness saw cross talk");
        _assertBothPairs();
    }

    /// forge-config: default.isolate = false
    function test_lentExitFence_aLoanOfTheSharedTokenOnOnePair_doesNotHoldItsLendersOnTheOther() public {
        token1.mint(maker, 200_000e18);
        vm.startPrank(maker);
        token1.approve(address(first.pair), type(uint256).max);
        token1.approve(address(second.pair), type(uint256).max);
        first.pair.lendAssets(false, 50_000e18, address(0));
        second.pair.lendAssets(true, 50_000e18, address(0));
        vm.stopPrank();
        (, uint128 sharesOnFirst,) = IUniPoolPair(address(first.pair)).getSupplyPosition(maker, false);
        (, uint128 sharesOnSecond,) = IUniPoolPair(address(second.pair)).getSupplyPosition(maker, true);
        assertGt(sharesOnFirst, 0, "the maker lends the shared token on the first pair");
        assertGt(sharesOnSecond, 0, "and on the second");

        _openToken1Loan(borrower, 2000e18, 2);

        vm.prank(maker);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentExitAfterDebt.selector);
        first.pair.unlendShares(false, sharesOnFirst, address(0));

        uint256 held = token1.balanceOf(maker);
        vm.prank(maker);
        second.pair.unlendShares(true, sharesOnSecond, address(0));
        assertGt(token1.balanceOf(maker), held, "the other pair paid its lender in the transaction of the loan");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_bothPairsStayBackedAndIndependent() public {
        _walk(61, 128, 16);
        assertGt(cross.chainedSwaps(), 0, "the walk never chained a swap through both pairs");
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        witness = new CrossPairWitness();
        handler_ = new PairSideDriver(pair, token0, token1, witness);
    }

    function _pick(uint256 word) internal view override returns (address target_, bytes4 action_) {
        uint256 draw = (word >> 248) % 10;
        if (draw == 9) {
            bytes4[] memory crossed = _crossSelectors();
            return (address(cross), crossed[word % crossed.length]);
        }
        bytes4[] memory actions = _handlerSelectors();
        target_ = draw % 2 == 0 ? address(first.driver) : address(second.driver);
        action_ = actions[word % actions.length];
    }

    function _crossSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](6);
        selectors_[0] = CrossPairActions.swapThroughBoth.selector;
        selectors_[1] = CrossPairActions.swapThroughBoth.selector;
        selectors_[2] = CrossPairActions.swapThroughBoth.selector;
        selectors_[3] = CrossPairActions.setOnBothPairs.selector;
        selectors_[4] = CrossPairActions.setOnOnePair.selector;
        selectors_[5] = CrossPairActions.setFactoryDefaults.selector;
    }

    function _createTheSecondPair() internal {
        thirdToken = new MockERC20("Mock C", "MCKC");
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token1.mint(owner, genesis0);
        thirdToken.mint(owner, genesis1);
        thirdToken.approve(address(factory), type(uint256).max);
        (IUniPoolPair created,) = createOpenPairWithConfig(
            factory,
            address(token1),
            address(thirdToken),
            _tier(),
            genesis0,
            genesis1,
            lp,
            atMinTickBuffer(factory, _tier(), _pairConfig())
        );
        vm.prank(address(factory));
        created.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = created;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
        UniPoolPairFillHarness harness = UniPoolPairFillHarness(address(created));
        PairSideDriver driver = new PairSideDriver(harness, token1, thirdToken, witness);
        IERC20 shares = lpOf(address(created));
        uint256 seededShares = shares.balanceOf(lp) / 2;
        vm.prank(lp);
        shares.transfer(address(driver), seededShares);
        second = PairSide({ pair: harness, driver: driver, token0: token1, token1: thirdToken });
    }

    function _tourOf(PairSideDriver driver) internal {
        driver.swapExactIn(true, 30_000e18);
        driver.placeLimitOrder(true, false, 5, 10_000e18);
        driver.placeLimitOrder(false, true, 7, 10_000e18);
        driver.supplyLend(true, 50_000e18);
        driver.supplyLend(false, 50_000e18);
        driver.openLoan(false, 200_001e18, 40);
        driver.openLoan(true, 200_000e18, 40);
        driver.mintLiquidity(100_000e18);
        driver.warpAndAccrue(1 hours);
        driver.swapExactIn(false, 60_000e18);
    }

    function _assertAlongTheWalk() internal override {
        _assertBothPairs();
    }

    function _assertBothPairs() internal {
        _use(second);
        _assertEveryStatefulIdentity();
        _use(first);
        _assertEveryStatefulIdentity();
        if (witness.crossTalk() != 0) {
            console.log("first pair moved by an action elsewhere:", witness.firstPairMoved());
            console.log("the action:", vm.toString(abi.encodePacked(witness.firstMover())));
        }
        assertEq(witness.crossTalk(), 0, "an action on one pair moved the state of the other");
    }

    function _use(PairSide memory side) internal {
        (pair, handler, token0, token1) = (side.pair, side.driver, side.token0, side.token1);
    }
}
