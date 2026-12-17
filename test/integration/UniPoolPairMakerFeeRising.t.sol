// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { OrderFilledData, SwapFlowData, SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { PIPS } from "../../src/libraries/UniPoolConstants.sol";
import { OrderBook } from "../utils/OrderBook.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { Ledger, UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using OrderBook for UniPoolPairFillHarness;

contract UniPoolPairMakerFeeRisingTest is UniPoolPairFillFixture {
    uint128 internal constant WALL = 25_000e18 + 12_345;
    uint128 internal constant ROUND_WALL = 25_000e18;
    uint128 internal constant BIG_SWAP = 600_000e18;
    uint24 internal constant LENT_SHARE = 100_000;
    uint24 internal constant NON_LENT_SHARE = 900_000;

    struct Capture {
        uint256 makerOutput;
        uint256 makerFee;
        uint256 fills;
        uint256 token1Fills;
        SwapFlowData flow;
    }

    function _spreadGuardOff() internal pure override returns (bool off_) {
        off_ = true;
    }

    function setUp() public override {
        super.setUp();
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = IUniPoolPair(address(pair));
        factory.setMakerFees(LENT_SHARE, NON_LENT_SHARE, only);
    }

    function _placeToken1Wall(bool wantsLent, uint128 wall) internal returns (uint256 id_) {
        token1.mint(maker, wall);
        vm.startPrank(maker);
        token1.approve(address(pair), type(uint256).max);
        (id_,) = pair.placeOrderTracked(false, _spotTick() + 1, wall, wantsLent, address(0));
        vm.stopPrank();
    }

    function _swapCapture(uint128 amountIn) internal returns (uint256 takerOut_, Capture memory cap_) {
        token0.mint(taker, amountIn);
        uint256 before = token1.balanceOf(taker);
        vm.recordLogs();
        vm.startPrank(taker);
        token0.approve(address(pair), type(uint256).max);
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: false, to: taker, callBackData: "" }));
        vm.stopPrank();
        takerOut_ = token1.balanceOf(taker) - before;
        cap_ = _decode(vm.getRecordedLogs());
    }

    function _decode(Vm.Log[] memory logs) internal pure returns (Capture memory cap_) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length == 0) continue;
            if (logs[i].topics[0] == IUniPoolPairCore.OrderFilled.selector) {
                OrderFilledData memory d = abi.decode(logs[i].data, (OrderFilledData));
                cap_.makerOutput += d.makerOutput;
                cap_.makerFee += d.makerFee;
                ++cap_.fills;
                if (!d.inputIsToken0) ++cap_.token1Fills;
            } else if (logs[i].topics[0] == IUniPoolPairCore.Swap.selector) {
                cap_.flow = abi.decode(logs[i].data, (SwapFlowData));
            }
        }
    }

    function _expectedFee(uint256 makerOutput, uint256 sharePips) internal view returns (uint256 fee_) {
        (uint24 lpSwapFeePips,,) = IUniPoolPair(address(pair)).getFeesPips();
        fee_ = ((makerOutput * lpSwapFeePips) / PIPS) * sharePips / PIPS;
    }

    function _feeFirstFloorRoundedUp(uint256 makerOutput, uint256 sharePips) internal view returns (uint256 fee_) {
        (uint24 lpSwapFeePips,,) = IUniPoolPair(address(pair)).getFeesPips();
        fee_ = ((makerOutput * lpSwapFeePips + PIPS - 1) / PIPS) * sharePips / PIPS;
    }

    function _assertExactFee(bool wantsLent, uint24 sharePips, uint128 wall)
        internal
        returns (uint256 id_, Capture memory cap_)
    {
        id_ = _placeToken1Wall(wantsLent, wall);
        Ledger memory beforeIn = pair.ledger0();
        (, cap_) = _swapCapture(BIG_SWAP);

        assertEq(cap_.fills, 1, "the swap fills the one token1-sell wall");
        assertEq(cap_.token1Fills, 1, "the fill is on the token1 grid");
        assertGt(cap_.makerOutput, 0, "the maker earns token0");
        assertGt(cap_.makerFee, 0, "the maker fee is nonzero");
        assertEq(cap_.makerFee, _expectedFee(cap_.makerOutput, sharePips), "maker fee != share of the mid-rate LP fee");
        assertEq(cap_.flow.makerFee, cap_.makerFee, "Swap.makerFee == sum of OrderFilled.makerFee");
        assertEq(
            uint256(pair.ledger0().fillClaimsOwed) - beforeIn.fillClaimsOwed,
            cap_.makerOutput + cap_.makerFee,
            "token0 fillClaimsOwed grows by makerOutput + makerFee"
        );
    }

    function test_makerFee_nonLentToken1WallReservesTheExactShare() public {
        (, Capture memory cap) = _assertExactFee(false, NON_LENT_SHARE, WALL);
        assertNotEq(
            _expectedFee(cap.makerOutput, NON_LENT_SHARE),
            _feeFirstFloorRoundedUp(cap.makerOutput, NON_LENT_SHARE),
            "setup: the fill's maker output tells the inner floor from a ceiling"
        );
    }

    function test_makerFee_lentToken1WallReservesTheExactShare() public {
        _assertExactFee(true, LENT_SHARE, WALL);
    }

    function test_makerFee_collectPaysToken1WallFillPlusFee() public {
        (uint256 id, Capture memory cap) = _assertExactFee(false, NON_LENT_SHARE, ROUND_WALL);

        uint256 before = token0.balanceOf(maker);
        vm.prank(maker);
        (uint256 collected, uint256 claimed) = pair.collectOrder(id, address(0));
        assertEq(claimed, 0, "no deferred claim expected");
        assertEq(collected, cap.makerOutput + cap.makerFee, "collect pays makerOutput + makerFee");
        assertEq(token0.balanceOf(maker) - before, cap.makerOutput + cap.makerFee, "maker balance delta");
    }

    function test_makerFee_quoteAmountOutTakerInvariantOnAToken1Wall() public {
        _placeToken1Wall(false, WALL);
        (uint128 quoted, uint256 wallOut,,) = IUniPoolPair(address(pair)).quoteAmountOut(false, BIG_SWAP);
        assertGt(wallOut, 0, "the quote fills the wall");
        (uint256 realized,) = _swapCapture(BIG_SWAP);
        assertEq(realized, quoted, "quoteAmountOut matches execution with the maker fee on");
    }
}
