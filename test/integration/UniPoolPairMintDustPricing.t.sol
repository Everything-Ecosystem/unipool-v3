// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { Test } from "forge-std/Test.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    UniPoolPairMintDustHarness,
    deployUniPoolPairMintDustHarness
} from "../harness/UniPoolPairMintDustHarness.t.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { SideView } from "./UniPoolPairReserveBacking.t.sol";
import { MockERC20 } from "./UniPoolPairTwoLedger.t.sol";

contract UniPoolPairMintDustPricingTest is Test {
    using FixedPointMathLib for uint256;

    uint256 constant RAY = 1e27;
    uint128 constant GENESIS = 1000e18;
    uint256 constant SINGLE_SHARE_INDEX = uint256(GENESIS) * RAY;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal minter = address(0x717BE2);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UniPoolFactory internal factory;
    UniPoolPairMintDustHarness internal pair;

    function setUp() public {
        MockERC20 a = new MockERC20("Mock A", "MCKA");
        MockERC20 b = new MockERC20("Mock B", "MCKB");
        UniPoolPairMintDustHarness impl = deployUniPoolPairMintDustHarness();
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

        token0.mint(owner, 1_000_000e18);
        token1.mint(owner, 1_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (IUniPoolPair p,) = createOpenPair(factory, address(token0), address(token1), 10_000, GENESIS, GENESIS, lp);
        pair = UniPoolPairMintDustHarness(address(p));
    }

    function _seedDustedSide(bool isToken0, uint128 dust) internal {
        pair.forceSideLedger(isToken0, GENESIS, 1, dust, SINGLE_SHARE_INDEX);
        (isToken0 ? token0 : token1).mint(address(pair), dust);
    }

    function _claimOf(bool isToken0) internal view returns (uint256 claim_) {
        SideView memory v = pair.sideView(isToken0);
        claim_ = uint256(v.reserveShares).fullMulDiv(v.supplyIndex, RAY);
    }

    function _pendingValueOf(bool isToken0) internal view returns (uint256 value_) {
        value_ = _claimOf(isToken0) + pair.sideView(isToken0).reserveDust;
    }

    function _basisAmount1(uint128 a0) internal view returns (uint128 a1_) {
        (uint256 basis0, uint256 basis1) = IUniPoolPair(address(pair)).getMintBasis();
        a1_ = uint128(uint256(a0).fullMulDiv(basis1, basis0));
    }

    function _mintAs(address who, uint128 a0, uint128 a1) internal returns (uint256 minted_) {
        token0.mint(who, a0);
        token1.mint(who, a1);
        vm.startPrank(who);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        minted_ = pair.mint(a0, a1, who, "");
        vm.stopPrank();
    }

    function test_mint_chargesMinterForBankedDust() public {
        _seedDustedSide(true, 500e18);

        uint256 ts = lpOf(address(pair)).totalSupply();
        uint128 dep = 1500e18;
        uint256 minted = _mintAs(minter, dep, _basisAmount1(dep));

        assertLe(
            minted,
            uint256(dep).fullMulDiv(ts, uint256(GENESIS) + 500e18),
            "minted LP exceeds the per-side claim+dust bound"
        );

        uint256 minterClaim0 = _claimOf(true).fullMulDiv(minted, lpOf(address(pair)).totalSupply());
        assertLe(minterClaim0, dep, "minter's token0 claim exceeds its deposit");
    }

    function test_mint_doesNotDiluteIncumbentPendingValue() public {
        _seedDustedSide(true, 500e18);

        uint256 ts = lpOf(address(pair)).totalSupply();
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        uint256 valueBefore = _pendingValueOf(true).fullMulDiv(lpBal, ts);

        _mintAs(minter, 1500e18, _basisAmount1(1500e18));

        uint256 valueAfter = _pendingValueOf(true).fullMulDiv(lpBal, lpOf(address(pair)).totalSupply());
        assertGe(valueAfter + 2, valueBefore, "incumbent's claim+dust value diluted by the mint");
    }

    function test_mint_zeroDustPricesOnClaimExactly() public {
        pair.forceSideLedger(true, GENESIS, 1, 0, SINGLE_SHARE_INDEX);

        uint256 ts = lpOf(address(pair)).totalSupply();
        uint256 minted = _mintAs(minter, 500e18, 500e18);

        assertEq(minted, uint256(500e18).fullMulDiv(ts, GENESIS), "zero-dust mint departs from claim-basis pricing");
    }

    function test_mint_refusesADepositWhenASideHasNoClaimBasis() public {
        pair.forceSideLedger(true, 0, 0, 0, RAY);
        _seedDustedSide(false, 500e18);

        token0.mint(minter, 500e18);
        token1.mint(minter, 1500e18);
        vm.startPrank(minter);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientMintedLiquidity.selector);
        pair.mint(500e18, 1500e18, minter, "");
        vm.stopPrank();
    }

    function testFuzz_mint_mintedLpBoundedByClaimPlusDust(uint128 dust, uint128 dep) public {
        dust = uint128(bound(dust, 0, GENESIS - 1));
        dep = uint128(bound(dep, 1e18, 100_000e18));
        _seedDustedSide(true, dust);

        uint256 ts = lpOf(address(pair)).totalSupply();
        uint256 lpBal = lpOf(address(pair)).balanceOf(lp);
        uint256 valueBefore = _pendingValueOf(true).fullMulDiv(lpBal, ts);

        uint256 minted = _mintAs(minter, dep, _basisAmount1(dep));

        assertLe(
            minted,
            uint256(dep).fullMulDiv(ts, uint256(GENESIS) + dust),
            "minted LP exceeds the per-side claim+dust bound"
        );

        uint256 valueAfter = _pendingValueOf(true).fullMulDiv(lpBal, lpOf(address(pair)).totalSupply());
        assertGe(valueAfter + 2, valueBefore, "incumbent's claim+dust value diluted by the mint");
    }
}
