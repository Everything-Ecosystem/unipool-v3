// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC4626 } from "@openzeppelin-contracts-5/interfaces/IERC4626.sol";
import { IERC20Errors } from "@openzeppelin-contracts-5/interfaces/draft-IERC6093.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Vm } from "forge-std/Vm.sol";

import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { BorrowParams, InterestParams, LoanParams, PairToken } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolSupplyToken } from "../../src/interfaces/IUniPoolSupplyToken.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { LiveLoans } from "../utils/LoanLists.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;
using LoanBook for UniPoolPairFillHarness;

contract UniPoolSupplyTokenERC4626Test is UniPoolPairFillFixture {
    struct Outcome {
        uint128 raw;
        uint128 shares;
        uint256 payerBalance;
        uint256 receiverBalance;
        bytes32 pairLogs;
        bytes32 underlyingTransfers;
        bytes32 tokenLogs;
    }

    uint256 internal constant ASSETS = 10_000e18;

    address internal alice = address(0xA71CE);
    address internal bob = address(0xB0BB);
    address internal spender = address(0x5E4D);

    UniPoolSupplyToken internal supply0;
    UniPoolSupplyToken internal supply1;

    function setUp() public override {
        super.setUp();
        (address s0, address s1) = IUniPoolPair(address(pair)).getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        supply1 = UniPoolSupplyToken(s1);
        token0.mint(alice, 10_000_000e18);
        vm.prank(alice);
        token0.approve(address(supply0), type(uint256).max);
    }

    function test_asset_isTheFrontedSidesUnderlying() public view {
        assertEq(supply0.asset(), address(token0), "token0 side");
        assertEq(supply1.asset(), address(token1), "token1 side");
    }

    function test_deposit_mintsThePreviewedSharesToTheReceiver() public {
        _accrueUnsettled();
        uint256 preview = supply0.previewDeposit(ASSETS);
        uint256 before = token0.balanceOf(alice);

        vm.expectEmit(address(supply0));
        emit IERC4626.Deposit(alice, bob, ASSETS, preview);
        vm.prank(alice);
        uint256 shares = supply0.deposit(ASSETS, bob);

        assertEq(shares, preview, "minted the preview");
        assertEq(supply0.balanceOf(bob), preview, "credited to the receiver");
        assertEq(supply0.balanceOf(alice), 0, "never to the caller");
        assertEq(before - token0.balanceOf(alice), ASSETS, "pulled in full from the caller");
        _assertTokenHoldsNothing();
    }

    function test_mint_chargesThePreviewedPriceForExactlyTheShares() public {
        _accrueUnsettled();
        uint256 shares = 3333e18 + 7;
        uint256 preview = supply0.previewMint(shares);
        uint256 before = token0.balanceOf(alice);

        vm.expectEmit(address(supply0));
        emit IERC4626.Deposit(alice, bob, preview, shares);
        vm.prank(alice);
        uint256 assets = supply0.mint(shares, bob);

        assertEq(assets, preview, "charged the preview");
        assertEq(supply0.balanceOf(bob), shares, "exactly the shares");
        assertEq(before - token0.balanceOf(alice), preview, "pulled the price from the caller");
        _assertTokenHoldsNothing();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_paysExactlyTheAssetsAndBurnsThePreviewedShares() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 assets = ASSETS / 3;
        uint256 preview = supply0.previewWithdraw(assets);
        uint256 before = token0.balanceOf(bob);

        vm.expectEmit(address(supply0));
        emit IERC4626.Withdraw(alice, bob, alice, assets, preview);
        vm.prank(alice);
        uint256 burned = supply0.withdraw(assets, bob, alice);

        assertEq(burned, preview, "burned the preview");
        assertEq(token0.balanceOf(bob) - before, assets, "paid exactly the assets to the receiver");
        assertEq(supply0.balanceOf(alice), held - preview, "from the owner's position");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_paysThePreviewedAssetsForExactlyTheShares() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 shares = held / 3;
        uint256 preview = supply0.previewRedeem(shares);
        uint256 before = token0.balanceOf(bob);

        vm.expectEmit(address(supply0));
        emit IERC4626.Withdraw(alice, bob, alice, preview, shares);
        vm.prank(alice);
        uint256 assets = supply0.redeem(shares, bob, alice);

        assertEq(assets, preview, "paid the preview");
        assertGt(assets, shares, "the shares grew");
        assertEq(token0.balanceOf(bob) - before, preview, "to the receiver");
        assertEq(supply0.balanceOf(alice), held - shares, "exactly the shares");
    }

    function test_redeem_emitsTheOwnersBurnTransferThenWithdraw() public {
        uint256 held = _deposit(alice, ASSETS);
        uint256 assets = supply0.previewRedeem(held);
        vm.prank(alice);
        supply0.approve(spender, held);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(alice, address(0), held);
        vm.expectEmit(address(supply0));
        emit IERC4626.Withdraw(spender, bob, alice, assets, held);
        vm.prank(spender);
        supply0.redeem(held, bob, alice);

        assertEq(supply0.balanceOf(alice), 0, "the position is gone");
        assertEq(supply0.totalSupply(), 0, "and the supply with it");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_bySpender_chargesTheAllowanceTheBurnedShares() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        vm.prank(alice);
        supply0.approve(spender, held);
        uint256 preview = supply0.previewWithdraw(ASSETS / 2);

        vm.prank(spender);
        uint256 burned = supply0.withdraw(ASSETS / 2, bob, alice);

        assertEq(burned, preview, "burned the preview");
        assertEq(supply0.allowance(alice, spender), held - burned, "charged exactly the burn");
        assertEq(token0.balanceOf(bob), ASSETS / 2, "paid the receiver");
    }

    function test_redeem_bySpender_chargesTheAllowanceTheShares() public {
        uint256 held = _deposit(alice, ASSETS);
        vm.prank(alice);
        supply0.approve(spender, held);

        vm.prank(spender);
        supply0.redeem(held / 4, bob, alice);

        assertEq(supply0.allowance(alice, spender), held - held / 4, "charged exactly the shares");
        assertEq(supply0.balanceOf(alice), held - held / 4, "from the owner");
    }

    function test_withdraw_bySpenderWithoutAllowance_reverts() public {
        _deposit(alice, ASSETS);
        uint256 shares = supply0.previewWithdraw(1e18);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, spender, 0, shares));
        vm.prank(spender);
        supply0.withdraw(1e18, spender, alice);
    }

    function test_redeem_bySpenderWithoutAllowance_reverts() public {
        _deposit(alice, ASSETS);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, spender, 0, 1e18));
        vm.prank(spender);
        supply0.redeem(1e18, spender, alice);
    }

    function test_erc4626Doors_toTheZeroReceiver_revert() public {
        _deposit(alice, ASSETS);
        vm.startPrank(alice);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenZeroAddress.selector);
        supply0.deposit(1e18, address(0));
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenZeroAddress.selector);
        supply0.mint(1e18, address(0));
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenZeroAddress.selector);
        supply0.withdraw(1e18, address(0), alice);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenZeroAddress.selector);
        supply0.redeem(1e18, address(0), alice);
        vm.stopPrank();
    }

    function test_totalAssets_isTheSupplyValuedAtTheProjectedIndex() public {
        _deposit(alice, ASSETS);
        _accrueUnsettled();
        (,, uint256 value) = IUniPoolPair(address(pair)).getSupplyPosition(alice, true);
        assertEq(supply0.totalAssets(), value, "the sole position's projected value");
        assertEq(supply0.totalAssets(), supply0.convertToAssets(supply0.totalSupply()), "the converted supply");
        assertGt(supply0.totalAssets(), ASSETS, "grown by the unsettled interest");
    }

    function test_convertToAssets_ofOneWholeToken_isThePricePerShare() public {
        _accrueUnsettled();
        assertEq(supply0.convertToAssets(10 ** supply0.decimals()), supply0.pricePerShare());
        assertGt(supply0.pricePerShare(), 10 ** supply0.decimals(), "the index grew");
    }

    function test_maxDeposit_isTheLendBudgetHeadroom_andDepositingItFillsTheBudget() public {
        uint256 max = supply0.maxDeposit(alice);
        assertGt(max, 0, "headroom to fill");
        assertEq(max, IUniPoolPair(address(pair)).getMaxLendAssets(true), "the pair's quote");

        vm.prank(alice);
        supply0.deposit(max, alice);

        assertEq(supply0.maxDeposit(alice), 0, "the budget is full");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector);
        vm.prank(alice);
        supply0.deposit(1e18, alice);
    }

    function test_maxMint_sharesAreAdmittedByTheBudget() public {
        _accrueUnsettled();
        uint256 max = supply0.maxMint(alice);
        assertGt(max, 0, "headroom to fill");

        vm.prank(alice);
        supply0.mint(max, alice);

        assertEq(supply0.balanceOf(alice), max, "minted the quote");
        assertLe(supply0.maxDeposit(alice), supply0.previewMint(1), "at most one share of headroom left");
    }

    function test_maxDeposit_everyQuoteIsAdmittedDownToZero() public {
        _accrueUnsettled();
        uint256 shares = supply0.convertToShares(supply0.maxDeposit(alice) - 1);
        vm.prank(alice);
        supply0.mint(shares, alice);

        for (uint256 i; i < 4 && supply0.maxDeposit(alice) > 0; ++i) {
            uint256 max = supply0.maxDeposit(alice);
            vm.prank(alice);
            assertGt(supply0.deposit(max, alice), 0, "the quote mints");
        }

        assertEq(supply0.maxDeposit(alice), 0, "no sub-share headroom is quoted");
        assertEq(IUniPoolPair(address(pair)).getMaxLendAssets(true), 0, "the pair's quote");
        assertEq(supply0.maxMint(alice), 0, "mint");
    }

    function test_maxViews_readZeroOnlyUnderTheirOwnDoorsPauseBit() public {
        _deposit(alice, ASSETS);
        uint64[4] memory flags = [
            Constants.PAUSE_LEND_ASSETS,
            Constants.PAUSE_LEND_SHARES,
            Constants.PAUSE_UNLEND_ASSETS,
            Constants.PAUSE_UNLEND_SHARES
        ];
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = IUniPoolPair(address(pair));
        for (uint256 i; i < flags.length; ++i) {
            uint256 snap = vm.snapshotState();
            factory.pause(flags[i], pairs);
            uint256[4] memory quotes = [
                supply0.maxDeposit(alice), supply0.maxMint(alice), supply0.maxWithdraw(alice), supply0.maxRedeem(alice)
            ];
            for (uint256 j; j < quotes.length; ++j) {
                if (i == j) assertEq(quotes[j], 0, "its own door's bit zeroes it");
                else assertGt(quotes[j], 0, "another door's bit leaves it");
            }
            vm.revertToState(snap);
        }
    }

    function test_maxDeposit_isZeroWhileTheSidesLendFactorIsZero() public {
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setLendFactor(0, tokens);

        assertEq(supply0.maxDeposit(alice), 0, "deposit");
        assertEq(supply0.maxMint(alice), 0, "mint");
        assertGt(supply1.maxDeposit(alice), 0, "the other side keeps its budget");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_maxWithdrawAndMaxRedeem_areThePairsExitQuotes() public {
        _deposit(alice, ASSETS);
        _accrueUnsettled();
        assertEq(supply0.maxWithdraw(alice), IUniPoolPair(address(pair)).getMaxUnlendAssets(alice, true), "withdraw");
        assertEq(supply0.maxRedeem(alice), IUniPoolPair(address(pair)).getMaxUnlendShares(alice, true), "redeem");
        assertEq(supply0.maxRedeem(alice), supply0.balanceOf(alice), "an unconstrained position redeems whole");
        assertEq(supply0.maxRedeem(bob), 0, "no position, no exit");
    }

    function test_unlendSharesFrom_byANonSatellite_reverts() public {
        _deposit(alice, ASSETS);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        vm.prank(alice);
        pair.unlendSharesFrom(true, alice, 1e18, alice);
    }

    function test_unlendAssetsFrom_byTheOtherSidesSatellite_reverts() public {
        _deposit(alice, ASSETS);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        vm.prank(address(supply1));
        pair.unlendAssetsFrom(true, alice, 1e18, alice);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_previewRedeem_matchesTheDoorWhenItsPreambleLiquidates() public {
        _deposit(alice, 200_000e18);
        PairToken[] memory tokens = new PairToken[](1);
        tokens[0] = PairToken({ pair: IUniPoolPair(address(pair)), isToken0: true });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 150_000,
                optimalPointBps: 9000,
                interestRateBaseBps: 100_000,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            tokens
        );
        _borrowToken0(100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        (uint256 loansBefore,) = LiveLoans.count(IUniPoolPair(address(pair)));
        uint256 shares = supply0.maxRedeem(alice) / 2;
        uint256 preview = supply0.previewRedeem(shares);

        vm.prank(alice);
        uint256 paid = supply0.redeem(shares, alice, alice);

        (uint256 loansAfter,) = LiveLoans.count(IUniPoolPair(address(pair)));
        assertLt(loansAfter, loansBefore, "the redeem's preamble liquidated");
        assertEq(paid, preview, "and the preview still priced it");
    }

    function test_deposit_matchesLendAssetsAwayFromGenesis() public {
        _approvePair(alice);
        _accrueUnsettled();
        assertGt(pair.ledger0().supplyIndex, RAY, "away from genesis");
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint128 viaPair,) = pair.lendAssets(true, uint128(ASSETS), bob);
        Outcome memory direct = _outcome(bob, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        uint256 viaToken = supply0.deposit(ASSETS, bob);
        Outcome memory face = _outcome(bob, alice, bob);

        assertEq(viaToken, viaPair, "the shares minted");
        _assertSameOutcome(direct, face);
        assertEq(face.tokenLogs, direct.tokenLogs, "the token's Transfer and Deposit");
        _assertTokenHoldsNothing();
    }

    function test_mint_matchesLendSharesAwayFromGenesis() public {
        _approvePair(alice);
        _accrueUnsettled();
        assertGt(pair.ledger0().supplyIndex, RAY, "away from genesis");
        uint256 shares = 3333e18 + 7;
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint128 viaPair,) = pair.lendShares(true, uint128(shares), bob);
        Outcome memory direct = _outcome(bob, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        uint256 viaToken = supply0.mint(shares, bob);
        Outcome memory face = _outcome(bob, alice, bob);

        assertEq(viaToken, viaPair, "the assets charged");
        _assertSameOutcome(direct, face);
        assertEq(face.tokenLogs, direct.tokenLogs, "the token's Transfer and Deposit");
        _assertTokenHoldsNothing();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_byOwner_matchesUnlendSharesEventForEvent() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        pair.unlendShares(true, uint128(held / 3), bob);
        Outcome memory direct = _outcome(alice, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        supply0.redeem(held / 3, bob, alice);
        Outcome memory face = _outcome(alice, alice, bob);

        _assertSameOutcome(direct, face);
        assertEq(face.tokenLogs, direct.tokenLogs, "the token's Transfer and Withdraw");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_byOwner_matchesUnlendAssetsEventForEvent() public {
        _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        pair.unlendAssets(true, uint128(ASSETS / 3), bob);
        Outcome memory direct = _outcome(alice, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(alice);
        supply0.withdraw(ASSETS / 3, bob, alice);
        Outcome memory face = _outcome(alice, alice, bob);

        _assertSameOutcome(direct, face);
        assertEq(face.tokenLogs, direct.tokenLogs, "the token's Transfer and Withdraw");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_withdraw_bySpender_matchesTheOwnersUnlendAssetsAwayFromGenesis() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        assertGt(pair.ledger0().supplyIndex, RAY, "away from genesis");
        vm.prank(alice);
        supply0.approve(spender, held);
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint128 viaPair,) = pair.unlendAssets(true, uint128(ASSETS / 3), bob);
        Outcome memory direct = _outcome(alice, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(spender);
        uint256 viaToken = supply0.withdraw(ASSETS / 3, bob, alice);

        assertEq(viaToken, viaPair, "the shares burned");
        _assertSameOutcome(direct, _outcome(alice, alice, bob));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_redeem_bySpender_matchesTheOwnersUnlendSharesAwayFromGenesis() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        assertGt(pair.ledger0().supplyIndex, RAY, "away from genesis");
        vm.prank(alice);
        supply0.approve(spender, held);
        uint256 snap = vm.snapshotState();

        vm.recordLogs();
        vm.prank(alice);
        (uint256 viaPair,) = pair.unlendShares(true, uint128(held / 3), bob);
        Outcome memory direct = _outcome(alice, alice, bob);
        vm.revertToState(snap);

        vm.recordLogs();
        vm.prank(spender);
        uint256 viaToken = supply0.redeem(held / 3, bob, alice);

        assertEq(viaToken, viaPair, "the assets paid");
        _assertSameOutcome(direct, _outcome(alice, alice, bob));
    }

    function test_redeem_ownerAsActorDoesNotLeakIntoALaterDirectExit() public {
        uint256 aliceHeld = _deposit(alice, ASSETS);
        token0.mint(bob, ASSETS);
        vm.prank(bob);
        token0.approve(address(supply0), type(uint256).max);
        uint256 bobHeld = _deposit(bob, ASSETS);
        vm.prank(alice);
        supply0.approve(spender, aliceHeld);

        vm.prank(spender);
        supply0.redeem(aliceHeld / 2, spender, alice);
        vm.prank(bob);
        pair.unlendShares(true, uint128(bobHeld), bob);

        assertEq(supply0.balanceOf(alice), aliceHeld - aliceHeld / 2, "the owner lost only what was redeemed");
        assertEq(supply0.balanceOf(bob), 0, "the later direct exit drew its own caller");
    }

    function test_lendAssets_direct_emitsTheTokensDeposit() public {
        _approvePair(alice);
        _accrueUnsettled();
        uint256 shares = supply0.previewDeposit(ASSETS);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(address(0), bob, shares);
        vm.expectEmit(address(supply0));
        emit IERC4626.Deposit(alice, bob, ASSETS, shares);
        vm.prank(alice);
        pair.lendAssets(true, uint128(ASSETS), bob);
    }

    function test_lendShares_direct_emitsTheTokensDeposit() public {
        _approvePair(alice);
        _accrueUnsettled();
        uint256 shares = 3333e18 + 7;
        uint256 assets = supply0.previewMint(shares);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(address(0), alice, shares);
        vm.expectEmit(address(supply0));
        emit IERC4626.Deposit(alice, alice, assets, shares);
        vm.prank(alice);
        pair.lendShares(true, uint128(shares), address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendShares_direct_emitsTheTokensWithdraw() public {
        uint256 held = _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 shares = held / 3;
        uint256 assets = supply0.previewRedeem(shares);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(alice, address(0), shares);
        vm.expectEmit(address(supply0));
        emit IERC4626.Withdraw(alice, bob, alice, assets, shares);
        vm.prank(alice);
        pair.unlendShares(true, uint128(shares), bob);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_unlendAssets_direct_emitsTheTokensWithdraw() public {
        _deposit(alice, ASSETS);
        _accrueUnsettled();
        uint256 assets = ASSETS / 3;
        uint256 shares = supply0.previewWithdraw(assets);

        vm.expectEmit(address(supply0));
        emit IERC20.Transfer(alice, address(0), shares);
        vm.expectEmit(address(supply0));
        emit IERC4626.Withdraw(alice, alice, alice, assets, shares);
        vm.prank(alice);
        pair.unlendAssets(true, uint128(assets), address(0));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_everyDoor_emitsExactlyOneErc4626EventPerCall() public {
        _approvePair(alice);
        _accrueUnsettled();
        vm.recordLogs();
        vm.startPrank(alice);
        supply0.deposit(ASSETS, alice);
        supply0.mint(1000e18, alice);
        pair.lendAssets(true, uint128(ASSETS), alice);
        pair.lendShares(true, 1000e18, alice);
        supply0.withdraw(ASSETS / 4, alice, alice);
        supply0.redeem(1000e18, alice, alice);
        pair.unlendAssets(true, uint128(ASSETS / 4), alice);
        pair.unlendShares(true, 1000e18, alice);
        vm.stopPrank();

        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 deposits;
        uint256 withdrawals;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(supply0)) continue;
            if (logs[i].topics[0] == IERC4626.Deposit.selector) ++deposits;
            if (logs[i].topics[0] == IERC4626.Withdraw.selector) ++withdrawals;
        }
        assertEq(deposits, 4, "two token entries, two direct entries");
        assertEq(withdrawals, 4, "two token exits, two direct exits");
    }

    function test_pullAssets_byANonPair_reverts() public {
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        vm.prank(alice);
        supply0.pullAssets(1e18);
    }

    function test_pullAssets_byThePairOutsideAnEntry_reverts() public {
        uint256 before = token0.balanceOf(alice);
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        vm.prank(address(pair));
        supply0.pullAssets(1e18);
        assertEq(token0.balanceOf(alice), before, "an approval of the token draws nothing");
    }

    function test_lendAssets_bySatelliteOutsideItsOwnEntry_reverts() public {
        vm.expectRevert(IUniPoolSupplyToken.UniPoolSupplyTokenUnauthorized.selector);
        vm.prank(address(supply0));
        pair.lendAssets(true, 1e18, bob);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function testFuzz_previews_matchTheDoorsWhileInterestIsUnsettled(uint256 amount, uint256 elapsed) public {
        _deposit(alice, 200_000e18);
        _borrowToken0(100_000e18);
        vm.warp(vm.getBlockTimestamp() + bound(elapsed, 0, 90 days));

        uint256 maxIn = supply0.maxDeposit(alice);
        if (maxIn >= 1e6) {
            uint256 assets = bound(amount, 1e6, maxIn);
            uint256 snap = vm.snapshotState();
            uint256 preview = supply0.previewDeposit(assets);
            vm.prank(alice);
            assertEq(supply0.deposit(assets, alice), preview, "deposit");
            vm.revertToState(snap);

            uint256 shares = supply0.convertToShares(assets);
            preview = supply0.previewMint(shares);
            vm.prank(alice);
            assertEq(supply0.mint(shares, alice), preview, "mint");
            vm.revertToState(snap);
        }

        uint256 maxOut = supply0.maxWithdraw(alice);
        if (maxOut >= 1e6) {
            uint256 assets = bound(amount, 1e6, maxOut);
            uint256 snap = vm.snapshotState();
            uint256 preview = supply0.previewWithdraw(assets);
            vm.prank(alice);
            assertEq(supply0.withdraw(assets, alice, alice), preview, "withdraw");
            vm.revertToState(snap);
        }

        uint256 maxShares = supply0.maxRedeem(alice);
        if (maxShares >= 1e6) {
            uint256 shares = bound(amount, 1e6, maxShares);
            uint256 preview = supply0.previewRedeem(shares);
            vm.prank(alice);
            assertEq(supply0.redeem(shares, alice, alice), preview, "redeem");
        }
    }

    function _deposit(address who, uint256 assets) internal returns (uint256 shares_) {
        vm.prank(who);
        shares_ = supply0.deposit(assets, who);
    }

    function _accrueUnsettled() internal {
        _borrowToken0(100_000e18);
        vm.warp(vm.getBlockTimestamp() + 30 days);
        pair.updateState();
        vm.warp(vm.getBlockTimestamp() + 7 days);
    }

    function _borrowToken0(uint128 amount) internal {
        pair.updateState();
        (uint256 r0, uint256 r1) = IUniPoolPair(address(pair)).getReserves();
        uint256 m0 = IUniPoolPair(address(pair)).getInterestMultiplier0();
        uint256 yieldAcc = IUniPoolPair(address(pair)).previewYieldAccumulator(true);
        int24 currentTick = IUniPoolPair(address(pair)).calcTickAtPrice((r1 * WAD) / r0, m0, yieldAcc, true);
        int24 liqTick = currentTick + IUniPoolPair(address(pair)).getTickBuffer() + 4;
        token1.mint(borrower, 5_000_000e18);
        vm.startPrank(borrower);
        token1.approve(address(pair), type(uint256).max);
        pair.borrowTracked(
            BorrowParams({
                isToken0: true,
                loanParams: LoanParams({
                    amountOut: amount, liquidationTick: liqTick, maxCollateralIn: type(uint128).max
                }),
                owner: borrower,
                to: borrower,
                callbackData: ""
            })
        );
        vm.stopPrank();
    }

    function _approvePair(address who) internal {
        vm.prank(who);
        token0.approve(address(pair), type(uint256).max);
    }

    function _outcome(address account, address payer, address receiver) internal returns (Outcome memory o_) {
        (o_.raw, o_.shares,) = IUniPoolPair(address(pair)).getSupplyPosition(account, true);
        o_.payerBalance = token0.balanceOf(payer);
        o_.receiverBalance = token0.balanceOf(receiver);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            bytes32 entry = keccak256(abi.encode(logs[i].topics, logs[i].data));
            if (logs[i].emitter == address(pair)) {
                o_.pairLogs = keccak256(abi.encode(o_.pairLogs, entry));
            } else if (logs[i].emitter == address(token0) && logs[i].topics[0] == IERC20.Transfer.selector) {
                o_.underlyingTransfers = keccak256(abi.encode(o_.underlyingTransfers, entry));
            } else if (logs[i].emitter == address(supply0)) {
                o_.tokenLogs = keccak256(abi.encode(o_.tokenLogs, entry));
            }
        }
    }

    function _assertSameOutcome(Outcome memory direct, Outcome memory face) internal pure {
        assertEq(face.raw, direct.raw, "the position's principal");
        assertEq(face.shares, direct.shares, "the position's shares");
        assertEq(face.payerBalance, direct.payerBalance, "the payer's underlying");
        assertEq(face.receiverBalance, direct.receiverBalance, "the receiver's underlying");
        assertEq(face.pairLogs, direct.pairLogs, "the pair's events");
        assertEq(face.underlyingTransfers, direct.underlyingTransfers, "the underlying's transfers");
        assertTrue(direct.pairLogs != bytes32(0) && direct.underlyingTransfers != bytes32(0), "something was recorded");
    }

    function _assertTokenHoldsNothing() internal view {
        assertEq(token0.balanceOf(address(supply0)), 0, "the token keeps no underlying");
        assertEq(token0.allowance(address(supply0), address(pair)), 0, "and grants the pair no allowance");
    }
}

contract UniPoolSupplyTokenERC4626ExitTest is UniPoolPairSupplyExitDriver {
    UniPoolSupplyToken internal supply0;

    function setUp() public override {
        super.setUp();
        (address s0,) = _v().getSupplyTokens();
        supply0 = UniPoolSupplyToken(s0);
        _seasonAndLend(400_000e18);
        _ladderBorrowT0(borrower, 9900);
        vm.warp(vm.getBlockTimestamp() + 120 days);
        pair.updateState();
    }

    function test_redeem_admitsMaxRedeemBelowTheBalanceAndRefusesOneMore() public {
        uint256 max = supply0.maxRedeem(lender);
        assertGt(max, 0, "some exit is open");
        assertLt(max, supply0.balanceOf(lender), "the borrowed-out liquidity caps it under the balance");

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.redeem(max, lender, lender);
        vm.revertToState(snap);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        supply0.redeem(max + 1, lender, lender);
    }

    function test_withdraw_admitsMaxWithdrawBelowTheValueAndRefusesOneMore() public {
        uint256 max = supply0.maxWithdraw(lender);
        assertGt(max, 0, "some exit is open");
        assertLt(max, supply0.previewRedeem(supply0.balanceOf(lender)), "the borrowed-out liquidity caps it");

        uint256 snap = vm.snapshotState();
        vm.prank(lender);
        supply0.withdraw(max, lender, lender);
        vm.revertToState(snap);

        vm.prank(lender);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLentCapacityExceeded.selector);
        supply0.withdraw(max + 1, lender, lender);
    }
}
