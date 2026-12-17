// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowMultipleParams,
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    PairToken,
    SwapParams,
    TickData
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;

abstract contract UniPoolPairBorrowMultipleFixture is UniPoolPairFillFixture {
    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0B1);

    struct Knobs {
        bool isToken0;
        uint256 n;
        uint24 feePips;
        uint128 lend;
        bool defaultCaps;
        uint256 warpDays;
        bool sameTick;
        uint256 seed;
    }

    struct Book {
        bool ok;
        bool isToken0;
        bytes err;
        LoanId[] ids;
        LoanInfo[] infos;
        TickData[] ticks;
        uint256 totalBorrowed;
        uint256 totalLoans;
        uint256 feeColl;
        uint256 balBorrowed;
        uint256 balColl;
        uint256 loans0;
        uint256 loans1;
        bytes ledger0;
        bytes ledger1;
    }

    function setUp() public virtual override {
        (MockERC20Flex a, MockERC20Flex b) = _deployTokens();
        UniPoolPairFillHarness impl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        _openPair(a, b, _pairConfig());
    }

    function _deployTokens() internal returns (MockERC20Flex a_, MockERC20Flex b_) {
        (uint8 d0, uint8 d1) = _decimals();
        a_ = new MockERC20Flex("Mock A", "MCKA", d0);
        b_ = new MockERC20Flex("Mock B", "MCKB", d1);
        while (address(b_) < address(a_)) {
            b_ = new MockERC20Flex("Mock B", "MCKB", d1);
        }
        token0 = MockERC20(address(a_));
        token1 = MockERC20(address(b_));
    }

    function _openPair(MockERC20Flex a, MockERC20Flex b, PairCreationConfig memory config) internal {
        (uint8 d0, uint8 d1) = _decimals();
        uint128 amount0 = uint128(2_000_000 * uint256(10) ** d0);
        uint128 amount1 = uint128(1_000_000 * uint256(10) ** d1);
        a.mint(owner, amount0);
        b.mint(owner, amount1);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPairWithConfig(factory, address(a), address(b), _tier(), amount0, amount1, lp, config);
        vm.prank(address(factory));
        p.setLentOrderFactor(FactoryConstants.MAX_LENT_ORDER_FACTOR_BPS);
        pair = UniPoolPairFillHarness(address(p));
        factory.setSwapPriceToleranceBps(type(uint16).max, _only());
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _only());
    }

    function _reopenOnCurve(uint64 ann, uint64 gamma) internal {
        PairCreationConfig memory config = unguardedPairCreationConfig();
        config.curve.ann = ann;
        config.curve.gamma = gamma;
        (MockERC20Flex a, MockERC20Flex b) = _deployTokens();
        _openPair(a, b, config);
    }

    function assertSameBookExternal(Book memory s, Book memory m) external pure {
        _assertSameBook(s, m);
    }

    function _spreadGuardOff() internal pure virtual override returns (bool off_) {
        off_ = true;
    }

    function _decimals() internal view virtual returns (uint8 d0_, uint8 d1_) {
        (d0_, d1_) = (18, 18);
    }

    function _v() internal view returns (IUniPoolPair v_) {
        v_ = IUniPoolPair(address(pair));
    }

    function _only() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = _v();
    }

    function _side(bool isToken0) internal view returns (PairToken[] memory tokens_) {
        tokens_ = new PairToken[](1);
        tokens_[0] = PairToken({ pair: _v(), isToken0: isToken0 });
    }

    function _min(uint256 a, uint256 b) internal pure returns (uint256 min_) {
        min_ = a < b ? a : b;
    }

    function _loans0() internal view returns (uint256 loans0_) {
        (loans0_,) = LiveLoans.count(_v());
    }

    function _entryTick(bool isToken0) internal view returns (int24 tick_) {
        (uint256 r0, uint256 r1) = _v().getReserves();
        (,,,, uint64 p0, uint64 p1) = _v().getCurveParams();
        (r0, r1) = (r0 * p0, r1 * p1);
        tick_ = _v()
            .calcTickAtPrice(
                isToken0 ? (r1 * WAD) / r0 : (r0 * WAD) / r1,
                isToken0 ? _v().getInterestMultiplier0() : _v().getInterestMultiplier1(),
                _v().previewYieldAccumulator(isToken0),
                true
            ) + _v().getTickBuffer();
    }

    function _fundAlice() internal {
        token0.mint(alice, 1e30);
        token1.mint(alice, 1e30);
        vm.startPrank(alice);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _prepare(Knobs memory k) internal {
        if (k.defaultCaps) factory.setMaxBorrowPerTickAndRange(20_000, 5250, _only());
        factory.setProtocolLoanFeePips(k.feePips, _side(k.isToken0));
        (,,,, uint64 p0, uint64 p1) = _v().getCurveParams();
        uint128 lendRaw = uint128(k.lend / (k.isToken0 ? p0 : p1));
        if (lendRaw != 0) {
            vm.prank(address(factory));
            pair.setLendFactor(k.isToken0, 1_000_000);
            (k.isToken0 ? token0 : token1).mint(address(this), lendRaw);
            (k.isToken0 ? token0 : token1).approve(address(pair), type(uint256).max);
            pair.lendAssets(k.isToken0, lendRaw, address(0));
        }
        if (k.warpDays != 0) {
            pair.updateState();
            (k.isToken0 ? token1 : token0).mint(bob, 1e30);
            vm.startPrank(bob);
            (k.isToken0 ? token1 : token0).approve(address(pair), type(uint256).max);
            try pair.borrow(
                BorrowParams({
                    isToken0: k.isToken0,
                    loanParams: LoanParams({
                        amountOut: uint128(k.isToken0 ? 40_000e18 / p0 : 20_000e18 / p1),
                        liquidationTick: _entryTick(k.isToken0) + 90,
                        maxCollateralIn: type(uint128).max
                    }),
                    owner: bob,
                    to: bob,
                    callbackData: ""
                })
            ) returns (
                LoanId, uint128, bytes memory lbBatch1
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            } catch { }
            vm.stopPrank();
            vm.warp(vm.getBlockTimestamp() + k.warpDays * 1 days);
        }
        pair.updateState();
    }

    function _loans(Knobs memory k) internal view returns (LoanParams[] memory lps_) {
        lps_ = new LoanParams[](k.n);
        int24 base = _entryTick(k.isToken0);
        int16 shared = int16(int256(2 + (k.seed % 40)));
        bool fill = (k.seed >> 250) % 2 == 0;
        for (uint256 i; i < k.n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(k.seed, i)));
            int24 tick = base + (fill ? int16(int256(2 + i)) : k.sameTick ? shared : int16(int256(2 + (r % 60))));
            (uint256 onTick, uint256 inRange) = _v().getAvailableBorrow(tick, k.isToken0);
            uint256 room = _min(onTick, inRange);
            uint256 cap = fill
                ? _min(onTick * 9 / 10, inRange * 9 / (10 * k.n))
                : (r >> 200) % 8 == 0 ? room + room / 4 : room / k.n;
            if (cap < 2) cap = 2;
            lps_[i] = LoanParams({
                amountOut: fill ? uint128(cap) : uint128(_bound(r >> 16, cap / 100 + 1, cap)),
                liquidationTick: tick,
                maxCollateralIn: type(uint128).max
            });
        }
    }

    function _singles(bool isToken0, LoanParams[] memory lps) internal returns (Book memory b_) {
        b_.ids = new LoanId[](lps.length);
        b_.ok = true;
        for (uint256 i; i < lps.length; ++i) {
            vm.prank(alice);
            try pair.borrow(
                BorrowParams({ isToken0: isToken0, loanParams: lps[i], owner: alice, to: alice, callbackData: "" })
            ) returns (
                LoanId id, uint128, bytes memory lbBatch2
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch2);
                b_.ids[i] = id;
            } catch (bytes memory err) {
                b_.ok = false;
                b_.err = err;
                break;
            }
        }
        if (b_.ok) _capture(b_, isToken0);
    }

    function _multi(bool isToken0, LoanParams[] memory lps) internal returns (Book memory b_) {
        vm.prank(alice);
        try pair.borrow(
            BorrowMultipleParams({ isToken0: isToken0, loanParams: lps, owner: alice, to: alice, callbackData: "" })
        ) returns (
            LoanId[] memory ids, uint128, bytes memory lbBatch3
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch3);
            b_.ids = ids;
            b_.ok = true;
        } catch (bytes memory err) {
            b_.err = err;
        }
        if (b_.ok) _capture(b_, isToken0);
    }

    function _run(Knobs memory k)
        internal
        returns (Book memory s_, Book memory m_, uint256 start_, LoanParams[] memory lps_)
    {
        _fundAlice();
        _prepare(k);
        lps_ = _loans(k);
        start_ = vm.snapshotState();
        s_ = _singles(k.isToken0, lps_);
        vm.revertToState(start_);
        m_ = _multi(k.isToken0, lps_);
    }

    function _infosOf(LoanId[] memory ids) internal view returns (LoanInfo[] memory infos_) {
        infos_ = new LoanInfo[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            infos_[i] = _v().getLoan(ids[i]);
        }
    }

    function _capture(Book memory b, bool isToken0) internal view {
        uint256 n = b.ids.length;
        b.isToken0 = isToken0;
        b.infos = _infosOf(b.ids);
        b.ticks = new TickData[](n);
        for (uint256 i; i < n; ++i) {
            b.ticks[i] = isToken0
                ? _v().getTickData0(b.infos[i].tick, uint232(b.infos[i].tickVersion))
                : _v().getTickData1(b.infos[i].tick, uint232(b.infos[i].tickVersion));
        }
        b.totalBorrowed = isToken0 ? _v().getTotalBorrowed0() : _v().getTotalBorrowed1();
        (b.loans0, b.loans1) = LiveLoans.count(_v());
        b.totalLoans = isToken0 ? b.loans0 : b.loans1;
        (uint256 f0, uint256 f1) = _v().getAccumulatedProtocolFees();
        b.feeColl = isToken0 ? f1 : f0;
        b.balBorrowed = (isToken0 ? token0 : token1).balanceOf(alice);
        b.balColl = (isToken0 ? token1 : token0).balanceOf(alice);
        b.ledger0 = abi.encode(pair.ledger0());
        b.ledger1 = abi.encode(pair.ledger1());
    }

    function _assertLoanEq(LoanInfo memory a, LoanInfo memory b) internal pure {
        assertEq(a.isToken0, b.isToken0, "loan side differs");
        assertEq(a.tick, b.tick, "loan tick differs");
        assertEq(uint256(a.tickVersion), uint256(b.tickVersion), "loan tick version differs");
        assertEq(a.isLent, b.isLent, "loan lent flag differs");
        assertEq(a.owner, b.owner, "loan owner differs");
        assertEq(uint256(a.amount), uint256(b.amount), "loan amount differs");
        assertEq(uint256(a.collateral), uint256(b.collateral), "loan collateral differs");
        assertEq(uint256(a.collateralShares), uint256(b.collateralShares), "loan collateral shares differ");
        assertEq(uint256(a.scaledDebt), uint256(b.scaledDebt), "loan scaled debt differs");
    }

    function _assertTickEq(TickData memory a, TickData memory b) internal pure {
        assertEq(uint256(a.loans), uint256(b.loans), "tick loan count differs");
        assertEq(uint256(a.scaledDebt), uint256(b.scaledDebt), "tick scaled debt differs");
        assertEq(uint256(a.amount), uint256(b.amount), "tick amount differs");
        assertEq(uint256(a.collateral), uint256(b.collateral), "tick collateral differs");
        assertEq(uint256(a.lentCollateral), uint256(b.lentCollateral), "tick lent collateral differs");
        assertEq(uint256(a.collateralShares), uint256(b.collateralShares), "tick collateral shares differ");
    }

    function _assertSameLoans(Book memory s, Book memory m) internal pure {
        assertEq(m.ids.length, s.ids.length, "loan count differs");
        for (uint256 i; i < s.ids.length; ++i) {
            assertEq(LoanId.unwrap(m.ids[i]), LoanId.unwrap(s.ids[i]), "loan id differs");
            _assertLoanEq(m.infos[i], s.infos[i]);
        }
        assertEq(m.balBorrowed, s.balBorrowed, "borrowed token received differs");
    }

    function _assertSameBook(Book memory s, Book memory m) internal pure {
        _assertSameLoans(s, m);
        for (uint256 i; i < s.ids.length; ++i) {
            _assertTickEq(m.ticks[i], s.ticks[i]);
        }
        assertEq(m.totalBorrowed, s.totalBorrowed, "side totalBorrowed differs");
        assertEq(m.totalLoans, s.totalLoans, "side totalLoans differs");
        assertLe(s.balColl, m.balColl, "the batch charged more loan fee than the sequence");
        assertLe(m.balColl - s.balColl, s.ids.length - 1, "loan fee gap exceeds one wei per extra loan");
        assertLe(s.feeColl, m.feeColl, "the sequence booked the protocol more loan fee than the batch");
        assertLe(m.feeColl - s.feeColl, s.ids.length - 1, "booked loan fee gap exceeds one wei per extra loan");
        assertEq(s.isToken0 ? m.ledger0 : m.ledger1, s.isToken0 ? s.ledger0 : s.ledger1, "borrowed-side ledger differs");
        if (s.feeColl == m.feeColl) {
            assertEq(
                s.isToken0 ? m.ledger1 : m.ledger0, s.isToken0 ? s.ledger1 : s.ledger0, "collateral ledger differs"
            );
        }
    }

    function _assertEachLoanCoversItsOwnSwapWhereItBooks(
        uint256 start,
        bool isToken0,
        LoanParams[] memory lps,
        LoanInfo[] memory infos
    ) internal {
        vm.revertToState(start);
        for (uint256 i; i < lps.length; ++i) {
            _assertCoversOwnSwap(infos[i]);
            vm.prank(alice);
            (,, bytes memory batch) = pair.borrow(
                BorrowParams({ isToken0: isToken0, loanParams: lps[i], owner: alice, to: alice, callbackData: "" })
            );
            LoanBook.keep(LoanBook.BOOK, address(pair), batch);
        }
    }

    function _assertCoversOwnSwap(LoanInfo memory loan) internal {
        (uint128 out,,,) = _v().quoteAmountOut(loan.isToken0, loan.collateral);
        assertGe(uint256(out) + 2, loan.amount, "a loan posts less collateral than the swap of its own amount");
    }

    function _perLoanTerms(bool isToken0, LoanParams[] memory lps)
        internal
        returns (uint128[] memory collateral_, uint256[] memory fee_)
    {
        collateral_ = new uint128[](lps.length);
        fee_ = new uint256[](lps.length);
        uint256 snap = vm.snapshotState();
        for (uint256 i; i < lps.length; ++i) {
            uint256 before = (isToken0 ? token1 : token0).balanceOf(alice);
            vm.prank(alice);
            try pair.borrow(
                BorrowParams({ isToken0: isToken0, loanParams: lps[i], owner: alice, to: alice, callbackData: "" })
            ) returns (
                LoanId, uint128 c, bytes memory lbBatch4
            ) {
                LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch4);
                collateral_[i] = c;
                fee_[i] = before - (isToken0 ? token1 : token0).balanceOf(alice) - c;
            } catch {
                break;
            }
        }
        vm.revertToState(snap);
    }

    function _seedBorrow(uint128 amount, int24 tick) internal {
        vm.prank(borrower);
        try pair.borrow(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId, uint128, bytes memory lbBatch5
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch5);
        } catch { }
    }

    function _maxRatesToken0() internal {
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            _side(true)
        );
        pair.updateState();
        token1.mint(borrower, 1e30);
        vm.prank(borrower);
        token1.approve(address(pair), type(uint256).max);
    }

    function _seedDueToken0Ladder(uint256 count) internal {
        _maxRatesToken0();
        int24 base = _entryTick(true);
        for (int16 i = 1; i <= int16(int256(count)); ++i) {
            _seedBorrow(2e15, base + i);
        }
        vm.warp(vm.getBlockTimestamp() + 365 days);
        pair.updateState();
    }

    function _seedToken0Backlog(uint256 firstPass, bool second, uint128 dump) internal {
        _maxRatesToken0();
        int24 base = _entryTick(true);
        for (int16 i = 1; i <= 64; ++i) {
            _seedBorrow(2e15, base + i);
        }
        for (uint256 i; i < firstPass; ++i) {
            _seedBorrow(1000e18, base + 65 + int16(int256(i)));
        }
        if (second) _seedBorrow(2e15, base + 132);
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
        if (dump != 0) {
            token0.mint(taker, dump);
            vm.startPrank(taker);
            token0.approve(address(pair), type(uint256).max);
            try pair.swap(
                SwapParams({ amountIn: dump, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" })
            ) { }
                catch { }
            vm.stopPrank();
        }
    }

    function _loansNear(bool isToken0, uint256 n, uint256 seed) internal view returns (LoanParams[] memory lps_) {
        lps_ = new LoanParams[](n);
        int24 base = _entryTick(isToken0);
        for (uint256 i; i < n; ++i) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            lps_[i] = LoanParams({
                amountOut: uint128(_bound(r >> 16, 1e18, isToken0 ? 400e18 : 200e18)),
                liquidationTick: base + int16(int256(1 + (r % 14))),
                maxCollateralIn: type(uint128).max
            });
        }
    }

    function _runBacklog(uint256 seed, uint8 nRaw, uint8 firstRaw, bool second, uint128 dumpRaw, bool isToken0)
        internal
        returns (Book memory s_, Book memory m_)
    {
        _fundAlice();
        uint128 dump = dumpRaw % 4 == 0 ? 0 : uint128(_bound(dumpRaw, 1e18, 600_000e18));
        _seedToken0Backlog(_bound(firstRaw, 56, 72), second, dump);
        LoanParams[] memory lps = _loansNear(isToken0, _bound(nRaw, 2, 5), seed);
        uint256 snap = vm.snapshotState();
        s_ = _singles(isToken0, lps);
        vm.revertToState(snap);
        m_ = _multi(isToken0, lps);
    }
}
