// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { ExecBucket, LoanId, TickData } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { lpHeldBy, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { SealableMintToken } from "../utils/SealableMintToken.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { BucketKey, LoanTickKey, UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using OrderBook for IUniPoolPair;

abstract contract UniPoolPairStatefulEnvironment is UniPoolPairStatefulWalk {
    function invariant_everyIdentityHoldsInThisEnvironment() public view {
        _assertEveryStatefulIdentity();
    }

    function test_walk_everyIdentityHoldsInThisEnvironment() public {
        _walk(_walkSeed(), 96, 16);
    }

    function test_tour_everyActionFamilyLandsInThisEnvironment() public {
        handler.swapExactIn(true, _amount1(15_000));
        handler.placeLimitOrder(true, false, 5, _amount0(10_000));
        handler.placeLimitOrder(false, false, 5, _amount1(5000));
        handler.placeLimitOrder(true, true, 9, _amount0(10_000));
        handler.supplyLend(true, _amount0(50_000));
        handler.supplyLend(false, _amount1(50_000));
        handler.openLoan(false, _amount1(100_000) + 1, 40);
        handler.openLoan(true, _amount0(200_000), 40);
        handler.placeLiquidityPosition(0, 1, _amount0(10_000));
        handler.mintLiquidity(_amount0(100_000));
        handler.warpAndAccrue(1 days);
        handler.swapExactIn(false, _amount0(60_000));
        handler.swapExactIn(true, _amount1(15_000));
        handler.fillWall(0, _amount1(2000));
        handler.repayLoan(0, type(uint256).max);
        handler.burnLiquidity(lpOf(address(pair)).balanceOf(address(handler)) / 10);
        handler.distributeFees(0);

        assertEq(handler.loansOpened(), 2, "a loan on either side opens in this environment");
        assertGe(handler.ordersPlaced(), 2, "orders on either side rest in this environment");
        assertEq(handler.liquidityDeposits(), 1, "a liquidity position rests in this environment");
        assertEq(handler.lpMints(), 1, "a mint lands in this environment");
        assertEq(handler.lpBurns(), 1, "a burn lands in this environment");
        assertEq(handler.loanRepays(), 1, "a repay lands in this environment");
        _assertEveryStatefulIdentity();
    }

    function test_setUp_thePairIsCreatedOnThisEnvironmentsTokens() public view {
        (uint8 decimals0, uint8 decimals1) = _decimals();
        assertEq(token0.decimals(), decimals0, "token0's decimals");
        assertEq(token1.decimals(), decimals1, "token1's decimals");
        (,,,, uint64 precision0, uint64 precision1) = _pairViews().getCurveParams();
        assertEq(precision0, 10 ** (18 - decimals0), "the pair's token0 precision");
        assertEq(precision1, 10 ** (18 - decimals1), "the pair's token1 precision");
        (uint256 reserve0, uint256 reserve1) = _pairViews().getReserves();
        assertEq(reserve0, 2_000_000 * 10 ** decimals0, "two million of token0 at genesis");
        assertEq(reserve1, 1_000_000 * 10 ** decimals1, "one million of token1 at genesis");
    }

    function _decimals() internal pure virtual returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 18);
    }

    function _walkSeed() internal pure virtual returns (uint256 seed_) {
        seed_ = 51;
    }

    function _amount0(uint256 whole) internal pure returns (uint256 amount_) {
        (uint8 decimals0,) = _decimals();
        amount_ = whole * 10 ** decimals0;
    }

    function _amount1(uint256 whole) internal pure returns (uint256 amount_) {
        (, uint8 decimals1) = _decimals();
        amount_ = whole * 10 ** decimals1;
    }

    function _genesis() internal pure override returns (uint128 amount0_, uint128 amount1_) {
        (uint8 decimals0, uint8 decimals1) = _decimals();
        (amount0_, amount1_) = (uint128(2_000_000 * 10 ** decimals0), uint128(1_000_000 * 10 ** decimals1));
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        (uint8 decimals0, uint8 decimals1) = _decimals();
        SealableMintToken low = new SealableMintToken("Cell A", "CELA", decimals0);
        SealableMintToken high = new SealableMintToken("Cell B", "CELB", decimals1);
        while (address(high) < address(low)) {
            high = new SealableMintToken("Cell B", "CELB", decimals1);
        }
        (a_, b_) = (MockERC20(address(low)), MockERC20(address(high)));
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulSixByEighteenTest is UniPoolPairStatefulEnvironment {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (6, 18);
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulEighteenBySixTest is UniPoolPairStatefulEnvironment {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (18, 6);
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 52;
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulEightBySixTest is UniPoolPairStatefulEnvironment {
    function _decimals() internal pure override returns (uint8 decimals0_, uint8 decimals1_) {
        (decimals0_, decimals1_) = (8, 6);
    }

    function _walkSeed() internal pure override returns (uint256 seed_) {
        seed_ = 53;
    }
}

contract SharedIndexWitness {
    uint256 public supplyIndex0;
    uint256 public supplyIndex1;
    uint256 public multiplier0;
    uint256 public multiplier1;
    uint256 public settles;

    function settle(uint256 index0, uint256 index1, uint256 m0, uint256 m1)
        external
        returns (uint256 was0_, uint256 was1_, uint256 wasM0_, uint256 wasM1_)
    {
        (was0_, was1_, wasM0_, wasM1_) = (supplyIndex0, supplyIndex1, multiplier0, multiplier1);
        (supplyIndex0, supplyIndex1, multiplier0, multiplier1) = (index0, index1, m0, m1);
        settles++;
    }
}

contract SharedPairDriver is UniPoolPairInvariantHandler {
    SharedIndexWitness internal witness;

    constructor(
        UniPoolPairFillHarness harness,
        MockERC20 mockToken0,
        MockERC20 mockToken1,
        SharedIndexWitness sharedWitness
    ) UniPoolPairInvariantHandler(harness, mockToken0, mockToken1) {
        witness = sharedWitness;
        if (sharedWitness.settles() == 0) {
            Ledger memory l0 = pair.ledger0();
            Ledger memory l1 = pair.ledger1();
            sharedWitness.settle(l0.supplyIndex, l1.supplyIndex, l0.interestMultiplier, l1.interestMultiplier);
        }
    }

    function _snap() internal override {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        (uint256 was0, uint256 was1, uint256 wasM0, uint256 wasM1) =
            witness.settle(l0.supplyIndex, l1.supplyIndex, l0.interestMultiplier, l1.interestMultiplier);
        assertGe(l0.supplyIndex, was0, "supply index L0 decreased under two drivers");
        assertGe(l1.supplyIndex, was1, "supply index L1 decreased under two drivers");
        if (l0.interestMultiplier < wasM0) {
            assertEq(l0.interestMultiplier, RAY, "M0 decreased to a non-RAY value under two drivers");
        }
        if (l1.interestMultiplier < wasM1) {
            assertEq(l1.interestMultiplier, RAY, "M1 decreased to a non-RAY value under two drivers");
        }
        _assertAccrualClockAndResets(l0, l1);
        fillClaimsHighWater =
            FixedPointMathLib.max(fillClaimsHighWater, FixedPointMathLib.max(l0.fillClaimsOwed, l1.fillClaimsOwed));
        frontedHighWater =
            FixedPointMathLib.max(frontedHighWater, FixedPointMathLib.max(l0.frontedYield, l1.frontedYield));
    }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 64
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulTwoDriversTest is UniPoolPairStatefulEnvironment {
    SharedIndexWitness internal witness;
    SharedPairDriver internal second;

    function setUp() public override {
        super.setUp();
        second = new SharedPairDriver(pair, token0, token1, witness);
        targetContract(address(second));
        targetSelector(FuzzSelector({ addr: address(second), selectors: _secondSelectors() }));
    }

    function afterInvariant() external view override {
        console.log("first driver loans / orders:", handler.loansOpened(), handler.ordersPlaced());
        console.log("second driver loans / orders:", second.loansOpened(), second.ordersPlaced());
        console.log(
            "buckets of the first / second / both:", handler.bucketCount(), second.bucketCount(), _buckets().length
        );
    }

    function test_twoDrivers_shareAnOrderTickALoanTickAndTheSupply_andEveryIdentityHolds() public {
        handler.placeLimitOrder(true, false, 5, 10_000e18);
        second.placeLimitOrder(true, false, 5, 20_000e18);
        handler.supplyLend(false, 50_000e18);
        second.supplyLend(false, 70_000e18);
        handler.openLoan(false, 200_001e18, 40);
        second.openLoan(false, 100_001e18, 40);
        assertEq(handler.ordersPlaced() + second.ordersPlaced(), 2, "both orders rest");
        assertEq(handler.loansOpened() + second.loansOpened(), 2, "both loans are open");
        assertEq(handler.bucketCount(), 1, "the first driver joined one bucket");
        assertEq(second.bucketCount(), 1, "the second driver joined one bucket");
        assertEq(_buckets().length, 1, "it is the same bucket");
        assertEq(_loanTicks().length, 1, "and both loans stand on one tick");
        _assertEveryStatefulIdentity();

        handler.warpAndAccrue(1 days);
        second.swapExactIn(true, 200_000e18);
        handler.collectLimitOrder(0);
        second.collectLimitOrder(0);
        second.repayLoan(0, type(uint256).max);
        handler.warpAndAccrue(1 days);
        handler.repayLoan(0, type(uint256).max);
        second.supplyUnlend(false, type(uint256).max);
        handler.supplyUnlend(false, type(uint256).max);

        assertEq(handler.loanRepays() + second.loanRepays(), 2, "both loans are repaid");
        assertGt(handler.ordersCollected() + second.ordersCollected(), 0, "no maker collected the shared fill");
        _assertEveryStatefulIdentity();
    }

    function test_twoDrivers_oneResetsTheInterestMultiplier_theOtherIsNotFooledByIt() public {
        handler.openLoan(false, 200_001e18, 40);
        handler.warpAndAccrue(30 days);
        second.warpAndAccrue(1);
        uint256 grown = pair.ledger1().interestMultiplier;
        assertGt(grown, RAY, "the multiplier grew under the first driver's loan");

        handler.repayLoan(0, type(uint256).max);
        second.openLoan(false, 100_001e18, 40);
        second.warpAndAccrue(1 hours);
        handler.warpAndAccrue(1);

        uint256 regrown = pair.ledger1().interestMultiplier;
        assertLt(regrown, grown, "the multiplier restarted below where the first driver last saw it");
        assertGt(regrown, RAY, "and grew again under the second driver's loan");
        assertEq(witness.multiplier1(), regrown, "the shared witness holds what the last action left");
        _assertEveryStatefulIdentity();
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        witness = new SharedIndexWitness();
        handler_ = new SharedPairDriver(pair, token0, token1, witness);
    }

    function _pick(uint256 word) internal view override returns (address target_, bytes4 action_) {
        if (word >> 255 == 0) return super._pick(word);
        bytes4[] memory actions = _secondSelectors();
        (target_, action_) = (address(second), actions[word % actions.length]);
    }

    function _secondSelectors() internal pure returns (bytes4[] memory selectors_) {
        selectors_ = new bytes4[](22);
        selectors_[0] = UniPoolPairInvariantHandler.warpAndAccrue.selector;
        selectors_[1] = UniPoolPairInvariantHandler.swapExactIn.selector;
        selectors_[2] = UniPoolPairInvariantHandler.placeLimitOrder.selector;
        selectors_[3] = UniPoolPairInvariantHandler.cancelLimitOrder.selector;
        selectors_[4] = UniPoolPairInvariantHandler.collectLimitOrder.selector;
        selectors_[5] = UniPoolPairInvariantHandler.fillWall.selector;
        selectors_[6] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[7] = UniPoolPairInvariantHandler.repayLoan.selector;
        selectors_[8] = UniPoolPairInvariantHandler.toggleCollateralLend.selector;
        selectors_[9] = UniPoolPairInvariantHandler.supplyLend.selector;
        selectors_[10] = UniPoolPairInvariantHandler.supplyUnlend.selector;
        selectors_[11] = UniPoolPairInvariantHandler.supplyUnlendAssets.selector;
        selectors_[12] = UniPoolPairInvariantHandler.supplyLendShares.selector;
        selectors_[13] = UniPoolPairInvariantHandler.liquidateSome.selector;
        selectors_[14] = UniPoolPairInvariantHandler.mintLiquidity.selector;
        selectors_[15] = UniPoolPairInvariantHandler.burnLiquidity.selector;
        selectors_[16] = UniPoolPairInvariantHandler.openLoanBatch.selector;
        selectors_[17] = UniPoolPairInvariantHandler.placeLimitOrderBatch.selector;
        selectors_[18] = UniPoolPairInvariantHandler.exitLimitOrderBatch.selector;
        selectors_[19] = UniPoolPairInvariantHandler.moveLoan.selector;
        selectors_[20] = UniPoolPairInvariantHandler.openLoan.selector;
        selectors_[21] = UniPoolPairInvariantHandler.placeLimitOrder.selector;
    }

    function _assertFillClaimsMatchBucketOutputOwed() internal view override {
        uint256 owedToken0;
        uint256 owedToken1;
        BucketKey[] memory keys = _buckets();
        for (uint256 i; i < keys.length; ++i) {
            BucketKey memory key = keys[i];
            ExecBucket memory bucket = key.inputIsToken0
                ? (key.isLent
                        ? pair.getExecBucket0AtVersion(key.tick, key.version)
                        : pair.getExecBucketDead0AtVersion(key.tick, key.version))
                : (key.isLent
                        ? pair.getExecBucket1AtVersion(key.tick, key.version)
                        : pair.getExecBucketDead1AtVersion(key.tick, key.version));
            if (key.inputIsToken0) owedToken1 += bucket.outputOwed;
            else owedToken0 += bucket.outputOwed;
        }
        assertEq(pair.ledger0().fillClaimsOwed, owedToken0, "fillClaimsOwed != both drivers' bucket outputOwed, token0");
        assertEq(pair.ledger1().fillClaimsOwed, owedToken1, "fillClaimsOwed != both drivers' bucket outputOwed, token1");
    }

    function _assertScaledBorrowMatchesTickSlices() internal view override {
        (uint256 slices0, uint256 slices1,,) = _liveTickTotals();
        assertEq(pair.ledger0().scaledBorrow, slices0, "scaledBorrow != both drivers' live tick scaledDebt on token0");
        assertEq(pair.ledger1().scaledBorrow, slices1, "scaledBorrow != both drivers' live tick scaledDebt on token1");
    }

    function _assertLoanPresenceMatchesLowestTick() internal view override {
        (,, uint256 loans0, uint256 loans1) = _liveTickTotals();
        _assertLoanPresence(true, loans0, " on token0");
        _assertLoanPresence(false, loans1, " on token1");
    }

    function _assertLoanListOwnershipCoherent() internal view override {
        super._assertLoanListOwnershipCoherent();
        LoanId[] memory ids = second.loansOf(address(second));
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_pairViews().getLoan(ids[i]).owner, address(second), "a loan of the second driver changed hands");
        }
    }

    function _assertHeldOrdersOwnershipCoherent() internal view override {
        super._assertHeldOrdersOwnershipCoherent();
        uint256[] memory ids = second.ordersOf(address(second));
        for (uint256 i; i < ids.length; ++i) {
            assertEq(
                _pairViews().getOrder(ids[i]).owner, address(second), "an order of the second driver changed hands"
            );
        }
    }

    function _assertLpBalancesSumToTheSupply() internal view override {
        address[] memory holders = new address[](5);
        holders[0] = lp;
        holders[1] = address(handler);
        holders[2] = handler.delegateOwner();
        holders[3] = address(0xdead);
        holders[4] = address(second);
        assertEq(
            lpHeldBy(address(pair), holders), lpOf(address(pair)).totalSupply(), "LP balances != the pair's LP supply"
        );
    }

    function _liveTickTotals()
        internal
        view
        returns (uint256 slices0_, uint256 slices1_, uint256 loans0_, uint256 loans1_)
    {
        LoanTickKey[] memory keys = _loanTicks();
        for (uint256 i; i < keys.length; ++i) {
            LoanTickKey memory key = keys[i];
            if (_pairViews().getTickVersion(key.tick, key.isToken0) != key.version) continue;
            TickData memory data = key.isToken0
                ? _pairViews().getTickData0(key.tick, key.version)
                : _pairViews().getTickData1(key.tick, key.version);
            if (key.isToken0) {
                slices0_ += data.scaledDebt;
                loans0_ += data.loans;
            } else {
                slices1_ += data.scaledDebt;
                loans1_ += data.loans;
            }
        }
    }

    function _buckets() internal view returns (BucketKey[] memory keys_) {
        uint256 first = handler.bucketCount();
        uint256 both = first + second.bucketCount();
        keys_ = new BucketKey[](both);
        bytes32[] memory seen = new bytes32[](both);
        uint256 n;
        for (uint256 i; i < both; ++i) {
            BucketKey memory key = i < first ? handler.bucketAt(i) : second.bucketAt(i - first);
            bytes32 id = keccak256(abi.encode(key.inputIsToken0, key.isLent, key.tick, key.version));
            if (_seen(seen, n, id)) continue;
            seen[n] = id;
            keys_[n++] = key;
        }
        assembly ("memory-safe") {
            mstore(keys_, n)
        }
    }

    function _loanTicks() internal view returns (LoanTickKey[] memory keys_) {
        uint256 first = handler.loanTickCount();
        uint256 both = first + second.loanTickCount();
        keys_ = new LoanTickKey[](both);
        bytes32[] memory seen = new bytes32[](both);
        uint256 n;
        for (uint256 i; i < both; ++i) {
            LoanTickKey memory key = i < first ? handler.loanTickAt(i) : second.loanTickAt(i - first);
            bytes32 id = keccak256(abi.encode(key.isToken0, key.tick, key.version));
            if (_seen(seen, n, id)) continue;
            seen[n] = id;
            keys_[n++] = key;
        }
        assembly ("memory-safe") {
            mstore(keys_, n)
        }
    }

    function _seen(bytes32[] memory seen, uint256 count, bytes32 id) internal pure returns (bool seen_) {
        for (uint256 i; i < count; ++i) {
            if (seen[i] == id) return true;
        }
    }
}
