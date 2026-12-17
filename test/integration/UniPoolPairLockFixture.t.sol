// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";
import { Vm } from "forge-std/Vm.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import {
    BorrowParams,
    FillTickParams,
    InterestParams,
    LiquidationResult,
    LoanId,
    LoanInfo,
    LoanParams,
    PairCreationConfig,
    PairToken,
    RepayParams,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_D } from "../../src/libraries/CryptoSwapConstants.sol";
import { CryptoSwapMath } from "../../src/libraries/CryptoSwapMath.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { RAY, WAD } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { gridOf } from "../utils/CurveMatrix.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans, OwnedLoans } from "../utils/LoanLists.sol";
import { openPair } from "../utils/OpenPair.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";
import { Ledger, UniPoolPairFillHarness, deployUniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;
using OrderBook for IUniPoolPair;
using OrderBook for IUniPoolPairCore;
using OrderBook for UniPoolPairFillHarness;

abstract contract UniPoolPairLockFixture is Test {
    function _tier() internal view virtual returns (uint24 tier_) {
        tier_ = 10_000;
    }

    function _pairConfig() internal view virtual returns (PairCreationConfig memory config_) {
        config_ = defaultPairCreationConfig();
    }

    using FixedPointMathLib for uint256;

    uint8 internal constant PRICED = 0;
    uint8 internal constant OUT_OF_RATIO = 1;
    uint8 internal constant OUT_OF_BOUNDS = 2;
    uint256 internal constant K = PairConstants.LOCK_RAW_UNITS;
    uint256 internal constant GATE_RAW = PairConstants.LOCK_RAW_UNITS * 100 + 37;
    uint256 internal constant MIN_VALUE0 = 6e16;
    uint256 internal constant MAX_VALUE0 = 1e32;

    struct Exit {
        uint256 lock;
        uint256 supply;
        uint256 reserve0;
        uint256 reserve1;
        uint256 basis0;
        uint256 basis1;
        uint256 index0;
        uint256 index1;
        uint256 left0;
        uint256 left1;
        uint256 leftBasis0;
        uint256 leftBasis1;
        uint8 status;
        uint256 dLeft;
        uint256 paid0;
        uint256 paid1;
        bool[2] unpricedBeforeExit;
    }

    struct Entry {
        uint256 deposit0;
        uint256 deposit1;
        uint256 lpMinted;
        uint256 reserve0;
        uint256 reserve1;
        uint256 d;
        uint256 basisPpm;
        uint256 curvePpm;
    }

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal newcomer = address(0x7E7C0);
    address internal trader = address(0xB0110);
    address internal borrower = address(0xB0B0);
    address internal maker = address(0x1A4E);
    address internal lender = address(0x1E4D);

    UniPoolFactory internal factory;
    UniPoolPairFillHarness internal pair;
    IUniPoolPair internal views;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;
    uint8 internal dec0;
    uint8 internal dec1;
    address[] internal holders;
    uint256[] internal orderIds;
    int24[] internal orderTicks;
    bool[] internal orderInputIsToken0;

    function setUp() public virtual {
        UpgradeableBeacon beacon = deployUpgradeableBeacon(_pairImplementation(), owner);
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
    }

    function _pairImplementation() internal virtual returns (address impl_) {
        impl_ = address(deployUniPoolPairFillHarness());
    }

    function _newTokens(uint8 decimals0, uint8 decimals1) internal {
        DecimalMockERC20 a = new DecimalMockERC20();
        DecimalMockERC20 b = new DecimalMockERC20();
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        (dec0, dec1) = (decimals0, decimals1);
        token0.setDecimals(decimals0);
        token1.setDecimals(decimals1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
    }

    function _tryCreate(uint256 raw0, uint256 raw1) internal returns (bool ok_, bytes4 selector_, uint256 lpMinted_) {
        _give(token0, owner, raw0);
        _give(token1, owner, raw1);
        try factory.createPairWithConfig(
            address(token0), address(token1), _tier(), uint128(raw0), uint128(raw1), lp, _pairConfig()
        ) returns (
            IUniPoolPair p, uint256 minted
        ) {
            openPair(factory, p);
            pair = UniPoolPairFillHarness(address(p));
            views = p;
            lpMinted_ = minted;
            ok_ = true;
            _approveActors();
            delete holders;
            holders.push(lp);
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
    }

    function _deployPair(uint8 decimals0, uint8 decimals1, uint256 raw0, uint256 raw1)
        internal
        returns (uint256 lpMinted_)
    {
        _newTokens(decimals0, decimals1);
        bool ok;
        bytes4 selector;
        (ok, selector, lpMinted_) = _tryCreate(raw0, raw1);
        assertTrue(ok, string.concat("genesis refused: ", vm.toString(selector)));
    }

    function _give(DecimalMockERC20 token, address to, uint256 amount) internal virtual {
        token.mint(to, amount);
    }

    function _approveActors() internal {
        address[5] memory actors = [newcomer, trader, borrower, maker, lender];
        for (uint256 i; i < actors.length; ++i) {
            vm.startPrank(actors[i]);
            token0.approve(address(pair), type(uint256).max);
            token1.approve(address(pair), type(uint256).max);
            vm.stopPrank();
        }
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = views;
    }

    function _lock() internal view returns (uint256 lock_) {
        lock_ = views.getLockedLiquidity();
    }

    function _supply() internal view returns (uint256 supply_) {
        supply_ = lpOf(address(pair)).totalSupply();
    }

    function _lpBalance(address who) internal view returns (uint256 balance_) {
        balance_ = lpOf(address(pair)).balanceOf(who);
    }

    function _status() internal view returns (uint8 status_) {
        status_ = views.getCurveStatus();
    }

    function _invariantD() internal view returns (uint256 d_) {
        (,,, d_,,) = views.getCurveParams();
    }

    function _assertGenesisLock(uint256 raw0, uint256 raw1, uint256 lpMinted) internal view {
        uint256 lock = _lock();
        uint256 lpTotal = lpMinted + lock;
        assertEq(_supply(), lpTotal, "the genesis supply is the depositor's LP plus the lock");
        assertEq(_lpBalance(address(0xdead)), lock, "the dead address holds exactly the stored lock");
        assertGe(lock * raw0, K * lpTotal, "the lock's slice of token0 is at least K raw units");
        assertGe(lock * raw1, K * lpTotal, "the lock's slice of token1 is at least K raw units");
        assertLt((lock - 1) * FixedPointMathLib.min(raw0, raw1), K * lpTotal, "the lock is the smallest such");
        assertGt(lpMinted, 0, "the depositor receives some LP");
    }

    function _swap(bool token0In, uint256 amountIn) internal returns (bool ok_) {
        _give(token0In ? token0 : token1, trader, amountIn);
        vm.prank(trader);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !token0In, to: trader, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch { }
    }

    function _swapOrRevertData(bool token0In, uint256 amountIn) internal returns (bool ok_, bytes4 selector_) {
        _give(token0In ? token0 : token1, trader, amountIn);
        vm.prank(trader);
        try pair.swap(
            SwapParams({
                amountIn: uint128(amountIn), amountOut: 0, isToken0Out: !token0In, to: trader, callBackData: ""
            })
        ) {
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
    }

    function _mintAs(address who, uint256 amount0, uint256 amount1) internal returns (uint256 lp_) {
        _give(token0, who, amount0);
        _give(token1, who, amount1);
        vm.prank(who);
        lp_ = pair.mint(uint128(amount0), uint128(amount1), who, "");
        _trackHolder(who);
    }

    function _trackHolder(address who) internal {
        for (uint256 i; i < holders.length; ++i) {
            if (holders[i] == who) return;
        }
        holders.push(who);
    }

    function _burnAll(address who) internal returns (uint256 paid0_, uint256 paid1_, bool feeExempt_) {
        uint256 balance = _lpBalance(who);
        vm.recordLogs();
        vm.prank(who);
        (uint128 a0, uint128 a1) = pair.burn(balance, who);
        (paid0_, paid1_) = (a0, a1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pair) || logs[i].topics[0] != IUniPoolPairCore.Burn.selector) continue;
            (,,,,, feeExempt_) = abi.decode(logs[i].data, (uint256, uint128, uint128, uint128, uint128, bool));
        }
    }

    function _repayAll(address who) internal {
        LoanId[] memory owned = OwnedLoans.ids(views, who);
        for (uint256 i; i < owned.length; ++i) {
            LoanInfo memory loan = views.getLoan(owned[i]);
            if (loan.amount == 0 || !views.getIsLoanActive(owned[i])) continue;
            _repay(who, owned[i], loan);
        }
    }

    function _repay(address who, LoanId id, LoanInfo memory loan) internal {
        uint256 multiplierNow = loan.isToken0
            ? views.previewInterestMultiplier0(vm.getBlockTimestamp())
            : views.previewInterestMultiplier1(vm.getBlockTimestamp());
        DecimalMockERC20 debtToken = loan.isToken0 ? token0 : token1;
        _give(debtToken, who, Repay._calcAmountToRepay(loan.scaledDebt, multiplierNow) + 2);
        vm.startPrank(who);
        debtToken.approve(address(pair), type(uint256).max);
        pair.repay(
            RepayParams({
                loanId: id,
                amount: loan.amount,
                to: address(0),
                deadline: uint40(vm.getBlockTimestamp()),
                requireCash: false,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _tryLiquidateUntilStable() internal returns (bool stable_) {
        for (uint256 guard; guard < 64; ++guard) {
            LiquidationResult memory res = pair.liquidate(type(uint256).max);
            if (res.liquidatedTicks0 + res.liquidatedTicks1 == 0 && !res.parked0 && !res.parked1) return true;
        }
    }

    function _settleBook() internal {
        assertTrue(_trySettleBook(), "the liquidation backlog never settles");
    }

    function _trySettleBook() internal returns (bool settled_) {
        if (!_tryLiquidateUntilStable()) return false;
        _repayAll(borrower);
        if (!_tryLiquidateUntilStable()) return false;
        settled_ = true;
        (uint256 loans0, uint256 loans1) = LiveLoans.count(views);
        assertEq(loans0 + loans1, 0, "the closing ritual leaves no loan open");
        assertLe(views.getFrontedYield(true), 0, "no positive token0 front survives the loan book");
        assertLe(views.getFrontedYield(false), 0, "no positive token1 front survives the loan book");
    }

    function _exitEveryone() internal returns (Exit memory e_) {
        if (!_trySettleBook()) {
            for (uint256 i; i < holders.length; ++i) {
                uint256 balance = _lpBalance(holders[i]);
                if (balance == 0) continue;
                vm.prank(holders[i]);
                pair.burn(balance, holders[i]);
                break;
            }
        }
        address last = _largestHolder();
        for (uint256 i; i < holders.length; ++i) {
            if (holders[i] != last && _lpBalance(holders[i]) > 0) _exitOrMerge(holders[i], last);
        }
        _assertNotShort();
        e_ = _lastExit(last);
    }

    function _largestHolder() internal view returns (address largest_) {
        uint256 best;
        for (uint256 i; i < holders.length; ++i) {
            uint256 balance = _lpBalance(holders[i]);
            if (balance > best) (best, largest_) = (balance, holders[i]);
        }
    }

    function _exitOrMerge(address who, address last) internal {
        uint256 balance = _lpBalance(who);
        vm.prank(who);
        try pair.burn(balance, who) { }
        catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            assertTrue(
                sel == IUniPoolPairCore.UniPoolPairInsufficientBurnedLiquidity.selector
                    || sel == IUniPoolPairCore.UniPoolPairBurnUnpriceable.selector,
                "a non-last exit is refused only as dust or by the post-burn fence"
            );
            IERC20 lpToken = lpOf(address(pair));
            vm.prank(who);
            lpToken.transfer(last, balance);
        }
    }

    function _lastExit(address last) internal returns (Exit memory e_) {
        e_.unpricedBeforeExit = [_smallSwapUnpriced(true), _smallSwapUnpriced(false)];
        e_.lock = _lock();
        e_.supply = _supply();
        assertEq(_lpBalance(last), e_.supply - e_.lock, "the last LP holds everything but the lock");
        (e_.reserve0, e_.reserve1) = views.getReserves();
        (e_.basis0, e_.basis1) = views.getMintBasis();
        e_.index0 = pair.ledger0().supplyIndex;
        e_.index1 = pair.ledger1().supplyIndex;
        bool feeExempt;
        (e_.paid0, e_.paid1, feeExempt) = _burnAll(last);
        assertTrue(feeExempt, "the last LP's exit is fee-exempt");
        assertTrue(e_.paid0 > 0 || e_.basis0 == 0, "the last LP is paid token0 unless that side is dead");
        assertTrue(e_.paid1 > 0 || e_.basis1 == 0, "the last LP is paid token1 unless that side is dead");
        _readLeftover(e_);
        _assertNotShort();
    }

    function _readLeftover(Exit memory e) internal view {
        assertEq(_supply(), e.lock, "only the lock remains");
        (e.left0, e.left1) = views.getReserves();
        (e.leftBasis0, e.leftBasis1) = views.getMintBasis();
        e.status = _status();
        e.dLeft = _invariantD();
    }

    function _assertLeftover(Exit memory e) internal pure {
        assertGe(e.left0 * e.supply, e.reserve0 * e.lock, "token0 leftover covers the lock's exact share");
        assertGe(e.left1 * e.supply, e.reserve1 * e.lock, "token1 leftover covers the lock's exact share");
        assertGe(e.left0, 1, "token0 leftover nonzero");
        assertGe(e.left1, 1, "token1 leftover nonzero");
        assertGe(e.leftBasis0, 1, "token0 basis nonzero");
        assertGe(e.leftBasis1, 1, "token1 basis nonzero");
        assertGe(
            (e.leftBasis0 + e.index0 / RAY + 2) * e.supply,
            e.basis0 * e.lock,
            "token0 basis keeps the lock's share up to the interest leg's ceil"
        );
        assertGe(
            (e.leftBasis1 + e.index1 / RAY + 2) * e.supply,
            e.basis1 * e.lock,
            "token1 basis keeps the lock's share up to the interest leg's ceil"
        );
        assertGt(e.dLeft, 0, "the scaled checkpoint never floors to the never-minted sentinel");
    }

    function _entryAmounts() internal view returns (uint256 deposit0_, uint256 deposit1_) {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 d = _invariantD();
        uint256 lambda = d >= 20 * MIN_D ? 1 : 20 * MIN_D / d + 1;
        uint256 scarce = FixedPointMathLib.min(basis0, basis1);
        if (scarce * lambda < 1e8) {
            lambda = FixedPointMathLib.min(1e8 / scarce + 1, FixedPointMathLib.max(1e32 / d, lambda));
        }
        lambda = FixedPointMathLib.min(lambda, type(uint128).max / 4 / FixedPointMathLib.max(basis0, basis1));
        (deposit0_, deposit1_) = (basis0 * lambda, basis1 * lambda);
    }

    function _reenter(address who, Exit memory e) internal returns (Entry memory n_) {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (n_.deposit0, n_.deposit1) = _entryAmounts();
        n_.lpMinted = _mintAs(who, n_.deposit0, n_.deposit1);
        _checkEntry(e, n_, basis0, basis1);
    }

    function _checkEntry(Exit memory e, Entry memory n, uint256 basis0, uint256 basis1) internal view {
        (n.reserve0, n.reserve1) = views.getReserves();
        n.d = _invariantD();
        assertEq(uint256(_status()), uint256(PRICED), "the re-entry prices the pair");
        assertGe(n.d, 10 * MIN_D, "the re-entry lifts D past the scale floor");
        n.basisPpm = _ppm(e.basis0, e.basis1, basis0, basis1);
        n.curvePpm = _ppm(e.reserve0, e.reserve1, n.reserve0, n.reserve1);
        // the last LP's claim floors twice (share value, then its slice), the lock keeps the banked sub-share
        // remainder (< L/RAY) and both mint bases round UP: under L/RAY + 3 raw per side off the lock's exact share
        uint256 basisBound = 1e6 * (e.index0 / RAY + 4) / basis0 + 1e6 * (e.index1 / RAY + 4) / basis1 + 1;
        assertLe(n.basisPpm, basisBound, "the re-entry's deposit ratio is the pre-exit basis ratio");
        uint256 curveBound = 1e6 / FixedPointMathLib.max(e.left0 - 1, 1) + 1e6 / FixedPointMathLib.max(e.left1 - 1, 1)
            + 1e6 * e.left0.zeroFloorSub(basis0) / e.left0 + 1e6 * e.left1.zeroFloorSub(basis1) / e.left1 + 2;
        assertLe(n.curvePpm, curveBound, "the re-entry's curve keeps the pre-exit curve ratio");
        _assertNotShort();
    }

    function _ppm(uint256 a0, uint256 a1, uint256 b0, uint256 b1) internal pure returns (uint256 ppm_) {
        ppm_ = FixedPointMathLib.dist(a1 * b0, a0 * b1).fullMulDiv(1e6, b0 * a1);
    }

    function _assertNewcomerRedeemsItsDeposit(address who, Entry memory n) internal {
        uint256 snapshot = vm.snapshotState();
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        uint256 slack0 = pair.ledger0().supplyIndex / RAY + 2;
        uint256 slack1 = pair.ledger1().supplyIndex / RAY + 2;
        (uint256 paid0, uint256 paid1, bool feeExempt) = _burnAll(who);
        assertTrue(feeExempt, "the newcomer is the last LP again");
        assertGe(paid0 + slack0, n.deposit0, "the newcomer redeems its token0 deposit, to a share's rounding");
        assertGe(paid1 + slack1, n.deposit1, "the newcomer redeems its token1 deposit, to a share's rounding");
        assertLe(paid0, n.deposit0 + slack0, "and no more token0");
        assertLe(paid1, n.deposit1 + slack1, "and no more token1");
        _assertNotShort();
        vm.revertToStateAndDelete(snapshot);
    }

    function _assertTradesAndBandRecover(Exit memory e) internal returns (bool deficit_) {
        bool curveAboveBasis = e.leftBasis0 < e.left0 || e.leftBasis1 < e.left1;
        deficit_ = _smallSwapTrades(true, curveAboveBasis, e.unpricedBeforeExit[0]);
        deficit_ = _smallSwapTrades(false, curveAboveBasis, e.unpricedBeforeExit[1]) || deficit_;
        _assertNotShort();
        vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        pair.updateState();
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        assertEq(priceBuy, priceSell, "the band closes on the new spot after one decay window");
        assertApproxEqAbs(priceBuy, pair.spotWadUp(), 1, "at the re-entered pair's spot");
    }

    function _smallSwapTrades(bool token0In, bool curveAboveBasis, bool unpricedBeforeExit)
        internal
        returns (bool deficit_)
    {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 reserveIn = token0In ? r0 : r1;
        (bool ok, bytes4 selector) = _smallSwapPastTheSpread(token0In, reserveIn / 1000 + 1);
        if (ok) return false;
        if (selector == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector) {
            assertTrue(
                unpricedBeforeExit, "a small swap the re-entered curve cannot price was unpriced before the exit"
            );
            return false;
        }
        assertEq(
            selector,
            IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
            "a small swap on the re-entered pair is refused only by the virtual-price gate"
        );
        assertTrue(curveAboveBasis, "a virtual-price deficit only follows a leftover curve above its claim basis");
        assertTrue(_clearVirtualPriceDeficit(), "one swap inside the spread tolerance clears the deficit");
        (ok, selector) = _swapOrRevertData(token0In, reserveIn / 1000 + 1);
        assertTrue(ok, string.concat("and small swaps trade again: ", vm.toString(selector)));
        deficit_ = true;
    }

    function _smallSwapPastTheSpread(bool token0In, uint256 amountIn) internal returns (bool ok_, bytes4 selector_) {
        (ok_, selector_) = _swapOrRevertData(token0In, amountIn);
        if (ok_ || selector_ != IUniPoolPairCore.UniPoolPairExcessiveSpread.selector) return (ok_, selector_);
        vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        pair.updateState();
        (ok_, selector_) = _swapOrRevertData(token0In, amountIn);
    }

    function _smallSwapUnpriced(bool token0In) internal returns (bool unpriced_) {
        uint256 snapshot = vm.snapshotState();
        (uint256 r0, uint256 r1) = views.getReserves();
        (bool ok, bytes4 selector) = _smallSwapPastTheSpread(token0In, (token0In ? r0 : r1) / 1000 + 1);
        unpriced_ = !ok && selector == IUniPoolPairCore.UniPoolPairInsufficientSwapLiquidity.selector;
        vm.revertToStateAndDelete(snapshot);
    }

    function _clearVirtualPriceDeficit() internal returns (bool cleared_) {
        vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        pair.updateState();
        uint16[5] memory sizesBps = [uint16(50), 100, 200, 400, 800];
        for (uint256 i; i < sizesBps.length; ++i) {
            for (uint256 side; side < 2; ++side) {
                (uint256 r0, uint256 r1) = views.getReserves();
                bool token0In = side == 0;
                (bool ok, bytes4 selector) = _swapOrRevertData(token0In, (token0In ? r0 : r1) * sizesBps[i] / 1e4 + 1);
                if (ok) return true;
                assertTrue(
                    selector == IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector
                        || selector == IUniPoolPairCore.UniPoolPairExcessiveSpread.selector,
                    "the deficit swap is refused by the virtual-price gate or the spread guard only"
                );
            }
        }
    }

    function _assertNotShort() internal view {
        _assertSideNotShort(true);
        _assertSideNotShort(false);
    }

    function _assertSideNotShort(bool isToken0) internal view {
        Ledger memory l = isToken0 ? pair.ledger0() : pair.ledger1();
        uint256 balance = (isToken0 ? token0 : token1).balanceOf(address(pair));
        uint256 grossBorrowed = uint256(l.totalBorrowed) + l.frontedYield;
        uint256 realizedFees = views.getRealizedFeeReserve(isToken0);
        uint256 spill = grossBorrowed.zeroFloorSub(l.pricingReserve);
        uint256 escrow = uint256(l.orderBalance) + l.collateralBalance + l.supplyBalance;
        assertGe(
            balance,
            uint256(l.pricingReserve).zeroFloorSub(grossBorrowed) + realizedFees + escrow.zeroFloorSub(spill)
                + l.fillClaimsOwed,
            isToken0 ? "token0 aggregate backing identity" : "token1 aggregate backing identity"
        );
        (uint256 availOrder, uint256 availCollat, uint256 availSupply) = pair.committedEscrowAvailability(isToken0);
        uint256 committedFree = pair.committedFreeReserve(isToken0);
        assertGe(
            balance,
            committedFree + realizedFees + availOrder + availCollat + availSupply + l.fillClaimsOwed,
            isToken0 ? "token0 availability backing identity" : "token1 availability backing identity"
        );
    }

    function _openLoan(bool isToken0, uint256 tickMargin, uint256 shareBps) internal returns (bool ok_, LoanId id_) {
        pair.updateState();
        (bool priced, int24 liquidationTick) = _loanTick(isToken0, tickMargin);
        if (!priced) return (false, id_);
        uint256 amount = _loanAmount(isToken0, liquidationTick, shareBps);
        if (amount == 0) return (false, id_);
        _give(isToken0 ? token1 : token0, borrower, type(uint128).max);
        vm.prank(borrower);
        try pair.borrow(
            BorrowParams({
                isToken0: isToken0,
                loanParams: LoanParams({
                    amountOut: uint128(amount), liquidationTick: liquidationTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        ) returns (
            LoanId id, uint128, bytes memory lbBatch1
        ) {
            LoanBook.keep(LoanBook.BOOK, address(pair), lbBatch1);
            (ok_, id_) = (true, id);
        } catch { }
    }

    function _loanTick(bool isToken0, uint256 tickMargin) internal view returns (bool ok_, int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
        if (priceSell == 0) return (false, 0);
        uint256 price = isToken0 ? WAD * WAD / priceSell : priceBuy;
        try views.calcTickAtPrice(
            price,
            isToken0 ? views.getInterestMultiplier0() : views.getInterestMultiplier1(),
            views.previewYieldAccumulator(isToken0),
            true
        ) returns (
            int24 t
        ) {
            int256 wide = int256(t) + views.getTickBuffer() + int256(tickMargin);
            if (wide < 13_597) (ok_, tick_) = (true, int16(wide));
        } catch { }
    }

    function _loanAmount(bool isToken0, int24 liquidationTick, uint256 shareBps)
        internal
        view
        returns (uint256 amount_)
    {
        try views.getAvailableBorrow(liquidationTick, isToken0) returns (uint256 onTick, uint256 inRange) {
            amount_ = FixedPointMathLib.min(onTick, inRange);
        } catch {
            return 0;
        }
        (uint256 r0, uint256 r1) = views.getReserves();
        amount_ = FixedPointMathLib.min(amount_, (isToken0 ? r0 : r1) * shareBps / 1e4);
        (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
        if (amount_ < (isToken0 ? min0 : min1)) amount_ = 0;
    }

    function _roundTrips(uint256 count) internal {
        for (uint256 i; i < count; ++i) {
            (uint256 r0, uint256 r1) = views.getReserves();
            assertTrue(_swap(true, r0 / 20 + 1), "token0-in leg");
            (uint256 priceBuy, uint256 priceSell) = views.getPriceBand();
            assertEq(priceBuy, priceSell, "the token0-in leg starts from a band an idle priceDecay closed");
            assertTrue(_swap(false, r1 / 20 + 1), "token1-in leg");
            (, uint256 walked) = views.getPriceBand();
            assertLt(walked, priceSell, "the same-block token1-in leg walks priceSell down");
            vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        }
        _assertNotShort();
    }

    function _scale() internal view returns (uint256 scale_) {
        (,, scale_,,,) = views.getCurveParams();
    }

    function _drift(bool scaleUp, uint256 f) internal returns (uint256 achievedWad_) {
        factory.setRepegParams(2 * 10 ** 12, 2 * 10 ** 15, 1, _pairs());
        factory.setSwapPriceToleranceBps(type(uint16).max, _pairs());
        uint256 start = _scale();
        uint256 target = scaleUp ? start * f : start / f;
        uint256 market = start;
        for (uint256 k; k < 120; ++k) {
            uint256 scale = _scale();
            if (scaleUp ? scale * 100 >= target * 99 : scale * 99 <= target * 100) break;
            market = scaleUp
                ? FixedPointMathLib.min(market * 12 / 10, target)
                : FixedPointMathLib.max(market * 10 / 12, target);
            _arbToward(scaleUp, market);
            for (uint256 j; j < 4; ++j) {
                vm.warp(vm.getBlockTimestamp() + 600);
                (uint256 r0, uint256 r1) = views.getReserves();
                _swap(true, r0 / 20 + 1);
                _swap(false, r1 / 20 + 1);
                _arbToward(scaleUp, market);
            }
        }
        uint256 end = _scale();
        achievedWad_ = scaleUp ? end.fullMulDiv(WAD, start) : start.fullMulDiv(WAD, end);
        _assertNotShort();
    }

    function _arbToward(bool up, uint256 market) internal {
        for (uint256 i; i < 80; ++i) {
            uint256 spot = pair.spotWadUp();
            if (up ? spot >= market : spot <= market) return;
            (uint256 r0, uint256 r1) = views.getReserves();
            if (!_swap(up, (up ? r0 : r1) / 40 + 1)) return;
        }
    }

    function _valueShareWad() internal view returns (uint256 share0Wad_) {
        (,, uint256 scale,, uint64 precision0, uint64 precision1) = views.getCurveParams();
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 value0 = r0 * precision0;
        uint256 value1 = (r1 * precision1).fullMulDiv(scale, WAD);
        share0Wad_ = value0.fullMulDiv(WAD, value0 + value1);
    }

    function _assertEdgeLeftoverRefusesAProportionalEntry() internal {
        (uint256 deposit0, uint256 deposit1) = _entryAmounts();
        _give(token0, newcomer, deposit0);
        _give(token1, newcomer, deposit1);
        vm.prank(newcomer);
        try pair.mint(uint128(deposit0), uint128(deposit1), newcomer, "") {
            assertTrue(false, "the call was expected to revert");
        } catch (bytes memory err) {
            assertEq(bytes4(err), CryptoSwapMath.CryptoSwapInvalidInput.selector, "a ratio, never a scale, refusal");
        }
    }

    function _proportionalEntryPrices() internal returns (bool prices_) {
        uint256 snapshot = vm.snapshotState();
        (uint256 deposit0, uint256 deposit1) = _entryAmounts();
        _give(token0, newcomer, deposit0);
        _give(token1, newcomer, deposit1);
        vm.prank(newcomer);
        try pair.mint(uint128(deposit0), uint128(deposit1), newcomer, "") {
            prices_ = true;
        } catch (bytes memory err) {
            assertEq(bytes4(err), CryptoSwapMath.CryptoSwapInvalidInput.selector, "a ratio, never a scale, refusal");
            emit log("S3 band-edge leftover: in-scale classification masks an out-of-band ratio, re-entry refused");
        }
        vm.revertToStateAndDelete(snapshot);
    }

    function _setInterest(bool isToken0, uint32 baseBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: views, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: baseBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _loanCycles() internal {
        for (uint256 side; side < 2; ++side) {
            (bool ok,) = _openLoan(side == 0, 100, 1000);
            if (!ok) {
                emit log("S4 no loan prices on this side of the cell");
                continue;
            }
            vm.warp(vm.getBlockTimestamp() + 30 days);
            _repayAll(borrower);
        }
        emit log_named_uint("S4 token0 supply index", pair.ledger0().supplyIndex);
        emit log_named_uint("S4 token1 supply index", pair.ledger1().supplyIndex);
        _assertNotShort();
    }

    function _writeOff(bool isToken0, uint256 shareBps, uint256 duration) internal returns (uint256 lossWad_) {
        _setInterest(isToken0, 100_000);
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, _pairs());
        _lend(isToken0, 9000);
        (uint256 b0, uint256 b1) = views.getMintBasis();
        uint256 before = isToken0 ? b0 : b1;
        for (uint256 i; i < 30; ++i) {
            _openLoan(isToken0, 1 + i, shareBps / 30);
        }
        vm.warp(vm.getBlockTimestamp() + duration);
        pair.updateState();
        _tryLiquidateUntilStable();
        (b0, b1) = views.getMintBasis();
        uint256 afterBasis = isToken0 ? b0 : b1;
        lossWad_ = afterBasis >= before ? 0 : (before - afterBasis).fullMulDiv(WAD, before);
    }

    function _lastExitOfADeadSide() internal {
        uint256 balance = _lpBalance(lp);
        vm.prank(lp);
        pair.burn(balance, lp);
        _assertDeadSideRefusesReentry();
    }

    function _assertDeadSideRefusesReentry() internal {
        (uint256 b0, uint256 b1) = views.getMintBasis();
        assertTrue(b0 == 0 || b1 == 0, "the dead side stays dead");
        _give(token0, newcomer, 1e30);
        _give(token1, newcomer, 1e30);
        vm.prank(newcomer);
        try pair.mint(1e24, 1e24, newcomer, "") {
            assertTrue(false, "a dead side must refuse re-entry");
        } catch (bytes memory err) {
            assertEq(
                bytes4(err),
                IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector,
                "a dead side refuses re-entry, typed"
            );
        }
    }

    function _spotTick() internal view returns (int24 tick_) {
        tick_ = TickMath._calcTickAtPrice(pair.spotWad(), TickMath.Rounding.Down, gridOf(IUniPoolPair(address(pair))));
    }

    function _placeOrder(bool inputIsToken0, bool isLent, uint256 shareBps) internal returns (bool ok_, int24 tick_) {
        if (_status() != PRICED) return (false, 0);
        int24 spot = _spotTick();
        tick_ = inputIsToken0 ? spot - 3 : spot + 3;
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 amount = (inputIsToken0 ? r0 : r1) * shareBps / 1e4;
        if (isLent) {
            (uint256 onTick, uint256 inRange) = views.getAvailableLentOrder(tick_, inputIsToken0);
            amount = FixedPointMathLib.min(amount, FixedPointMathLib.min(onTick, inRange));
        }
        (uint128 min0, uint128 min1) = views.getMinTokenAmounts();
        if (amount < (inputIsToken0 ? min0 : min1)) return (false, tick_);
        _give(inputIsToken0 ? token0 : token1, maker, amount);
        vm.prank(maker);
        try pair.placeOrder(inputIsToken0, tick_, uint128(amount), isLent, maker) returns (
            uint256 id, uint128, bytes memory bookBatch
        ) {
            OrderBook.keep(OrderBook.BOOK, address(pair), bookBatch);
            ok_ = true;
            orderIds.push(id);
            orderTicks.push(tick_);
            orderInputIsToken0.push(inputIsToken0);
        } catch { }
    }

    function _fillPart(bool inputIsToken0, int24 tick, uint256 partBps) internal returns (bool ok_) {
        (ok_,) = _tryFillPart(inputIsToken0, tick, partBps);
    }

    function _tryFillPart(bool inputIsToken0, int24 tick, uint256 partBps)
        internal
        returns (bool ok_, bytes4 selector_)
    {
        uint256 amountIn;
        try views.quoteFillTick(inputIsToken0, tick, type(uint128).max / 2) returns (uint128, uint128 fullIn) {
            amountIn = uint256(fullIn) * partBps / 1e4 + 1;
        } catch (bytes memory err) {
            return (false, bytes4(err));
        }
        _give(inputIsToken0 ? token1 : token0, trader, amountIn);
        vm.prank(trader);
        try pair.fillTick(
            FillTickParams({
                isToken0Out: inputIsToken0, tick: tick, amountIn: uint128(amountIn), amountOut: 0, to: trader
            })
        ) {
            ok_ = true;
        } catch (bytes memory err) {
            selector_ = bytes4(err);
        }
    }

    function _makerValue() internal view returns (uint256 v0_, uint256 v1_) {
        (,, uint256 s0) = views.getSupplyPosition(maker, true);
        (,, uint256 s1) = views.getSupplyPosition(maker, false);
        v0_ = token0.balanceOf(maker) + s0;
        v1_ = token1.balanceOf(maker) + s1;
    }

    function _makerExit() internal returns (uint256 got0_, uint256 got1_) {
        (uint256 v0, uint256 v1) = _makerValue();
        vm.prank(maker);
        pair.cancelOrder(orderIds[0], 0, false, maker);
        (uint256 w0, uint256 w1) = _makerValue();
        (got0_, got1_) = (w0 - v0, w1 - v1);
        _assertNotShort();
    }

    function _lend(bool isToken0, uint256 shareBps) internal {
        (uint256 r0, uint256 r1) = views.getReserves();
        uint256 amount = (isToken0 ? r0 : r1) * shareBps / 1e4 + 1;
        _give(isToken0 ? token0 : token1, lender, amount);
        vm.prank(lender);
        pair.lendAssets(isToken0, uint128(amount), lender);
    }

    function _lenderValue(bool isToken0) internal view returns (uint256 value_) {
        (,, value_) = views.getSupplyPosition(lender, isToken0);
    }

    function _unlendAll(bool isToken0) internal returns (uint256 paid_) {
        uint256 before = isToken0 ? token0.balanceOf(lender) : token1.balanceOf(lender);
        (, uint128 shares,) = views.getSupplyPosition(lender, isToken0);
        vm.prank(lender);
        pair.unlendShares(isToken0, shares, lender);
        paid_ = (isToken0 ? token0.balanceOf(lender) : token1.balanceOf(lender)) - before;
        _assertNotShort();
    }

    function _valueAt(uint256 a0, uint256 a1, uint256 marketScale) internal view returns (uint256 value_) {
        (,,,, uint64 precision0, uint64 precision1) = views.getCurveParams();
        value_ = a0 * precision0 + (a1 * precision1).fullMulDiv(marketScale, WAD);
    }

    function _arbTo(address who, uint256 marketScale) internal returns (uint256 spent0_) {
        for (uint256 i; i < 200; ++i) {
            if (pair.spotWadUp().fullMulDiv(1e4, marketScale) >= 9990) return spent0_;
            (uint256 r0,) = views.getReserves();
            uint256 amountIn = r0 / 100 + 1;
            _give(token0, who, amountIn);
            vm.prank(who);
            try pair.swap(
                SwapParams({ amountIn: uint128(amountIn), amountOut: 0, isToken0Out: false, to: who, callBackData: "" })
            ) {
                spent0_ += amountIn;
            } catch {
                return spent0_;
            }
            vm.warp(vm.getBlockTimestamp() + views.getPriceDecay());
        }
    }

    function _netLossBps(uint256 spent0, uint256 spent1, uint256 back0, uint256 back1, uint256 market)
        internal
        view
        returns (uint256 lossBps_)
    {
        uint256 spent = _valueAt(spent0, spent1, market);
        uint256 back = _valueAt(back0, back1, market);
        lossBps_ = back >= spent ? 0 : (spent - back) * 1e4 / spent;
    }

    function _bulkMultiple(uint256 unit0) internal view returns (uint256 multiple_) {
        (uint256 basis0,) = views.previewMintBasis();
        uint256 lambda = unit0 / basis0;
        multiple_ = FixedPointMathLib.max(FixedPointMathLib.min(100, 1e32 / (_invariantD() * lambda)), 2);
    }

    function _staleBulk(uint256 unit0, uint256 unit1, uint256 market) internal returns (uint256 lossBps_) {
        uint256 multiple = _bulkMultiple(unit0);
        _mintAs(newcomer, unit0 * multiple, unit1 * multiple);
        _arbTo(trader, market);
        (uint256 paid0, uint256 paid1,) = _burnAll(newcomer);
        lossBps_ = _netLossBps(unit0 * multiple, unit1 * multiple, paid0, paid1, market);
    }

    function _staleSeeded(uint256 unit0, uint256 unit1, uint256 market) internal returns (uint256 lossBps_) {
        uint256 multiple = _bulkMultiple(unit0);
        _mintAs(newcomer, unit0, unit1);
        uint256 arbIn = _arbTo(newcomer, market);
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 bulk0 = unit0 * (multiple - 1);
        uint256 bulk1 = bulk0.fullMulDiv(basis1, basis0);
        _mintAs(newcomer, bulk0, bulk1);
        _burnAll(newcomer);
        lossBps_ = _netLossBps(
            unit0 + arbIn + bulk0, unit1 + bulk1, token0.balanceOf(newcomer), token1.balanceOf(newcomer), market
        );
    }

    function _feasibleGenesis(uint8 d0, uint8 d1, uint256 priceSeed, uint256 sizeSeed, uint256 jitter)
        internal
        pure
        returns (uint256 raw0_, uint256 raw1_)
    {
        (raw0_, raw1_) = _feasibleGenesis(d0, d1, priceSeed, sizeSeed, jitter, 0, type(uint256).max);
    }

    function _feasibleGenesis(
        uint8 d0,
        uint8 d1,
        uint256 priceSeed,
        uint256 sizeSeed,
        uint256 jitter,
        uint256 scaleFloor,
        uint256 scaleCeiling
    ) internal pure returns (uint256 raw0_, uint256 raw1_) {
        uint256 prec0 = 10 ** (18 - d0);
        uint256 prec1 = 10 ** (18 - d1);
        uint256 minScale = FixedPointMathLib.max(PairConstants.MIN_PRICE_SCALE * 101 / 100, scaleFloor);
        uint256 maxScale = FixedPointMathLib.min(MAX_VALUE0.fullMulDiv(WAD, GATE_RAW * prec1 * 101 / 100), scaleCeiling);
        uint256 scale = _logUniform(priceSeed, minScale, maxScale);
        uint256 lo = FixedPointMathLib.max(
            FixedPointMathLib.max(MIN_VALUE0, GATE_RAW * prec0), (GATE_RAW * prec1 * 101 / 100).fullMulDivUp(scale, WAD)
        );
        uint256 hi = FixedPointMathLib.min(MAX_VALUE0, (type(uint128).max / 2 * prec1).fullMulDiv(scale, WAD));
        uint256 value0 = _logUniform(sizeSeed, lo, hi);
        raw0_ = value0 / prec0 + jitter % 997;
        raw1_ = (raw0_ * prec0).fullMulDiv(WAD, scale) / prec1;
    }

    function _logUniform(uint256 seed, uint256 lo, uint256 hi) internal pure returns (uint256 x_) {
        if (hi <= lo) return lo;
        uint256 ratio = hi / lo;
        uint256 steps = FixedPointMathLib.log2(ratio);
        uint256 shift = bound(seed, 0, steps);
        x_ = lo << shift;
        uint256 mantissa = bound(seed >> 8, 1000, 1999);
        x_ = FixedPointMathLib.min(x_ * mantissa / 1000, hi);
    }

    function ritual() external returns (Exit memory e_) {
        e_ = _exitEveryone();
    }

    function _closeAndReenter() internal {
        try this.ritual() returns (Exit memory e) {
            _reenterOrClassify(e);
        } catch (bytes memory err) {
            bytes4 sel = bytes4(err);
            bool lockIndependent = sel == IUniPoolPairCore.UniPoolPairImpairedBurn.selector
                || sel == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                || sel == IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector;
            if (!lockIndependent) _exitEveryone();
            emit log_named_bytes32("lock-independent exit refusal", sel);
        }
    }

    function _reenterOrClassify(Exit memory e) internal {
        if (e.leftBasis0 == 0 || e.leftBasis1 == 0) {
            _assertDeadSideRefusesReentry();
            return;
        }
        _assertLeftover(e);
        if (!_proportionalEntryPrices()) {
            emit log("band-edge leftover: re-entry refused on ratio");
            return;
        }
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }

    function _lentOrderExitCycle() internal {
        (bool placed, int24 tick) = _placeOrder(true, true, 500);
        if (!placed) (placed, tick) = _placeOrder(false, true, 500);
        assertTrue(placed, "a lent order rests");
        bool inputIsToken0 = orderInputIsToken0[0];
        assertTrue(_fillPart(inputIsToken0, tick, 3000), "a partial fill");
        uint256 control = vm.snapshotState();
        (uint256 c0, uint256 c1) = _makerExit();
        vm.revertToStateAndDelete(control);
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        (uint256 a0, uint256 a1) = _makerExit();
        assertGe(a0 + 1, c0, "the maker's token0 is whole after the last LP left");
        assertGe(a1 + 1, c1, "the maker's token1 is whole after the last LP left");
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
    }

    function _dustExitCycle(address sink) internal {
        IERC20 lpToken = lpOf(address(pair));
        vm.prank(lp);
        lpToken.transfer(sink, 1);
        (,, bool feeExempt) = _burnAll(lp);
        assertFalse(feeExempt, "a dust holder voids the exemption");
        assertTrue(_status() != OUT_OF_RATIO, "the dust-parked shrink lands in ratio");
        (uint256 deposit0, uint256 deposit1) = _entryAmounts();
        _mintAs(newcomer, deposit0, deposit1);
        assertEq(uint256(_status()), uint256(PRICED), "the re-entry prices the pair");
        _assertNotShort();
    }

    function _staleRecipes() internal returns (uint256 lossBulk_, uint256 lossSeeded_) {
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        uint256 market = _scale() * 12 / 10;
        (uint256 unit0, uint256 unit1) = _entryAmounts();
        uint256 snapshot = vm.snapshotState();
        lossBulk_ = _staleBulk(unit0, unit1, market);
        vm.revertToStateAndDelete(snapshot);
        lossSeeded_ = _staleSeeded(unit0, unit1, market);
        assertLe(lossSeeded_, lossBulk_, "the seeded recipe never loses more than the bulk deposit");
    }
}
