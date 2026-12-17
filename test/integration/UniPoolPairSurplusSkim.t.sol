// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";
import { Vm } from "forge-std/Vm.sol";

import { LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolMintCallback } from "../../src/interfaces/IUniPoolMintCallback.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { OwnedLoans } from "../utils/LoanLists.sol";
import { UniPoolPairInterestRayPrecisionFixture } from "./UniPoolPairInterestRayPrecision.t.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

using LoanBook for IUniPoolPair;
using LoanBook for IUniPoolPairCore;

contract SurplusFlashSkimmer is IUniPoolFlashBorrower {
    IUniPoolFactory internal immutable FACTORY;
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolFactory factory, IUniPoolPair pair) {
        FACTORY = factory;
        PAIR = pair;
    }

    function run(address token, uint256 amount) external {
        PAIR.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        FACTORY.skimSurplus(PAIR, true, address(this), type(uint256).max);
        DecimalMockERC20(token).approve(msg.sender, amount + fee);
    }
}

contract SurplusMintReenterer is IUniPoolMintCallback {
    IUniPoolFactory internal immutable FACTORY;
    IUniPoolPair internal immutable PAIR;

    constructor(IUniPoolFactory factory, IUniPoolPair pair) {
        FACTORY = factory;
        PAIR = pair;
    }

    function run(uint128 amount0, uint128 amount1) external {
        PAIR.mint(amount0, amount1, address(this), "");
    }

    function uniPoolMintCallback(MintCallbackData calldata data) external {
        FACTORY.skimSurplus(PAIR, true, address(this), type(uint256).max);
        DecimalMockERC20(data.token0).transfer(msg.sender, data.amount0);
        DecimalMockERC20(data.token1).transfer(msg.sender, data.amount1);
    }

    function supportsInterface(bytes4 interfaceId) external pure returns (bool) {
        return interfaceId == type(IUniPoolMintCallback).interfaceId || interfaceId == type(IERC165).interfaceId;
    }
}

contract NotAPair {
    function skimSurplus(bool, address, uint256) external pure returns (uint256 skimmed_) {
        skimmed_ = 1;
    }
}

abstract contract UniPoolPairSurplusHelpers is UniPoolPairInterestRayPrecisionFixture {
    address internal constant RECIPIENT = address(0x5C1A);
    uint256 internal constant ITER = Constants.PREAMBLE_LIQUIDATION_ITER;

    address internal alice = address(0xA71CE);

    function _skim(bool isToken0, uint256 maxAmount) internal returns (uint256 skimmed_) {
        uint256 before = _recipient(isToken0);
        uint256 otherBefore = _recipient(!isToken0);
        skimmed_ = factory.skimSurplus(ipair, isToken0, RECIPIENT, maxAmount);
        assertEq(_recipient(isToken0) - before, skimmed_, "the recipient receives exactly the skimmed amount");
        assertEq(_recipient(!isToken0), otherBefore, "the other token does not move");
        _assertSurplusRead(isToken0);
        _assertNotShort();
    }

    function _surplus(bool isToken0) internal view returns (int256 ownerless_, uint256 skimmable_) {
        (ownerless_, skimmable_) = ipair.getRoundingSurplus(isToken0);
    }

    function _ownerless(bool isToken0) internal view returns (int256 ownerless_) {
        (ownerless_,) = _surplus(isToken0);
    }

    function _exitBase(bool isToken0) internal view returns (uint256 base_) {
        uint256 balance = _token(isToken0).balanceOf(address(pair));
        uint256 reserved = _reservedAvailability(isToken0);
        base_ = balance > reserved ? balance - reserved : 0;
    }

    function _credit(bool isToken0) internal view returns (uint256 credit_) {
        int256 front = ipair.getFrontedYield(isToken0);
        if (front < 0) credit_ = uint256(-front);
    }

    function _unownedCash(bool isToken0) internal view returns (uint256 cash_) {
        uint256 base = _exitBase(isToken0);
        uint256 credit = _credit(isToken0);
        cash_ = base > credit ? base - credit : 0;
    }

    function _assertSurplusRead(bool isToken0) internal view {
        (int256 ownerless, uint256 skimmable) = _surplus(isToken0);
        uint256 cash = _unownedCash(isToken0);
        uint256 expected = ownerless > 0 ? (uint256(ownerless) < cash ? uint256(ownerless) : cash) : 0;
        assertEq(skimmable, expected, "skimmable is min(ownerless, the escrow exit base - the prepaid credit)");
    }

    function _donate(bool isToken0, uint256 amount) internal {
        _token(isToken0).mint(address(pair), amount);
    }

    function _fee(bool isToken0) internal view returns (uint256 fee_) {
        (uint256 f0, uint256 f1) = ipair.getAccumulatedProtocolFees();
        fee_ = isToken0 ? f0 : f1;
    }

    function _recipient(bool isToken0) internal view returns (uint256 balance_) {
        balance_ = _token(isToken0).balanceOf(RECIPIENT);
    }

    function _borrowSpread(bool isToken0, uint256 want, int16 offset) internal returns (uint256 borrowed_) {
        for (uint256 j; j < 24 && borrowed_ < want; ++j) {
            int16 at = offset + int16(int256(j));
            (uint256 onTick, uint256 inRange) = ipair.getAvailableBorrow(_loanTick(isToken0, at), isToken0);
            uint256 room = (onTick < inRange ? onTick : inRange) / 2;
            if (room > want - borrowed_) room = want - borrowed_;
            if (room < uint256(_minOrder(isToken0)) * 4) continue;
            _borrowAt(isToken0, uint128(room - 3), at);
            borrowed_ += room - 3;
        }
        assertGt(borrowed_, 0, "setup: the side lent");
    }

    function _repayEveryLoan() internal {
        LoanId[] memory owned = OwnedLoans.ids(ipair, borrower);
        for (uint256 n = owned.length; n > 0; --n) {
            LoanId id = owned[n - 1];
            if (ipair.getIsLoanActive(id)) _repayLoan(ipair.getLoan(id).isToken0, id);
        }
        _assertNotShort();
    }

    function _skimEverything() internal returns (uint256 skimmed0_, uint256 skimmed1_) {
        skimmed0_ = _skim(true, type(uint256).max);
        skimmed1_ = _skim(false, type(uint256).max);
    }
}

abstract contract UniPoolPairSurplusFixture is UniPoolPairSurplusHelpers {
    function _pick() internal pure virtual returns (uint256 pick_) {
        pick_ = 5;
    }

    function setUp() public virtual override {
        super.setUp();
        _open(_config(_pick()));
    }

    function _seasonWorkedExample(uint16 cutBps) internal {
        _rates(true, cutBps, 2000, 0, 0);
        _lend(alice, true, 100_000e6);
        _borrowSpread(true, 500_000e6, 40);
        vm.warp(vm.getBlockTimestamp() + 365 days);
        ipair.stabilize();
    }

    function _crumbsWithAndWithoutDonation(uint256 donation) internal returns (int256 with_, int256 without_) {
        uint256 snap = vm.snapshotState();
        without_ = _ownerless(true);
        vm.revertToState(snap);
        _donate(true, donation);
        with_ = _ownerless(true);
    }

    function _exitEveryone() internal {
        _repayEveryLoan();
        (, uint128 shares,) = ipair.getSupplyPosition(alice, true);
        if (shares != 0) _unlendAll(alice, true);
        _assertNotShort();
        uint256 lpHeld = _lpBalance(lp);
        if (lpHeld != 0) _burn(lp, lpHeld);
        _assertNotShort();
        assertGe(_ownerless(true), -1, "the full wind-down leaves the side short of nothing it owes");
    }

    function _seedUnderwaterBacklog(uint256 n) internal {
        _rates(true, 0, 100_000, 0, 0);
        uint128 amount = _minOrder(true) * 3 + 7;
        for (uint256 i; i < n; ++i) {
            _borrowAt(true, amount, int16(int256(i + 1)));
        }
        vm.warp(vm.getBlockTimestamp() + 365 days);
    }

    function _pairState() internal view returns (bytes memory state_) {
        (uint256 r0, uint256 r1) = ipair.getReserves();
        (,, uint256 priceScale, uint256 d,,) = ipair.getCurveParams();
        (uint256 oracle, uint256 last,, uint256 xcpProfit, uint256 virtualPrice) = ipair.getOracleState();
        (uint256 band0, uint256 band1) = ipair.getPriceBand();
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        state_ = abi.encode(
            abi.encode(r0, r1, priceScale, d, oracle, last, xcpProfit, virtualPrice, band0, band1, basis0, basis1),
            abi.encode(_ledger(true), _ledger(false))
        );
    }
}

contract UniPoolPairSurplusSkimTest is UniPoolPairSurplusFixture {
    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_workedExampleBaseCase() public {
        _seasonWorkedExample(0);
        (int256 ownerless, int256 crumbs) = _crumbsWithAndWithoutDonation(3);
        assertEq(ownerless - crumbs, 3, "a donation is ownerless to the raw unit");
        assertLe(crumbs < 0 ? -crumbs : crumbs, 3, "the seasoned side's own rounding crumbs are a few raw units");
        _assertSurplusRead(true);

        _unlendAll(alice, true);
        int256 afterAlice = _ownerless(true);
        assertGe(afterAlice, ownerless, "a lender's floored exit never takes ownerless value");
        assertGt(ipair.getFrontedYield(true), 0, "the exit fronted its interest against the open loan");
        _assertSurplusRead(true);

        _repayEveryLoan();
        int256 afterRepay = _ownerless(true);
        assertGe(afterRepay, afterAlice, "a ceiled repay never takes ownerless value");
        assertLt(ipair.getFrontedYield(true), 0, "the repay cleared the front and left a credit");
        (, uint256 skimmable) = _surplus(true);
        assertLe(skimmable, uint256(afterRepay), "the skim never takes past the ownerless surplus");
        assertEq(
            skimmable,
            _unownedCash(true) < uint256(afterRepay) ? _unownedCash(true) : uint256(afterRepay),
            "the skim takes the ownerless surplus up to the base less the prepaid credit"
        );
        assertApproxEqAbs(skimmable, uint256(afterRepay), 8, "the credit holds back no more than its rounding");

        uint256 skimmed = _skim(true, type(uint256).max);
        assertEq(skimmed, skimmable, "the skim takes what the view quoted");
        assertEq(_ownerless(true), afterRepay - int256(skimmed), "the surplus drops by exactly the skimmed amount");
        assertEq(_skim(true, type(uint256).max), 0, "a second skim finds nothing");

        _exitEveryone();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_workedExampleWithInterestCut() public {
        _seasonWorkedExample(1000);
        assertGt(_fee(true), 0, "the cut is booked into the fee pot");
        (int256 ownerless, int256 crumbs) = _crumbsWithAndWithoutDonation(3);
        assertEq(ownerless - crumbs, 3, "a donation is ownerless to the raw unit");
        assertLe(crumbs < 0 ? -crumbs : crumbs, 3, "the fee pot, realized or not, is never ownerless");

        int256 loans = int256(OwnedLoans.ids(ipair, borrower).length);
        _repayEveryLoan();
        assertLe(_ownerless(true), ownerless + loans + 1, "the realized cut is the protocol's, not surplus");
        _donate(true, 1000);
        uint256 feeBefore = _fee(true);
        uint256 realizedBefore = ipair.getRealizedFeeReserve(true);
        assertGt(_skim(true, type(uint256).max), 0, "the crumbs are skimmed");
        assertEq(_fee(true), feeBefore, "the skim never takes from the fee pot");
        assertEq(ipair.getRealizedFeeReserve(true), realizedBefore, "nor from its realized slice");
        _exitEveryone();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_thenFullLpExitConsumesTheCredit() public {
        _seasonWorkedExample(0);
        _donate(true, 1_000_003);
        _repayEveryLoan();
        uint256 skimmed = _skim(true, type(uint256).max);
        assertGe(skimmed, 1_000_000, "the donation is skimmed");
        int128 credit = ipair.getFrontedYield(true);
        assertLt(credit, 0, "the repaid interest sits as LP-owned credit");
        _unlendAll(alice, true);
        uint256 lpHeld = _lpBalance(lp);
        _burn(lp, lpHeld);
        _assertNotShort();
        assertGe(ipair.getFrontedYield(true), credit, "the burn's interest leg consumed the credit");
        assertLe(ipair.getFrontedYield(true), 0, "and booked no front past it");
        assertGe(_ownerless(true), -1, "nothing it owes is left unpaid");
    }

    function test_skimSurplus_changesNoLedgerAndNoCurveState() public {
        _seasonWorkedExample(1000);
        _donate(true, 5_000_001);
        _donate(false, 7_000_003);
        _repayEveryLoan();
        ipair.stabilize();
        bytes memory before = _pairState();
        (uint256 skimmed0, uint256 skimmed1) = _skimEverything();
        assertGt(skimmed0, 0, "setup: token0 skimmed");
        assertGt(skimmed1, 0, "setup: token1 skimmed");
        assertEq(_pairState(), before, "reserves, D, scale, oracle, band, mint basis and both ledgers unchanged");
    }

    function test_skimSurplus_bothTokensInTwoCalls() public {
        ipair.stabilize();
        _donate(true, 123_457);
        _donate(false, 9_876_543);
        (int256 ownerless0, uint256 skimmable0) = _surplus(true);
        (int256 ownerless1, uint256 skimmable1) = _surplus(false);
        assertGe(skimmable0, 123_457, "setup: the token0 donation is skimmable");
        assertGe(skimmable1, 9_876_543, "setup: the token1 donation is skimmable");
        assertEq(_skim(true, type(uint256).max), skimmable0, "the first call takes the token0 side only");
        assertEq(_ownerless(false), ownerless1, "the token1 surplus is untouched by the token0 skim");
        assertEq(_skim(false, type(uint256).max), skimmable1, "the second call takes the token1 side");
        assertEq(_ownerless(true), ownerless0 - int256(skimmable0), "token0 dropped by exactly its skim");
        assertEq(_ownerless(false), ownerless1 - int256(skimmable1), "token1 dropped by exactly its skim");
        assertEq(_recipient(true), skimmable0, "the recipient holds the token0 surplus");
        assertEq(_recipient(false), skimmable1, "and the token1 surplus");
        _burn(lp, _lpBalance(lp));
        _assertNotShort();
    }

    function test_skimSurplus_respectsMaxAmount() public {
        _seasonWorkedExample(0);
        _donate(true, 10_000);
        _repayEveryLoan();
        (int256 ownerless, uint256 skimmable) = _surplus(true);
        uint256 skimmed = _skim(true, skimmable / 3);
        assertEq(skimmed, skimmable / 3, "the cap binds");
        assertEq(_ownerless(true), ownerless - int256(skimmed));
        (, uint256 rest) = _surplus(true);
        assertEq(rest, skimmable - skimmed, "the rest stays skimmable");
        assertEq(_skim(true, type(uint256).max), rest, "a later skim takes the rest");
    }

    function test_skimSurplus_returnsZeroWithoutEventWhenNothingIsOwnerless() public {
        _seasonWorkedExample(0);
        _repayEveryLoan();
        _skim(true, type(uint256).max);
        _donate(true, 77);
        vm.recordLogs();
        assertEq(_skim(true, 0), 0, "a zero cap sends nothing");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IUniPoolPairCore.SurplusSkimmed.selector, "no SurplusSkimmed at zero");
            assertTrue(logs[i].topics[0] != IERC20.Transfer.selector, "no transfer at zero");
        }
        _skim(true, type(uint256).max);
        vm.recordLogs();
        assertEq(_skim(true, type(uint256).max), 0, "a skim after a full one finds nothing");
        logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IUniPoolPairCore.SurplusSkimmed.selector, "no SurplusSkimmed at zero");
            assertTrue(logs[i].topics[0] != IERC20.Transfer.selector, "no transfer at zero");
        }
    }

    function test_skimSurplus_emitsSurplusSkimmedBeforeTheTransfer() public {
        _seasonWorkedExample(0);
        _donate(true, 99);
        _repayEveryLoan();
        ipair.stabilize();
        (, uint256 skimmable) = _surplus(true);
        vm.recordLogs();
        _skim(true, type(uint256).max);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (uint256 skimmedAt, uint256 transferAt) = (type(uint256).max, type(uint256).max);
        for (uint256 i; i < logs.length; ++i) {
            bytes32 topic = logs[i].topics[0];
            if (topic == IUniPoolPairCore.SurplusSkimmed.selector) {
                skimmedAt = i;
                assertEq(logs[i].emitter, address(pair));
                assertEq(logs[i].topics[1], bytes32(uint256(1)), "isToken0 is indexed");
                assertEq(logs[i].topics[2], bytes32(uint256(uint160(RECIPIENT))), "the recipient is indexed");
                assertEq(abi.decode(logs[i].data, (uint256)), skimmable, "the amount sent");
            }
            if (topic == IERC20.Transfer.selector && logs[i].emitter == address(token0)) transferAt = i;
        }
        assertLt(skimmedAt, transferAt, "the event precedes the transfer");
        assertLt(transferAt, logs.length, "the transfer ran");
    }

    function test_getRoundingSurplus_matchesTheSkimAfterStabilize() public {
        _seasonWorkedExample(0);
        _donate(true, 31_337);
        vm.warp(vm.getBlockTimestamp() + 3 days);
        ipair.stabilize();
        (, uint256 skimmable) = _surplus(true);
        assertEq(_skim(true, type(uint256).max), skimmable, "the committed view is the skim's own read");
    }

    function test_skimSurplus_skimsALockOnlyPair() public {
        _donate(true, 5000);
        _burn(lp, _lpBalance(lp));
        assertGe(_skim(true, type(uint256).max), 5000, "a lock-only pair still gives its surplus up");
    }

    function test_skimSurplus_revertsWhenCallerIsNotTheFactory() public {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairUnauthorized.selector);
        ipair.skimSurplus(true, RECIPIENT, type(uint256).max);
    }

    function test_skimSurplus_revertsWithoutTheConfiguratorRole() public {
        address stranger = address(0x5713);
        bytes32 role = factory.CONFIGURATOR_ROLE();
        vm.expectRevert(abi.encodeWithSignature("AccessControlUnauthorizedAccount(address,bytes32)", stranger, role));
        vm.prank(stranger);
        factory.skimSurplus(ipair, true, stranger, type(uint256).max);
    }

    function test_skimSurplus_revertsOnAnAddressThatIsNotAPair() public {
        NotAPair fake = new NotAPair();
        vm.expectRevert(IUniPoolFactory.UniPoolFactoryInvalidAddress.selector);
        factory.skimSurplus(IUniPoolPair(address(fake)), true, RECIPIENT, 1);
    }

    function test_skimSurplus_revertsOnTheZeroRecipient() public {
        _donate(true, 1000);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        factory.skimSurplus(ipair, true, address(0), type(uint256).max);
    }

    function test_skimSurplus_revertsWhenThePairIsTheRecipient() public {
        _donate(false, 1000);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInvalidTo.selector);
        factory.skimSurplus(ipair, false, address(pair), type(uint256).max);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_skimSurplus_revertsAfterABudgetStopPark() public {
        _seedUnderwaterBacklog(ITER + 16);
        _donate(true, 1000);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        factory.skimSurplus(ipair, true, RECIPIENT, type(uint256).max);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairLiquidationParked.selector);
        factory.skimSurplus(ipair, false, RECIPIENT, type(uint256).max);
        ipair.liquidate(4 * ITER);
        _skimEverything();
        _burn(lp, _lpBalance(lp));
        _assertNotShort();
        assertGe(_ownerless(true), -1, "after the write-off and the skims the side owes nothing it cannot pay");
        assertGe(_ownerless(false), -1, "after the write-off and the skims the side owes nothing it cannot pay");
    }

    function test_skimSurplus_revertsInsideAFlashCallback() public {
        SurplusFlashSkimmer skimmer = new SurplusFlashSkimmer(IUniPoolFactory(address(factory)), ipair);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(skimmer));
        _donate(true, 1000);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairSurplusDuringFlash.selector);
        skimmer.run(address(token0), 1000e6);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairSurplusDuringFlash.selector);
        skimmer.run(address(token1), 1000e6);
    }

    function test_skimSurplus_revertsOnReentryFromAMintCallback() public {
        SurplusMintReenterer reenterer = new SurplusMintReenterer(IUniPoolFactory(address(factory)), ipair);
        factory.grantRole(factory.CONFIGURATOR_ROLE(), address(reenterer));
        (uint256 basis0, uint256 basis1) = ipair.getMintBasis();
        uint128 amount0 = 1000e6;
        uint128 amount1 = uint128(uint256(amount0) * basis1 / basis0);
        token0.mint(address(reenterer), amount0);
        token1.mint(address(reenterer), amount1);
        vm.expectRevert(abi.encodeWithSignature("ReentrancyGuardReentrantCall()"));
        reenterer.run(amount0, amount1);
    }
}
