// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Test, Vm } from "forge-std/Test.sol";
import { console2 } from "forge-std/console2.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    Action,
    BorrowMultipleParams,
    BorrowParams,
    Delegation,
    FeeParams,
    FillTickParams,
    InterestParams,
    LoanId,
    LoanParams,
    MoveLoanTickParams,
    OrderExit,
    OrderPlacement,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolSwapCallback } from "../../src/interfaces/IUniPoolSwapCallback.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for IUniPoolPairViews;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for IUniPoolPairViews;
using OrderBook for UniPoolPairFillHarness;

contract SyncFlashBorrower is IUniPoolFlashBorrower {
    function borrow(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).approve(msg.sender, amount + fee);
    }
}

contract UpdateStateReenteringPayer is IUniPoolSwapCallback {
    address public immutable pair;

    constructor(address pairAddress) {
        pair = pairAddress;
    }

    function doSwap(SwapParams calldata params) external {
        IUniPoolPair(pair).swap(params);
    }

    function uniPoolSwapCallback(IERC20 token, uint128 amount, bytes calldata) external {
        IUniPoolPair(pair).updateState();
        token.transfer(pair, amount);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolSwapCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract UniPoolPairSyncTest is Test {
    struct AccrualEvt {
        uint256 interestMultiplier0;
        uint256 interestMultiplier1;
        uint256 supplyIndex0;
        uint256 supplyIndex1;
        uint256 priceBuy;
        uint256 priceSell;
        uint256 bandSpot;
    }

    uint256 internal constant G_RESERVE = 1;
    uint256 internal constant G_ORACLE = 2;
    uint256 internal constant G_ACCRUAL = 4;
    uint256 internal constant G_FEE = 8;
    uint256 internal constant G_DEBT0 = 16;
    uint256 internal constant G_DEBT1 = 32;
    uint256 internal constant G_SHARES0 = 64;
    uint256 internal constant G_SHARES1 = 128;
    uint256 internal constant RAY = 1e27;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x3A3E5);
    address internal filler = address(0xF111);
    address internal lender = address(0x1E4D);

    MockERC20 internal token0;
    MockERC20 internal token1;

    uint256 internal preOpState;
    bool internal preOpTaken;

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;

    uint128 internal genesis0 = 2_000_000e18;
    uint128 internal genesis1 = 1_000_000e18;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPairFillHarness pairImpl = deployUniPoolPairFillHarness();
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = UniPoolPairFillHarness(address(p));
    }

    function _groupBit(bytes32 selector, Vm.Log memory log) internal pure returns (uint256) {
        if (selector == IUniPoolPairCore.ReserveSync.selector) return G_RESERVE;
        if (selector == IUniPoolPairCore.OracleSync.selector) return G_ORACLE;
        if (selector == IUniPoolPairCore.AccrualSync.selector) return G_ACCRUAL;
        if (selector == IUniPoolPairCore.FeeSync.selector) return G_FEE;
        if (selector == IUniPoolPairCore.DebtSync.selector) {
            return uint256(log.topics[1]) == 1 ? G_DEBT0 : G_DEBT1;
        }
        if (selector == IUniPoolPairCore.SharesSync.selector) {
            return uint256(log.topics[1]) == 1 ? G_SHARES0 : G_SHARES1;
        }
        return 0;
    }

    function _lastLog(Vm.Log[] memory logs, bytes32 selector) internal view returns (Vm.Log memory found) {
        bool seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(pair) && logs[i].topics[0] == selector) {
                found = logs[i];
                seen = true;
            }
        }
        assertTrue(seen, "the op emitted the event");
    }

    function _lastWord(Vm.Log memory log) internal pure returns (uint256 word) {
        bytes memory data = log.data;
        assembly ("memory-safe") {
            word := mload(add(data, mload(data)))
        }
    }

    function _recordOp() internal {
        preOpState = vm.snapshotState();
        preOpTaken = true;
        vm.recordLogs();
    }

    function _trailingGroups(address emitter) internal returns (uint256 present) {
        present = _trailingGroups(vm.getRecordedLogs(), emitter);
    }

    function _trailingGroups(Vm.Log[] memory logs, address emitter) internal returns (uint256 present) {
        uint256 firstGroupIdx = type(uint256).max;
        uint256 lastOrder;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter) continue;
            uint256 bit = _groupBit(logs[i].topics[0], logs[i]);
            if (bit == 0) {
                assertEq(firstGroupIdx, type(uint256).max, "no domain event after the first group sync");
                continue;
            }
            if (firstGroupIdx == type(uint256).max) firstGroupIdx = i;
            assertEq(present & bit, 0, "each group emitted at most once per op");
            assertGt(bit, lastOrder, "canonical group order (declaration order)");
            lastOrder = bit;
            present |= bit;
            _assertGroupMatchesGetters(bit, logs[i]);
        }
        _assertEachBucketSnapshottedOnce(logs, emitter);
        if (preOpTaken) _assertEmittedAreChanged(present);
    }

    function _assertEachBucketSnapshottedOnce(Vm.Log[] memory logs, address emitter) internal pure {
        bytes32[] memory seen = new bytes32[](logs.length);
        uint256 n;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter) continue;
            bool inputIsToken0;
            bool isLent;
            if (logs[i].topics[0] == IUniPoolPairCore.ExecBucketUpdated.selector) {
                (inputIsToken0, isLent) = abi.decode(logs[i].data, (bool, bool));
            } else if (logs[i].topics[0] == IUniPoolPairCore.ExecBucketPotUpdated.selector) {
                (inputIsToken0,) = abi.decode(logs[i].data, (bool, uint256));
            } else {
                continue;
            }
            bytes32 key = keccak256(abi.encode(logs[i].topics[1], inputIsToken0, isLent));
            for (uint256 j; j < n; ++j) {
                assertTrue(seen[j] != key, "a sub-bucket snapshotted twice in one op");
            }
            seen[n++] = key;
        }
    }

    function _assertEmittedAreChanged(uint256 present) internal {
        preOpTaken = false;
        bytes32[8] memory post = _groupHashes();
        uint256 postOpState = vm.snapshotState();
        vm.revertToState(preOpState);
        bytes32[8] memory pre = _groupHashes();
        vm.revertToState(postOpState);
        uint256 changed;
        for (uint256 i; i < 8; ++i) {
            if (pre[i] != post[i]) changed |= 1 << i;
        }
        assertEq(changed & ~present, 0, "a group changed without its snapshot");
        if (present & ~changed != 0) console2.log("SYNC-REDUNDANT mask", present & ~changed);
    }

    function _groupHashes() internal view returns (bytes32[8] memory h) {
        Ledger memory l0 = pair.ledger0();
        Ledger memory l1 = pair.ledger1();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        (,, uint256 priceScale, uint256 invariantD,,) = IUniPoolPair(address(pair)).getCurveParams();
        (uint256 priceOracle, uint256 lastPrices,, uint256 xcpProfit, uint256 virtualPrice) =
            IUniPoolPair(address(pair)).getOracleState();
        (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(pair)).getPriceBand();
        h[0] = keccak256(abi.encode(r0, r1, invariantD));
        h[1] = keccak256(abi.encode(priceScale, lastPrices, priceOracle, virtualPrice, xcpProfit));
        h[2] = keccak256(
            abi.encode(
                l0.interestMultiplier, l1.interestMultiplier, l0.supplyIndex, l1.supplyIndex, priceBuy, priceSell
            )
        );
        h[3] = keccak256(
            abi.encode(
                l0.protocolFeesAccumulated,
                l0.unrealizedInterestCut,
                l1.protocolFeesAccumulated,
                l1.unrealizedInterestCut
            )
        );
        h[4] = keccak256(abi.encode(l0.totalBorrowed, l0.scaledBorrow));
        h[5] = keccak256(abi.encode(l1.totalBorrowed, l1.scaledBorrow));
        h[6] = keccak256(abi.encode(l0.reserveShares, l0.totalSupplyShares, l0.reserveDust));
        h[7] = keccak256(abi.encode(l1.reserveShares, l1.totalSupplyShares, l1.reserveDust));
    }

    function _emits(Vm.Log[] memory logs, address emitter, bytes32 selector) internal pure returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == emitter && logs[i].topics[0] == selector) return true;
        }
        return false;
    }

    function _assertGroupMatchesGetters(uint256 bit, Vm.Log memory log) internal view {
        UniPoolPairFillHarness p = UniPoolPairFillHarness(log.emitter);
        if (bit == G_RESERVE) {
            (uint128 reserve0, uint128 reserve1, uint256 invariantD) = abi.decode(log.data, (uint128, uint128, uint256));
            (uint256 r0, uint256 r1) = IUniPoolPair(address(p)).getReserves();
            assertEq(reserve0, r0, "reserve0");
            assertEq(reserve1, r1, "reserve1");
            (,,, uint256 storedD,,) = IUniPoolPair(address(p)).getCurveParams();
            assertEq(invariantD, storedD, "invariantD");
        } else if (bit == G_ORACLE) {
            (uint256 priceScale,,,,,) = abi.decode(log.data, (uint256, uint256, uint256, uint256, uint256, uint256));
            (,, uint256 storedScale,,,) = IUniPoolPair(address(p)).getCurveParams();
            assertEq(priceScale, storedScale, "priceScale");
        } else if (bit == G_ACCRUAL) {
            AccrualEvt memory a = abi.decode(log.data, (AccrualEvt));
            assertEq(a.interestMultiplier0, IUniPoolPair(address(p)).getInterestMultiplier0(), "interestMultiplier0");
            assertEq(a.interestMultiplier1, IUniPoolPair(address(p)).getInterestMultiplier1(), "interestMultiplier1");
            (uint256 supplyIndex0, uint256 supplyIndex1) = IUniPoolPair(address(p)).getLastYieldAccumulator();
            assertEq(a.supplyIndex0, supplyIndex0, "supplyIndex0");
            assertEq(a.supplyIndex1, supplyIndex1, "supplyIndex1");
            (uint256 priceBuy, uint256 priceSell) = IUniPoolPair(address(p)).getPriceBand();
            assertEq(a.priceBuy, priceBuy, "priceBuy");
            assertEq(a.priceSell, priceSell, "priceSell");
        } else if (bit == G_FEE) {
            (uint128 fee0, uint128 cut0, uint128 fee1, uint128 cut1) =
                abi.decode(log.data, (uint128, uint128, uint128, uint128));
            (uint256 stored0, uint256 stored1) = IUniPoolPair(address(p)).getAccumulatedProtocolFees();
            assertEq(fee0, stored0, "protocolFeesAccumulated0");
            assertEq(fee1, stored1, "protocolFeesAccumulated1");
            assertEq(cut0, p.ledger0().unrealizedInterestCut, "unrealizedInterestCut0");
            assertEq(cut1, p.ledger1().unrealizedInterestCut, "unrealizedInterestCut1");
        } else if (bit == G_DEBT0 || bit == G_DEBT1) {
            (uint128 totalBorrowed, uint256 scaledBorrow) = abi.decode(log.data, (uint128, uint256));
            Ledger memory stored = bit == G_DEBT0 ? p.ledger0() : p.ledger1();
            assertEq(totalBorrowed, stored.totalBorrowed, "totalBorrowed");
            assertEq(scaledBorrow, stored.scaledBorrow, "scaledBorrow");
        } else {
            (uint128 reserveShares, uint256 totalSupplyShares, uint128 reserveDust) =
                abi.decode(log.data, (uint128, uint256, uint128));
            Ledger memory stored = bit == G_SHARES0 ? p.ledger0() : p.ledger1();
            assertEq(reserveShares, stored.reserveShares, "reserveShares");
            assertEq(totalSupplyShares, stored.totalSupplyShares, "totalSupplyShares");
            assertEq(reserveDust, stored.reserveDust, "reserveDust");
        }
    }

    function _openToken0Loan(uint128 borrowAmount, int16 tickOffset) internal returns (LoanId loanId) {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                price,
                IUniPoolPair(address(pair)).getInterestMultiplier0(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(true),
                true
            );
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;

        LoanParams memory lpar =
            LoanParams({ amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        BorrowParams memory bp =
            BorrowParams({ isToken0: true, loanParams: lpar, owner: borrower, to: borrower, callbackData: "" });

        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        (loanId,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    function _placeToken0Wall(uint128 inputAmount) internal returns (uint256 orderId, int24 tick) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 spot = (r0 * 1e18) / r1;
        tick = IUniPoolPair(address(pair)).calcTickAtPrice(spot, 1e27, 1e27, false) - 4;
        token0.mint(maker, inputAmount);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (orderId,) = pair.placeOrderTracked(true, tick, inputAmount, false, address(0));
        vm.stopPrank();
    }

    function _fillToken0Wall(int24 tick, uint128 amountIn) internal {
        token1.mint(filler, amountIn);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: amountIn, amountOut: 0, to: filler }));
        vm.stopPrank();
    }

    function _crankToken0Rates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
    }

    function test_genesisMint_emitsCurveAndLedgerSyncs() public {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        MockERC20 tokenD = new MockERC20("Mock D", "MCKD");
        tokenC.mint(owner, 1000e18);
        tokenD.mint(owner, 1000e18);
        tokenC.approve(address(factory), type(uint256).max);
        tokenD.approve(address(factory), type(uint256).max);

        vm.recordLogs();
        (IUniPoolPair p2,) = factory.createPairWithConfig(
            address(tokenC), address(tokenD), 10_000, 1000e18, 1000e18, lp, defaultPairCreationConfig()
        );

        Vm.Log[] memory recorded = vm.getRecordedLogs();
        Vm.Log memory pauseLog = recorded[recorded.length - 1];
        assertEq(pauseLog.emitter, address(p2), "the creation pause is the pair's last event");
        assertEq(pauseLog.topics[0], IUniPoolPairCore.PausedMaskUpdated.selector, "the creation pause follows the mint");
        Vm.Log[] memory logs = new Vm.Log[](recorded.length - 1);
        for (uint256 i; i < logs.length; ++i) {
            logs[i] = recorded[i];
        }
        uint256 present;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(p2)) continue;
            present |= _groupBit(logs[i].topics[0], logs[i]);
            if (logs[i].topics[0] == IUniPoolPairCore.ReserveSync.selector) {
                (uint128 r0,,) = abi.decode(logs[i].data, (uint128, uint128, uint256));
                assertEq(r0, 1000e18, "genesis reserve0");
            } else if (logs[i].topics[0] == IUniPoolPairCore.SharesSync.selector) {
                (uint128 reserveShares, uint256 totalSupplyShares, uint128 reserveDust) =
                    abi.decode(logs[i].data, (uint128, uint256, uint128));
                assertEq(reserveShares, 1000e18, "genesis reserveShares == deposit at L == RAY");
                assertEq(totalSupplyShares, 1000e18, "genesis totalSupplyShares == reserveShares");
                assertEq(reserveDust, 0, "genesis banks no dust at L == RAY");
            } else if (logs[i].topics[0] == IUniPoolPairCore.OracleSync.selector) {
                (
                    uint256 priceScale,
                    uint256 lastPrices,
                    uint256 priceOracle,
                    uint256 virtualPrice,
                    uint256 xcpProfit,
                    uint256 bandSpot
                ) = abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, uint256, uint256));
                assertGt(priceScale, 0, "genesis priceScale set");
                assertEq(priceOracle, priceScale, "genesis oracle starts at the peg");
                assertEq(virtualPrice, 1e18, "genesis LP virtual price is 1.0");
                assertEq(xcpProfit, 1e18, "genesis profit tracker at break-even");
                assertEq(lastPrices, priceScale, "genesis spot hold starts at the peg");
                assertGt(bandSpot, 0, "genesis publishes the spot the band decays toward");
            } else if (logs[i].topics[0] == IUniPoolPairCore.AccrualSync.selector) {
                AccrualEvt memory a = abi.decode(logs[i].data, (AccrualEvt));
                assertEq(a.interestMultiplier0, 1e27, "genesis M0 baseline");
                assertEq(a.supplyIndex0, 1e27, "genesis L0 baseline");
                assertGt(a.priceBuy, 0, "genesis band anchor initialized");
                assertEq(a.bandSpot, 0, "the genesis preamble had no curve to decay toward");
            } else if (logs[i].topics[0] == IUniPoolPairCore.FeeSync.selector) {
                (uint128 fee0, uint128 cut0, uint128 fee1, uint128 cut1) =
                    abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
                assertEq(uint256(fee0) + fee1, 0, "genesis fee pots empty");
                assertEq(uint256(cut0) + cut1, 0, "genesis unrealized cuts empty");
            }
        }
        assertEq(
            present,
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_SHARES0 | G_SHARES1,
            "genesis emits exactly its t0 baseline: no debt sides"
        );
        assertEq(_trailingGroups(logs, address(p2)), present, "genesis log order");
    }

    function test_secondMint_emitsCurveAndLedgerSyncs() public {
        token0.mint(lp, 100_000e18);
        token1.mint(lp, 50_000e18);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.mint(100_000e18, 50_000e18, lp, "");
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_RESERVE | G_SHARES0 | G_SHARES1, "mint: reserves + both share sides");
    }

    function test_burn_emitsCurveAndLedgerSyncs() public {
        uint256 lpBalance = lpOf(address(pair)).balanceOf(lp);
        vm.startPrank(lp);
        _recordOp();
        pair.burn(lpBalance / 4, lp);
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_RESERVE | G_SHARES0 | G_SHARES1, "burn: reserves + both share sides");
    }

    function test_swap_emitsAllGroups() public {
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_FEE | G_SHARES0 | G_SHARES1,
            "swap: reserves, oracle, fee, both share mirrors"
        );
    }

    function test_swap_sharesSyncCarriesReserveDust() public {
        _matureSupplyIndex(true, token0, 1e9 * RAY);
        _matureSupplyIndex(false, token1, 3e9 * RAY);
        _assertSwapHeartbeatReplaysMintBasis(token0, 2e9 + 123_456_789, false);
        _assertSwapHeartbeatReplaysMintBasis(token1, 5e9 + 987_654_321, true);
    }

    function _matureSupplyIndex(bool isToken0, MockERC20 token, uint256 supplyIndex) internal {
        pair.forceSupplyIndex(isToken0, supplyIndex);
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        token.mint(address(pair), uint256(l.reserveShares) * supplyIndex / RAY - token.balanceOf(address(pair)));
    }

    function _assertSwapHeartbeatReplaysMintBasis(MockERC20 tokenIn, uint128 amountIn, bool isToken0Out) internal {
        tokenIn.mint(trader, amountIn);
        vm.warp(vm.getBlockTimestamp() + 1);
        vm.startPrank(trader);
        tokenIn.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: trader, callBackData: "" })
        );
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();

        Ledger memory inSide = isToken0Out ? pair.ledger1() : pair.ledger0();
        assertGt(inSide.reserveDust, 0, "the swap banked a sub-share remainder");
        (uint256 basis0, uint256 basis1) = IUniPoolPairViews(address(pair)).getMintBasis();
        assertEq(_replayLpBasis(logs, true), basis0, "token0 heartbeat replay == getMintBasis");
        assertEq(_replayLpBasis(logs, false), basis1, "token1 heartbeat replay == getMintBasis");
    }

    function _replayLpBasis(Vm.Log[] memory logs, bool isToken0) internal view returns (uint256 basis_) {
        uint256 reserveShares;
        uint256 reserveDust;
        uint256 supplyIndex;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair)) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.AccrualSync.selector) {
                AccrualEvt memory a = abi.decode(logs[i].data, (AccrualEvt));
                supplyIndex = isToken0 ? a.supplyIndex0 : a.supplyIndex1;
            } else if (
                logs[i].topics[0] == IUniPoolPairCore.SharesSync.selector
                    && (uint256(logs[i].topics[1]) == 1) == isToken0
            ) {
                (reserveShares,, reserveDust) = abi.decode(logs[i].data, (uint128, uint256, uint128));
            }
        }
        assertGt(supplyIndex, 0, "the heartbeat carried the side's supply index");
        basis_ = reserveShares * supplyIndex / RAY + reserveDust;
    }

    function test_updateState_elapsed_emitsAccrualSyncOnly() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _recordOp();
        pair.updateState();
        assertEq(_trailingGroups(address(pair)), G_ACCRUAL, "elapsed updateState: accrual only");
    }

    function test_updateState_sameBlock_emitsNothing() public {
        pair.updateState();
        _recordOp();
        pair.updateState();
        assertEq(_trailingGroups(address(pair)), 0, "same-block updateState: no sync at all");
    }

    function test_swap_oracleSync_publishesTheSpotTheBandRestsOn() public {
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        uint256 bandSpot = _lastWord(_lastLog(vm.getRecordedLogs(), IUniPoolPairCore.OracleSync.selector));
        assertGt(bandSpot, 0, "the committed curve is priceable");
        (,, FeeParams memory feesNow) = IUniPoolPairViews(address(pair)).getReservesAndFees();
        assertGt(feesNow.priceBuy, bandSpot, "right after the trade the upper anchor still lags above the spot");
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        (,, FeeParams memory feesLater) = IUniPoolPairViews(address(pair)).getReservesAndFees();
        assertEq(feesLater.priceBuy, bandSpot, "a full window decays the upper anchor onto the published spot");
        assertEq(feesLater.priceSell, bandSpot, "and the lower anchor");
    }

    function test_updateState_accrualSync_publishesTheSpotTheAdvanceDecayedToward() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        vm.recordLogs();
        pair.updateState();
        AccrualEvt memory a =
            abi.decode(_lastLog(vm.getRecordedLogs(), IUniPoolPairCore.AccrualSync.selector).data, (AccrualEvt));
        assertGt(a.bandSpot, 0, "the pre-op curve is priceable");
        assertEq(a.priceBuy, a.bandSpot, "a full window decays the upper anchor onto the spot it published");
        assertEq(a.priceSell, a.bandSpot, "and the lower anchor");
    }

    function test_placeOrders_rerunApplyingAReset_publishesTheFirstPreambleSpot() public {
        _dueLastToken0LoanBehindAMovedSpot();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint256 priceBuy,) = IUniPoolPair(address(pair)).getPriceBand();
        int24 tick = _spotTick0() - 40;
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: tick,
            inputAmount: 1000e18,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        orders[1] = orders[0];
        token0.mint(maker, 2000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.placeOrdersTracked(orders, address(0));
        vm.stopPrank();
        _assertFirstPreambleSpotPublished(priceBuy);
    }

    function test_exitOrders_rerunApplyingAReset_publishesTheFirstPreambleSpot() public {
        _dueLastToken0LoanBehindAMovedSpot();
        int24 tick = _spotTick0() - 40;
        token0.mint(maker, 2000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 first,) = pair.placeOrderTracked(true, tick, 1000e18, false, address(0));
        (uint256 second,) = pair.placeOrderTracked(true, tick - 1, 1000e18, false, address(0));
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint256 priceBuy,) = IUniPoolPair(address(pair)).getPriceBand();
        OrderExit[] memory exits = new OrderExit[](2);
        exits[0] = _cancelExit(second);
        exits[1] = _cancelExit(first);
        vm.prank(maker);
        vm.recordLogs();
        pair.exitOrders(exits, address(0));
        _assertFirstPreambleSpotPublished(priceBuy);
    }

    function _dueLastToken0LoanBehindAMovedSpot() internal {
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        token1.mint(trader, 100_000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 100_000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function _cancelExit(uint256 orderId) internal pure returns (OrderExit memory exit_) {
        exit_ = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: orderId,
            amount: 0,
            requireCash: false,
            tick: 0
        });
    }

    function _assertFirstPreambleSpotPublished(uint256 priceBuyBefore) internal {
        AccrualEvt memory a =
            abi.decode(_lastLog(vm.getRecordedLogs(), IUniPoolPairCore.AccrualSync.selector).data, (AccrualEvt));
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), 0, "the first preamble liquidated the last loan");
        assertEq(a.interestMultiplier0, RAY, "a later entry's re-run applied the pending reset");
        assertNotEq(a.priceBuy, priceBuyBefore, "the first preamble moved the anchors");
        assertEq(a.priceBuy, a.bandSpot, "a full window decays the upper anchor onto the spot it published");
        assertEq(a.priceSell, a.bandSpot, "and the lower anchor");
    }

    function test_swap_sameBlockAfterPreamble_publishesNoAccrualSync() public {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        pair.updateState();
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        vm.recordLogs();
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(
                logs[i].topics[0] != IUniPoolPairCore.AccrualSync.selector,
                "a same-block follow-up advances nothing and republishes no accrual group"
            );
        }
    }

    function test_borrow_emitsDebtSideLedgerOnly() public {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(price, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e19, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_FEE | G_DEBT0, "non-lent borrow: debt side + the fee pot");
    }

    /// @notice The two ledgers of a lent-collateral loan are emitted by TWO calls, never one. `borrow` mints no
    /// collateral-side shares at all now — it admits pure custody — so its sync carries the debt side and the fee
    /// pot and nothing else, whatever the borrower intends to do next; the collateral-side shares group arrives
    /// only with the separate {IUniPoolPairCore.lendCollateral}.
    function test_borrowThenLendCollateral_emitsTheLedgersInSeparateCalls() public {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(price, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        (LoanId loanId,) = pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: 1e19, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        assertEq(
            _trailingGroups(address(pair)),
            G_FEE | G_DEBT0,
            "borrow: debt side + the fee pot, NO collateral-side shares (lent intent or not)"
        );

        _recordOp();
        pair.lendCollateral(loanId);
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_SHARES1, "the opt-in carries the collateral-side shares by itself");
    }

    function test_borrowMultiple_emitsDebtSideLedger() public {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 price = (r1 * 1e18) / r0;
        int24 baseTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(price, IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        LoanParams[] memory loans = new LoanParams[](2);
        loans[0] = LoanParams({ amountOut: 5e18, liquidationTick: baseTick, maxCollateralIn: type(uint128).max });
        loans[1] = LoanParams({ amountOut: 5e18, liquidationTick: baseTick + 1, maxCollateralIn: type(uint128).max });
        token1.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.borrowTracked(
            BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: borrower, to: borrower, callbackData: "" })
        );
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_FEE | G_DEBT0, "multi borrow: debt side + fee pot");
    }

    function test_repay_emitsDebtSideLedger() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        token0.mint(borrower, 1e19);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        (bool success,) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 1e19,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertTrue(success, "repay succeeds");
        assertEq(_trailingGroups(address(pair)), G_DEBT0, "direct same-block repay: debt side only");
    }

    function test_repay_onLiquidatedLoan_emitsLiquidationGroups() public {
        LoanId loanId = _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        vm.prank(borrower);
        _recordOp();
        (bool success, uint256 remaining) = pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 1e21,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: false,
                callbackData: ""
            })
        );
        assertFalse(success, "loan was liquidated in the preamble");
        assertEq(remaining, 0);
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_DEBT0 | G_SHARES0 | G_SHARES1,
            "preamble liquidation: everything but the untouched token1 debt"
        );
    }

    function test_liquidate_emitsAllGroups() public {
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        pair.liquidate();
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_DEBT0 | G_SHARES0 | G_SHARES1,
            "liquidation: all but token1 debt"
        );
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), 0, "loan written off");
    }

    function test_placeOrder_nonLent_emitsNoSync() public {
        _recordOp();
        _placeToken0Wall(10_000e18);
        assertEq(_trailingGroups(address(pair)), 0, "same-block non-lent place: NO sync events at all");
    }

    function test_placeOrder_lent_emitsInputSideLedger() public {
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 spot = (r0 * 1e18) / r1;
        int24 tick = IUniPoolPair(address(pair)).calcTickAtPrice(spot, 1e27, 1e27, false) - 4;
        token0.mint(maker, 10_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.placeOrderTracked(true, tick, 10_000e18, true, address(0));
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_SHARES0, "lent place: input-side shares");
    }

    function test_cancelOrder_emitsAccrualFromElapsedPreambleOnly() public {
        (uint256 orderId,) = _placeToken0Wall(10_000e18);
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(maker);
        _recordOp();
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(_trailingGroups(address(pair)), G_ACCRUAL, "non-lent cancel after warp: accrual only");
    }

    function test_cancelOrder_fullyFilled_settleOnly_emitsNoSync() public {
        (uint256 orderId, int24 tick) = _placeToken0Wall(10_000e18);
        _fillToken0Wall(tick, 100_000e18);
        vm.prank(maker);
        _recordOp();
        pair.cancelOrder(orderId, 0, false, address(0));
        assertEq(_trailingGroups(address(pair)), 0, "same-block settle-only cancel: no sync");
    }

    function test_collectOrder_partialFill_emitsNoSync() public {
        (uint256 orderId, int24 tick) = _placeToken0Wall(10_000e18);
        _fillToken0Wall(tick, 100e18);
        vm.prank(maker);
        _recordOp();
        pair.collectOrder(orderId, address(0));
        assertEq(_trailingGroups(address(pair)), 0, "same-block collect: no sync (pots are not sync fields)");
    }

    function test_fillTick_emitsAllGroups() public {
        (, int24 tick) = _placeToken0Wall(10_000e18);
        token1.mint(filler, 100e18);
        vm.startPrank(filler);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 100e18, amountOut: 0, to: filler }));
        vm.stopPrank();
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_FEE | G_SHARES1,
            "external fill: fee inflow moves the curve + the in-side share mirror"
        );
    }

    function test_lend_emitsSideLedger() public {
        token0.mint(lender, 1000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.lendAssets(true, 1000e18, address(0));
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_SHARES0, "lend: side shares only");
    }

    function test_unlend_emitsSideLedger() public {
        token0.mint(lender, 1000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 1000e18, address(0));
        _recordOp();
        pair.unlendShares(true, 400e18, address(0));
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_SHARES0, "unlend: side shares only");
    }

    function test_lendCollateral_emitsCollateralSideLedger() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        vm.prank(borrower);
        _recordOp();
        pair.lendCollateral(loanId);
        assertEq(_trailingGroups(address(pair)), G_SHARES1, "lend toggle: collateral-side shares");
    }

    function test_unlendCollateral_emitsCollateralSideLedger() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        vm.prank(borrower);
        pair.lendCollateral(loanId);
        vm.prank(borrower);
        _recordOp();
        pair.unlendCollateral(loanId);
        assertEq(_trailingGroups(address(pair)), G_SHARES1, "unlend toggle: collateral-side shares");
    }

    function test_transferLoan_emitsNoSync() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        vm.prank(borrower);
        _recordOp();
        pair.transferLoan(loanId, trader);
        assertEq(_trailingGroups(address(pair)), 0, "ownership move touches no sync field");
    }

    function _swapForProtocolFees() internal {
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
    }

    function test_distributeProtocolFees_emitsAccrualSync() public {
        _swapForProtocolFees();
        _recordOp();
        pair.distributeProtocolFees();
        assertEq(_trailingGroups(address(pair)), G_FEE, "fee distribution: the pot only");
    }

    function test_distributeProtocolFees_afterAccrual_emitsTheGroupsOnceAfterThePayout() public {
        _swapForProtocolFees();
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _recordOp();
        pair.distributeProtocolFees();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_emits(logs, address(pair), IUniPoolPairCore.ProtocolFeesDistributed.selector), "pot paid out");
        assertEq(
            _trailingGroups(logs, address(pair)), G_ACCRUAL | G_FEE, "accrual books a cut, the payout drains the pot"
        );
        assertGt(IUniPoolPair(address(pair)).getTotalBorrowed0(), 0, "loan still open");
    }

    function test_distributeProtocolFees_afterLiquidation_emitsTheGroupsOnceAfterThePayout() public {
        _swapForProtocolFees();
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        pair.distributeProtocolFees();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(_emits(logs, address(pair), IUniPoolPairCore.ProtocolFeesDistributed.selector), "pot paid out");
        assertEq(
            _trailingGroups(logs, address(pair)),
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_DEBT0 | G_SHARES0 | G_SHARES1,
            "preamble liquidation, then the payout: all but token1 debt"
        );
        assertEq(IUniPoolPair(address(pair)).getTotalBorrowed0(), 0, "loan written off in the preamble");
    }

    function test_setInterestRates_emitsAccrualSync() public {
        _openToken0Loan(1e21, 4);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        _crankToken0Rates();
        assertEq(_trailingGroups(address(pair)), G_ACCRUAL | G_FEE, "rate setter: settled accrual + its protocol cut");
        assertGt(IUniPoolPair(address(pair)).getInterestMultiplier0(), 1e27, "the accrual window settled");
    }

    function test_setBorrowLimitBps_emitsAccrualSync() public {
        _openToken0Loan(1e21, 4);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        _recordOp();
        factory.setBorrowLimitBps(8000, pairs);
        assertEq(_trailingGroups(address(pair)), G_ACCRUAL | G_FEE, "limit setter: settled accrual + its protocol cut");
    }

    function test_setLendFactor_emitsAccrualSync() public {
        _openToken0Loan(1e21, 4);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        _recordOp();
        factory.setLendFactor(20_000, tokens);
        assertEq(
            _trailingGroups(address(pair)), G_ACCRUAL | G_FEE, "lend-factor setter: settled accrual + its protocol cut"
        );
    }

    function test_liquidateBounded_emitsAllGroups() public {
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        pair.liquidate(5);
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_DEBT0 | G_SHARES0 | G_SHARES1,
            "bounded liquidation: everything but the untouched token1 debt"
        );
    }

    function _openToken1Loan(uint128 borrowAmount, int16 tickOffset) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 currentTick = IUniPoolPair(address(pair))
            .calcTickAtPrice(
                (r0 * 1e18) / r1,
                IUniPoolPair(address(pair)).getInterestMultiplier1(),
                IUniPoolPair(address(pair)).previewYieldAccumulator(false),
                true
            );
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + tickOffset;
        token0.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _crankToken1Rates() internal {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: false });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 80_000,
                interestRateOptimalBps: 1500,
                interestRateAddBps: 18_500
            }),
            tokens
        );
    }

    function test_borrowToken1_emitsDebtSide1() public {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        int24 liqTick = IUniPoolPair(address(pair))
            .calcTickAtPrice((r0 * 1e18) / r1, IUniPoolPair(address(pair)).getInterestMultiplier1(), 1e27, true)
        + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        token0.mint(borrower, 100_000e18);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.borrowTracked(
            BorrowParams({
                isToken0: false,
                loanParams: LoanParams({
                    amountOut: 1e19, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), G_FEE | G_DEBT1, "token1 borrow: the OTHER debt side + fee pot");
    }

    function test_liquidateBothSides_emitsBothDebtSides() public {
        _openToken0Loan(1e21, 3);
        _openToken1Loan(1e21, 3);
        _crankToken0Rates();
        _crankToken1Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        pair.liquidate();
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_ACCRUAL | G_FEE | G_DEBT0 | G_DEBT1 | G_SHARES0 | G_SHARES1,
            "both-sides liquidation: every group, both debt sides accumulated across the two commits"
        );
        assertEq(
            IUniPoolPair(address(pair)).getTotalBorrowed0() + IUniPoolPair(address(pair)).getTotalBorrowed1(),
            0,
            "both loans written off (fixture sanity)"
        );
    }

    function _spotTick0() internal view returns (int24 tick) {
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        tick = IUniPoolPair(address(pair)).calcTickAtPrice((r0 * 1e18) / r1, 1e27, 1e27, false);
    }

    function _depositLiquidity(int24 tick, uint128 amount0) internal {
        token0.mint(maker, amount0);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.placeLiquidity(tick, amount0, 0, 0, address(0));
        vm.stopPrank();
    }

    function test_placeLiquidity_emitsSyncLast() public {
        _depositLiquidity(_spotTick0() - 4, 10_000e18);
        _trailingGroups(address(pair));
    }

    function test_closeLiquidity_emitsSyncLast() public {
        int24 tick = _spotTick0() - 4;
        _depositLiquidity(tick, 10_000e18);
        vm.prank(maker);
        _recordOp();
        pair.closeLiquidity(tick, 0.5e18, address(0));
        _trailingGroups(address(pair));
    }

    function test_placeOrders_emitsSyncLast() public {
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        int24 tick = _spotTick0() - 4;
        OrderPlacement[] memory orders = new OrderPlacement[](2);
        orders[0] = OrderPlacement({
            isLiquidity: false,
            inputIsToken0: true,
            isLent: false,
            tick: tick,
            inputAmount: 1000e18,
            amount0Max: 0,
            amount1Max: 0,
            minShares: 0
        });
        orders[1] = orders[0];
        orders[1].isLent = true;
        orders[1].tick = tick - 1;
        token0.mint(maker, 2000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.placeOrdersTracked(orders, address(0));
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_exitOrders_emitsSyncLast() public {
        (uint256 orderId, int24 tick) = _placeToken0Wall(10_000e18);
        _fillToken0Wall(tick, 100e18);
        OrderExit[] memory exits = new OrderExit[](1);
        exits[0] = OrderExit({
            kind: uint8(IUniPoolPairCore.ActionKind.CANCEL_ORDER),
            orderId: orderId,
            amount: 0,
            requireCash: false,
            tick: 0
        });
        vm.prank(maker);
        _recordOp();
        pair.exitOrders(exits, address(0));
        _trailingGroups(address(pair));
    }

    function test_cancelOrder_partiallyFilled_emitsSyncLast() public {
        (uint256 orderId, int24 tick) = _placeToken0Wall(10_000e18);
        _fillToken0Wall(tick, 100e18);
        vm.warp(vm.getBlockTimestamp() + 61);
        vm.prank(maker);
        _recordOp();
        pair.cancelOrder(orderId, 0, false, address(0));
        _trailingGroups(address(pair));
    }

    function test_cancelOrder_lentCash_emitsSyncLast() public {
        vm.prank(address(factory));
        pair.setLendFactor(true, 10_000);
        int24 tick = _spotTick0() - 4;
        token0.mint(maker, 10_000e18);
        vm.startPrank(maker);
        token0.approve(address(pair), type(uint256).max);
        (uint256 orderId,) = pair.placeOrderTracked(true, tick, 10_000e18, true, address(0));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _recordOp();
        pair.cancelOrder(orderId, 0, true, address(0));
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_moveLoanTick_emitsSyncLast() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        int24 tick = IUniPoolPair(address(pair)).getLoan(loanId).tick;
        vm.startPrank(borrower);
        _recordOp();
        pair.moveLoanTick(
            MoveLoanTickParams({
                loanId: loanId, tick: tick + 2, maxCollateralIn: type(uint128).max, to: borrower, callbackData: ""
            })
        );
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_repayLentCollateral_emitsSyncLast() public {
        LoanId loanId = _openToken0Loan(1e19, 4);
        vm.prank(borrower);
        pair.lendCollateral(loanId);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        token0.mint(borrower, 2e19);
        vm.startPrank(borrower);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.repay(
            RepayParams({
                loanId: loanId,
                amount: 5e18,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp() + 1),
                requireCash: true,
                callbackData: ""
            })
        );
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_repegDonate_emitsSyncLast() public {
        vm.startPrank(address(factory));
        pair.setSwapPriceToleranceBps(type(uint16).max);
        pair.setFees(2000, 500, 0, 0);
        vm.stopPrank();
        token0.mint(trader, 400_000e18);
        vm.startPrank(trader);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: 300_000e18, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            pair.swap(SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: false, to: trader, callBackData: "" }));
        }
        (,,,,, uint256 amount0,) = IUniPoolPair(address(pair)).previewRepeg();
        assertLt(amount0, 100_000e18, "the drift leaves a donation-funded repeg (fixture sanity)");
        _recordOp();
        pair.repegDonate(uint128(amount0), 0);
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_forceRepeg_emitsSyncLast() public {
        _swapForProtocolFees();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(address(factory));
        _recordOp();
        pair.forceRepeg();
        _trailingGroups(address(pair));
    }

    function test_rampAGamma_thenStop_emitsSyncLast() public {
        (uint64 ann, uint64 gamma,,,,) = IUniPoolPair(address(pair)).getCurveParams();
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(address(factory));
        _recordOp();
        pair.rampAGamma(ann + ann / 10, gamma, uint64(vm.getBlockTimestamp() + 7 days));
        _trailingGroups(address(pair));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        vm.prank(address(factory));
        _recordOp();
        pair.stopRampAGamma();
        _trailingGroups(address(pair));
    }

    function test_skimSurplus_emitsSyncLast() public {
        token0.mint(address(pair), 1e18);
        vm.prank(address(factory));
        _recordOp();
        pair.skimSurplus(true, owner, type(uint256).max);
        _trailingGroups(address(pair));
    }

    function test_stabilize_emitsSyncLast() public {
        _openToken0Loan(1e21, 3);
        _crankToken0Rates();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _recordOp();
        pair.stabilize();
        _trailingGroups(address(pair));
    }

    function test_lendShares_unlendAssets_emitSyncLast() public {
        token0.mint(lender, 1000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.lendShares(true, 500e18, address(0));
        _trailingGroups(address(pair));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        _recordOp();
        pair.unlendAssets(true, 100e18, address(0));
        _trailingGroups(address(pair));
        vm.stopPrank();
    }

    function test_executeFor_ownBatchOfOne_emitsSyncLast() public {
        token0.mint(lender, 1000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 1000e18, address(0));
        Action[] memory actions = new Action[](1);
        actions[0] = Action({
            kind: uint8(IUniPoolPairCore.ActionKind.UNLEND_SHARES), data: abi.encode(true, uint128(400e18), lender)
        });
        _recordOp();
        pair.executeFor(
            lender, Delegation({ actions: actions, executor: address(0), nonce: 0, deadline: 0, reusable: false }), ""
        );
        vm.stopPrank();
        _trailingGroups(address(pair));
    }

    function test_settlingSetters_emitSyncLast() public {
        _openToken0Loan(1e19, 4);
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint16 lendBorrowBps = IUniPoolPair(address(pair)).getLendBorrowBps();
        vm.prank(address(factory));
        _recordOp();
        pair.setLendBorrowBps(lendBorrowBps);
        _trailingGroups(address(pair));
        vm.warp(vm.getBlockTimestamp() + 1 days);
        uint64 priceDecay = IUniPoolPair(address(pair)).getPriceDecay();
        vm.prank(address(factory));
        _recordOp();
        pair.setPriceDecay(priceDecay);
        _trailingGroups(address(pair));
    }

    function test_swap_zeroProtocolFee_publishesNoFeeSync() public {
        (uint24 lpFee,, uint24 burnFee) = IUniPoolPair(address(pair)).getFeesPips();
        vm.prank(address(factory));
        pair.setFees(lpFee, 0, burnFee, 0);
        token1.mint(trader, 1000e18);
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);
        _recordOp();
        pair.swap(SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();
        assertEq(
            _trailingGroups(address(pair)),
            G_RESERVE | G_ORACLE | G_SHARES0 | G_SHARES1,
            "a zero protocol fee leaves the fee pot alone, and its snapshot out"
        );
    }

    function test_borrow_zeroLoanFee_publishesNoFeeSync() public {
        vm.prank(address(factory));
        pair.setProtocolLoanFeePips(0, true);
        _recordOp();
        _openToken0Loan(1e19, 4);
        assertEq(_trailingGroups(address(pair)), G_DEBT0, "a zero loan fee: the debt side only");
    }

    function test_nonSettlingSetters_publishNoGroup() public {
        _openToken0Loan(1e19, 4);
        _feeSetterOps();
        _limitSetterOps();
        _curveSetterOps();
    }

    function _feeSetterOps() internal {
        IUniPoolPair v = IUniPoolPair(address(pair));
        {
            (uint24 lpFee, uint24 protocolFee, uint24 burnFee) = v.getFeesPips();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setFees, (lpFee, protocolFee, burnFee, 0)));
        }
        {
            (uint24 outFee, uint64 feeGamma) = v.getDynamicFeeParams();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setDynamicFee, (outFee, feeGamma)));
        }
        {
            (uint24 makerLent, uint24 makerNonLent) = v.getMakerFeesPips();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setMakerFees, (makerLent, makerNonLent)));
        }
        {
            (uint24 utilMax, uint16 utilKink) = v.getUtilizationFee();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setUtilizationFee, (utilMax, utilKink)));
        }
        {
            (uint24 loanFee0,) = v.getProtocolLoanFeesPips();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setProtocolLoanFeePips, (loanFee0, true)));
        }
        _setterOp(abi.encodeCall(IUniPoolPairCore.setFeeCollector, (v.getFeeCollector())));
    }

    function _limitSetterOps() internal {
        IUniPoolPair v = IUniPoolPair(address(pair));
        {
            (uint16 minFill, uint16 maxFill) = v.getFillTicks();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setFillTicks, (minFill, maxFill)));
        }
        {
            (uint32 perTick, uint32 perRange) = v.getMaxBorrowPerTickAndRange();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setMaxBorrowPerTickAndRange, (perTick, perRange)));
        }
        {
            (uint128 min0,) = v.getMinTokenAmounts();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setMinTokenAmount, (true, min0)));
        }
        _setterOp(abi.encodeCall(IUniPoolPairCore.setLentOrderFactor, (v.getLentOrderFactor())));
        _setterOp(abi.encodeCall(IUniPoolPairCore.setLiquidationPenaltyBps, (v.getLiquidationPenaltyBps())));
        _setterOp(abi.encodeCall(IUniPoolPairCore.setPaused, (v.getPausedMask(), true)));
    }

    function _curveSetterOps() internal {
        IUniPoolPair v = IUniPoolPair(address(pair));
        {
            (uint64 extraProfit, uint64 adjustmentStep, uint64 maTime) = v.getRepegParams();
            _setterOp(abi.encodeCall(IUniPoolPairCore.setRepegParams, (extraProfit, adjustmentStep, maTime)));
        }
        _setterOp(abi.encodeCall(IUniPoolPairCore.setSwapPriceToleranceBps, (v.getSwapPriceToleranceBps())));
        _setterOp(abi.encodeCall(IUniPoolPairCore.setTickBuffer, (v.getTickBuffer())));
        _setterOp(abi.encodeCall(IUniPoolPairCore.setCapacityModel, (v.getCapacityModel())));
    }

    function _setterOp(bytes memory call) internal {
        vm.warp(vm.getBlockTimestamp() + 1 hours);
        _recordOp();
        vm.prank(address(factory));
        (bool ok,) = address(pair).call(call);
        assertTrue(ok, "setter accepted its own current value");
        assertEq(_trailingGroups(address(pair)), 0, "a non-settling setter publishes no group");
    }

    function test_flashLoan_publishesNoGroup() public {
        SyncFlashBorrower flash = new SyncFlashBorrower();
        _recordOp();
        flash.borrow(IUniPoolPair(address(pair)), address(token0), 1000e18);
        assertEq(_trailingGroups(address(pair)), 0, "a flash loan moves no group");
    }

    function test_invalidateNonces_publishesNoGroup() public {
        vm.prank(lender);
        _recordOp();
        pair.invalidateNonces(0, 1);
        assertEq(_trailingGroups(address(pair)), 0, "a nonce invalidation moves no group");
    }

    function test_transferSupply_publishesNoGroup() public {
        token0.mint(lender, 1000e18);
        vm.startPrank(lender);
        token0.approve(address(pair), type(uint256).max);
        pair.lendAssets(true, 1000e18, address(0));
        (address supplyToken0,) = IUniPoolPair(address(pair)).getSupplyTokens();
        _recordOp();
        IERC20(supplyToken0).transfer(trader, 400e18);
        vm.stopPrank();
        assertEq(_trailingGroups(address(pair)), 0, "a position transfer moves no aggregate");
    }

    function test_updateState_reentrancyFromSwapCallbackReverts() public {
        UpdateStateReenteringPayer payer = new UpdateStateReenteringPayer(address(pair));
        token1.mint(address(payer), 1000e18);
        vm.expectRevert(abi.encodeWithSignature("ReentrancyGuardReentrantCall()"));
        payer.doSwap(
            SwapParams({ amountIn: 1000e18, amountOut: 0, isToken0Out: true, to: address(payer), callBackData: "" })
        );
    }
}
