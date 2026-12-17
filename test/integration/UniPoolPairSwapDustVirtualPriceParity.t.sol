// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { PairCreationConfig, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolFactoryConstants as FactoryConstants } from "../../src/libraries/UniPoolFactoryConstants.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { OnePercentGrid } from "../utils/OnePercentGrid.sol";
import { atMinTickBuffer, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract UniPoolPairSwapDustVirtualPriceParityTest is Test {
    struct Probe {
        bool ok;
        uint256 out;
        bytes4 err;
    }

    struct Tally {
        uint256 probes;
        uint256 agreed;
        uint256 refusedAlike;
        uint256 virtualPriceOnly;
    }

    uint24 internal constant LP_FEE_PIPS = FactoryConstants.MIN_LP_SWAP_FEE_PIPS;
    uint256 internal constant DUST_BOUND = 1e6 / LP_FEE_PIPS;
    uint128 internal constant DENSE_DUST = 48;
    uint128 internal constant SCAN_CEILING = 1e22;
    uint256 internal constant REPEG_ROUNDS = 12;

    error SwapDelivered(uint256 amountOut);

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    MockERC20Flex internal token0;
    MockERC20Flex internal token1;

    function setUp() public {
        UpgradeableBeacon beacon =
            deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), address(this));
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(beacon),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
    }

    function test_swap_atTheLpFeeFloorADustSwapDisagreesWithItsQuoteOnlyByVirtualPriceDecreased() public {
        _open(18, 18, 2_000_000e18, 1_000_000e18);
        Tally memory tally = _scanStates();
        assertEq(
            tally.agreed + tally.refusedAlike + tally.virtualPriceOnly,
            tally.probes,
            "every probe agrees, refuses alike, or is the accepted dust disagreement"
        );
        assertGt(tally.agreed, 0, "the scan reaches paying swaps");
        assertGt(tally.refusedAlike, 0, "the scan reaches dust both refuse");
    }

    function test_swap_atTheLpFeeFloorASixDecimalInputNeverDisagreesWithItsQuote() public {
        _open(18, 6, 2_000_000e18, 1_000_000e6);
        Tally memory tally = _scanStates();
        assertEq(tally.agreed + tally.refusedAlike, tally.probes, "a six-decimal input never diverges");
        assertGt(tally.agreed, 0, "the scan reaches paying swaps");
    }

    function probeSwap(bool isToken0Out, uint128 amountIn) external {
        MockERC20Flex tokenOut = isToken0Out ? token0 : token1;
        uint256 before = tokenOut.balanceOf(address(this));
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
        revert SwapDelivered(tokenOut.balanceOf(address(this)) - before);
    }

    function _scanStates() internal returns (Tally memory tally_) {
        _scanBoth(tally_);
        _ordinarySwap(true, 30_000);
        _ordinarySwap(false, 70_000);
        _scanBoth(tally_);
        assertTrue(_repeg(), "the third scan runs right after a repeg");
        _scanBoth(tally_);
    }

    function _repeg() internal returns (bool repegged_) {
        for (uint256 i; i < REPEG_ROUNDS && !repegged_; ++i) {
            bool isToken0Out = i % 2 == 0;
            _ordinarySwap(isToken0Out, 30_000);
            vm.warp(vm.getBlockTimestamp() + 30 minutes);
            (,, uint256 priceScaleBefore,,,) = pair.getCurveParams();
            _ordinarySwap(!isToken0Out, 100);
            (,, uint256 priceScaleAfter,,,) = pair.getCurveParams();
            repegged_ = priceScaleAfter != priceScaleBefore;
        }
    }

    function _scanBoth(Tally memory tally) internal {
        _scan(tally, true);
        _scan(tally, false);
    }

    function _scan(Tally memory tally, bool isToken0Out) internal {
        for (uint128 amountIn = 1; amountIn <= SCAN_CEILING; amountIn = _next(amountIn)) {
            _compare(tally, isToken0Out, amountIn);
        }
    }

    function _next(uint128 amountIn) internal pure returns (uint128 next_) {
        next_ = amountIn < DENSE_DUST ? amountIn + 1 : amountIn * 3 / 2;
    }

    function _compare(Tally memory tally, bool isToken0Out, uint128 amountIn) internal {
        Probe memory quote = _quote(isToken0Out, amountIn);
        Probe memory exec = _execute(isToken0Out, amountIn);
        ++tally.probes;
        if (quote.ok && exec.ok) {
            assertEq(quote.out, exec.out, "a swap delivers exactly its quote");
            ++tally.agreed;
        } else if (!quote.ok && !exec.ok) {
            assertEq(quote.err, exec.err, "the quote refuses with the swap's own error");
            ++tally.refusedAlike;
        } else {
            assertTrue(quote.ok, "the quote never refuses a swap that executes");
            assertEq(
                exec.err,
                IUniPoolPairCore.UniPoolPairVirtualPriceDecreased.selector,
                "the only quote-then-revert is the virtual-price check"
            );
            assertLt(amountIn, DUST_BOUND, "only an input under 1e6 / feePips wei reaches it");
            assertEq(_tokenIn(isToken0Out).decimals(), 18, "only an eighteen-decimal input reaches it");
            ++tally.virtualPriceOnly;
        }
    }

    function _quote(bool isToken0Out, uint128 amountIn) internal view returns (Probe memory probe_) {
        try pair.quoteAmountOut(isToken0Out, amountIn) returns (uint128 out, uint256, uint256, uint256) {
            (probe_.ok, probe_.out) = (true, out);
        } catch (bytes memory reason) {
            probe_.err = bytes4(reason);
        }
    }

    function _execute(bool isToken0Out, uint128 amountIn) internal returns (Probe memory probe_) {
        try this.probeSwap(isToken0Out, amountIn) { }
        catch (bytes memory reason) {
            probe_.err = bytes4(reason);
            if (probe_.err == SwapDelivered.selector) {
                (probe_.ok, probe_.err) = (true, bytes4(0));
                probe_.out = abi.decode(_tail(reason), (uint256));
            }
        }
    }

    function _tail(bytes memory reason) internal pure returns (bytes memory tail_) {
        tail_ = new bytes(reason.length - 4);
        for (uint256 i; i < tail_.length; ++i) {
            tail_[i] = reason[i + 4];
        }
    }

    function _ordinarySwap(bool isToken0Out, uint256 wholeTokens) internal {
        uint128 amountIn = uint128(wholeTokens * 10 ** _tokenIn(isToken0Out).decimals());
        pair.swap(
            SwapParams({
                amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: address(this), callBackData: ""
            })
        );
    }

    function _open(uint8 decimals0, uint8 decimals1, uint128 genesis0, uint128 genesis1) internal {
        token0 = new MockERC20Flex("Dust Zero", "DZ", decimals0);
        token1 = new MockERC20Flex("Dust One", "DO", decimals1);
        token0.mint(address(this), type(uint128).max);
        token1.mint(address(this), type(uint128).max);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        PairCreationConfig memory config = unguardedPairCreationConfig();
        (pair,) = createOpenPairWithConfig(
            factory,
            address(token0),
            address(token1),
            OnePercentGrid.TIER,
            genesis0,
            genesis1,
            address(0xA11CE),
            atMinTickBuffer(factory, OnePercentGrid.TIER, config)
        );
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        _warmUpThenFloorTheFee();
    }

    function _warmUpThenFloorTheFee() internal {
        for (uint256 i; i < 6; ++i) {
            _ordinarySwap(true, 200_000);
            _ordinarySwap(false, 400_000);
        }
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = pair;
        factory.setFees(LP_FEE_PIPS, 0, DefaultPairConfig.BURN_FEE_PIPS, 0, 0, 0, 0, only);
        (uint24 lpSwapFeePips, uint24 protocolSwapFeePips,) = pair.getFeesPips();
        assertEq(uint256(lpSwapFeePips) + protocolSwapFeePips, LP_FEE_PIPS, "the swap fee sits at the LP fee floor");
    }

    function _tokenIn(bool isToken0Out) internal view returns (MockERC20Flex token_) {
        token_ = isToken0Out ? token1 : token0;
    }
}
