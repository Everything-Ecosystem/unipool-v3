// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { LiquidationResult } from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { UniPoolPairParkedExitFrontFixture } from "./UniPoolPairParkedExitFront.t.sol";

contract UniPoolMorphoSupplyAdapterLossPastTheLpReserveTest is UniPoolPairParkedExitFrontFixture {
    uint256 internal constant FIRST_DEPOSIT = 3_000_000e18;
    uint256 internal constant LAST_DEPOSIT = 30_000_000e18;
    uint256 internal constant LENT = FIRST_DEPOSIT + LAST_DEPOSIT;
    uint256 internal constant PARKED_FOR = 30 days;

    address internal _first = makeAddr("first to leave");
    address internal _last = makeAddr("last to leave");

    VaultV2 internal _vault;
    UniPoolMorphoSupplyAdapter internal _adapter;
    IUniPoolPair internal _p;
    bytes internal _pairData;
    uint256 internal _firstShares;
    uint256 internal _lastShares;

    function setUp() public override {
        super.setUp();
        _vault = new VaultV2(address(this), address(token0));
        _vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        _adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(_vault)))));
        _p = IUniPoolPair(address(pair));
        _pairData = abi.encode(_p);

        _exec(abi.encodeCall(_vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(_vault.addAdapter, (address(_adapter))));
        bytes[] memory idData = _adapter.getIdData(_p);
        for (uint256 i; i < idData.length; ++i) {
            _exec(abi.encodeCall(_vault.increaseAbsoluteCap, (idData[i], type(uint128).max)));
            _exec(abi.encodeCall(_vault.increaseRelativeCap, (idData[i], VAULT_WAD)));
        }
        _vault.setMaxRate(MAX_MAX_RATE);

        _firstShares = _deposit(_first, FIRST_DEPOSIT);
        _lastShares = _deposit(_last, LAST_DEPOSIT);
        _vault.allocate(address(_adapter), _pairData, LENT);
        assertEq(_adapter.realAssets(), LENT, "setup: the position is valued at what was lent");
        assertEq(_adapter.deliverableAssets(), LENT, "setup: and all of it is deliverable before the loss");
        assertEq(token0.balanceOf(address(_vault)), 0, "setup: the vault holds no idle cash");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_realAssets_holdsThroughALossPastTheLpReserveAndKeepsRisingWhileTheDeliverableFalls() public {
        uint128 reserveBefore = pair.ledger0().pricingReserve;
        _openDeadLoansAndAccrue();
        uint256 accrued = _adapter.realAssets();
        assertGt(accrued, LENT, "setup: the dead loans accrued into the supply index");

        _parkPastTheLpReserve();
        assertLt(pair.ledger0().pricingReserve, reserveBefore, "setup: the LP reserve paid for the ticks it absorbed");

        assertEq(_adapter.realAssets(), accrued, "the loss takes nothing off the value the vault reads");
        uint256 deliverable = _adapter.deliverableAssets();
        assertLt(deliverable, LENT, "the pair delivers less than was lent to it");
        assertEq(_adapter.deliverableAssets(_p), deliverable, "per pair too");
        _vault.accrueInterest();
        assertEq(_vault.totalAssets(), accrued, "the vault books the whole unmarked value");
        assertGt(_vault.previewRedeem(_firstShares), FIRST_DEPOSIT, "the share price rose on unpaid interest");
        assertGt(_vault.previewRedeem(_lastShares), LAST_DEPOSIT, "for every holder");

        vm.warp(vm.getBlockTimestamp() + PARKED_FOR);
        pair.updateState();
        LiquidationResult memory later = pair.liquidate(type(uint256).max);
        assertTrue(later.parked0, "setup: the side is still parked");
        assertEq(later.liquidatedTicks0, 0, "setup: and the dead loan is still unabsorbed");

        uint256 stillRising = _adapter.realAssets();
        assertGt(stillRising, accrued, "the parked dead loan keeps accruing into the value");
        assertLt(_adapter.deliverableAssets(), deliverable, "while the pair delivers still less");
        _vault.accrueInterest();
        assertEq(_vault.totalAssets(), stillRising, "and the vault distributes that unpaid interest");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_forceDeallocate_theFirstDepositorToLeaveAfterTheLossIsPaidInFull() public {
        _openDeadLoansAndAccrue();
        _parkPastTheLpReserve();
        _vault.accrueInterest();
        uint256 lastClaim = _vault.previewRedeem(_lastShares);

        uint256 paid = _firstLeavesWhole();

        assertGt(paid, FIRST_DEPOSIT, "the first to leave takes the deposit and a share of the unpaid interest");
        assertApproxEqAbs(
            _vault.previewRedeem(_lastShares), lastClaim, _sharePrice(), "the holder left behind keeps the same claim"
        );
        uint256 deliverable = _adapter.deliverableAssets();
        assertGt(_vault.previewRedeem(_lastShares), deliverable, "a claim the pair can no longer deliver in full");
        vm.prank(_last);
        vm.expectRevert(IUniPoolPairCore.UniPoolPairInsufficientLiquidity.selector);
        _vault.forceDeallocate(address(_adapter), _pairData, deliverable + 1, _last);
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_writeOff_afterTheFirstLeftWholeMarksTheRemainingHolderDownToWhatThePairDelivers() public {
        _openDeadLoansAndAccrue();
        _parkPastTheLpReserve();
        _vault.accrueInterest();
        uint256 firstPaid = _firstLeavesWhole();
        uint256 unmarked = _vault.previewRedeem(_lastShares);
        assertGt(unmarked, LAST_DEPOSIT, "setup: unmarked, the remaining holder's claim still shows a gain");

        (uint256 shortfall, uint256 marked) = _writeOffTheShortfall();

        _vault.accrueInterest();
        assertEq(_vault.totalAssets(), marked, "the vault books the fall at its next accrual");
        uint256 markedClaim = _vault.previewRedeem(_lastShares);
        assertApproxEqAbs(markedClaim, marked, 1, "the remaining holder owns what is still counted");
        assertApproxEqAbs(unmarked - markedClaim, shortfall, 2 * _sharePrice(), "marked down by the shortfall");
        assertLt(markedClaim, LAST_DEPOSIT, "the holder left behind carries the loss");

        vm.prank(_last);
        _vault.forceDeallocate(address(_adapter), _pairData, markedClaim, _last);
        vm.prank(_last);
        uint256 lastPaid = _vault.redeem(_lastShares, _last, _last);
        assertEq(lastPaid, markedClaim, "the marked-down claim is paid in full");
        assertEq(token0.balanceOf(_last), lastPaid, "in the asset");
        assertGt(firstPaid, FIRST_DEPOSIT, "the first to leave took more than the deposit");
        assertLt(lastPaid, LAST_DEPOSIT, "the last took less");
    }

    function _firstLeavesWhole() internal returns (uint256 paid_) {
        uint256 claim = _vault.previewRedeem(_firstShares);
        assertLe(claim, _adapter.deliverableAssets(), "setup: the pair can still deliver the first exit");

        vm.prank(_first);
        uint256 penaltyShares = _vault.forceDeallocate(address(_adapter), _pairData, claim, _first);
        assertEq(penaltyShares, 0, "setup: the vault sets no penalty on a forced exit");
        vm.prank(_first);
        paid_ = _vault.redeem(_firstShares, _first, _first);

        assertApproxEqAbs(paid_, claim, _sharePrice(), "paid at the unmarked share price");
        assertEq(token0.balanceOf(_first), paid_, "in the asset");
        assertEq(_vault.balanceOf(_first), 0, "for every share held");
    }

    function _writeOffTheShortfall() internal returns (uint256 shortfall_, uint256 marked_) {
        uint256 real = _adapter.realAssets();
        uint256 deliverable = _adapter.deliverableAssets();
        shortfall_ = real - deliverable;
        uint256 index = _p.previewYieldAccumulator(false);
        uint128 counted = _adapter.getSupplyShares(_p);
        uint128 off = uint128(FixedPointMathLib.fullMulDivUp(shortfall_, RAY, index));
        assertLt(off, counted, "setup: the shortfall is a part of the position");

        _adapter.submit(abi.encodeCall(_adapter.writeOff, (_p, off)));
        vm.expectEmit(true, true, true, true, address(_adapter));
        emit IUniPoolMorphoSupplyAdapter.WriteOff(_p, off);
        _adapter.writeOff(_p, off);

        marked_ = _adapter.realAssets();
        assertEq(marked_, uint256(counted - off) * index / RAY, "realAssets drops the written-off shares at once");
        assertApproxEqAbs(real - marked_, shortfall_, _sharePrice(), "by the shortfall");
        assertEq(_adapter.deliverableAssets(), marked_, "what is still counted is what the pair delivers");
        assertEq(
            _p.getSupplyPositionSharesOf(address(_adapter), true), counted, "the written-off shares stay at the pair"
        );
    }

    function _openDeadLoansAndAccrue() internal {
        for (uint256 i; i < DEAD_TICKS; ++i) {
            _openToken0Loan(borrower, DEAD_LOAN, DEAD_OFFSET + int16(uint16(i)));
        }
        vm.warp(vm.getBlockTimestamp() + PARKING_ACCRUAL);
        pair.updateState();
    }

    function _parkPastTheLpReserve() internal {
        LiquidationResult memory pass = pair.liquidate(type(uint256).max);
        pair.stabilize();
        assertGt(pass.liquidatedTicks0, 0, "setup: the LP reserve absorbs the first dead ticks");
        assertTrue(pass.parked0, "setup: the pass parks on a tick the LP reserve cannot absorb");
        assertGt(_loans0(), 0, "setup: a dead loan stays open");
        assertTrue(_fencedDoorParked(), "setup: the side is parked");
    }

    function _sharePrice() internal view returns (uint256 price_) {
        price_ = _p.previewYieldAccumulator(false) / RAY + 1;
    }

    function _deposit(address who, uint256 assets) internal returns (uint256 shares_) {
        token0.mint(who, assets);
        vm.startPrank(who);
        token0.approve(address(_vault), type(uint256).max);
        shares_ = _vault.deposit(assets, who);
        vm.stopPrank();
    }

    function _exec(bytes memory data) internal {
        _vault.submit(data);
        (bool ok,) = address(_vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }
}
