// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { Vm } from "forge-std/Vm.sol";

import { FillTickParams, LoanId, PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { MIN_A, MIN_GAMMA } from "../../src/libraries/CryptoSwapConstants.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { lpOf } from "../utils/LPToken.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { unguardedCeilingCurvePairCreationConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { BackingSurplusOracle } from "./BackingSurplusOracle.t.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract UniPoolPairProtocolFeeThresholdFixture is UniPoolPairFillFixture, BackingSurplusOracle {
    uint128 internal constant SWAP_IN = 4000e18;
    uint128 internal constant ORDER_SIZE = 40_000e18;

    address internal stranger = address(0x5712);

    function setUp() public virtual override {
        super.setUp();
        _fund(lp);
        _fund(stranger);
        _fund(maker);
        _fund(taker);
    }

    function _oraclePair() internal view override returns (UniPoolPairFillHarness pair_) {
        pair_ = pair;
    }

    function _oracleToken(bool isT0) internal view override returns (MockERC20 token_) {
        token_ = isT0 ? token0 : token1;
    }

    function _views() internal view returns (IUniPoolPair views_) {
        views_ = IUniPoolPair(address(pair));
    }

    function _pairs() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }

    function _fund(address who) internal {
        token0.mint(who, 100_000_000e18);
        token1.mint(who, 100_000_000e18);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
    }

    function _accruePots() internal returns (uint256 pot0_, uint256 pot1_) {
        _swapToken0Out(SWAP_IN);
        _crashToken0In(SWAP_IN);
        pot0_ = _views().getRealizedFeeReserve(true);
        pot1_ = _views().getRealizedFeeReserve(false);
        assertGt(pot0_, 0, "token0 pot accrued");
        assertGt(pot1_, 0, "token1 pot accrued");
    }

    function _setThresholds(uint8 digit0, uint8 exponent0, uint8 digit1, uint8 exponent1) internal {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = _views().getFeesPips();
        factory.setFees(lpSwapFeePips, protocolSwapFeePips, burnFeePips, digit0, exponent0, digit1, exponent1, _pairs());
    }

    function _expectThresholdsRefused(uint8 digit0, uint8 exponent0, uint8 digit1, uint8 exponent1) internal {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = _views().getFeesPips();
        IUniPoolPair[] memory pairs = _pairs();
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.setFees(lpSwapFeePips, protocolSwapFeePips, burnFeePips, digit0, exponent0, digit1, exponent1, pairs);
    }

    function _digits(uint256 amount) internal pure returns (uint8 digits_) {
        while (amount != 0) {
            amount /= 10;
            ++digits_;
        }
    }

    function _exactly(uint256 amount) internal pure returns (uint8 digit_, uint8 exponent_) {
        while (amount % 10 == 0) {
            amount /= 10;
            ++exponent_;
        }
        assertLe(amount, PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT, "the pot is a representable threshold");
        digit_ = uint8(amount);
    }

    function _holdBoth(uint256 pot0, uint256 pot1) internal {
        _setThresholds(1, _digits(pot0), 1, _digits(pot1));
        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertGt(threshold0, pot0, "token0 threshold above its pot");
        assertGt(threshold1, pot1, "token1 threshold above its pot");
    }

    function _payBoth(uint256 pot0, uint256 pot1) internal {
        _setThresholds(1, _digits(pot0) - 1, 1, _digits(pot1) - 1);
        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertGt(threshold0, 0, "token0 threshold set");
        assertGt(threshold1, 0, "token1 threshold set");
        assertLe(threshold0, pot0, "token0 threshold at or below its pot");
        assertLe(threshold1, pot1, "token1 threshold at or below its pot");
    }

    function _mint(address who) internal returns (uint256 lpAmount_) {
        (uint256 basis0, uint256 basis1) = _views().previewMintBasis();
        vm.prank(who);
        lpAmount_ = pair.mint(uint128(basis0 / 1000), uint128(basis1 / 1000), who, "");
    }

    function _burn() internal returns (uint128 amount0_, uint128 amount1_) {
        uint256 lpAmount = lpOf(address(pair)).balanceOf(lp) / 100;
        vm.prank(lp);
        (amount0_, amount1_) = pair.burn(lpAmount, lp);
    }

    function _fillAnOrder() internal {
        int24 tick = _spotTick() - 5;
        vm.prank(maker);
        pair.placeOrder(true, tick, ORDER_SIZE, false, address(0));
        vm.prank(taker);
        pair.fillTick(FillTickParams({ isToken0Out: true, tick: tick, amountIn: 3119e18, amountOut: 0, to: taker }));
        assertGt(pair.ledger0().fillClaimsOwed + pair.ledger1().fillClaimsOwed, 0, "the fill booked a claim");
    }

    function _distributions(Vm.Log[] memory logs) internal view returns (uint256 count_) {
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(pair) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.ProtocolFeesDistributed.selector
            ) ++count_;
        }
    }

    function _assertPaid(Vm.Log[] memory logs, uint256 paid0, uint256 paid1) internal view {
        uint256 seen;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0 || logs[i].topics[0] != IUniPoolPairCore.ProtocolFeesDistributed.selector) {
                continue;
            }
            (uint128 amount0, uint128 amount1,,) = abi.decode(logs[i].data, (uint128, uint128, uint128, uint128));
            assertEq(amount0, paid0, "token0 amount of the distribution");
            assertEq(amount1, paid1, "token1 amount of the distribution");
            ++seen;
        }
        assertEq(seen, 1, "one distribution");
        assertEq(token0.balanceOf(feeCollector), paid0, "token0 paid to the collector");
        assertEq(token1.balanceOf(feeCollector), paid1, "token1 paid to the collector");
    }

    function test_mint_belowTheThresholdsPaysNothingAndKeepsThePots() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _holdBoth(pot0, pot1);
        uint128 gross0 = pair.ledger0().protocolFeesAccumulated;
        uint128 gross1 = pair.ledger1().protocolFeesAccumulated;

        vm.recordLogs();
        _mint(stranger);

        assertEq(_distributions(vm.getRecordedLogs()), 0, "no distribution");
        assertEq(token0.balanceOf(feeCollector), 0, "no token0 paid");
        assertEq(token1.balanceOf(feeCollector), 0, "no token1 paid");
        assertEq(pair.ledger0().protocolFeesAccumulated, gross0, "token0 pot kept");
        assertEq(pair.ledger1().protocolFeesAccumulated, gross1, "token1 pot kept");
        _check("mint below the thresholds");
    }

    function test_burn_belowTheThresholdsPaysNothingAndKeepsThePots() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _holdBoth(pot0, pot1);
        uint128 gross0 = pair.ledger0().protocolFeesAccumulated;
        uint128 gross1 = pair.ledger1().protocolFeesAccumulated;

        vm.recordLogs();
        _burn();

        assertEq(_distributions(vm.getRecordedLogs()), 0, "no distribution");
        assertEq(token0.balanceOf(feeCollector), 0, "no token0 paid");
        assertEq(token1.balanceOf(feeCollector), 0, "no token1 paid");
        assertEq(pair.ledger0().protocolFeesAccumulated, gross0, "token0 pot kept");
        assertEq(pair.ledger1().protocolFeesAccumulated, gross1, "token1 pot kept");
        _check("burn below the thresholds");
    }

    function test_mint_atTheThresholdsPaysTheWholeRealizedReserves() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        (uint8 digit0, uint8 exponent0) = _exactly(pot0);
        (uint8 digit1, uint8 exponent1) = _exactly(pot1);
        _setThresholds(digit0, exponent0, digit1, exponent1);
        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertEq(threshold0, pot0, "token0 threshold is its pot");
        assertEq(threshold1, pot1, "token1 threshold is its pot");

        vm.recordLogs();
        _mint(stranger);

        _assertPaid(vm.getRecordedLogs(), pot0, pot1);
        assertEq(_views().getRealizedFeeReserve(true), 0, "token0 realized reserve paid out");
        assertEq(_views().getRealizedFeeReserve(false), 0, "token1 realized reserve paid out");
        _check("mint at the thresholds");
    }

    function test_burn_atTheThresholdsPaysTheWholeRealizedReserves() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        (uint8 digit0, uint8 exponent0) = _exactly(pot0);
        (uint8 digit1, uint8 exponent1) = _exactly(pot1);
        _setThresholds(digit0, exponent0, digit1, exponent1);

        vm.recordLogs();
        _burn();

        _assertPaid(vm.getRecordedLogs(), pot0, pot1);
        assertEq(_views().getRealizedFeeReserve(true), 0, "token0 realized reserve paid out");
        assertEq(_views().getRealizedFeeReserve(false), 0, "token1 realized reserve paid out");
        _check("burn at the thresholds");
    }

    function test_mint_aboveTheThresholdsPaysWhatAZeroThresholdPays() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        uint256 root = vm.snapshotState();
        uint256 lpAtZero = _mint(stranger);
        uint256 paid0 = token0.balanceOf(feeCollector);
        uint256 paid1 = token1.balanceOf(feeCollector);
        uint128 gross0 = pair.ledger0().protocolFeesAccumulated;
        uint128 gross1 = pair.ledger1().protocolFeesAccumulated;
        assertEq(paid0, pot0, "token0 pot paid at threshold 0");
        assertEq(paid1, pot1, "token1 pot paid at threshold 0");
        vm.revertToState(root);

        _payBoth(pot0, pot1);
        assertEq(_mint(stranger), lpAtZero, "same LP minted");

        assertEq(token0.balanceOf(feeCollector), paid0, "same token0 payout");
        assertEq(token1.balanceOf(feeCollector), paid1, "same token1 payout");
        assertEq(pair.ledger0().protocolFeesAccumulated, gross0, "same token0 pot");
        assertEq(pair.ledger1().protocolFeesAccumulated, gross1, "same token1 pot");
        _check("mint above the thresholds");
    }

    function test_burn_aboveTheThresholdsPaysWhatAZeroThresholdPays() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        uint256 root = vm.snapshotState();
        (uint128 out0, uint128 out1) = _burn();
        uint256 paid0 = token0.balanceOf(feeCollector);
        uint256 paid1 = token1.balanceOf(feeCollector);
        assertEq(paid0, pot0, "token0 pot paid at threshold 0");
        assertEq(paid1, pot1, "token1 pot paid at threshold 0");
        vm.revertToState(root);

        _payBoth(pot0, pot1);
        (uint128 again0, uint128 again1) = _burn();

        assertEq(again0, out0, "same token0 burn payout");
        assertEq(again1, out1, "same token1 burn payout");
        assertEq(token0.balanceOf(feeCollector), paid0, "same token0 fee payout");
        assertEq(token1.balanceOf(feeCollector), paid1, "same token1 fee payout");
        _check("burn above the thresholds");
    }

    function test_mint_decidesEachSideOnItsOwn() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _setThresholds(1, _digits(pot0) - 1, 1, _digits(pot1));
        uint128 gross1 = pair.ledger1().protocolFeesAccumulated;

        vm.recordLogs();
        _mint(stranger);

        _assertPaid(vm.getRecordedLogs(), pot0, 0);
        assertEq(pair.ledger1().protocolFeesAccumulated, gross1, "token1 pot kept");
        _check("mint pays token0 only");
    }

    function test_burn_decidesEachSideOnItsOwn() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _setThresholds(1, _digits(pot0), 1, _digits(pot1) - 1);
        uint128 gross0 = pair.ledger0().protocolFeesAccumulated;

        vm.recordLogs();
        _burn();

        _assertPaid(vm.getRecordedLogs(), 0, pot1);
        assertEq(pair.ledger0().protocolFeesAccumulated, gross0, "token0 pot kept");
        _check("burn pays token1 only");
    }

    function test_distributeProtocolFees_paysBelowTheThresholds() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _holdBoth(pot0, pot1);

        vm.recordLogs();
        pair.distributeProtocolFees();

        _assertPaid(vm.getRecordedLogs(), pot0, pot1);
        _check("external distribution below the thresholds");
    }

    function test_mint_pauseHoldsThePotsAboveTheThresholds() public {
        (uint256 pot0, uint256 pot1) = _accruePots();
        _payBoth(pot0, pot1);
        factory.pause(PairConstants.PAUSE_DISTRIBUTE_PROTOCOL_FEES, _pairs());

        vm.recordLogs();
        _mint(stranger);
        _burn();

        assertEq(_distributions(vm.getRecordedLogs()), 0, "no distribution");
        assertEq(token0.balanceOf(feeCollector), 0, "no token0 paid");
        assertEq(token1.balanceOf(feeCollector), 0, "no token1 paid");
        _check("paused above the thresholds");
    }

    function test_heldPots_keepThePoolBackedThroughSwapsFillsMintsAndBurns() public {
        _setThresholds(
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT
        );
        _accruePots();
        _check("pots accrued");
        _fillAnOrder();
        _check("order filled");
        _mint(stranger);
        _check("mint");
        _burn();
        _check("burn");
        _swapToken0Out(SWAP_IN);
        _crashToken0In(SWAP_IN);
        _check("swaps");
        _mint(stranger);
        _burn();
        _check("mint and burn again");
        assertEq(token0.balanceOf(feeCollector), 0, "no token0 paid");
        assertEq(token1.balanceOf(feeCollector), 0, "no token1 paid");

        uint256 held0 = _views().getRealizedFeeReserve(true);
        uint256 held1 = _views().getRealizedFeeReserve(false);
        vm.recordLogs();
        pair.distributeProtocolFees();
        _assertPaid(vm.getRecordedLogs(), held0, held1);
        _check("held pots distributed");
    }
}

contract UniPoolPairProtocolFeeThresholdTest is UniPoolPairProtocolFeeThresholdFixture {
    function _configWithThresholds(uint8 digit0, uint8 exponent0, uint8 digit1, uint8 exponent1)
        internal
        pure
        returns (PairCreationConfig memory config_)
    {
        config_ = unguardedPairCreationConfig();
        config_.fees.protocolFeeThresholdDigit0 = digit0;
        config_.fees.protocolFeeThresholdExponent0 = exponent0;
        config_.fees.protocolFeeThresholdDigit1 = digit1;
        config_.fees.protocolFeeThresholdExponent1 = exponent1;
    }

    function _newTokens() internal returns (MockERC20 token0_, MockERC20 token1_) {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        (token0_, token1_) = address(a) < address(b) ? (a, b) : (b, a);
        (uint128 genesis0, uint128 genesis1) = _genesis();
        token0_.mint(owner, genesis0);
        token1_.mint(owner, genesis1);
        token0_.approve(address(factory), type(uint256).max);
        token1_.approve(address(factory), type(uint256).max);
    }

    function test_getProtocolFeeThresholds_zeroByDefault() public view {
        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertEq(threshold0, 0, "token0 threshold");
        assertEq(threshold1, 0, "token1 threshold");
    }

    function test_setFees_emitsTheDecodedThresholds() public {
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips, uint24 burnFeePips) = _views().getFeesPips();
        IUniPoolPair[] memory pairs = _pairs();
        vm.expectEmit(true, true, true, true, address(pair));
        emit IUniPoolPairCore.ProtocolFeeThresholdsUpdated(50e6, 5e16);
        factory.setFees(lpSwapFeePips, protocolSwapFeePips, burnFeePips, 50, 6, 5, 16, pairs);

        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertEq(threshold0, 50e6, "token0 threshold");
        assertEq(threshold1, 5e16, "token1 threshold");
    }

    function test_setFees_acceptsTheLargestDigitAndExponent() public {
        _setThresholds(127, 31, 127, 31);

        (uint256 threshold0, uint256 threshold1) = _views().getProtocolFeeThresholds();
        assertEq(threshold0, 127e31, "token0 threshold");
        assertEq(threshold1, 127e31, "token1 threshold");
    }

    function test_setFees_revertsOnADigitAbove127() public {
        _expectThresholdsRefused(128, 0, 0, 0);
        _expectThresholdsRefused(0, 0, 128, 0);
        _expectThresholdsRefused(type(uint8).max, 0, 0, 0);
    }

    function test_setFees_revertsOnAnExponentAbove31() public {
        _expectThresholdsRefused(1, 32, 0, 0);
        _expectThresholdsRefused(0, 0, 1, 32);
        _expectThresholdsRefused(0, 0, 0, type(uint8).max);
    }

    function test_setFees_revertsForAnyCallerButTheFactory() public {
        vm.prank(stranger);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        _views().setFees(0, 0, 0, 1);
    }

    function test_setFees_revertsForAnyCallerButAConfigurator() public {
        bytes32 role = factory.CONFIGURATOR_ROLE();
        IUniPoolPair[] memory pairs = _pairs();
        vm.prank(stranger);
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, stranger, role)
        );
        factory.setFees(42_500, 7500, 1000, 1, 0, 1, 0, pairs);
    }

    function test_createPairWithConfig_setsAndAnnouncesTheThresholds() public {
        (MockERC20 tokenA, MockERC20 tokenB) = _newTokens();
        (uint128 genesis0, uint128 genesis1) = _genesis();

        vm.recordLogs();
        (IUniPoolPair created,) = createOpenPairWithConfig(
            factory,
            address(tokenA),
            address(tokenB),
            _tier(),
            genesis0,
            genesis1,
            lp,
            _configWithThresholds(50, 6, 5, 16)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (uint256 threshold0, uint256 threshold1) = created.getProtocolFeeThresholds();
        assertEq(threshold0, 50e6, "token0 threshold");
        assertEq(threshold1, 5e16, "token1 threshold");
        uint256 announced;
        for (uint256 i; i < logs.length; ++i) {
            if (
                logs[i].emitter == address(created) && logs[i].topics.length != 0
                    && logs[i].topics[0] == IUniPoolPairCore.ProtocolFeeThresholdsUpdated.selector
            ) {
                assertEq(logs[i].data, abi.encode(uint256(50e6), uint256(5e16)), "announced thresholds");
                ++announced;
            }
        }
        assertEq(announced, 1, "announced once");
    }

    function test_createPairWithConfig_revertsOnAnInvalidThreshold() public {
        (MockERC20 tokenA, MockERC20 tokenB) = _newTokens();
        (uint128 genesis0, uint128 genesis1) = _genesis();

        PairCreationConfig memory config = _configWithThresholds(1, 32, 0, 0);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidProtocolFeeThreshold.selector);
        factory.createPairWithConfig(address(tokenA), address(tokenB), _tier(), genesis0, genesis1, lp, config);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_heldPots_keepThePoolBackedWithLoansOpen() public {
        _setThresholds(
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_DIGIT,
            PairConstants.MAX_PROTOCOL_FEE_THRESHOLD_EXPONENT
        );
        _accruePots();
        (LoanId loanId,) = _openToken1Loan(borrower, 10_000e18, 5);
        assertGt(LoanId.unwrap(loanId), 0, "loan opened");
        _check("loan opened");
        vm.warp(vm.getBlockTimestamp() + 7 days);
        pair.updateState();
        _check("interest accrued");
        _mint(stranger);
        _check("mint with a loan");
        _burn();
        _check("burn with a loan");
        _swapToken0Out(SWAP_IN);
        _check("swap with a loan");
        assertEq(token0.balanceOf(feeCollector), 0, "no token0 paid");
        assertEq(token1.balanceOf(feeCollector), 0, "no token1 paid");
    }
}

contract UniPoolPairProtocolFeeThresholdCeilingCurveTest is UniPoolPairProtocolFeeThresholdFixture {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedCeilingCurvePairCreationConfig();
    }
}

contract UniPoolPairProtocolFeeThresholdFlattestCurveTest is UniPoolPairProtocolFeeThresholdFixture {
    function _pairConfig() internal pure override returns (PairCreationConfig memory config_) {
        config_ = unguardedPairCreationConfig();
        config_.curve.ann = uint64(MIN_A);
        config_.curve.gamma = uint64(MIN_GAMMA);
    }
}
