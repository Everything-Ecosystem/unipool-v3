// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPairLockFixture } from "../integration/UniPoolPairLockFixture.t.sol";
import { DecimalMockERC20 } from "../integration/UniPoolPairMixedDecimalFill.t.sol";

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairLockReentryForkTest is UniPoolPairLockFixture {
    uint256 internal constant FORK_BLOCK = 510_854_516;
    address internal constant USDC = 0xaf88d065e77c8cC2239327C5EDb3A432268e5831;
    address internal constant WBTC = 0x2f2a2543B76A4166549F7aaB2e75Bef0aefC5B0f;
    address internal constant WETH = 0x82aF49447D8a07e3bd95BD0d56f35241523fBab1;
    address internal constant ARB = 0x912CE59144191C1204E64559FE8253a0e49E6548;
    address internal constant USDT0 = 0xFd086bC7CD5C481DCC9C85ebE478A1C0b69FCbb9;

    struct Market {
        string label;
        address a;
        uint256 amountA;
        uint256 microUsdA;
        address b;
        uint256 amountB;
        uint256 microUsdB;
    }

    function setUp() public override {
        if (bytes(vm.envOr("URL_ARBITRUM_MAINNET", string(""))).length == 0) vm.skip(true);
        vm.createSelectFork("arbitrum", FORK_BLOCK);
        super.setUp();
    }

    function _give(DecimalMockERC20 token, address to, uint256 amount) internal override {
        deal(address(token), to, IERC20(address(token)).balanceOf(to) + amount);
    }

    function _realPair(Market memory m, uint256 divisor) internal returns (uint256 usd0_, uint256 usd1_) {
        bool aFirst = m.a < m.b;
        token0 = DecimalMockERC20(aFirst ? m.a : m.b);
        token1 = DecimalMockERC20(aFirst ? m.b : m.a);
        (usd0_, usd1_) = aFirst ? (m.microUsdA, m.microUsdB) : (m.microUsdB, m.microUsdA);
        (uint256 g0, uint256 g1) =
            aFirst ? (m.amountA / divisor, m.amountB / divisor) : (m.amountB / divisor, m.amountA / divisor);
        dec0 = IERC20Metadata(address(token0)).decimals();
        dec1 = IERC20Metadata(address(token1)).decimals();
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (bool ok, bytes4 selector, uint256 lpMinted) = _tryCreate(g0 + 7, g1 + 3);
        assertTrue(ok, string.concat(m.label, " genesis refused: ", vm.toString(selector)));
        _assertGenesisLock(g0 + 7, g1 + 3, lpMinted);
    }

    function _markets() internal pure returns (Market[5] memory m_) {
        m_[0] = Market({
            label: "WETH/ARB",
            a: WETH,
            amountA: 100e18,
            microUsdA: 2400e6,
            b: ARB,
            amountB: 400_000e18,
            microUsdB: 600_000
        });
        m_[1] = Market({
            label: "WETH/USDC",
            a: WETH,
            amountA: 1000e18,
            microUsdA: 2400e6,
            b: USDC,
            amountB: 2_400_000e6,
            microUsdB: 1e6
        });
        m_[2] = Market({
            label: "WBTC/USDC",
            a: WBTC,
            amountA: 50e8,
            microUsdA: 100_000e6,
            b: USDC,
            amountB: 5_000_000e6,
            microUsdB: 1e6
        });
        m_[3] = Market({
            label: "WETH/WBTC",
            a: WETH,
            amountA: 1000e18,
            microUsdA: 2400e6,
            b: WBTC,
            amountB: 24e8,
            microUsdB: 100_000e6
        });
        m_[4] = Market({
            label: "USDC/USDT0",
            a: USDC,
            amountA: 5_000_000e6,
            microUsdA: 1e6,
            b: USDT0,
            amountB: 5_000_000e6,
            microUsdB: 1e6
        });
    }

    function _smallestDivisor(Market memory m) internal view returns (uint256 divisor_) {
        bool aFirst = m.a < m.b;
        (uint256 g0, uint256 g1) = aFirst ? (m.amountA, m.amountB) : (m.amountB, m.amountA);
        uint256 prec0 = 10 ** (18 - IERC20Metadata(aFirst ? m.a : m.b).decimals());
        divisor_ = 1;
        while (
            (g0 / (divisor_ * 10)) * prec0 >= MIN_VALUE0 && FixedPointMathLib.min(g0, g1) / (divisor_ * 10) > GATE_RAW
        ) {
            divisor_ *= 10;
        }
    }

    function _deadUsdMicro(uint256 left0, uint256 left1, uint256 usd0, uint256 usd1)
        internal
        view
        returns (uint256 micro_)
    {
        micro_ = left0 * usd0 / 10 ** dec0 + left1 * usd1 / 10 ** dec1;
    }

    function _plain(Market memory m, uint256 divisor) internal {
        (uint256 usd0, uint256 usd1) = _realPair(m, divisor);
        Exit memory e = _exitEveryone();
        _assertLeftover(e);
        assertGe(FixedPointMathLib.min(e.leftBasis0, e.leftBasis1), K, "the lock keeps K raw units on both sides");
        assertTrue(e.status != OUT_OF_RATIO, "in ratio");
        Entry memory n = _reenter(newcomer, e);
        _assertNewcomerRedeemsItsDeposit(newcomer, n);
        _assertTradesAndBandRecover(e);
        emit log(string.concat(
                m.label,
                divisor == 1 ? " (brief size)" : " (small genesis)",
                " | lock ",
                vm.toString(e.lock),
                " | left raw ",
                vm.toString(e.left0),
                " / ",
                vm.toString(e.left1),
                " | dead USD x1e6 ",
                vm.toString(_deadUsdMicro(e.left0, e.left1, usd0, usd1)),
                " | ratio ppm ",
                vm.toString(n.basisPpm)
            ));
    }

    function _scenarios(Market memory m) internal {
        uint256 snapshot = vm.snapshotState();
        _plain(m, 1);
        vm.revertToStateAndDelete(snapshot);
        snapshot = vm.snapshotState();
        _plain(m, _smallestDivisor(m));
        vm.revertToStateAndDelete(snapshot);

        snapshot = vm.snapshotState();
        _realPair(m, 1);
        _roundTrips(50);
        _closeAndReenter();
        vm.revertToStateAndDelete(snapshot);

        snapshot = vm.snapshotState();
        _realPair(m, 1);
        _loanCycles();
        _closeAndReenter();
        vm.revertToStateAndDelete(snapshot);

        for (uint256 side; side < 2; ++side) {
            snapshot = vm.snapshotState();
            _realPair(m, 1);
            uint256 loss = _writeOff(side == 0, 3000, 120 days);
            emit log_named_decimal_uint(string.concat(m.label, " write-off"), loss, 18);
            _closeAndReenter();
            vm.revertToStateAndDelete(snapshot);
        }

        snapshot = vm.snapshotState();
        _realPair(m, 1);
        _lentOrderExitCycle();
        vm.revertToStateAndDelete(snapshot);

        snapshot = vm.snapshotState();
        _realPair(m, 1);
        _dustExitCycle(address(0xdead));
        vm.revertToStateAndDelete(snapshot);

        snapshot = vm.snapshotState();
        _realPair(m, 1);
        (uint256 bulk, uint256 seeded) = _staleRecipes();
        emit log(string.concat(
                m.label, " stale 20 % | loss bps bulk ", vm.toString(bulk), " seeded ", vm.toString(seeded)
            ));
        vm.revertToStateAndDelete(snapshot);
    }

    function test_lockFork_wethArb() public {
        _scenarios(_markets()[0]);
    }

    function test_lockFork_wethUsdc() public {
        _scenarios(_markets()[1]);
    }

    function test_lockFork_wbtcUsdc() public {
        _scenarios(_markets()[2]);
    }

    function test_lockFork_wethWbtc() public {
        _scenarios(_markets()[3]);
    }

    function test_lockFork_usdcUsdt0() public {
        _scenarios(_markets()[4]);
    }
}
