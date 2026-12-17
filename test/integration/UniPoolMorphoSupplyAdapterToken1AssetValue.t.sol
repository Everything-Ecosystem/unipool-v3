// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LoanId,
    LoanInfo,
    LoanParams,
    PairToken,
    RepayParams
} from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { AdapterPairInfo, IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairRepay as Repay } from "../../src/libraries/UniPoolPairRepay.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { EventsLib } from "../vendor/morpho-vault-v2/libraries/EventsLib.sol";
import { UniPoolPairFillFixture } from "./UniPoolPairFillFixture.t.sol";

using LoanBook for IUniPoolPair;

contract UniPoolMorphoSupplyAdapterToken1AssetValueTest is UniPoolPairFillFixture {
    struct Market {
        IUniPoolPair pair;
        MockERC20Flex counter;
        MockERC20Flex asset;
        VaultV2 vault;
        UniPoolMorphoSupplyAdapter adapter;
        bytes pairData;
        uint256 unit;
        uint256 booked;
    }

    uint256 internal constant ACCRUAL = 90 days;
    uint32 internal constant BASE_RATE_BPS = 2000;
    int24 internal constant TICKS_FROM_THE_FRONTIER = 20;

    address internal _depositor = address(0xDE90);
    address internal _indexer = address(0x1DE7);

    Market internal _m;

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_allocate_reportsTheInterestAccruedOnToken1WhenTheAssetIsToken1() public {
        _open(18);
        _assertTheToken1IndexValuesThePositionAndPaysItOut();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_allocate_reportsTheInterestAccruedOnToken1WhenTheAssetIsToken1WithSixDecimals() public {
        _open(6);
        _assertTheToken1IndexValuesThePositionAndPaysItOut();
    }

    function test_realAssets_ofAToken1AssetIgnoresTheInterestAccruedOnToken0() public {
        _open(18);
        _assertTheToken0IndexLeavesThePositionWhereItWas();
    }

    function test_realAssets_ofAToken1AssetWithSixDecimalsIgnoresTheInterestAccruedOnToken0() public {
        _open(6);
        _assertTheToken0IndexLeavesThePositionWhereItWas();
    }

    function _assertTheToken1IndexValuesThePositionAndPaysItOut() internal {
        uint256 index1 = _growIndex(false);
        assertEq(_m.pair.previewYieldAccumulator(false), RAY, "setup: the token0 index stays where it started");

        uint256 value = _pairViewOfThePosition();
        assertEq(
            value,
            uint256(_m.adapter.getSupplyShares(_m.pair)) * index1 / RAY,
            "the pair values the position with the token1 index"
        );
        assertGt(value, _m.booked + _m.unit, "setup: the position earned more than one whole token");
        assertEq(_m.adapter.realAssets(), value, "realAssets is the position at the token1 index");
        assertEq(_m.adapter.deliverableAssets(), value, "the whole value is deliverable once the borrower repaid");
        assertEq(_m.adapter.deliverableAssets(_m.pair), value, "per pair too");

        _expectTheVaultToBeToldTheChange(value, int256(value) - int256(_m.booked));
        _m.vault.allocate(address(_m.adapter), _m.pairData, 0);
        _assertEveryIdRecords(value);

        uint256 idle = _m.asset.balanceOf(address(_m.vault));
        _m.vault.deallocate(address(_m.adapter), _m.pairData, value);
        assertEq(_m.asset.balanceOf(address(_m.vault)) - idle, value, "the pair pays the whole value out");
        assertEq(_m.adapter.getSupplyShares(_m.pair), 0, "and it took every counted share");
        assertEq(_m.adapter.realAssets(), 0, "nothing is left to value");
        _assertEveryIdRecords(0);
    }

    function _assertTheToken0IndexLeavesThePositionWhereItWas() internal {
        uint256 index0 = _growIndex(true);
        assertEq(_m.pair.previewYieldAccumulator(false), index0, "setup: the token0 index is the one that grew");
        assertEq(_m.pair.previewYieldAccumulator(true), RAY, "setup: the token1 index stays where it started");

        assertEq(_pairViewOfThePosition(), _m.booked, "the pair's view of the position did not move");
        assertEq(_m.adapter.realAssets(), _m.booked, "token0's interest does not reach a token1 position");
        assertEq(_m.adapter.deliverableAssets(), _m.booked, "nor what it can deliver");
        assertEq(_m.adapter.deliverableAssets(_m.pair), _m.booked, "per pair too");

        _expectTheVaultToBeToldTheChange(_m.booked, 0);
        _m.vault.allocate(address(_m.adapter), _m.pairData, 0);
        _assertEveryIdRecords(_m.booked);
    }

    function _open(uint8 assetDecimals) internal {
        _m.asset = new MockERC20Flex("Asset", "AST", assetDecimals);
        _m.counter = _tokenBelow(address(_m.asset));
        _m.unit = 10 ** assetDecimals;
        _m.pair = _pairWithTheAssetAsToken1(uint128(1_000_000 * _m.unit));
        _m.pairData = abi.encode(_m.pair);
        _openVault();

        uint256 assets = 100_000 * _m.unit;
        _m.asset.mint(_depositor, assets);
        vm.startPrank(_depositor);
        _m.asset.approve(address(_m.vault), type(uint256).max);
        _m.vault.deposit(assets, _depositor);
        vm.stopPrank();
        _m.vault.allocate(address(_m.adapter), _m.pairData, assets);

        _m.booked = _m.vault.allocation(_m.adapter.getPairId(_m.pair));
        assertEq(_m.booked, assets, "setup: the position is booked at par while the index is at its start");
        assertEq(_m.adapter.realAssets(), assets, "setup: and valued at par");
        AdapterPairInfo memory info = _m.adapter.getPairInfo(_m.pair);
        assertTrue(info.known, "setup: the pair is admitted");
        assertFalse(info.isToken0, "setup: the vault asset is the pair's token1");
        assertEq(address(info.counterToken), address(_m.counter), "setup: token0 is the counter token");
    }

    function _tokenBelow(address ceiling) internal returns (MockERC20Flex token_) {
        for (uint256 i; i < 64; ++i) {
            token_ = new MockERC20Flex("Counter", "CTR", 18);
            if (address(token_) < ceiling) return token_;
        }
        revert("no token sorts below the asset");
    }

    function _pairWithTheAssetAsToken1(uint128 assetGenesis) internal returns (IUniPoolPair pair_) {
        _m.counter.mint(owner, 1_000_000e18);
        _m.asset.mint(owner, assetGenesis);
        _m.counter.approve(address(factory), type(uint256).max);
        _m.asset.approve(address(factory), type(uint256).max);
        (pair_,) =
            createOpenPair(factory, address(_m.counter), address(_m.asset), _tier(), 1_000_000e18, assetGenesis, lp);
        IUniPoolPair[] memory only = new IUniPoolPair[](1);
        only[0] = pair_;
        factory.setMaxBorrowPerTickAndRange(200_000, 100_000, only);
    }

    function _openVault() internal {
        _m.vault = new VaultV2(address(this), address(_m.asset));
        _m.vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        _m.adapter =
            UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(_m.vault)))));
        _exec(abi.encodeCall(_m.vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(_m.vault.addAdapter, (address(_m.adapter))));
        bytes[] memory idData = _m.adapter.getIdData(_m.pair);
        for (uint256 i; i < idData.length; ++i) {
            _exec(abi.encodeCall(_m.vault.increaseAbsoluteCap, (idData[i], type(uint128).max)));
            _exec(abi.encodeCall(_m.vault.increaseRelativeCap, (idData[i], VAULT_WAD)));
        }
    }

    function _exec(bytes memory data) internal {
        _m.vault.submit(data);
        (bool ok,) = address(_m.vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }

    function _growIndex(bool isToken0) internal returns (uint256 grown_) {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: _m.pair, isToken0: isToken0 });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: BASE_RATE_BPS,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );

        LoanId id = _borrow(isToken0);
        vm.warp(vm.getBlockTimestamp() + ACCRUAL);
        _m.pair.updateState();
        _repayInFull(id, isToken0);
        _m.pair.updateState();

        grown_ = _m.pair.previewYieldAccumulator(!isToken0);
        assertGt(grown_, RAY, "setup: the supply index of the borrowed side did not move");
    }

    function _borrow(bool isToken0) internal returns (LoanId id_) {
        _m.pair.updateState();
        int24 tick = _frontierTick(isToken0) + _m.pair.getTickBuffer() + TICKS_FROM_THE_FRONTIER;
        (uint256 onTick, uint256 inRange) = _m.pair.getAvailableBorrow(tick, isToken0);
        uint128 amount = uint128(FixedPointMathLib.min(onTick, inRange));
        assertGt(amount, 0, "setup: the tick admits no borrow");

        MockERC20Flex collateral = isToken0 ? _m.asset : _m.counter;
        collateral.mint(_indexer, isToken0 ? 10_000_000 * _m.unit : 10_000_000e18);
        vm.startPrank(_indexer);
        collateral.approve(address(_m.pair), type(uint256).max);
        (id_,) = _m.pair
            .borrowTracked(
                BorrowParams({
                    isToken0: isToken0,
                    loanParams: LoanParams({
                        amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: _indexer,
                    to: _indexer,
                    callbackData: ""
                })
            );
        vm.stopPrank();
    }

    function _frontierTick(bool isToken0) internal view returns (int24 tick_) {
        (uint256 priceBuy, uint256 priceSell) = _m.pair.getPriceBand();
        tick_ = isToken0
            ? _m.pair
                .calcTickAtPrice(
                    FixedPointMathLib.fullMulDivUp(WAD, WAD, priceSell), _m.pair.getInterestMultiplier0(), RAY, true
                )
            : _m.pair.calcTickAtPrice(priceBuy, _m.pair.getInterestMultiplier1(), RAY, true);
    }

    function _repayInFull(LoanId id, bool isToken0) internal {
        LoanInfo memory loan = _m.pair.getLoan(id);
        uint256 multiplier = isToken0 ? _m.pair.getInterestMultiplier0() : _m.pair.getInterestMultiplier1();
        MockERC20Flex debt = isToken0 ? _m.counter : _m.asset;
        debt.mint(_indexer, Repay._calcAmountToRepay(loan.scaledDebt, multiplier) + (isToken0 ? 1e18 : _m.unit));
        vm.startPrank(_indexer);
        debt.approve(address(_m.pair), type(uint256).max);
        _m.pair
            .repay(
                RepayParams({
                    loanId: id,
                    amount: loan.amount,
                    to: address(0),
                    deadline: uint40(vm.getBlockTimestamp() + 1),
                    requireCash: false,
                    callbackData: ""
                })
            );
        vm.stopPrank();
    }

    function _pairViewOfThePosition() internal view returns (uint256 value_) {
        uint128 shares;
        (, shares, value_) = _m.pair.getSupplyPosition(address(_m.adapter), false);
        assertEq(shares, _m.adapter.getSupplyShares(_m.pair), "setup: the adapter counts the whole position");
    }

    function _expectTheVaultToBeToldTheChange(uint256 newAllocation, int256 change) internal {
        vm.expectEmit(true, true, true, true, address(_m.adapter));
        emit IUniPoolMorphoSupplyAdapter.Allocate(_m.pair, newAllocation, 0);
        vm.expectEmit(true, true, true, true, address(_m.vault));
        emit EventsLib.Allocate(address(this), address(_m.adapter), 0, _m.adapter.getIds(_m.pair), change);
    }

    function _assertEveryIdRecords(uint256 allocation) internal view {
        bytes32[] memory ids = _m.adapter.getIds(_m.pair);
        assertEq(ids[1], keccak256(abi.encode("collateralToken", address(_m.counter))), "the counter-token id");
        for (uint256 i; i < ids.length; ++i) {
            assertEq(_m.vault.allocation(ids[i]), allocation, "the vault's record follows the position");
        }
    }
}
