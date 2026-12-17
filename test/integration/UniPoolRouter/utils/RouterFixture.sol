// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { Test } from "forge-std/Test.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { UniPoolFactory } from "../../../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../../../src/UniPoolPair.sol";
import { UniPoolQuoter } from "../../../../src/UniPoolQuoter.sol";
import { BorrowParams, LoanId, LoanParams, SwapParams } from "../../../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../../../src/interfaces/IUniPoolPair.sol";
import { CryptoSwapMath } from "../../../../src/libraries/CryptoSwapMath.sol";
import { UniPoolRouterHandler, deployUniPoolRouterHandler } from "../../../harness/UniPoolRouterHandler.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../../../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../../../utils/LPToken.sol";
import { LoanBook } from "../../../utils/LoanBook.sol";
import { createOpenPair } from "../../../utils/OpenPair.sol";
import { DefaultPairConfig } from "../../../utils/PairCreationConfig.sol";
import { deployQuoter } from "../../../utils/QuoterProxy.sol";
import { deployRouterProxy } from "../../../utils/RouterProxy.sol";
import { deploySupplyTokenBeacon } from "../../../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "../../UniPoolPairOrders.t.sol";
import { MockAggregator, MockPermit2 } from "./Mocks.sol";

using LoanBook for IUniPoolPair;
using LoanBook for UniPoolPair;

/// @title Shared fixture for the `UniPoolRouter` integration suites — a live factory with TWO pools
/// (token0/token1 at a 2:1 genesis and token1/tokenC at 1:1, enabling multi-hop paths), WETH, the quoter, and a
/// router wired to the local Permit2/Enso mocks.
/// @dev Mirrors the proven self-contained pair fixtures (Admin/Borrow/Quoter suites): the test contract is the
/// factory owner, `lp` holds the genesis liquidity, and loan/swap helpers reproduce the canonical borrow shape.
contract UniPoolRouterFixture is Test {
    address internal owner = address(this); // the factory owner
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal borrower = address(0xB0B0);
    address internal trader = address(0xB0B);

    MockERC20 internal token0; // sorted: token0 < token1 (the 2:1 pool)
    MockERC20 internal token1;
    MockERC20 internal tokenC; // second pool token1 <-> tokenC (1:1), for multi-hop paths
    WETH9 internal weth;

    UniPoolFactory internal factory;
    UniPoolPair internal pair; // token0/token1
    IUniPoolPair internal pairBC; // token1/tokenC
    UniPoolQuoter internal quoter;
    MockPermit2 internal permit2;
    MockAggregator internal enso;
    UniPoolRouterHandler internal router;

    function setUp() public virtual {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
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
        (token0, token1) = address(a) < address(b) ? (a, b) : (b, a);
        // balanced 2:1 genesis (token1 worth ~2 token0), mirroring the proven borrow/liquidation fixtures.
        token0.mint(owner, 2_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 2_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));

        // second live pool (token1 <-> tokenC, 1:1) for multi-hop routes.
        tokenC = new MockERC20("Mock C", "MCKC");
        token1.mint(owner, 1_500_000e18);
        tokenC.mint(owner, 1_500_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        (pairBC,) = createOpenPair(factory, address(token1), address(tokenC), 10_000, 1_500_000e18, 1_500_000e18, lp);

        weth = new WETH9();
        permit2 = new MockPermit2();
        enso = new MockAggregator();
        quoter = deployQuoter(address(this), address(factory));
        router = UniPoolRouterHandler(
            payable(deployRouterProxy(
                    address(
                        deployUniPoolRouterHandler(
                            IUniPoolFactory(address(factory)),
                            IAllowanceTransfer(address(permit2)),
                            IWETH9(address(weth))
                        )
                    ),
                    owner,
                    address(enso),
                    address(0),
                    address(0)
                ))
        );
    }

    /* ───────────────────────────── shared helpers
    ───────────────────────────── */

    function _pairs() internal view returns (IUniPoolPair[] memory arr) {
        arr = new IUniPoolPair[](1);
        arr[0] = IUniPoolPair(address(pair));
    }

    /// @dev Build a healthy token1-collateralised TOKEN0 borrow with the liquidation tick placed `margin` ticks past
    /// the buffer (the proven Admin/SwapFill borrow shape). Reads only — the caller drives the actual `borrow`.
    function _buildToken0Borrow(address asOwner, uint128 amount, int16 margin)
        internal
        returns (BorrowParams memory bp)
    {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 liqTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * 1e18) / r0, m0, yieldAcc, true)
            + IUniPoolPair(address(pair)).getTickBuffer() + margin;
        LoanParams memory lpar =
            LoanParams({ amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max });
        bp = BorrowParams({ isToken0: true, loanParams: lpar, owner: asOwner, to: asOwner, callbackData: "" });
    }

    /// @dev Open the canonical token0 loan DIRECTLY on the pair (not through the router) — for suites that need an
    /// existing loan to repay/transfer/liquidate through router commands.
    function _openToken0Loan(address asOwner, uint128 amount, int16 margin) internal returns (LoanId loanId_) {
        BorrowParams memory bp = _buildToken0Borrow(asOwner, amount, margin);
        token1.mint(asOwner, 5_000_000e18);
        vm.startPrank(asOwner);
        token1.approve(address(pair), type(uint256).max);
        (loanId_,) = pair.borrowTracked(bp);
        vm.stopPrank();
    }

    /// @dev Swap `amountIn` DIRECTLY on the pair (not through the router) — for price moves in a test's arrange
    /// phase.
    function _swapOnPair(uint128 amountIn, bool isToken0Out, address from) internal {
        MockERC20 tin = isToken0Out ? token1 : token0;
        tin.mint(from, amountIn);
        vm.startPrank(from);
        tin.approve(address(pair), type(uint256).max);
        pair.swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: from, callBackData: "" })
        );
        vm.stopPrank();
    }

    function _pairOf(address x, address y) internal view returns (address pair_) {
        pair_ = x == address(tokenC) || y == address(tokenC) ? address(pairBC) : address(pair);
    }

    function _path(address x, address y) internal view returns (address[] memory path_) {
        path_ = new address[](3);
        (path_[0], path_[1], path_[2]) = (x, _pairOf(x, y), y);
    }

    function _path(address x, address y, address z) internal view returns (address[] memory path_) {
        path_ = new address[](5);
        (path_[0], path_[1], path_[2], path_[3], path_[4]) = (x, _pairOf(x, y), y, _pairOf(y, z), z);
    }

    /// @dev Whether `token` is `p`'s token0, read from the pair: the creator orders a pair's tokens.
    function _isToken0Of(IUniPoolPair p, address token) internal view returns (bool isToken0_) {
        (IERC20 pairToken0,) = p.getTokens();
        isToken0_ = address(pairToken0) == token;
    }

    /// @dev Senior solvency on one side: the physical balance covers every fixed claim booked against it (the
    /// `seniorPhysicalDeficit` terms of `UniPoolPairClaim`). Every batch a suite runs must leave this true.
    function _assertPairNotShort(IUniPoolPair p, IERC20 tok, bool isToken0, string memory label) internal view {
        (uint128 orderBalance, uint128 collateralBalance, uint128 supplyBalance,,, uint256 fillClaimsOwed) =
            p.getSideLedger(isToken0);
        uint256 senior = uint256(orderBalance) + collateralBalance + supplyBalance + fillClaimsOwed
            + p.getRealizedFeeReserve(isToken0);
        assertGe(tok.balanceOf(address(p)), senior, string.concat("pool is short on ", label));
    }

    /// @dev The first pair's LIVE curve state, built exactly like {UniPoolPairSwap.getSwapInfo} does.
    function _liveCurve() internal view returns (CryptoSwapMath.CurveState memory curve) {
        (uint128 r0, uint128 r1,) = IUniPoolPair(address(pair)).getReservesAndFees();
        (uint256 ann, uint256 gamma, uint256 priceScale, uint256 invariantD, uint256 p0, uint256 p1) =
            IUniPoolPair(address(pair)).getCurveParams();
        curve = CryptoSwapMath.CurveState({
            ann: ann,
            gamma: gamma,
            priceScale: priceScale,
            d: invariantD,
            precision0: p0,
            precision1: p1,
            reserve0: r0,
            reserve1: r1
        });
    }
}
