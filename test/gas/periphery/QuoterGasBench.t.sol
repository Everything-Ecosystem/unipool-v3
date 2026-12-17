// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolQuoter } from "../../../src/UniPoolQuoter.sol";
import { FeeParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairViews } from "../../../src/interfaces/IUniPoolPairViews.sol";
import { IUniPoolQuoter } from "../../../src/interfaces/IUniPoolQuoter.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../../utils/OpenPair.sol";
import { deployQuoter } from "../../utils/QuoterProxy.sol";
import { GasBenchFixture } from "../fixtures/GasBenchFixture.sol";

contract QuoterGasBenchTest is GasBenchFixture {
    uint128 internal constant QUOTE_IN = 50_000e18;
    uint256 internal constant BOOK = 64;

    UniPoolQuoter internal quoter;
    MockERC20Flex internal tokenC;
    IUniPoolPair internal pairC;

    function setUp() public override {
        super.setUp();
        quoter = deployQuoter(owner, address(factory));
        tokenC = new MockERC20Flex("Bench TokenC", "BTC", 18);
        tokenC.mint(owner, 2_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        uint24 tier = _pairTypeTier();
        (pairC,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenC), tier, 2_000_000e18, 2_000_000e18, lp, _pairTypeConfigOn(tier)
        );
    }

    function test_gas_quoter_curveOnlyQuotes_empty() public {
        _enterState(State.Empty);
        address[] memory path = new address[](5);
        (path[0], path[1], path[2], path[3], path[4]) =
        (address(token1), address(pair), address(token0), address(pairC), address(tokenC));

        (uint256 used, bytes memory ret) = _measureCall(
            address(quoter),
            abi.encodeWithSignature("getAmountOut(address,address,uint128)", address(pair), address(token1), QUOTE_IN)
        );
        uint128 out = abi.decode(ret, (uint128));
        assertGt(out, 0, "QUOTER-01: getAmountOut quotes");
        _recordView("QUOTER-01", "quoter getAmountOut", used);

        (used, ret) = _measureCall(
            address(quoter),
            abi.encodeWithSignature("getAmountIn(address,address,uint128)", address(pair), address(token1), out / 2)
        );
        assertGt(abi.decode(ret, (uint128)), 0, "QUOTER-01: getAmountIn quotes");
        _recordView("QUOTER-01", "quoter getAmountIn", used);

        (used, ret) = _measureCall(address(quoter), abi.encodeCall(IUniPoolQuoter.getAmountsOut, (QUOTE_IN, path)));
        uint128 outC = abi.decode(ret, (uint128[]))[2];
        assertGt(outC, 0, "QUOTER-01: getAmountsOut quotes both hops");
        _recordView("QUOTER-01", "quoter getAmountsOut, 2 hops", used);

        (used, ret) = _measureCall(address(quoter), abi.encodeCall(IUniPoolQuoter.getAmountsIn, (outC / 2, path)));
        assertGt(abi.decode(ret, (uint128[]))[0], 0, "QUOTER-01: getAmountsIn quotes both hops");
        _recordView("QUOTER-01", "quoter getAmountsIn, 2 hops", used);
    }

    function _wallAware(uint256 walls) internal {
        uint256 root = vm.snapshotState();
        uint8 orderTypes = UNLENT | LENT | LIQUIDITY;
        if (walls != 0) _placeWalls(_ticksDown(_spotTick(), walls), orderTypes);
        _enterState(State.Empty);
        uint128 amountIn = walls == 0 ? QUOTE_IN : _sweepAmount(walls, orderTypes);
        string memory book = walls == 0 ? ", no walls" : string.concat(", ", vm.toString(walls), " all-three walls");

        (uint256 used, bytes memory ret) = _measureCall(
            address(quoter), abi.encodeCall(IUniPoolQuoter.quoteAmountOut, (address(pair), address(token1), amountIn))
        );
        (uint128 out, uint256 wallOut,,) = abi.decode(ret, (uint128, uint256, uint256, uint256));
        assertGt(out, 0, "QUOTER-01: quoteAmountOut quotes");
        if (walls != 0) assertGt(wallOut, 0, "QUOTER-01: quoteAmountOut fills the walls");
        _recordView("QUOTER-01", string.concat("quoter quoteAmountOut", book), used);

        (used, ret) = _measureCall(
            address(quoter),
            abi.encodeCall(IUniPoolQuoter.quoteAmountIn, (address(pair), address(token1), out - out / 10))
        );
        (uint128 needed,) = abi.decode(ret, (uint128, uint128));
        assertGt(needed, 0, "QUOTER-01: quoteAmountIn quotes");
        _recordView("QUOTER-01", string.concat("quoter quoteAmountIn", book), used);

        uint256 snap = vm.snapshotState();
        (used, ret) = _measureCall(
            address(quoter),
            abi.encodeCall(IUniPoolQuoter.simulateAmountOut, (address(pair), address(token1), amountIn))
        );
        vm.revertToState(snap);
        (uint128 simulated,,,) = abi.decode(ret, (uint128, uint256, uint256, uint256));
        assertEq(simulated, out, "QUOTER-01: simulateAmountOut matches in the same block");
        _recordView("QUOTER-01", string.concat("quoter simulateAmountOut", book), used);

        (used, ret) = _measureCall(
            address(quoter),
            abi.encodeCall(IUniPoolQuoter.simulateAmountIn, (address(pair), address(token1), out - out / 10))
        );
        vm.revertToState(snap);
        (uint128 simulatedIn,) = abi.decode(ret, (uint128, uint128));
        assertEq(simulatedIn, needed, "QUOTER-01: simulateAmountIn matches quoteAmountIn in the same block");
        _recordView("QUOTER-01", string.concat("quoter simulateAmountIn", book), used);

        (used, ret) = _measureCall(
            address(quoter), abi.encodeCall(IUniPoolQuoter.previewSwapPlan, (address(pair), address(token1), amountIn))
        );
        vm.revertToState(snap);
        uint16 plan = abi.decode(ret, (uint16));
        if (walls != 0) assertGt(plan, 0, "QUOTER-01: previewSwapPlan counts the walls");
        else assertEq(plan, 0, "QUOTER-01: previewSwapPlan finds no wall");
        _recordView("QUOTER-01", string.concat("quoter previewSwapPlan", book), used);

        (used, ret) =
            _measureCall(address(pair), abi.encodeWithSignature("quoteAmountOut(bool,uint128)", true, amountIn));
        (uint128 pairOut,,,) = abi.decode(ret, (uint128, uint256, uint256, uint256));
        assertEq(pairOut, out, "QUOTER-01: the pair's quoteAmountOut matches the quoter's");
        _recordView("QUOTER-01", string.concat("pair quoteAmountOut", book), used);
        vm.revertToState(root);
    }

    function test_gas_quoter_wallAwareQuotes_empty() public {
        _wallAware(0);
        _wallAware(BOOK);
    }

    function _view(string memory label, bytes memory data) internal returns (bytes memory ret_) {
        uint256 used;
        (used, ret_) = _measureCall(address(pair), data);
        _recordView("QUOTER-01", label, used);
    }

    function _pairViews(State state) internal {
        vm.prank(lp2);
        pair.lendAssets(true, 50_000e18, address(0));
        _enterState(state);
        int24 liqTick = _liquidationTick(true, 40);

        bytes memory ret = _view("pair getReserves", abi.encodeCall(IUniPoolPairViews.getReserves, ()));
        (uint256 reserve0, uint256 reserve1) = abi.decode(ret, (uint256, uint256));
        assertGt(reserve0 * reserve1, 0, "QUOTER-01: getReserves reads both reserves");

        ret = _view("pair getReservesAndFees", abi.encodeCall(IUniPoolPairViews.getReservesAndFees, ()));
        (uint128 preview0,, FeeParams memory fees) = abi.decode(ret, (uint128, uint128, FeeParams));
        if (state != State.Due) assertEq(preview0, reserve0, "QUOTER-01: nothing pending, the preview is the reserve");
        assertGt(fees.lpSwapFeePips, 0, "QUOTER-01: getReservesAndFees reads the fees");

        ret = _view("pair getMintBasis", abi.encodeCall(IUniPoolPairViews.getMintBasis, ()));
        (uint256 basis0, uint256 basis1) = abi.decode(ret, (uint256, uint256));
        assertGt(basis0 * basis1, 0, "QUOTER-01: getMintBasis reads both sides");

        ret = _view("pair previewMintBasis", abi.encodeCall(IUniPoolPairViews.previewMintBasis, ()));
        (basis0, basis1) = abi.decode(ret, (uint256, uint256));
        assertGt(basis0 * basis1, 0, "QUOTER-01: previewMintBasis reads both sides");

        ret = _view("pair previewReserves", abi.encodeCall(IUniPoolPairViews.previewReserves, ()));
        (reserve0, reserve1) = abi.decode(ret, (uint256, uint256));
        assertGt(reserve0 * reserve1, 0, "QUOTER-01: previewReserves reads both reserves");

        ret = _view("pair getAvailableBorrow", abi.encodeCall(IUniPoolPairViews.getAvailableBorrow, (liqTick, true)));
        (uint256 onTick, uint256 inRange) = abi.decode(ret, (uint256, uint256));
        assertGt(onTick, 0, "QUOTER-01: getAvailableBorrow on the tick");
        assertGt(inRange, 0, "QUOTER-01: getAvailableBorrow over the range");

        ret = _view("pair getSideCap", abi.encodeCall(IUniPoolPairViews.getSideCap, (true)));
        assertGt(abi.decode(ret, (uint256)), 0, "QUOTER-01: getSideCap reads the cap");

        _view("pair getLentExitCapacity", abi.encodeCall(IUniPoolPairViews.getLentExitCapacity, (true)));

        ret = _view("pair getMaxUnlendShares", abi.encodeCall(IUniPoolPairViews.getMaxUnlendShares, (lp2, true)));
        assertGt(abi.decode(ret, (uint128)), 0, "QUOTER-01: the supplier can unlend shares");

        ret = _view("pair getMaxUnlendAssets", abi.encodeCall(IUniPoolPairViews.getMaxUnlendAssets, (lp2, true)));
        assertGt(abi.decode(ret, (uint128)), 0, "QUOTER-01: the supplier can unlend assets");

        _view("pair getRoundingSurplus", abi.encodeCall(IUniPoolPairViews.getRoundingSurplus, (true)));
    }

    function test_gas_pairViews_empty() public {
        _pairViews(State.Empty);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_pairViews_loans() public {
        _pairViews(State.Loans);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_pairViews_due() public {
        _pairViews(State.Due);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_gas_pairViews_moved() public {
        _pairViews(State.Moved);
    }
}
