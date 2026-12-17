// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { RAY } from "../../src/libraries/UniPoolConstants.sol";
import { UniPoolPairLockFixture } from "./UniPoolPairLockFixture.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairLpDonationAndInflationTest is UniPoolPairLockFixture {
    using FixedPointMathLib for uint256;

    struct LpQuote {
        uint256 basis0;
        uint256 basis1;
        uint256 previewBasis0;
        uint256 previewBasis1;
        uint256 reserve0;
        uint256 reserve1;
        uint256 minted;
        uint256 paid0;
        uint256 paid1;
    }

    struct SatelliteQuote {
        uint256 totalAssets;
        uint256 convertToShares;
        uint256 convertToAssets;
        uint256 previewDeposit;
        uint256 previewMint;
        uint256 previewWithdraw;
        uint256 previewRedeem;
        uint256 pricePerShare;
    }

    struct Attack {
        uint256 lockValue0;
        uint256 lockValue1;
        uint256 victim0;
        uint256 victim1;
        uint256 victimSlack0;
        uint256 victimSlack1;
    }

    uint256 internal constant DONATION0 = 777e18 + 3;
    uint256 internal constant DONATION1 = 555e18 + 5;
    uint256 internal constant PUMP_VALUE = 1e32;
    address internal constant DONOR = address(0xD0A0);
    address internal constant SKIM_TO = address(0x5C1);

    mapping(address => uint256[2]) internal given;

    function _give(DecimalMockERC20 token, address to, uint256 amount) internal override {
        given[to][token == token0 ? 0 : 1] += amount;
        super._give(token, to, amount);
    }

    function _donate() internal {
        (address supply0, address supply1) = views.getSupplyTokens();
        _give(token0, DONOR, 3 * DONATION0);
        _give(token1, DONOR, 3 * DONATION1);
        vm.startPrank(DONOR);
        token0.transfer(address(pair), DONATION0);
        token1.transfer(address(pair), DONATION1);
        token0.transfer(supply0, DONATION0);
        token1.transfer(supply1, DONATION1);
        vm.stopPrank();
    }

    function _quoteLp(uint256 deposit0, uint256 deposit1, uint256 lpToBurn) internal returns (LpQuote memory q_) {
        (q_.basis0, q_.basis1) = views.getMintBasis();
        (q_.previewBasis0, q_.previewBasis1) = views.previewMintBasis();
        (q_.reserve0, q_.reserve1) = views.getReserves();
        uint256 snapshot = vm.snapshotState();
        q_.minted = _mintAs(newcomer, deposit0, deposit1);
        vm.revertToState(snapshot);
        vm.prank(lp);
        (uint128 paid0, uint128 paid1) = pair.burn(lpToBurn, lp);
        (q_.paid0, q_.paid1) = (paid0, paid1);
        vm.revertToStateAndDelete(snapshot);
    }

    function _skimmable(bool isToken0) internal returns (uint256 skimmable_) {
        uint256 snapshot = vm.snapshotState();
        skimmable_ = factory.skimSurplus(views, isToken0, SKIM_TO, type(uint256).max);
        vm.revertToStateAndDelete(snapshot);
    }

    function _quoteSatellite(address satellite) internal view returns (SatelliteQuote memory q_) {
        IUniPoolSupplyToken t = IUniPoolSupplyToken(satellite);
        uint256 x = 10 ** t.decimals() + 7;
        q_ = SatelliteQuote({
            totalAssets: t.totalAssets(),
            convertToShares: t.convertToShares(x),
            convertToAssets: t.convertToAssets(x),
            previewDeposit: t.previewDeposit(x),
            previewMint: t.previewMint(x),
            previewWithdraw: t.previewWithdraw(x),
            previewRedeem: t.previewRedeem(x),
            pricePerShare: t.pricePerShare()
        });
    }

    function _assertSameSatelliteQuote(SatelliteQuote memory a, SatelliteQuote memory b) internal pure {
        assertEq(a.totalAssets, b.totalAssets, "totalAssets");
        assertEq(a.convertToShares, b.convertToShares, "convertToShares");
        assertEq(a.convertToAssets, b.convertToAssets, "convertToAssets");
        assertEq(a.previewDeposit, b.previewDeposit, "previewDeposit");
        assertEq(a.previewMint, b.previewMint, "previewMint");
        assertEq(a.previewWithdraw, b.previewWithdraw, "previewWithdraw");
        assertEq(a.previewRedeem, b.previewRedeem, "previewRedeem");
        assertEq(a.pricePerShare, b.pricePerShare, "pricePerShare");
    }

    function _lockValue() internal view returns (uint256 value0_, uint256 value1_) {
        (uint256 basis0, uint256 basis1) = views.getMintBasis();
        uint256 supply = _supply();
        (value0_, value1_) = (basis0.fullMulDiv(_lock(), supply), basis1.fullMulDiv(_lock(), supply));
    }

    function _seasonTheToken0Index(uint256 index) internal {
        pair.forceSupplyIndex(true, index);
        (uint256 basis0,) = views.getMintBasis();
        uint256 have = token0.balanceOf(address(pair));
        if (basis0 > have) _give(token0, address(pair), basis0 - have);
    }

    function _pumpValuePerLpByBurnFee(address attacker) internal {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 scale = PUMP_VALUE / FixedPointMathLib.max(basis0, basis1);
        uint256 big = _mintAs(attacker, basis0 * scale, basis1 * scale);
        assertLt(big, _supply() - _lock(), "the pump's burn is not the last LP's");
        vm.prank(attacker);
        pair.burn(big, attacker);
    }

    function _victimMintsJustUnderTwoLp(Attack memory a) internal {
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        uint256 supply = _supply();
        assertGt(basis0 / supply, 1e6, "the pump made one LP wei worth a million token0 units");
        assertGt(basis1 / supply, 1e6, "the pump made one LP wei worth a million token1 units");
        (a.victim0, a.victim1) = ((2 * basis0 - 1) / supply, (2 * basis1 - 1) / supply);
        a.victimSlack0 = basis0.divUp(supply) + pair.ledger0().supplyIndex / RAY + 2;
        a.victimSlack1 = basis1.divUp(supply) + pair.ledger1().supplyIndex / RAY + 2;
        assertEq(_mintAs(newcomer, a.victim0, a.victim1), 1, "the victim's deposit floors to one LP wei");
    }

    function _assertVictimKeepsItsDepositToOneLp(Attack memory a) internal {
        uint256 snapshot = vm.snapshotState();
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        uint256 balance = _lpBalance(newcomer);
        vm.prank(newcomer);
        (uint128 paid0, uint128 paid1) = pair.burn(balance, newcomer);
        assertLe(paid0, a.victim0, "the victim never redeems more token0 than it deposited");
        assertLe(paid1, a.victim1, "the victim never redeems more token1 than it deposited");
        assertGe(paid0 + a.victimSlack0, a.victim0, "the victim loses at most one LP wei's worth of token0");
        assertGe(paid1 + a.victimSlack1, a.victim1, "the victim loses at most one LP wei's worth of token1");
        (uint256 lockValue0, uint256 lockValue1) = _lockValue();
        assertGt(lockValue0 - a.lockValue0, a.victim0 - paid0, "the lock absorbed more token0 than the victim lost");
        assertGt(lockValue1 - a.lockValue1, a.victim1 - paid1, "the lock absorbed more token1 than the victim lost");
        vm.revertToStateAndDelete(snapshot);
    }

    function _assertAttackerEndsShort(address attacker, uint256 spent0, uint256 spent1) internal {
        uint256 snapshot = vm.snapshotState();
        factory.setFees(42_500, 7500, 0, 0, 0, 0, 0, _pairs());
        uint256 balance = _lpBalance(attacker);
        vm.prank(attacker);
        pair.burn(balance, attacker);
        assertLt(token0.balanceOf(attacker), spent0, "the attacker ends with less token0 than it brought");
        assertLt(token1.balanceOf(attacker), spent1, "the attacker ends with less token1 than it brought");
        vm.revertToStateAndDelete(snapshot);
    }

    function test_mint_aDonationToThePairMovesNoBasisNoMintedLpAndNoBurnPayout() public {
        _deployPair(18, 18, 1000e18, 1000e18);
        _seasonTheToken0Index(RAY + RAY / 7 + 3);
        _roundTrips(3);
        (uint256 basis0, uint256 basis1) = views.previewMintBasis();
        (uint256 reserve0, uint256 reserve1) = views.getReserves();
        assertTrue(basis0 * reserve1 != basis1 * reserve0, "the mint basis departs from the reserves");
        (uint256 deposit0, uint256 deposit1) = (basis0 / 10, basis0 / 10 * basis1 / basis0);
        uint256 lpToBurn = _lpBalance(lp) / 10;
        LpQuote memory before = _quoteLp(deposit0, deposit1, lpToBurn);
        uint256 skimmable0 = _skimmable(true);
        uint256 skimmable1 = _skimmable(false);

        _donate();

        LpQuote memory donated = _quoteLp(deposit0, deposit1, lpToBurn);
        assertEq(donated.basis0, before.basis0, "token0 mint basis");
        assertEq(donated.basis1, before.basis1, "token1 mint basis");
        assertEq(donated.previewBasis0, before.previewBasis0, "token0 previewed mint basis");
        assertEq(donated.previewBasis1, before.previewBasis1, "token1 previewed mint basis");
        assertEq(donated.reserve0, before.reserve0, "token0 reserve");
        assertEq(donated.reserve1, before.reserve1, "token1 reserve");
        assertGt(before.minted, 0, "the fixed deposit mints");
        assertEq(donated.minted, before.minted, "the LP a fixed deposit mints");
        assertGt(before.paid0 + before.paid1, 0, "the fixed burn pays");
        assertEq(donated.paid0, before.paid0, "token0 burn payout");
        assertEq(donated.paid1, before.paid1, "token1 burn payout");
        assertEq(_skimmable(true), skimmable0 + DONATION0, "the token0 donation is skimmable whole");
        assertEq(_skimmable(false), skimmable1 + DONATION1, "the token1 donation is skimmable whole");
        _assertNotShort();
    }

    function test_mint_lockOnlySupplyInflationNeverPaysTheAttacker() public {
        _deployPair(18, 18, 1000e18, 1000e18);
        _burnAll(lp);
        assertEq(_supply(), _lock(), "only the lock remains");
        Attack memory a;
        (a.lockValue0, a.lockValue1) = _lockValue();
        (uint256 entry0, uint256 entry1) = _entryAmounts();
        _mintAs(trader, entry0, entry1);
        _pumpValuePerLpByBurnFee(trader);
        _victimMintsJustUnderTwoLp(a);
        _assertVictimKeepsItsDepositToOneLp(a);
        _assertAttackerEndsShort(trader, given[trader][0], given[trader][1]);
        _assertNotShort();
    }

    function test_mint_firstDepositorInflationNeverPaysTheAttacker() public {
        _deployPair(18, 18, 1e17, 1e17);
        vm.startPrank(lp);
        token0.approve(address(pair), type(uint256).max);
        token1.approve(address(pair), type(uint256).max);
        vm.stopPrank();
        Attack memory a;
        (a.lockValue0, a.lockValue1) = _lockValue();
        _pumpValuePerLpByBurnFee(lp);
        _victimMintsJustUnderTwoLp(a);
        _assertVictimKeepsItsDepositToOneLp(a);
        _assertAttackerEndsShort(lp, given[lp][0] + 1e17, given[lp][1] + 1e17);
        _assertNotShort();
    }

    function test_supplyToken_aDonationMovesNoPriceOnEitherSatelliteEmptyOrNot() public {
        _deployPair(18, 18, 1000e18, 1000e18);
        _setInterest(true, 5000);
        _setInterest(false, 5000);
        _lend(true, 2000);
        (bool opened0,) = _openLoan(true, 100, 1000);
        (bool opened1,) = _openLoan(false, 100, 1000);
        assertTrue(opened0 && opened1, "a loan accrues on each side");
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        (address supply0, address supply1) = views.getSupplyTokens();
        assertGt(IUniPoolSupplyToken(supply0).totalSupply(), 0, "the token0 satellite holds a position");
        assertEq(IUniPoolSupplyToken(supply1).totalSupply(), 0, "the token1 satellite is empty");
        assertGt(IUniPoolSupplyToken(supply0).pricePerShare(), 1e18, "the token0 index has grown");
        assertGt(IUniPoolSupplyToken(supply1).pricePerShare(), 1e18, "the token1 index has grown");

        uint256 snapshot = vm.snapshotState();
        vm.warp(vm.getBlockTimestamp() + 30 days);
        SatelliteQuote memory later0 = _quoteSatellite(supply0);
        SatelliteQuote memory later1 = _quoteSatellite(supply1);
        vm.revertToStateAndDelete(snapshot);

        SatelliteQuote memory before0 = _quoteSatellite(supply0);
        SatelliteQuote memory before1 = _quoteSatellite(supply1);
        _donate();
        _assertSameSatelliteQuote(_quoteSatellite(supply0), before0);
        _assertSameSatelliteQuote(_quoteSatellite(supply1), before1);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        _assertSameSatelliteQuote(_quoteSatellite(supply0), later0);
        _assertSameSatelliteQuote(_quoteSatellite(supply1), later1);
        _assertNotShort();
    }
}
