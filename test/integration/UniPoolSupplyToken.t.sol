// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { MessageHashUtils } from "@openzeppelin-contracts-5/utils/cryptography/MessageHashUtils.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, LoanParams } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { deployBeaconProxy, deployUniPoolSupplyToken } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { Ledger } from "./UniPoolPairSwapFill.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract CounterfeitPair {
    IUniPoolPair internal immutable LIVE;
    address internal immutable FACTORY;

    constructor(IUniPoolPair live, address factory) {
        LIVE = live;
        FACTORY = factory;
    }

    function transferSupply(bool isToken0, address from, address to, uint128 shares) external {
        LIVE.transferSupply(isToken0, from, to, shares);
    }

    function getFactory() external view returns (address factory_) {
        factory_ = FACTORY;
    }

    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        (token0_, token1_) = LIVE.getTokens();
    }

    function getSupplyPositionShares(bool isToken0) external view returns (uint128 shares_) {
        shares_ = LIVE.getSupplyPositionShares(isToken0);
    }

    function getSupplyPositionSharesOf(address supplier, bool isToken0) external view returns (uint128 shares_) {
        shares_ = LIVE.getSupplyPositionSharesOf(supplier, isToken0);
    }

    function previewYieldAccumulator(bool isToken0) external view returns (uint256 yieldAcc_) {
        yieldAcc_ = LIVE.previewYieldAccumulator(isToken0);
    }
}

contract UniPoolSupplyTokenTest is UniPoolPairFillFixture {
    uint256 internal constant LENDER_PK = 0x1E4D;
    uint128 internal constant SHARES = 1000e18;
    bytes32 internal constant PERMIT_TYPEHASH =
        keccak256("Permit(address owner,address spender,uint256 value,uint256 nonce,uint256 deadline)");

    address internal lender;
    address internal other = address(0x07E4);

    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public override {
        super.setUp();
        lender = vm.addr(LENDER_PK);
        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        supply1 = UniPoolSupplyToken(s1);
        token0.mint(lender, 10_000_000e18);
        vm.prank(lender);
        token0.approve(address(pair), type(uint256).max);
        token0.mint(other, 10_000_000e18);
        vm.prank(other);
        token0.approve(address(pair), type(uint256).max);
    }

    function test_factory_wiresOneSatellitePerSide() public view {
        assertTrue(address(supply0) != address(0) && address(supply1) != address(0), "both wired");
        assertTrue(address(supply0) != address(supply1), "distinct");
        assertEq(address(supply0.getPair()), address(pair), "token0 satellite fronts the pair");
        assertEq(address(supply1.getPair()), address(pair), "token1 satellite fronts the pair");
        assertTrue(supply0.getIsToken0(), "token0 side");
        assertFalse(supply1.getIsToken0(), "token1 side");
    }

    function test_metadata_derivesFromTheUnderlying() public view {
        string memory pairName = string.concat("Everything Supply (", token0.symbol(), "/", token1.symbol(), ")");
        assertEq(supply0.name(), pairName, "the name is the pair's");
        assertEq(supply1.name(), pairName, "both sides share it");
        assertEq(supply0.symbol(), string.concat("ev", token0.symbol()), "the symbol is the side's");
        assertEq(supply1.symbol(), string.concat("ev", token1.symbol()), "token1 side");
        assertEq(supply0.decimals(), token0.decimals(), "decimals");
    }

    function test_pricePerShare_isWhatOneWholeTokenRedeemsForNow() public {
        uint128 one = uint128(10 ** supply0.decimals());
        _lendShares(lender, one);
        (,, uint256 valueAtDeposit) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(supply0.pricePerShare(), valueAtDeposit, "one whole token = a one-token position's value");
        assertGe(supply0.pricePerShare(), one, "a share never redeems below one raw unit");

        // interest committed by a state update
        _accrueYield();
        (,, uint256 valueCommitted) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertGt(valueCommitted, valueAtDeposit, "interest accrued");
        assertEq(supply0.pricePerShare(), valueCommitted, "tracks the side's committed index");

        // interest accrued since, with no transaction on the pair: projected, not stale
        vm.warp(vm.getBlockTimestamp() + 7 days);
        (,, uint256 valueProjected) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertGt(valueProjected, valueCommitted, "keeps accruing between updates");
        assertEq(supply0.pricePerShare(), valueProjected, "projected to this block, like the position's value");
    }

    function test_pricePerShare_readsTheFrontedSidesOwnIndex() public {
        // the token1 satellite prices on token1's index, not on the index token0 loans are collateralized by
        uint128 one = uint128(10 ** supply1.decimals());
        token1.mint(other, one);
        vm.startPrank(other);
        token1.approve(address(pair), type(uint256).max);
        pair.lendShares(false, one, address(0));
        vm.stopPrank();
        _accrueYield();
        (,, uint256 value1) = IUniPoolPair(address(pair)).getSupplyPosition(other, false);
        assertEq(supply1.pricePerShare(), value1, "token1 side: a one-token position's value");
        assertNotEq(supply1.pricePerShare(), supply0.pricePerShare(), "the two sides price on their own index");
    }

    function test_balanceOf_isThePositionShares_andTotalSupplyTheirSum() public {
        _lendShares(lender, SHARES);
        _lendShares(other, 3 * SHARES);

        (, uint128 lenderShares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(supply0.balanceOf(lender), lenderShares, "a balance is the position's shares");
        assertEq(supply0.balanceOf(lender), SHARES, "exactly the shares minted");
        assertEq(supply0.balanceOf(other), 3 * SHARES, "the other position");
        assertEq(supply0.totalSupply(), 4 * SHARES, "the sum of the positions");
        assertEq(supply1.totalSupply(), 0, "the token1 side is empty");
        assertEq(supply0.balanceOf(address(this)), 0, "no position, no balance");
    }

    function test_lend_emitsAMintTransferOnTheSatellite() public {
        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(address(0), lender, SHARES);
        _lendShares(lender, SHARES);
    }

    function test_unlend_emitsABurnTransferOnTheSatellite() public {
        _lendShares(lender, SHARES);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(lender, address(0), SHARES / 4);
        vm.prank(lender);
        pair.unlendShares(true, SHARES / 4, address(0));

        assertEq(supply0.balanceOf(lender), SHARES - SHARES / 4, "burned off the balance");
        assertEq(supply0.totalSupply(), SHARES - SHARES / 4, "and off the total");
    }

    function test_transfer_wholeMovesTheSharesAndAllThePrincipal() public {
        _lendShares(lender, SHARES);
        (uint128 rawBefore,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        Ledger memory pre = pair.ledger0();

        vm.expectEmit(address(pair));
        emit IUniPoolPairCore.SupplyTransferred(lender, other, true, rawBefore, SHARES);
        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(lender, other, SHARES);
        vm.prank(lender);
        assertTrue(supply0.transfer(other, SHARES), "transfer returns true");

        (uint128 fromRaw, uint128 fromShares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        (uint128 toRaw, uint128 toShares,) = IUniPoolPair(address(pair)).getSupplyPosition(other, true);
        assertEq(fromRaw, 0, "the sender keeps no principal");
        assertEq(fromShares, 0, "nor shares");
        assertEq(toRaw, rawBefore, "the receiver holds the whole principal");
        assertEq(toShares, SHARES, "and the whole share stack");
        assertEq(supply0.balanceOf(other), SHARES, "the balance followed");
        Ledger memory post = pair.ledger0();
        assertEq(post.supplyBalance, pre.supplyBalance, "the side's supply escrow is untouched");
        assertEq(post.totalSupplyShares, pre.totalSupplyShares, "no share minted or burned");
        assertEq(supply0.totalSupply(), SHARES, "the total is unchanged");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_transfer_partialMovesThePrincipalProRataUpAgainstTheSender() public {
        _accrueYield();
        _lendAssets(lender, 1_000_000e18 + 7);
        (uint128 rawBefore, uint128 sharesBefore,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertGt(rawBefore, sharesBefore, "yield accrued: a share is worth more than a wei");
        uint128 moved = sharesBefore / 3;

        vm.prank(lender);
        supply0.transfer(other, moved);

        (uint128 fromRaw, uint128 fromShares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        (uint128 toRaw, uint128 toShares,) = IUniPoolPair(address(pair)).getSupplyPosition(other, true);
        assertEq(toShares, moved, "the receiver holds the moved shares");
        assertEq(fromShares, sharesBefore - moved, "the sender keeps the rest");
        assertEq(uint256(fromRaw) + toRaw, rawBefore, "principal is conserved");
        assertGe(
            uint256(toRaw) * sharesBefore, uint256(moved) * rawBefore, "the receiver's principal is at least pro-rata"
        );
        assertLe(uint256(fromRaw) * sharesBefore, uint256(fromShares) * rawBefore, "the sender's is at most pro-rata");
        assertTrue(fromRaw == 0 || fromShares > 0, "no share-less principal on the sender");
        assertTrue(toRaw == 0 || toShares > 0, "nor on the receiver");
    }

    function test_transfer_zeroValueEmitsAndMovesNothing() public {
        _lendShares(lender, SHARES);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(lender, other, 0);
        vm.prank(lender);
        supply0.transfer(other, 0);

        assertEq(supply0.balanceOf(lender), SHARES, "untouched");
        assertEq(supply0.balanceOf(other), 0, "untouched");
    }

    function test_transfer_toSelfIsNeutral() public {
        _lendShares(lender, SHARES);
        (uint128 rawBefore,,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);

        vm.prank(lender);
        supply0.transfer(lender, SHARES / 2);

        (uint128 raw, uint128 shares,) = IUniPoolPair(address(pair)).getSupplyPosition(lender, true);
        assertEq(raw, rawBefore, "principal unchanged");
        assertEq(shares, SHARES, "shares unchanged");
    }

    function test_transfer_moreThanTheBalance_reverts() public {
        _lendShares(lender, SHARES);
        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidAmount.selector);
        supply0.transfer(other, SHARES + 1);
    }

    function test_transfer_toZero_reverts() public {
        _lendShares(lender, SHARES);
        vm.prank(lender);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InvalidReceiver.selector, address(0)));
        supply0.transfer(address(0), SHARES);
    }

    function test_transferFrom_withAllowance_thenTheReceiverUnlendsToTheSender() public {
        _lendShares(lender, SHARES);
        vm.prank(lender);
        supply0.approve(other, SHARES);

        vm.prank(other);
        supply0.transferFrom(lender, other, SHARES);
        assertEq(supply0.allowance(lender, other), 0, "allowance spent");
        assertEq(supply0.balanceOf(other), SHARES, "moved");

        uint256 before = token0.balanceOf(lender);
        vm.prank(other);
        (uint256 withdrawn,) = pair.unlendShares(true, SHARES, lender);
        assertEq(token0.balanceOf(lender) - before, withdrawn, "the holder exits the position to whom it likes");
        assertEq(supply0.balanceOf(other), 0, "burned");
    }

    function test_transferFrom_withPermit() public {
        _lendShares(lender, SHARES);
        uint256 deadline = vm.getBlockTimestamp() + 1 days;
        bytes32 digest = MessageHashUtils.toTypedDataHash(
            supply0.DOMAIN_SEPARATOR(),
            keccak256(abi.encode(PERMIT_TYPEHASH, lender, other, SHARES, supply0.nonces(lender), deadline))
        );
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(LENDER_PK, digest);

        vm.prank(other);
        supply0.permit(lender, other, SHARES, deadline, v, r, s);
        vm.prank(other);
        supply0.transferFrom(lender, other, SHARES);

        assertEq(supply0.balanceOf(other), SHARES, "permit then pull");
        assertEq(supply0.nonces(lender), 1, "nonce consumed");
    }

    function test_transferFrom_withoutAllowance_reverts() public {
        _lendShares(lender, SHARES);
        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, other, 0, SHARES));
        supply0.transferFrom(lender, other, SHARES);
    }

    function test_transferSupply_directCallByANonSatellite_reverts() public {
        _lendShares(lender, SHARES);
        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.transferSupply(true, lender, other, SHARES);

        vm.prank(address(supply1));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.transferSupply(true, lender, other, SHARES);
    }

    function test_onSupplied_byANonPair_reverts() public {
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        supply0.onSupplied(lender, lender, 1, 1);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        supply0.onUnsupplied(lender, lender, lender, 1, 1);
    }

    function test_initialize_cannotRunTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        supply0.initialize(IUniPoolPair(address(pair)), true);
    }

    function test_initialize_byAnyoneButThePairsFactory_reverts() public {
        bytes memory init = abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(pair)), true));
        address beacon = factory.getSupplyTokenBeacon();
        vm.prank(other);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        deployBeaconProxy(beacon, init);

        vm.prank(address(factory));
        UniPoolSupplyToken clone = UniPoolSupplyToken(address(deployBeaconProxy(beacon, init)));
        assertEq(address(clone.getPair()), address(pair), "the pair's factory still initializes");
    }

    function testFuzz_initialize_revertsForEveryCallerButThePairsFactory(
        uint256 pick,
        address stranger,
        bool isToken0,
        bool atDeployment
    ) public {
        address[5] memory named = [
            address(pair), address(supply0), address(supply1), IUniPoolPair(address(pair)).getLPToken(), owner
        ];
        address caller = pick % 6 < 5 ? named[pick % 6] : stranger;
        vm.assume(caller != address(factory));
        assumeNotForgeAddress(caller);
        address beacon = factory.getSupplyTokenBeacon();
        bytes memory init = abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(pair)), isToken0));

        if (atDeployment) {
            vm.prank(caller);
            vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
            deployBeaconProxy(beacon, init);
        } else {
            UniPoolSupplyToken bare = UniPoolSupplyToken(address(deployBeaconProxy(beacon, "")));
            vm.prank(caller);
            vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
            bare.initialize(IUniPoolPair(address(pair)), isToken0);
            assertEq(address(bare.getPair()), address(0), "the bare proxy stays unbound");
        }
    }

    function test_initialize_throughACounterfeitPair_frontsTheCounterfeitNeverTheLivePair() public {
        _lendShares(lender, SHARES);
        address attacker = address(0xBAD);
        address beacon = factory.getSupplyTokenBeacon();
        CounterfeitPair fake = new CounterfeitPair(IUniPoolPair(address(pair)), attacker);

        vm.prank(attacker);
        UniPoolSupplyToken clone = UniPoolSupplyToken(
            address(
                deployBeaconProxy(
                    beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(fake)), true))
                )
            )
        );
        assertEq(clone.name(), supply0.name(), "the name is copied");
        assertEq(clone.symbol(), supply0.symbol(), "the symbol is copied");
        assertEq(clone.decimals(), supply0.decimals(), "the decimals are copied");
        assertEq(clone.balanceOf(lender), supply0.balanceOf(lender), "the balances are mirrored");
        assertEq(address(clone.getPair()), address(fake), "it fronts the counterfeit pair");
        assertNotEq(address(clone.getPair()), address(pair), "never the live pair");
        assertFalse(factory.isPair(address(clone.getPair())), "which the factory never created");

        uint256 pairBalance = token0.balanceOf(address(pair));
        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        clone.transfer(other, SHARES);
        assertEq(supply0.balanceOf(lender), SHARES, "the live position does not move");
        assertEq(supply0.balanceOf(other), 0, "nothing reaches the counterfeit's receiver");
        assertEq(token0.balanceOf(address(pair)), pairBalance, "the pair's funds do not move");

        vm.prank(attacker);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        deployBeaconProxy(beacon, abi.encodeCall(IUniPoolSupplyToken.initialize, (IUniPoolPair(address(pair)), true)));
    }

    function test_createPairWithConfig_wiresBothSatellitesOfTheNewPair() public {
        _assertSatellitesWired(_createPairOnFreshTokens());
    }

    function test_beaconUpgrade_keepsTheWiringAndNeverReinitializes() public {
        _lendShares(lender, SHARES);
        UpgradeableBeacon beacon = UpgradeableBeacon(factory.getSupplyTokenBeacon());
        address newImpl = address(deployUniPoolSupplyToken());
        string memory symbol0 = supply0.symbol();

        beacon.upgradeTo(newImpl);

        assertEq(beacon.implementation(), newImpl, "switched");
        assertEq(address(supply0.getPair()), address(pair), "the token0 wiring survives");
        assertTrue(supply0.getIsToken0(), "on its side");
        assertEq(address(supply1.getPair()), address(pair), "the token1 wiring survives");
        assertFalse(supply1.getIsToken0(), "on its side");
        assertEq(supply0.symbol(), symbol0, "the metadata survives");
        assertEq(supply0.balanceOf(lender), SHARES, "the balance still reads off the pair");

        vm.prank(address(factory));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        supply0.initialize(IUniPoolPair(address(pair)), false);
        assertTrue(supply0.getIsToken0(), "not even the factory re-points it");

        vm.prank(lender);
        supply0.transfer(other, SHARES);
        assertEq(supply0.balanceOf(other), SHARES, "a transfer still moves the position on the pair");
    }

    function test_setSupplyTokens_isOneShotAndFactoryOnly() public {
        vm.prank(address(factory));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairSupplyTokensSet.selector);
        pair.setSupplyTokens(address(1), address(2));

        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        pair.setSupplyTokens(address(1), address(2));

        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        assertEq(s0, address(supply0), "still wired");
        assertEq(s1, address(supply1), "still wired");
    }

    function test_positionShares_areASubsetOfTotalSupplyShares() public {
        _lendShares(lender, SHARES);
        Ledger memory l = pair.ledger0();
        assertEq(IUniPoolPair(address(pair)).getSupplyPositionShares(true), SHARES, "aggregate");
        assertLt(SHARES, l.totalSupplyShares, "the reserve holds the rest of the side's shares");
        assertEq(IUniPoolPair(address(pair)).getSupplyPositionSharesOf(lender, true), SHARES, "position");
    }

    function _lendShares(address who, uint128 shares) internal {
        vm.prank(who);
        pair.lendShares(true, shares, address(0));
    }

    function _createPairOnFreshTokens() internal returns (IUniPoolPair created) {
        MockERC20 a = new MockERC20("Mock C", "MCKC");
        MockERC20 b = new MockERC20("Mock D", "MCKD");
        a.mint(owner, 2_000_000e18);
        b.mint(owner, 1_000_000e18);
        a.approve(address(factory), type(uint256).max);
        b.approve(address(factory), type(uint256).max);
        (created,) = createOpenPair(factory, address(a), address(b), 10_000, 2_000_000e18, 1_000_000e18, lp);
    }

    function _assertSatellitesWired(IUniPoolPair created) internal view {
        (address s0, address s1) = created.getSupplyTokens();
        assertTrue(s0 != address(0) && s1 != address(0) && s0 != s1, "two distinct satellites");
        assertTrue(s0 != address(supply0) && s1 != address(supply1), "fresh ones, not the live pair's");
        assertEq(address(UniPoolSupplyToken(s0).getPair()), address(created), "token0 satellite fronts the pair");
        assertTrue(UniPoolSupplyToken(s0).getIsToken0(), "token0 side");
        assertEq(address(UniPoolSupplyToken(s1).getPair()), address(created), "token1 satellite fronts the pair");
        assertFalse(UniPoolSupplyToken(s1).getIsToken0(), "token1 side");
        assertEq(address(created.getFactory()), address(factory), "bound by the pair's own factory");
    }

    function _lendAssets(address who, uint128 assets) internal {
        vm.prank(who);
        pair.lendAssets(true, assets, address(0));
    }

    function _accrueYield() internal {
        address seeder = address(0x5EED);
        token0.mint(seeder, SHARES);
        vm.prank(seeder);
        token0.approve(address(pair), type(uint256).max);
        _lendShares(seeder, SHARES);
        _openToken0Loan(borrower, 100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
    }

    function _openToken0Loan(address who, uint128 borrowAmount) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        token1.mint(who, 5_000_000e18);
        vm.startPrank(who);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: borrowAmount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: who,
                to: who,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }
}
