// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console2 } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { BorrowParams, LoanId, PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MAX_A, MAX_GAMMA, MIN_A, MIN_GAMMA, MIN_RAMP_TIME } from "../../src/libraries/CryptoSwapConstants.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { lpOf } from "../utils/LPToken.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import {
    defaultPairCreationConfig,
    logUniform,
    randomCurve,
    unguardedPairCreationConfig
} from "../utils/PairCreationConfig.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairWallSwapMatrixFixture } from "./UniPoolPairWallSwapMatrixFixture.t.sol";

contract UniPoolPairMintBurnVirtualPriceTest is UniPoolPairWallSwapMatrixFixture {
    using FixedPointMathLib for uint256;

    uint256 internal constant ONE = 1e18;
    uint256 internal constant CASES = 25;
    uint8 internal constant BURN_HALF = 0;
    uint8 internal constant BURN_THIRD = 1;
    uint8 internal constant MINT_TENTH = 2;
    uint8 internal constant MINT_QUARTER = 3;
    uint8 internal constant MINT_HALF = 4;
    uint8 internal constant MINT_DOUBLE = 5;
    uint256 internal constant AMOUNTS = 6;
    uint256 internal constant TRIALS_PER_OP = 2 * AMOUNTS;

    struct Case {
        uint64 ann;
        uint64 gamma;
        uint8 decimals0;
        uint8 decimals1;
        uint256 priceScale;
        uint256 value0;
        bool cheapFee;
        bool recentered;
        uint24 tier;
    }

    struct Checkpoint {
        uint256 virtualPrice;
        uint256 xcpProfit;
    }

    struct Trial {
        bool done;
        bool capped;
        bool offLattice;
        uint256 drop;
    }

    struct Tally {
        uint256 cases;
        uint256 trials;
        uint256 capped;
        uint256 offLattice;
        uint256 maxDrop;
    }

    function _matrixCase(uint256 i) internal pure returns (Case memory c_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256[5] memory scales = [uint256(1e18), 9e22, 1e27, 1e14, 1e9];
        (uint64 ann, uint64 gamma) = _matrixCurve(i);
        uint256 pick = (i / CURVES + i) % 5;
        c_ = Case({
            ann: ann,
            gamma: gamma,
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1],
            priceScale: scales[(i / 5) % 5],
            value0: ONE,
            cheapFee: (i / 2) % 2 == 1,
            recentered: (i / 4) % 2 == 1,
            tier: _matrixTier(i)
        });
    }

    function _fuzzCase(uint256 seed) internal pure returns (Case memory c_) {
        uint8[2][5] memory decimals = [[18, 18], [6, 18], [18, 6], [8, 18], [6, 6]];
        uint256 pick = (seed >> 8) % 5;
        (uint64 ann, uint64 gamma) = randomCurve(seed);
        c_ = Case({
            ann: ann,
            gamma: gamma,
            decimals0: decimals[pick][0],
            decimals1: decimals[pick][1],
            priceScale: logUniform(uint256(keccak256(abi.encode(seed, "scale"))), 1e6, 1e28),
            value0: logUniform(uint256(keccak256(abi.encode(seed, "value"))), 2e17, 1e20),
            cheapFee: (seed >> 24) % 2 == 1,
            recentered: (seed >> 88) % 2 == 1,
            tier: _matrixTier(seed >> 32)
        });
    }

    function _config(Case memory c, bool guarded) internal pure returns (PairCreationConfig memory config_) {
        config_ = guarded ? defaultPairCreationConfig() : unguardedPairCreationConfig();
        (config_.curve.ann, config_.curve.gamma) = (c.ann, c.gamma);
        config_.fees.burnFeePips = 0;
        if (c.cheapFee) (config_.fees.lpSwapFeePips, config_.fees.protocolSwapFeePips) = (1, 0);
    }

    function openCase(Case memory c, PairCreationConfig memory config) external {
        (token0, token1) = _orderedTokens(c.decimals0, c.decimals1);
        uint128 g0 = uint128(c.value0 / 10 ** (18 - c.decimals0));
        uint128 g1 =
            uint128((uint256(g0) * 10 ** (18 - c.decimals0)).fullMulDiv(ONE, c.priceScale) / 10 ** (18 - c.decimals1));
        token0.mint(owner, g0);
        token1.mint(owner, g1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), c.tier, g0, g1, lp, atMinTickBuffer(factory, c.tier, config)
        );
        pair = UniPoolPairFillHarness(address(p));
        (uint64 lnBase,,, uint16 rangeSize) = p.getTickGrid();
        grid = TickMath._buildGrid(lnBase, rangeSize);
    }

    function _open(Case memory c, PairCreationConfig memory config) internal returns (bool opened_) {
        for (uint256 k; k < 5; ++k) {
            try this.openCase(c, config) {
                if (c.recentered) _recenter();
                return true;
            } catch {
                c.value0 *= 1000;
            }
        }
    }

    function _recenter() internal {
        _swapIn(true, _reserveIn(true) / 20);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        _swapIn(false, _reserveIn(false) / 1e4 + 1);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.roll(vm.getBlockNumber() + 1);
        try factory.forceRepeg(_pairList()) returns (bool[] memory) { } catch { }
    }

    function _checkpoint() internal view returns (Checkpoint memory c_) {
        (,,, c_.xcpProfit, c_.virtualPrice) = _p().getOracleState();
    }

    function _swapIn(bool isToken0Out, uint256 amountIn) internal returns (bool ok_, bytes4 selector_) {
        if (amountIn == 0 || amountIn > type(uint128).max) return (false, bytes4(0));
        _tokenIn(isToken0Out).mint(arb, amountIn);
        vm.startPrank(arb);
        _tokenIn(isToken0Out).approve(address(pair), type(uint256).max);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: isToken0Out, to: arb, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
    }

    function _burnShare(uint256 num, uint256 den) internal returns (bool ok_) {
        uint256 amount = lpOf(address(pair)).balanceOf(lp) * num / den;
        if (amount == 0) return false;
        vm.recordLogs();
        vm.prank(lp);
        try pair.burn(amount, lp) {
            ok_ = true;
        } catch { }
    }

    function _mintShare(address who, uint256 num, uint256 den)
        internal
        returns (bool ok_, uint256 deposit0_, uint256 deposit1_)
    {
        (uint256 basis0, uint256 basis1) = _p().getMintBasis();
        (deposit0_, deposit1_) = (basis0 * num / den, basis1 * num / den);
        if (deposit0_ == 0 || deposit1_ == 0) return (false, 0, 0);
        token0.mint(who, deposit0_);
        token1.mint(who, deposit1_);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        try pair.mint(uint128(deposit0_), uint128(deposit1_), who, "") {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    function _previewSelector() internal view returns (bytes4 selector_) {
        try _p().previewRepeg() returns (bool, uint256, uint256, bool, uint256, uint256, uint256) { }
        catch (bytes memory err) {
            selector_ = bytes4(err);
            if (selector_ == bytes4(0)) selector_ = bytes4(0xffffffff);
        }
    }

    function _forceRepegBooks() internal returns (bytes4 selector_, uint256 booked_) {
        uint256 snapshot = vm.snapshotState();
        try factory.forceRepeg(_pairList()) returns (bool[] memory committed) {
            if (!committed[0]) (,,,, booked_) = _p().getOracleState();
        } catch (bytes memory err) {
            selector_ = bytes4(err);
            if (selector_ == bytes4(0)) selector_ = bytes4(0xffffffff);
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _swapSelectorAside(bool isToken0Out, uint256 amountIn) internal returns (bytes4 selector_) {
        uint256 snapshot = vm.snapshotState();
        (, selector_) = _swapIn(isToken0Out, amountIn);
        vm.revertToStateAndDelete(snapshot);
    }

    function _donateSelectorAside(bool donateToken0, uint256 amount) internal returns (bytes4 selector_) {
        uint256 snapshot = vm.snapshotState();
        (donateToken0 ? token0 : token1).mint(arb, amount);
        vm.startPrank(arb);
        (donateToken0 ? token0 : token1).approve(address(pair), type(uint256).max);
        try pair.repegDonate(donateToken0 ? uint128(amount) : 0, donateToken0 ? 0 : uint128(amount)) { }
        catch (bytes memory err) {
            selector_ = bytes4(err);
        }
        vm.stopPrank();
        vm.revertToStateAndDelete(snapshot);
    }

    function _assertNoVirtualPriceRevert(bytes4 selector, string memory what, string memory where) internal pure {
        assertTrue(
            selector != IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
            string.concat(what, " reverts on the stored virtual price @", where)
        );
    }

    function _assertDoorsTrade(string memory where) internal returns (uint256 booked_) {
        assertEq(_previewSelector(), bytes4(0), string.concat("previewRepeg reverts @", where));
        bytes4 selector;
        (selector, booked_) = _forceRepegBooks();
        assertEq(selector, bytes4(0), string.concat("forceRepeg reverts @", where));
        for (uint256 side; side < 2; ++side) {
            bool isToken0Out = side == 0;
            _assertNoVirtualPriceRevert(
                _swapSelectorAside(isToken0Out, _reserveIn(isToken0Out) / 1e6 + 1), "a small swap", where
            );
            _assertNoVirtualPriceRevert(
                _donateSelectorAside(!isToken0Out, _reserveIn(isToken0Out) / 1e9 + 1), "a repeg donation", where
            );
        }
        _check(where);
    }

    function _assertDustDoorsTrade(string memory where) internal {
        for (uint256 side; side < 2; ++side) {
            bool isToken0Out = side == 0;
            _assertNoVirtualPriceRevert(_swapSelectorAside(isToken0Out, 282), "a 282 wei swap", where);
            _assertNoVirtualPriceRevert(_swapSelectorAside(isToken0Out, 90_100), "a 90,100 wei swap", where);
            (uint128 smallest,) = _p().quoteAmountIn(isToken0Out, 1);
            assertEq(
                _swapSelectorAside(isToken0Out, smallest),
                bytes4(0),
                string.concat("the smallest swap that pays one unit out reverts @", where)
            );
            _assertNoVirtualPriceRevert(_donateSelectorAside(!isToken0Out, 1), "a one-unit repeg donation", where);
        }
    }

    function _oracleSyncs(Vm.Log[] memory logs) internal view returns (uint256 count_, Checkpoint memory last_) {
        for (uint256 k; k < logs.length; ++k) {
            if (logs[k].emitter != address(pair) || logs[k].topics[0] != IUniPoolPairCore.OracleSync.selector) {
                continue;
            }
            ++count_;
            (,,, last_.virtualPrice, last_.xcpProfit,) =
                abi.decode(logs[k].data, (uint256, uint256, uint256, uint256, uint256, uint256));
        }
    }

    function _assertPublished(Vm.Log[] memory logs, Checkpoint memory afterOp, bool capped, string memory where)
        internal
        view
    {
        (uint256 count, Checkpoint memory published) = _oracleSyncs(logs);
        if (!capped) {
            assertEq(count, 0, string.concat("a mint or burn that keeps the checkpoint publishes none @", where));
            return;
        }
        assertEq(count, 1, string.concat("a lowered checkpoint is published once @", where));
        assertEq(published.virtualPrice, afterOp.virtualPrice, string.concat("its virtual price @", where));
        assertEq(published.xcpProfit, afterOp.xcpProfit, string.concat("its xcpProfit @", where));
    }

    function _assertRebasedDown(Checkpoint memory before, string memory where) internal returns (Trial memory t_) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        Checkpoint memory afterOp = _checkpoint();
        _assertPublished(logs, afterOp, afterOp.virtualPrice != before.virtualPrice, where);
        uint256 booked = _assertDoorsTrade(where);
        assertLe(
            afterOp.virtualPrice,
            before.virtualPrice,
            string.concat("a mint or burn never raises the stored virtual price @", where)
        );
        if (afterOp.virtualPrice == before.virtualPrice) {
            assertEq(
                afterOp.xcpProfit, before.xcpProfit, string.concat("an untouched checkpoint keeps xcpProfit @", where)
            );
            if (booked != 0) {
                assertGe(booked, afterOp.virtualPrice, string.concat("the next accrual books at or above it @", where));
            }
            return Trial({ done: true, capped: false, offLattice: false, drop: 0 });
        }
        assertEq(
            afterOp.xcpProfit,
            before.xcpProfit.fullMulDivUp(afterOp.virtualPrice, before.virtualPrice),
            string.concat("xcpProfit moves with the virtual price, rounded up @", where)
        );
        if (booked != 0) {
            assertEq(
                booked,
                afterOp.virtualPrice,
                string.concat("the lowered checkpoint is the virtual price the next accrual books @", where)
            );
        }
        t_ = Trial({
            done: true,
            capped: true,
            offLattice: mulmod(before.xcpProfit, afterOp.virtualPrice, before.virtualPrice) != 0,
            drop: before.virtualPrice - afterOp.virtualPrice
        });
    }

    function _burnTrial(uint8 op, bool isToken0Out, uint256 amountIn) internal returns (Trial memory t_) {
        uint256 snapshot = vm.snapshotState();
        (bool swapped,) = _swapIn(isToken0Out, amountIn);
        Checkpoint memory before = _checkpoint();
        if (swapped && _burnShare(1, op == BURN_HALF ? 2 : 3)) {
            t_ = _assertRebasedDown(before, op == BURN_HALF ? "half burn" : "third burn");
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _mintFraction(uint8 op) internal pure returns (uint256 num_, uint256 den_) {
        if (op == MINT_TENTH) return (1, 10);
        if (op == MINT_QUARTER) return (1, 4);
        if (op == MINT_HALF) return (1, 2);
        return (2, 1);
    }

    function _roundTripBurn(uint256 deposit0, uint256 deposit1, string memory where)
        internal
        returns (Trial memory t_)
    {
        Checkpoint memory before = _checkpoint();
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp2);
        vm.recordLogs();
        vm.prank(lp2);
        (uint128 out0, uint128 out1) = pair.burn(lpAmount, lp2);
        assertLe(out0, deposit0, string.concat("the round trip returns at most the token0 deposit @", where));
        assertLe(out1, deposit1, string.concat("the round trip returns at most the token1 deposit @", where));
        t_ = _assertRebasedDown(before, string.concat("the round-trip burn after ", where));
    }

    function _mintThenRoundTrip(uint256 num, uint256 den, Checkpoint memory before, string memory where)
        internal
        returns (Trial memory t_)
    {
        (bool minted, uint256 deposit0, uint256 deposit1) = _mintShare(lp2, num, den);
        if (!minted) return t_;
        t_ = _assertRebasedDown(before, where);
        Trial memory back = _roundTripBurn(deposit0, deposit1, where);
        if (back.capped) t_.capped = true;
        if (back.offLattice) t_.offLattice = true;
        if (back.drop > t_.drop) t_.drop = back.drop;
    }

    function _mintTrial(uint8 op, bool isToken0Out, uint256 amountIn) internal returns (Trial memory t_) {
        uint256 snapshot = vm.snapshotState();
        (bool swapped,) = _swapIn(isToken0Out, amountIn);
        if (swapped) {
            (uint256 num, uint256 den) = _mintFraction(op);
            t_ = _mintThenRoundTrip(num, den, _checkpoint(), "a proportional mint");
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _amounts(bool isToken0Out) internal view returns (uint256[AMOUNTS] memory amounts_) {
        uint256 reserveIn = _reserveIn(isToken0Out);
        amounts_ = [uint256(282), 1e6, 2e6, reserveIn / 1e9 + 7, reserveIn / 1e6 + 3, reserveIn / 1e3 + 1];
    }

    function _runCase(Case memory c, uint8 firstOp, uint8 lastOp, bool withLoan, Tally memory t)
        internal
        returns (bool ran_)
    {
        uint256 snapshot = vm.snapshotState();
        if (_open(c, _config(c, false)) && (!withLoan || _openLoan())) {
            ran_ = true;
            ++t.cases;
            _assertDoorsTrade(withLoan ? "a loan open" : "genesis");
            for (uint256 i = firstOp * TRIALS_PER_OP; i < (lastOp + 1) * TRIALS_PER_OP; ++i) {
                Trial memory r = _trial(i);
                if (!r.done) continue;
                ++t.trials;
                if (r.capped) ++t.capped;
                if (r.offLattice) ++t.offLattice;
                if (r.drop > t.maxDrop) t.maxDrop = r.drop;
            }
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _trial(uint256 i) internal returns (Trial memory t_) {
        uint8 op = uint8(i / TRIALS_PER_OP);
        bool isToken0Out = i / AMOUNTS % 2 == 0;
        uint256 amountIn = _amounts(isToken0Out)[i % AMOUNTS];
        t_ = op <= BURN_THIRD ? _burnTrial(op, isToken0Out, amountIn) : _mintTrial(op, isToken0Out, amountIn);
    }

    function _logTally(string memory tag, Tally memory t) internal pure {
        console2.log(tag);
        console2.log("  cases", t.cases, "trials", t.trials);
        console2.log("  checkpoints lowered", t.capped, "largest drop (wei)", t.maxDrop);
        console2.log("  of which xcpProfit re-based off its lattice", t.offLattice);
    }

    function test_burnAtZeroFee_neverLeavesTheStoredVirtualPriceAboveTheOneItLeaves_tenCurvesFiveDecimalsFiveScales()
        public
    {
        Tally memory t;
        for (uint256 i; i < CASES; ++i) {
            _runCase(_matrixCase(i), BURN_HALF, BURN_THIRD, false, t);
        }
        _logTally("burn at zero fee", t);
        assertEq(t.cases, CASES, "every case opens");
        assertGt(t.capped, 0, "the matrix reaches burns whose virtual price falls below the stored one");
        assertGt(t.offLattice, 0, "and burns whose xcpProfit re-base is not exact");
    }

    function test_proportionalMint_neverLeavesTheStoredVirtualPriceAboveTheOneItLeaves_tenCurvesFiveDecimalsFiveScales()
        public
    {
        Tally memory t;
        for (uint256 i; i < CASES; ++i) {
            _runCase(_matrixCase(i), MINT_TENTH, MINT_DOUBLE, false, t);
        }
        _logTally("proportional mint and its round trip", t);
        assertEq(t.cases, CASES, "every case opens");
        assertGt(t.capped, 0, "the matrix reaches mints whose virtual price falls below the stored one");
        assertGt(t.offLattice, 0, "and mints whose xcpProfit re-base is not exact");
    }

    function test_burn_halfAtZeroFeeAfterA282WeiSwap_storedVirtualPriceFallsFromWadPlus8ToWadPlus7_everyDoorTrades()
        public
    {
        Case memory c = Case({
            ann: defaultPairCreationConfig().curve.ann,
            gamma: defaultPairCreationConfig().curve.gamma,
            decimals0: 18,
            decimals1: 18,
            priceScale: ONE,
            value0: ONE,
            cheapFee: false,
            recentered: false,
            tier: _tier()
        });
        assertTrue(_open(c, _config(c, true)), "the audit pair opens");
        (bool swapped,) = _swapIn(false, 282);
        assertTrue(swapped, "the 282 wei swap trades");
        Checkpoint memory before = _checkpoint();
        assertEq(before.virtualPrice, ONE + 8, "the swap books WAD + 8");
        int24 tick = _spotTick();
        _place(maker, true, uint128(10 * ONE / 1000), tick, false);
        uint256 supply = lpOf(address(pair)).totalSupply();
        vm.recordLogs();
        vm.prank(lp);
        pair.burn(supply / 2, lp);
        assertEq(lpOf(address(pair)).totalSupply(), supply - supply / 2, "half the supply burned");
        Trial memory t = _assertRebasedDown(before, "the audit half burn");
        assertTrue(t.capped, "the burn lowers the checkpoint");
        assertEq(_checkpoint().virtualPrice, ONE + 7, "onto WAD + 7");
        _assertDustDoorsTrade("the audit half burn");
        assertTrue(_fillWall(true, tick, 1e6), "a dust fill of the resting order trades");
        assertEq(_previewSelector(), bytes4(0), "and the repeg preview still answers");
    }

    function test_mint_tenPercentAfterADustSwap_storedVirtualPriceFallsFromWadPlus514ToWadPlus513_everyDoorTrades()
        public
    {
        Case memory c = Case({
            ann: defaultPairCreationConfig().curve.ann,
            gamma: defaultPairCreationConfig().curve.gamma,
            decimals0: 18,
            decimals1: 18,
            priceScale: 9e22,
            value0: 90 * ONE,
            cheapFee: false,
            recentered: false,
            tier: _tier()
        });
        PairCreationConfig memory config = _config(c, true);
        config.fees.burnFeePips = defaultPairCreationConfig().fees.burnFeePips;
        assertTrue(_open(c, config), "the audit pair opens");
        (uint256 r0, uint256 r1) = _p().getReserves();
        assertEq(r0, 90 * ONE, "token0 genesis");
        assertEq(r1, 1e15, "token1 genesis");
        (bool swapped,) = _swapIn(false, 1e6);
        assertTrue(swapped, "the dust swap trades");
        Checkpoint memory before = _checkpoint();
        assertEq(before.virtualPrice, ONE + 514, "the swap books WAD + 514");
        int24 tick = _spotTick();
        _place(maker, true, uint128(ONE), tick, false);
        (bool minted,,) = _mintShare(lp2, 1, 10);
        assertTrue(minted, "the 10 % proportional mint goes through");
        Trial memory t = _assertRebasedDown(before, "the audit mint");
        assertTrue(t.capped, "the mint lowers the checkpoint");
        assertEq(_checkpoint().virtualPrice, ONE + 513, "onto WAD + 513");
        _assertDustDoorsTrade("the audit mint");
        assertTrue(_fillWall(true, tick, 1e6), "a dust fill of the resting order trades");
    }

    function test_mint_eighthAtTheCheapestLpFeeAfterADustSwap_aSwapQuotedOneUnitOutTrades() public {
        Case memory c = Case({
            ann: defaultPairCreationConfig().curve.ann,
            gamma: defaultPairCreationConfig().curve.gamma,
            decimals0: 18,
            decimals1: 18,
            priceScale: 9e22,
            value0: 90 * ONE,
            cheapFee: true,
            recentered: false,
            tier: _tier()
        });
        PairCreationConfig memory config = _config(c, true);
        config.fees.burnFeePips = defaultPairCreationConfig().fees.burnFeePips;
        config.orders.minTokenAmountValue = 1e12;
        assertTrue(_open(c, config), "the audit pair opens");
        (bool swapped,) = _swapIn(true, 2e6);
        assertTrue(swapped, "the dust swap trades");
        Checkpoint memory before = _checkpoint();
        assertEq(before.virtualPrice, ONE + 1001, "the swap books WAD + 1001");
        (bool minted,,) = _mintShare(lp2, 1, 8);
        assertTrue(minted, "the 12.5 % proportional mint goes through");
        Trial memory t = _assertRebasedDown(before, "the cheapest-fee mint");
        assertTrue(t.capped, "the mint lowers the checkpoint");
        assertEq(_checkpoint().virtualPrice, ONE + 999, "onto WAD + 999");
        (uint128 quoted,,,) = _p().quoteAmountOut(false, 90_100);
        assertEq(quoted, 1, "the dust swap quotes one unit out");
        (bool dust, bytes4 selector) = _swapIn(false, 90_100);
        assertTrue(dust, string.concat("and trades: ", vm.toString(abi.encodePacked(selector))));
        _assertDustDoorsTrade("the cheapest-fee mint");
    }

    function _openLoan() internal returns (bool ok_) {
        (uint256 r0, uint256 r1) = _p().getReserves();
        BorrowParams memory bp = _borrowParams(true, uint128(r0 / 50), _ticksFor(0.4e18));
        (uint256 onTick, uint256 inRange) = _p().getAvailableBorrow(bp.loanParams.liquidationTick, true);
        uint256 capacity = FixedPointMathLib.min(onTick, inRange);
        if (capacity < bp.loanParams.amountOut) bp.loanParams.amountOut = uint128(capacity / 2);
        if (bp.loanParams.amountOut == 0) return false;
        token1.mint(borrower, r1);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        try pair.borrow(bp) returns (LoanId, uint128, bytes memory) {
            ok_ = true;
        } catch { }
        vm.stopPrank();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_mintAndBurn_withALoanOpen_neverLeaveTheStoredVirtualPriceAboveTheOneTheyLeave_tenCurves() public {
        Tally memory t;
        uint256 loans;
        for (uint256 i; i < CURVES; ++i) {
            Case memory c = _matrixCase(i);
            (c.decimals0, c.decimals1, c.priceScale) = (18, 18, ONE);
            if (_runCase(c, BURN_HALF, MINT_DOUBLE, true, t)) ++loans;
        }
        _logTally("mint and burn at zero fee with a loan open", t);
        console2.log("  curves with a loan open", loans);
        assertGe(loans, 2, "a loan opens on the small pool on two curves at least");
        assertGt(t.capped, 0, "a mint or burn with a loan open reaches the lowered checkpoint");
    }

    function _opKeepingRampDebt(bool burn, string memory where) internal returns (Trial memory t_) {
        (,,,,, uint64 debtBefore) = _p().getAGammaRampState();
        Checkpoint memory before = _checkpoint();
        bool done;
        if (burn) done = _burnShare(1, 2);
        else (done,,) = _mintShare(lp2, 1, 4);
        if (!done) return t_;
        (,,,,, uint64 debtAfter) = _p().getAGammaRampState();
        assertEq(debtAfter, debtBefore, string.concat("a mint or burn leaves the ramp debt as it found it @", where));
        t_ = _assertRebasedDown(before, where);
    }

    function _rampRow(bool burn, bool swapFirst, string memory where) internal returns (Trial memory t_) {
        uint256 snapshot = vm.snapshotState();
        bool ready = true;
        if (swapFirst) (ready,) = _swapIn(false, 1e6);
        if (ready) t_ = _opKeepingRampDebt(burn, where);
        vm.revertToStateAndDelete(snapshot);
    }

    function _startRamp(Case memory c) internal returns (uint256 rampEnd_) {
        vm.warp(vm.getBlockTimestamp() + MIN_RAMP_TIME);
        vm.roll(vm.getBlockNumber() + 1);
        uint256 futureAnn = c.ann * 2 > MAX_A ? c.ann / 2 : c.ann * 2;
        uint256 futureGamma = c.gamma * 2 > MAX_GAMMA ? c.gamma / 2 : c.gamma * 2;
        assertTrue(futureAnn >= MIN_A && futureGamma >= MIN_GAMMA, "the ramp target is admitted");
        rampEnd_ = vm.getBlockTimestamp() + MIN_RAMP_TIME;
        factory.rampAGamma(uint64(futureAnn), uint64(futureGamma), uint64(rampEnd_), _pairList());
    }

    function test_mintAndBurn_midRampAtItsEndAndAfterItSettles_leaveTheRampDebtAndEveryDoorTrades_tenCurves() public {
        Tally memory t;
        for (uint256 i; i < CURVES; ++i) {
            Case memory c = _matrixCase(i);
            (c.decimals0, c.decimals1, c.priceScale) = (18, 18, ONE);
            uint256 snapshot = vm.snapshotState();
            assertTrue(_open(c, _config(c, false)), "the pair opens");
            _swapIn(true, 1e6);
            _swapIn(false, 282);
            uint256 rampEnd = _startRamp(c);
            uint256[3] memory at = [rampEnd - MIN_RAMP_TIME / 2, rampEnd, rampEnd + 1];
            for (uint256 w; w < at.length + 1; ++w) {
                if (w < at.length) {
                    vm.warp(at[w]);
                } else {
                    (bool settled,) = _swapIn(true, _reserveIn(true) / 1e3);
                    assertTrue(settled, "the first swap after the ramp trades");
                    (,,,,, uint64 debt) = _p().getAGammaRampState();
                    assertEq(debt, 0, "and settles the ramp debt");
                }
                vm.roll(vm.getBlockNumber() + 1);
                for (uint256 row; row < 4; ++row) {
                    Trial memory r = _rampRow(row % 2 == 0, row >= 2, "a mint or burn across a ramp");
                    if (!r.done) continue;
                    ++t.trials;
                    if (r.capped) ++t.capped;
                    if (r.drop > t.maxDrop) t.maxDrop = r.drop;
                }
            }
            ++t.cases;
            vm.revertToStateAndDelete(snapshot);
        }
        _logTally("mint and burn across a ramp", t);
        assertEq(t.trials, CURVES * 16, "every ramp row trades");
    }

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_mintOrBurn_neverLeavesTheStoredVirtualPriceAboveTheOneItLeaves(uint256 seed) public {
        Case memory c = _fuzzCase(seed);
        vm.assume(_open(c, _config(c, false)));
        uint256 swaps = (seed >> 40) % 4;
        for (uint256 j; j < swaps; ++j) {
            uint256 draw = uint256(keccak256(abi.encode(seed, "swap", j)));
            bool isToken0Out = draw % 2 == 0;
            _swapIn(isToken0Out, logUniform(draw >> 8, 1, _reserveIn(isToken0Out) / 1e5 + 2));
        }
        if ((seed >> 48) % 3 == 0) {
            vm.warp(vm.getBlockTimestamp() + logUniform(seed >> 56, 1, 30 days));
            vm.roll(vm.getBlockNumber() + 1);
            pair.updateState();
        }
        Checkpoint memory before = _checkpoint();
        uint256 den = (seed >> 64) % 9 + 2;
        uint256 num = (seed >> 72) % (2 * den) + 1;
        if ((seed >> 80) % 2 == 0) {
            vm.assume(_burnShare(num % den == 0 ? 1 : num % den, den));
            _assertRebasedDown(before, "a fuzzed burn");
        } else {
            vm.assume(_mintThenRoundTrip(num, den, before, "a fuzzed mint").done);
        }
    }
}
