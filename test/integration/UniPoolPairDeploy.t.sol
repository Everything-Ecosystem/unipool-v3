// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

/// @dev Minimal 18-decimal ERC20 used only by these deploy/functional tests. The pair reads `decimals()` at
/// `initialize` time to compute the curve precision factor, so this must expose it (18 => precision == 1).
contract MockERC20 is IERC20 {
    string public name;
    string public symbol;
    uint8 public constant decimals = 18;
    uint256 public totalSupply;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory _name, string memory _symbol) {
        name = _name;
        symbol = _symbol;
    }

    function mint(address to, uint256 amount) external {
        totalSupply += amount;
        balanceOf[to] += amount;
        emit Transfer(address(0), to, amount);
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        emit Approval(msg.sender, spender, amount);
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        if (allowed != type(uint256).max) {
            allowance[from][msg.sender] = allowed - amount;
        }
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
        emit Transfer(from, to, amount);
    }
}

/// @title First Aave-free deploy + functional harness for the CurveV2 UniPool pair.
/// @notice Proves the post-Aave, vault-free (pair-self-custody) wiring is fully deployable and exercisable with NO fork
/// and NO Aave pool: deploy two mock ERC20s, the pair-impl beacon, the UUPS factory, then create the pair with a
/// genesis mint and drive `swap` / `mint` / `burn` directly against the deployed proxy. The pair holds all token
/// custody itself (collateral included) — there is no separate vault.
contract UniPoolPairSmokeTest is Test {
    uint256 constant WAD = 1e18;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal trader = address(0xB0B);

    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    // sorted (token0 < token1), set in setUp
    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    IUniPoolPair internal pair;

    uint128 internal genesis0;
    uint128 internal genesis1;
    uint256 internal lpMinted;

    function setUp() public {
        // 1. two fungible test tokens
        tokenA = new MockERC20("Mock A", "MCKA");
        tokenB = new MockERC20("Mock B", "MCKB");

        // 2. pair implementation behind an upgradeable beacon (the factory deploys pairs as BeaconProxy)
        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        // 3. factory (UUPS) — initialize(owner, beacon, feeCollector)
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

        // pre-resolve the canonical sort order so assertions can reason about token0/token1. The pair self-custodies
        // collateral now — no vault to deploy or wire.
        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);

        // 4. genesis mint amounts (balanced 2:1 in raw units; with 18-dec tokens precision==1 so value units match)
        genesis0 = 2_000_000e18;
        genesis1 = 1_000_000e18;

        // fund the factory owner (this contract) and approve the factory to pull the genesis liquidity
        token0.mint(owner, genesis0);
        token1.mint(owner, genesis1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        // 5. create the pair with the genesis mint, LP shares minted to `lp`
        (IUniPoolPair p, uint256 lpAmount) =
            createOpenPair(factory, address(token0), address(token1), 10_000, genesis0, genesis1, lp);
        pair = p;
        lpMinted = lpAmount;
    }

    function test_constructor_revertsOnZeroViews() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairZeroAddress.selector);
        deployUniPoolPair(address(0));
    }

    /// @notice (a) Genesis mint: reserves equal the deposited amounts, LP minted > 0, and the curve peg
    /// (priceScale) + invariant (D) are seeded.
    function test_genesisMint() public view {
        (uint256 r0, uint256 r1) = pair.getReserves();
        assertEq(r0, genesis0, "reserve0 == genesis amount0");
        assertEq(r1, genesis1, "reserve1 == genesis amount1");

        // LP was minted to `lp`, and the factory returned that exact amount
        assertGt(lpMinted, 0, "LP minted > 0");
        assertEq(lpOf(address(pair)).balanceOf(lp), lpMinted, "lp holds the minted shares");

        // pair actually custodies the genesis tokens
        assertEq(token0.balanceOf(address(pair)), genesis0, "pair holds token0");
        assertEq(token1.balanceOf(address(pair)), genesis1, "pair holds token1");

        // curve was initialized at first mint: peg + invariant set
        (,, uint256 priceScale, uint256 invariantD,,) = pair.getCurveParams();
        // priceScale = value0/value1 (WAD); 2:1 raw with precision 1 => 2 * WAD
        assertEq(priceScale, 2 * WAD, "priceScale == value0/value1");
        assertGt(invariantD, 0, "invariant D seeded");
    }

    /// @notice (b) Swap: a token1-in / token0-out exact-in swap moves the reserves on-curve, pays out a sane amount
    /// (out < in at this peg since 1 token1 is worth ~2 token0... so out should be ~2x in but bounded by the curve),
    /// and the invariant is (re-solved and) non-decreasing because the LP fee stays in the reserve.
    function test_swap() public {
        (uint256 r0Before, uint256 r1Before) = pair.getReserves();
        (,,, uint256 dBefore,,) = pair.getCurveParams();

        uint128 amountIn = 1000e18; // token1 in
        token1.mint(trader, amountIn);

        // approve the pair (direct-transfer path: msg.sender is an EOA-like account with no swap-callback iface)
        vm.startPrank(trader);
        token1.approve(address(pair), type(uint256).max);

        uint256 outBalBefore = token0.balanceOf(trader);
        // amountOut acts as a slippage floor; 0 means "take whatever the curve gives"
        pair.swap(SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: true, to: trader, callBackData: "" }));
        vm.stopPrank();

        uint256 amountOut = token0.balanceOf(trader) - outBalBefore;
        assertGt(amountOut, 0, "received some token0");

        // reserves moved the right direction: token1 reserve up, token0 reserve down
        (uint256 r0After, uint256 r1After) = pair.getReserves();
        assertLt(r0After, r0Before, "token0 reserve decreased by the payout");
        assertGt(r1After, r1Before, "token1 reserve increased by the input");
        assertEq(r0Before - r0After, amountOut, "token0 reserve delta == payout");

        // trader actually received the output tokens out of the pair's custody
        assertEq(token0.balanceOf(address(pair)), r0After, "pair custody matches reserve0");

        // sanity on price: at a 2:1 (token0 per token1) peg, 1000 token1 in should fetch < 2000 token0
        // (curve slippage + fee), and clearly more than the input notional in token0 terms is NOT expected here
        // because token1 is the more valuable coin — assert it lands in the open interval (0, 2000e18).
        assertLt(amountOut, 2 * uint256(amountIn), "output below the frictionless 2:1 peg (slippage+fee)");

        // invariant D is re-solved on the new reserves; the LP fee retained in-reserve makes it non-decreasing
        (,,, uint256 dAfter,,) = pair.getCurveParams();
        assertGe(dAfter, dBefore, "invariant D non-decreasing (LP fee accrues to the curve)");
    }

    /// @notice (c) Add proportional liquidity then burn it: the second LP gets ~their proportional reserves back.
    /// At genesis the pool is balanced so a proportional mint of fraction f mints ~f * totalSupply LP, and burning
    /// that LP returns ~f of the (post-fee) reserves.
    function test_addLiquidityAndBurn() public {
        uint256 tsBefore = lpOf(address(pair)).totalSupply();
        (uint256 r0Before, uint256 r1Before) = pair.getReserves();

        // proportional second mint: 10% of current reserves (keeps r0:r1 ratio so the mint passes the
        // proportionality check in UniPoolPairMint)
        uint128 add0 = uint128(r0Before / 10);
        uint128 add1 = uint128(r1Before / 10);

        token0.mint(lp, add0);
        token1.mint(lp, add1);

        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        uint256 lp2 = pair.mint(add0, add1, lp, "");
        vm.stopPrank();

        assertGt(lp2, 0, "second mint produced LP");
        // proportional 10% mint => ~10% of the pre-mint total supply
        assertApproxEqRel(lp2, tsBefore / 10, 1e15, "second mint ~= 10% of supply");

        (uint256 r0Mid, uint256 r1Mid) = pair.getReserves();
        assertEq(r0Mid, r0Before + add0, "reserve0 grew by the deposit");
        assertEq(r1Mid, r1Before + add1, "reserve1 grew by the deposit");

        // now burn exactly the LP shares just minted
        uint256 bal0Before = token0.balanceOf(lp);
        uint256 bal1Before = token1.balanceOf(lp);

        vm.startPrank(lp);
        (uint128 out0, uint128 out1) = pair.burn(lp2, lp);
        vm.stopPrank();

        assertEq(token0.balanceOf(lp) - bal0Before, out0, "token0 returned to lp");
        assertEq(token1.balanceOf(lp) - bal1Before, out1, "token1 returned to lp");

        // the burn returns ~the deposited proportion of reserves. A burn fee (burnFeePips) is retained, so the
        // returned amounts are <= deposit and within the burn-fee tolerance below it.
        assertLe(out0, add0, "burn return <= deposit (burn fee retained)");
        assertLe(out1, add1, "burn return <= deposit (burn fee retained)");
        // within ~1% (burn fee default is small); proportional split is byte-exact modulo the fee + rounding
        assertApproxEqRel(out0, add0, 1e16, "token0 burn ~= deposit");
        assertApproxEqRel(out1, add1, 1e16, "token1 burn ~= deposit");

        // pool returns to ~its pre-add reserves (minus the retained burn fee)
        (uint256 r0After, uint256 r1After) = pair.getReserves();
        assertApproxEqRel(r0After, r0Before, 1e15, "reserve0 back to pre-add");
        assertApproxEqRel(r1After, r1Before, 1e15, "reserve1 back to pre-add");
    }
}
