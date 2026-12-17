// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolPairViews } from "../../src/UniPoolPairViews.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { GenericCalldata } from "./UniPoolPairBatchSettledPreambleAbi.t.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolPairViewsUnderPauseTest is UniPoolPairSwapWithHintFixture {
    struct Reading {
        string name;
        bytes data;
        bool nonZero;
    }

    uint256 internal constant PROFILES = 4;
    uint256 internal constant CALL_GAS = 30_000_000;

    address internal supplier = address(0x5099);

    int24 internal askTick;
    int24 internal bidTick;
    int24 internal borrowTick;

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan is open");
        _walls(4, 20_000, true, false);
        askTick = wallTicks[0];
        _walls(2, 10_000, false, false);
        bidTick = wallTicks[0];
        borrowTick = _lendTick(false) + _p().getTickBuffer() + 6;

        uint128 assets = uint128(FixedPointMathLib.min(10_000 * _unit(false), _p().getMaxLendAssets(false) / 2));
        token1.mint(supplier, assets);
        vm.startPrank(supplier);
        token1.approve(address(pair), type(uint256).max);
        pair.lendAssets(false, assets, supplier);
        vm.stopPrank();
    }

    function _pauseAll() internal {
        factory.pause(PairConstants.PAUSE_ALL, _pairList());
    }

    function _readings() internal view returns (Reading[] memory readings_) {
        uint128 in0 = uint128(1000 * _unit(true));
        uint128 in1 = uint128(1000 * _unit(false));
        readings_ = new Reading[](26);
        readings_[0] = _reading("quoteAmountOut, token0 out", _quote("quoteAmountOut(bool,uint128)", true, in1), true);
        readings_[1] = _reading("quoteAmountOut, token1 out", _quote("quoteAmountOut(bool,uint128)", false, in0), true);
        readings_[2] = _reading(
            "quoteAmountOut, capped",
            abi.encodeWithSignature("quoteAmountOut(bool,uint128,uint16)", true, in1, uint16(2)),
            true
        );
        readings_[3] = _reading("quoteAmountIn, token0 out", _quote("quoteAmountIn(bool,uint128)", true, in0), true);
        readings_[4] = _reading("quoteAmountIn, token1 out", _quote("quoteAmountIn(bool,uint128)", false, in1), true);
        readings_[5] = _reading(
            "quoteAmountIn, capped",
            abi.encodeWithSignature("quoteAmountIn(bool,uint128,uint16)", false, in1, uint16(2)),
            true
        );
        readings_[6] = _reading(
            "quoteSwapPlan", abi.encodeCall(IUniPoolPairViews.quoteSwapPlan, (true, uint128(200 * in1))), false
        );
        readings_[7] = _reading(
            "quoteFillTick, ask", abi.encodeCall(IUniPoolPairViews.quoteFillTick, (true, askTick, in1)), false
        );
        readings_[8] = _reading(
            "quoteFillTick, bid", abi.encodeCall(IUniPoolPairViews.quoteFillTick, (false, bidTick, in0)), false
        );
        readings_[9] = _reading(
            "getAvailableBorrow, token1",
            abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (borrowTick, false)),
            true
        );
        readings_[10] = _reading(
            "getAvailableLentOrder, token0 in",
            abi.encodeCall(IUniPoolPairViews.getAvailableLentOrder, (askTick, true)),
            false
        );
        readings_[11] = _reading(
            "getAvailableLentOrder, token1 in",
            abi.encodeCall(IUniPoolPairViews.getAvailableLentOrder, (bidTick, false)),
            false
        );
        readings_[12] =
            _reading("getMaxLendAssets, token0", abi.encodeCall(IUniPoolPairViews.getMaxLendAssets, (true)), true);
        readings_[13] =
            _reading("getMaxLendAssets, token1", abi.encodeCall(IUniPoolPairViews.getMaxLendAssets, (false)), true);
        readings_[14] = _reading(
            "getMaxUnlendShares", abi.encodeCall(IUniPoolPairViews.getMaxUnlendShares, (supplier, false)), true
        );
        readings_[15] = _reading(
            "getMaxUnlendAssets", abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (supplier, false)), true
        );
        readings_[16] = _reading(
            "previewLiquidityDeposit",
            abi.encodeCall(IUniPoolPairViews.previewLiquidityDeposit, (_spotTick() - 6, in0, 0)),
            false
        );
        readings_[17] = _reading("previewRepeg", abi.encodeCall(IUniPoolPairViews.previewRepeg, ()), true);
        readings_[18] = _reading("previewReserves", abi.encodeCall(IUniPoolPairViews.previewReserves, ()), true);
        readings_[19] = _reading("previewMintBasis", abi.encodeCall(IUniPoolPairViews.previewMintBasis, ()), true);
        readings_[20] = _reading("getSideCap", abi.encodeCall(IUniPoolPairViews.getSideCap, (false)), true);
        readings_[21] =
            _reading("getLentExitCapacity", abi.encodeCall(IUniPoolPairViews.getLentExitCapacity, (false)), false);
        readings_[22] = _reading("getFreeReserve", abi.encodeCall(IUniPoolPairViews.getFreeReserve, (true)), true);
        readings_[23] = _reading("getReservesAndFees", abi.encodeCall(IUniPoolPairViews.getReservesAndFees, ()), true);
        readings_[24] = _reading(
            "previewInterestMultiplier0",
            abi.encodeCall(IUniPoolPairViews.previewInterestMultiplier0, (vm.getBlockTimestamp() + 1 days)),
            true
        );
        readings_[25] =
            _reading("flashFee", abi.encodeCall(IUniPoolPairCore.flashFee, (address(token0), uint256(in0))), false);
    }

    function _reading(string memory name, bytes memory data, bool nonZero)
        internal
        pure
        returns (Reading memory reading_)
    {
        reading_ = Reading({ name: name, data: data, nonZero: nonZero });
    }

    function _quote(string memory signature, bool isToken0Out, uint128 amount)
        internal
        pure
        returns (bytes memory data_)
    {
        data_ = abi.encodeWithSignature(signature, isToken0Out, amount);
    }

    function _read(Reading[] memory readings) internal view returns (bytes[] memory answers_) {
        answers_ = new bytes[](readings.length);
        for (uint256 i; i < readings.length; ++i) {
            bool ok;
            (ok, answers_[i]) = address(pair).staticcall(readings[i].data);
            assertTrue(ok, readings[i].name);
            if (!readings[i].nonZero) continue;
            assertTrue(
                keccak256(answers_[i]) != keccak256(new bytes(answers_[i].length)),
                string.concat(readings[i].name, " reads something on this pair")
            );
        }
    }

    function _sweep(string[] memory signatures) internal view returns (bytes32[] memory answers_) {
        answers_ = new bytes32[](signatures.length);
        for (uint256 i; i < signatures.length; ++i) {
            for (uint256 profile; profile < PROFILES; ++profile) {
                (bool ok, bytes memory ret) = address(pair).staticcall{ gas: CALL_GAS }(
                    GenericCalldata.encode(signatures[i], profile, address(pair), supplier)
                );
                answers_[i] = keccak256(abi.encode(answers_[i], ok, ret));
            }
        }
    }

    function test_views_theQuotesAndTheAvailabilityViewsReadTheSameUnderPauseAll() public {
        Reading[] memory readings = _readings();
        bytes[] memory open = _read(readings);

        _pauseAll();

        bytes[] memory paused = _read(readings);
        for (uint256 i; i < readings.length; ++i) {
            assertEq(paused[i], open[i], readings[i].name);
        }
        assertEq(_p().getPausedMask(), PairConstants.PAUSE_ALL, "the mask is the one reading that moved");
    }

    function test_views_everySatelliteViewButTheMaskReadsTheSameUnderPauseAll() public {
        string[] memory signatures =
            BuildArtifact.signatures(type(UniPoolPairViews).creationCode, address(new UniPoolPairViews()).code);
        bytes32[] memory open = _sweep(signatures);

        _pauseAll();

        bytes32[] memory paused = _sweep(signatures);
        uint256 moved;
        for (uint256 i; i < signatures.length; ++i) {
            if (bytes4(keccak256(bytes(signatures[i]))) == IUniPoolPairViews.getPausedMask.selector) {
                assertTrue(paused[i] != open[i], "the mask view reads the pause");
                ++moved;
                continue;
            }
            assertEq(paused[i], open[i], signatures[i]);
        }
        assertEq(moved, 1, "the mask view was read");
    }

    function test_maxFlashLoan_isTheOneViewOfThePairThatReadsTheMask() public {
        uint256 open0 = pair.maxFlashLoan(address(token0));
        uint256 open1 = pair.maxFlashLoan(address(token1));
        bytes32 domain = pair.DOMAIN_SEPARATOR();
        assertGt(open0, 0, "token0 can be flashed on the open pair");
        assertGt(open1, 0, "token1 can be flashed on the open pair");

        _pauseAll();

        assertEq(pair.maxFlashLoan(address(token0)), 0, "token0 under the pause");
        assertEq(pair.maxFlashLoan(address(token1)), 0, "token1 under the pause");
        assertEq(pair.DOMAIN_SEPARATOR(), domain, "the signing domain");

        factory.unpause(PairConstants.PAUSE_LIQUIDATION_GROUP | PairConstants.PAUSE_FLASH_LOAN, _pairList());
        assertEq(pair.maxFlashLoan(address(token0)), open0, "token0 with every user door still paused");
        assertEq(pair.maxFlashLoan(address(token1)), open1, "token1 with every user door still paused");
    }
}
