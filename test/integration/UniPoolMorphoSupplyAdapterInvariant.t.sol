// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import {
    BorrowParams,
    InterestParams,
    LiquidationResult,
    LoanParams,
    PairToken,
    SwapParams
} from "../../src/UniPoolTypes.sol";
import { UniPoolMorphoSupplyAdapter } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../utils/MorphoSupplyAdapter.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { VaultV2 } from "../vendor/morpho-vault-v2/VaultV2.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";
import { MAX_MAX_RATE, WAD as VAULT_WAD } from "../vendor/morpho-vault-v2/libraries/ConstantsLib.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "./UniPoolPairSupplyExitDriver.t.sol";

contract UniPoolMorphoSupplyAdapterHandler {
    UniPoolMorphoSupplyAdapterInvariantTest internal immutable SUITE;

    constructor(UniPoolMorphoSupplyAdapterInvariantTest suite) {
        SUITE = suite;
    }

    function deposit(uint256 seed) external {
        SUITE.actDeposit(seed);
    }

    function withdraw(uint256 seed) external {
        SUITE.actWithdraw(seed);
    }

    function allocate(uint256 marketSeed, uint256 seed) external {
        SUITE.actAllocate(marketSeed, seed);
    }

    function deallocate(uint256 marketSeed, uint256 seed) external {
        SUITE.actDeallocate(marketSeed, seed >> 3, seed & 7 == 0);
    }

    function forceDeallocate(uint256 marketSeed, uint256 seed) external {
        SUITE.actForceDeallocate(marketSeed, seed);
    }

    function writeOff(uint256 marketSeed, uint256 seed) external {
        SUITE.actWriteOff(marketSeed, seed);
    }

    function restore(uint256 marketSeed, uint256 seed) external {
        SUITE.actRestore(marketSeed, seed >> 2, seed & 3 == 0);
    }

    function gift(uint256 marketSeed, uint256 seed) external {
        SUITE.actGift(marketSeed, seed);
    }

    function borrow(uint256 marketSeed, uint256 seed) external {
        SUITE.actBorrow(marketSeed, seed);
    }

    function swap(uint256 marketSeed, uint256 seed) external {
        SUITE.actSwap(marketSeed, seed);
    }

    function liquidate(uint256 marketSeed) external {
        SUITE.actLiquidate(marketSeed);
    }

    function setRate(uint256 marketSeed, uint256 seed) external {
        SUITE.actSetRate(marketSeed, seed);
    }

    function nextBlock(uint256 seed) external {
        SUITE.actNextBlock(seed);
    }
}

/// forge-config: default.invariant.runs = 24
/// forge-config: default.invariant.depth = 40
/// forge-config: ci.invariant.runs = 24
/// forge-config: ci.invariant.depth = 40
contract UniPoolMorphoSupplyAdapterInvariantTest is UniPoolPairSupplyExitDriver {
    uint256 internal constant MARKETS = 2;
    uint256 internal constant PENALTY = 0.01e18;
    uint128 internal constant GENESIS = 1_000_000e18;
    uint32 internal constant CALM_RATE_BPS = 2000;
    uint32 internal constant HOT_RATE_BPS = 80_000;
    bytes4 internal constant PANIC = 0x4e487b71;

    address internal depositor = address(0xDE90);
    address internal donor = address(0xD040);
    address internal marketBorrower = address(0xB022);

    VaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    UniPoolMorphoSupplyAdapterHandler internal handler;

    IUniPoolPair[2] internal markets;
    bool[2] internal assetIsToken0;
    MockERC20[2] internal counters;

    uint256 internal fallsOutsideAnExitOrAWriteOff;
    uint256 internal giftsThatMovedTheValue;
    uint256 internal recordsOffThePosition;
    uint256 internal idleMovesOffTheAssetsNamed;
    uint256 internal exitsRefusedWithinTheDeliverable;
    uint256 internal exitsAdmittedAboveTheDeliverable;
    uint256 internal refusedExitsThatMovedTheCount;
    uint256 internal countsOffTheWriteOffOrRestore;
    uint256 internal restoresAdmittedPastTheWrittenOffShares;
    bytes4 internal lastExitRefusal;

    uint256 internal deposits;
    uint256 internal withdrawals;
    uint256 internal allocations;
    uint256 internal deallocations;
    uint256 internal forcedExits;
    uint256 internal overExitsRefused;
    uint256 internal writeOffs;
    uint256 internal restores;
    uint256 internal pastRestoresRefused;
    uint256 internal gifts;
    uint256 internal loans;
    uint256 internal swaps;
    uint256 internal liquidations;
    uint256 internal listAdds;
    uint256 internal listDrops;

    function setUp() public override {
        super.setUp();
        vault = new VaultV2(address(this), address(token0));
        vault.setCurator(address(this));
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(address(new VaultV2Factory())), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));

        markets[0] = IUniPoolPair(address(pair));
        assetIsToken0[0] = true;
        counters[0] = token1;
        _createTheMarketWithTheAssetAsToken1();

        _exec(abi.encodeCall(vault.setIsAllocator, (address(this), true)));
        _exec(abi.encodeCall(vault.addAdapter, (address(adapter))));
        _exec(abi.encodeCall(vault.setForceDeallocatePenalty, (address(adapter), PENALTY)));
        vault.setMaxRate(MAX_MAX_RATE);
        for (uint256 k; k < MARKETS; ++k) {
            bytes[] memory idData = adapter.getIdData(markets[k]);
            for (uint256 i; i < idData.length; ++i) {
                _exec(abi.encodeCall(vault.increaseAbsoluteCap, (idData[i], type(uint128).max)));
                _exec(abi.encodeCall(vault.increaseRelativeCap, (idData[i], VAULT_WAD)));
            }
            _setTheAssetRate(k, CALM_RATE_BPS);
            vm.prank(donor);
            token0.approve(address(markets[k]), type(uint256).max);
            vm.prank(marketBorrower);
            counters[k].approve(address(markets[k]), type(uint256).max);
            vm.startPrank(taker);
            token0.approve(address(markets[k]), type(uint256).max);
            counters[k].approve(address(markets[k]), type(uint256).max);
            vm.stopPrank();
        }
        vm.prank(depositor);
        token0.approve(address(vault), type(uint256).max);
        actDeposit(150_000e18);
        actDeposit(150_000e18);
        actAllocate(0, 100_000e18);
        actAllocate(1, 80_000e18);
        assertEq(adapter.getPairs().length, MARKETS, "setup: both markets are listed");

        handler = new UniPoolMorphoSupplyAdapterHandler(this);
        bytes4[] memory selectors = new bytes4[](26);
        selectors[0] = UniPoolMorphoSupplyAdapterHandler.deposit.selector;
        selectors[1] = UniPoolMorphoSupplyAdapterHandler.deposit.selector;
        selectors[2] = UniPoolMorphoSupplyAdapterHandler.withdraw.selector;
        selectors[3] = UniPoolMorphoSupplyAdapterHandler.allocate.selector;
        selectors[4] = UniPoolMorphoSupplyAdapterHandler.allocate.selector;
        selectors[5] = UniPoolMorphoSupplyAdapterHandler.allocate.selector;
        selectors[6] = UniPoolMorphoSupplyAdapterHandler.allocate.selector;
        selectors[7] = UniPoolMorphoSupplyAdapterHandler.deallocate.selector;
        selectors[8] = UniPoolMorphoSupplyAdapterHandler.deallocate.selector;
        selectors[9] = UniPoolMorphoSupplyAdapterHandler.deallocate.selector;
        selectors[10] = UniPoolMorphoSupplyAdapterHandler.forceDeallocate.selector;
        selectors[11] = UniPoolMorphoSupplyAdapterHandler.forceDeallocate.selector;
        selectors[12] = UniPoolMorphoSupplyAdapterHandler.writeOff.selector;
        selectors[13] = UniPoolMorphoSupplyAdapterHandler.writeOff.selector;
        selectors[14] = UniPoolMorphoSupplyAdapterHandler.restore.selector;
        selectors[15] = UniPoolMorphoSupplyAdapterHandler.restore.selector;
        selectors[16] = UniPoolMorphoSupplyAdapterHandler.gift.selector;
        selectors[17] = UniPoolMorphoSupplyAdapterHandler.borrow.selector;
        selectors[18] = UniPoolMorphoSupplyAdapterHandler.borrow.selector;
        selectors[19] = UniPoolMorphoSupplyAdapterHandler.swap.selector;
        selectors[20] = UniPoolMorphoSupplyAdapterHandler.swap.selector;
        selectors[21] = UniPoolMorphoSupplyAdapterHandler.liquidate.selector;
        selectors[22] = UniPoolMorphoSupplyAdapterHandler.nextBlock.selector;
        selectors[23] = UniPoolMorphoSupplyAdapterHandler.nextBlock.selector;
        selectors[24] = UniPoolMorphoSupplyAdapterHandler.nextBlock.selector;
        selectors[25] = UniPoolMorphoSupplyAdapterHandler.setRate.selector;
        targetSelector(FuzzSelector({ addr: address(handler), selectors: selectors }));
        targetContract(address(handler));
    }

    function _createTheMarketWithTheAssetAsToken1() internal {
        MockERC20 low;
        for (uint256 i; i < 64; ++i) {
            low = new MockERC20("Low", "LOW");
            if (address(low) < address(token0)) break;
        }
        low.mint(owner, GENESIS);
        low.approve(address(factory), type(uint256).max);
        token0.mint(owner, GENESIS);
        (markets[1],) = createOpenPair(factory, address(low), address(token0), _tier(), GENESIS, GENESIS, lp);
        counters[1] = low;
        (, address pairToken1) = _tokensOf(1);
        assertEq(pairToken1, address(token0), "setup: the asset is the second market's token1");
        vm.startPrank(address(factory));
        IUniPoolPairCore(address(markets[1])).setLendFactor(true, 50_000);
        IUniPoolPairCore(address(markets[1])).setLendFactor(false, 50_000);
        vm.stopPrank();
    }

    function _tokensOf(uint256 k) internal view returns (address token0_, address token1_) {
        (token0_, token1_) =
            assetIsToken0[k] ? (address(token0), address(counters[k])) : (address(counters[k]), address(token0));
    }

    function _setTheAssetRate(uint256 k, uint32 baseRateBps) internal {
        PairToken[] memory sides = new PairToken[](1);
        sides[0] = PairToken({ pair: markets[k], isToken0: assetIsToken0[k] });
        factory.setInterestRates(
            InterestParams({
                protocolInterestFeePips: 0,
                optimalPointBps: 9000,
                interestRateBaseBps: baseRateBps,
                interestRateOptimalBps: 0,
                interestRateAddBps: 0
            }),
            sides
        );
    }

    function _exec(bytes memory data) internal {
        vault.submit(data);
        (bool ok,) = address(vault).call(data);
        assertTrue(ok, "timelocked vault call failed");
    }

    function _rethrowUnlessALendRefusal(bytes memory reason) internal pure {
        bytes4 selector = bytes4(reason);
        if (
            reason.length >= 4
                && (selector == IUniPoolPairCore.UniPoolPairLendBudgetExhausted.selector
                    || selector == IUniPoolPairCore.UniPoolPairLiquidationParked.selector
                    || selector == IUniPoolPairCore.UniPoolPairInvalidAmount.selector)
        ) return;
        assembly ("memory-safe") {
            revert(add(reason, 32), mload(reason))
        }
    }

    function _rethrowUnless(bytes memory reason, bytes4 designed) internal pure {
        if (reason.length >= 4 && bytes4(reason) == designed) return;
        assembly ("memory-safe") {
            revert(add(reason, 32), mload(reason))
        }
    }

    function _rethrowAPanic(bytes memory reason) internal pure {
        if (reason.length < 4 || bytes4(reason) != PANIC) return;
        assembly ("memory-safe") {
            revert(add(reason, 32), mload(reason))
        }
    }

    function _settleTheMarket(uint256 k) internal {
        try markets[k].liquidate(400) returns (LiquidationResult memory result) {
            if (result.liquidatedTicks0 + result.liquidatedTicks1 != 0) ++liquidations;
        } catch (bytes memory reason) {
            _rethrowAPanic(reason);
        }
    }

    function _idle() internal view returns (uint256 idle_) {
        idle_ = token0.balanceOf(address(vault));
    }

    function _recorded(uint256 k) internal view returns (uint256 allocation_) {
        allocation_ = vault.allocation(adapter.getPairId(markets[k]));
    }

    function _position(uint256 k) internal view returns (uint256 shares_, uint256 value_) {
        (, shares_, value_) = markets[k].getSupplyPosition(address(adapter), assetIsToken0[k]);
    }

    function _countedValue(uint256 k) internal view returns (uint256 value_, bool exact_) {
        uint256 counted = adapter.getSupplyShares(markets[k]);
        if (counted == 0) return (0, true);
        (uint256 shares, uint256 value) = _position(k);
        if (counted == shares) return (value, true);
        value_ = value * counted / shares;
    }

    function _isTheCountedValue(uint256 k, uint256 amount) internal view returns (bool is_) {
        (uint256 value, bool exact) = _countedValue(k);
        is_ = amount == value || (!exact && amount == value + 1);
    }

    function _listed(uint256 k) internal view returns (bool listed_) {
        IUniPoolPair[] memory listed = adapter.getPairs();
        for (uint256 i; i < listed.length; ++i) {
            if (address(listed[i]) == address(markets[k])) return true;
        }
    }

    function _afterACallThatIsNoExit(uint256 realBefore) internal {
        if (adapter.realAssets() < realBefore) ++fallsOutsideAnExitOrAWriteOff;
    }

    function _afterASettlement(uint256 k, uint256 listedBefore) internal {
        if (!_isTheCountedValue(k, _recorded(k))) ++recordsOffThePosition;
        uint256 listedAfter = adapter.getPairs().length;
        if (listedAfter > listedBefore) ++listAdds;
        if (listedAfter < listedBefore) ++listDrops;
    }

    function actDeposit(uint256 seed) public {
        uint256 real = adapter.realAssets();
        uint256 assets = bound(seed, 1e18, 200_000e18);
        token0.mint(depositor, assets);
        vm.prank(depositor);
        vault.deposit(assets, depositor);
        ++deposits;
        _afterACallThatIsNoExit(real);
    }

    function actWithdraw(uint256 seed) public {
        uint256 real = adapter.realAssets();
        uint256 redeemable = vault.previewRedeem(vault.balanceOf(depositor));
        uint256 most = FixedPointMathLib.min(_idle(), redeemable) * 99 / 100;
        if (most == 0) return;
        uint256 assets = bound(seed, 1, most);
        vm.prank(depositor);
        vault.withdraw(assets, depositor, depositor);
        ++withdrawals;
        _afterACallThatIsNoExit(real);
    }

    function actAllocate(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        uint256 real = adapter.realAssets();
        uint256 idle = _idle();
        uint256 listed = adapter.getPairs().length;
        uint256 assets = bound(seed, 0, FixedPointMathLib.min(idle, 150_000e18));
        try vault.allocate(address(adapter), abi.encode(markets[k]), assets) {
            ++allocations;
            if (idle - _idle() != assets) ++idleMovesOffTheAssetsNamed;
            _afterASettlement(k, listed);
        } catch (bytes memory reason) {
            _rethrowUnlessALendRefusal(reason);
        }
        _afterACallThatIsNoExit(real);
    }

    function actDeallocate(uint256 marketSeed, uint256 seed, bool above) public {
        uint256 k = marketSeed % MARKETS;
        if (_recorded(k) == 0) return;
        _settleTheMarket(k);
        uint256 deliverable = adapter.deliverableAssets(markets[k]);
        if (above) {
            _exitAboveTheDeliverable(k, deliverable + 1 + bound(seed, 0, 1e18));
            return;
        }
        uint256 idle = _idle();
        uint256 listed = adapter.getPairs().length;
        uint256 assets = bound(seed, 0, deliverable);
        try vault.deallocate(address(adapter), abi.encode(markets[k]), assets) {
            ++deallocations;
            if (_idle() - idle != assets) ++idleMovesOffTheAssetsNamed;
            _afterASettlement(k, listed);
        } catch (bytes memory reason) {
            _rethrowAPanic(reason);
            ++exitsRefusedWithinTheDeliverable;
            lastExitRefusal = bytes4(reason);
        }
    }

    function _exitAboveTheDeliverable(uint256 k, uint256 assets) internal {
        uint256 counted = adapter.getSupplyShares(markets[k]);
        uint256 recorded = _recorded(k);
        try vault.deallocate(address(adapter), abi.encode(markets[k]), assets) {
            ++exitsAdmittedAboveTheDeliverable;
        } catch (bytes memory reason) {
            _rethrowAPanic(reason);
            ++overExitsRefused;
            if (adapter.getSupplyShares(markets[k]) != counted || _recorded(k) != recorded) {
                ++refusedExitsThatMovedTheCount;
            }
        }
    }

    function actForceDeallocate(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        if (_recorded(k) == 0) return;
        _settleTheMarket(k);
        uint256 redeemable = vault.previewRedeem(vault.balanceOf(depositor));
        uint256 most = FixedPointMathLib.min(adapter.deliverableAssets(markets[k]), redeemable * 50);
        uint256 idle = _idle();
        uint256 listed = adapter.getPairs().length;
        uint256 assets = bound(seed, 0, most);
        vm.prank(depositor);
        try vault.forceDeallocate(address(adapter), abi.encode(markets[k]), assets, depositor) {
            ++forcedExits;
            if (_idle() - idle != assets) ++idleMovesOffTheAssetsNamed;
            _afterASettlement(k, listed);
        } catch (bytes memory reason) {
            _rethrowAPanic(reason);
            ++exitsRefusedWithinTheDeliverable;
            lastExitRefusal = bytes4(reason);
        }
    }

    function actWriteOff(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        uint128 counted = adapter.getSupplyShares(markets[k]);
        uint128 writtenOff = adapter.getWrittenOffShares(markets[k]);
        uint128 shares = uint128(bound(seed, 0, uint256(counted) + counted / 4 + 1));
        adapter.submit(abi.encodeCall(adapter.writeOff, (markets[k], shares)));
        adapter.writeOff(markets[k], shares);
        ++writeOffs;
        uint128 moved = shares > counted ? counted : shares;
        if (
            adapter.getSupplyShares(markets[k]) != counted - moved
                || adapter.getWrittenOffShares(markets[k]) != writtenOff + moved
        ) ++countsOffTheWriteOffOrRestore;
    }

    function actRestore(uint256 marketSeed, uint256 seed, bool past) public {
        uint256 k = marketSeed % MARKETS;
        uint256 real = adapter.realAssets();
        uint128 counted = adapter.getSupplyShares(markets[k]);
        uint128 writtenOff = adapter.getWrittenOffShares(markets[k]);
        uint128 shares = past ? writtenOff + 1 : uint128(bound(seed, 0, writtenOff));
        adapter.submit(abi.encodeCall(adapter.restore, (markets[k], shares)));
        try adapter.restore(markets[k], shares) {
            if (past) ++restoresAdmittedPastTheWrittenOffShares;
            ++restores;
            if (
                adapter.getSupplyShares(markets[k]) != counted + shares
                    || adapter.getWrittenOffShares(markets[k]) != writtenOff - shares
            ) ++countsOffTheWriteOffOrRestore;
        } catch (bytes memory reason) {
            _rethrowUnless(reason, IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterSharesExceeded.selector);
            if (!past) ++countsOffTheWriteOffOrRestore;
            ++pastRestoresRefused;
            adapter.revoke(abi.encodeCall(adapter.restore, (markets[k], shares)));
        }
        _afterACallThatIsNoExit(real);
    }

    function actGift(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        uint256 real = adapter.realAssets();
        uint128 assets = uint128(bound(seed, 1e15, 20_000e18));
        token0.mint(donor, assets);
        vm.prank(donor);
        try markets[k].lendAssets(assetIsToken0[k], assets, address(adapter)) {
            ++gifts;
        } catch (bytes memory reason) {
            _rethrowUnlessALendRefusal(reason);
        }
        if (adapter.realAssets() != real) ++giftsThatMovedTheValue;
    }

    function actBorrow(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        IUniPoolPair market = markets[k];
        bool side = assetIsToken0[k];
        uint256 real = adapter.realAssets();
        market.updateState();
        int24 tick = _liquidationTick(market, side, int16(int256(1 + seed % 6)));
        (uint256 onTick, uint256 inRange) = market.getAvailableBorrow(tick, side);
        uint256 room = FixedPointMathLib.min(FixedPointMathLib.min(onTick, inRange), 25_000e18);
        if (room >= 1e18) {
            uint128 amount = uint128(bound(seed >> 8, 1e18, room));
            counters[k].mint(marketBorrower, 100 * uint256(amount));
            vm.prank(marketBorrower);
            try market.borrow(
                BorrowParams({
                    isToken0: side,
                    loanParams: LoanParams({
                        amountOut: amount, liquidationTick: tick, maxCollateralIn: type(uint128).max
                    }),
                    owner: marketBorrower,
                    to: marketBorrower,
                    callbackData: ""
                })
            ) {
                ++loans;
            } catch (bytes memory reason) {
                _rethrowAPanic(reason);
            }
        }
        _afterACallThatIsNoExit(real);
    }

    function _liquidationTick(IUniPoolPair market, bool side, int16 margin) internal view returns (int24 tick_) {
        (uint256 reserve0, uint256 reserve1) = market.getReserves();
        uint256 price = side ? reserve1 * WAD / reserve0 : reserve0 * WAD / reserve1;
        uint256 multiplier = side ? market.getInterestMultiplier0() : market.getInterestMultiplier1();
        tick_ = market.calcTickAtPrice(price, multiplier, market.previewYieldAccumulator(side), true)
            + market.getTickBuffer() + margin;
    }

    function actSwap(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        uint256 real = adapter.realAssets();
        bool isToken0Out = seed & 1 == 1;
        (uint256 reserve0, uint256 reserve1) = markets[k].getReserves();
        uint128 amountIn = uint128(bound(seed >> 1, 1e15, (isToken0Out ? reserve1 : reserve0) / 12));
        (address pairToken0, address pairToken1) = _tokensOf(k);
        MockERC20(isToken0Out ? pairToken1 : pairToken0).mint(taker, amountIn);
        vm.prank(taker);
        try markets[k].swap(
            SwapParams({ amountIn: amountIn, amountOut: 0, isToken0Out: isToken0Out, to: taker, callBackData: "" })
        ) {
            ++swaps;
        } catch (bytes memory reason) {
            _rethrowAPanic(reason);
        }
        _settleTheMarket(k);
        _afterACallThatIsNoExit(real);
    }

    function actLiquidate(uint256 marketSeed) public {
        uint256 real = adapter.realAssets();
        _settleTheMarket(marketSeed % MARKETS);
        _afterACallThatIsNoExit(real);
    }

    function actSetRate(uint256 marketSeed, uint256 seed) public {
        uint256 k = marketSeed % MARKETS;
        uint256 real = adapter.realAssets();
        markets[k].updateState();
        _setTheAssetRate(k, seed & 1 == 1 ? HOT_RATE_BPS : CALM_RATE_BPS);
        _afterACallThatIsNoExit(real);
    }

    function actNextBlock(uint256 seed) public {
        uint256 real = adapter.realAssets();
        vm.warp(vm.getBlockTimestamp() + bound(seed, 1 hours, 20 days));
        vm.roll(vm.getBlockNumber() + 1);
        markets[0].updateState();
        markets[1].updateState();
        _afterACallThatIsNoExit(real);
    }

    function _assertTheValueFallsOnlyByAnExitOrAWriteOff() internal view {
        assertEq(fallsOutsideAnExitOrAWriteOff, 0, "realAssets fell across a call that is no exit and no write-off");
        assertEq(giftsThatMovedTheValue, 0, "a position lent to the adapter moved realAssets");
    }

    function _assertTheRecordFollowsThePosition() internal view {
        assertEq(recordsOffThePosition, 0, "the vault's record is not the counted value after a settlement");
        assertEq(idleMovesOffTheAssetsNamed, 0, "the vault's idle cash did not move by the assets named");
        assertEq(
            vault.allocation(adapter.getAdapterId()),
            _recorded(0) + _recorded(1),
            "the adapter's record is not the sum of its pairs' records"
        );
    }

    function _assertTheCountsAreCoveredAndNothingRests() internal view {
        assertEq(countsOffTheWriteOffOrRestore, 0, "a write-off or a restore moved the counts by another amount");
        assertEq(restoresAdmittedPastTheWrittenOffShares, 0, "a restore past the written-off shares was admitted");
        for (uint256 k; k < MARKETS; ++k) {
            (uint256 shares,) = _position(k);
            assertLe(
                uint256(adapter.getSupplyShares(markets[k])) + adapter.getWrittenOffShares(markets[k]),
                shares,
                "the counts exceed the adapter's position"
            );
            assertEq(token0.allowance(address(adapter), address(markets[k])), 0, "an allowance to a pair is left");
        }
        assertEq(token0.balanceOf(address(adapter)), 0, "the asset rests in the adapter");
        assertEq(token0.allowance(address(adapter), address(vault)), type(uint256).max, "the vault's pull allowance");
    }

    function _assertTheListIsTheRecordedPairsAndTheirCountedValue() internal view {
        IUniPoolPair[] memory listed = adapter.getPairs();
        assertLe(listed.length, MARKETS, "a pair is listed twice");
        if (listed.length == MARKETS) assertTrue(address(listed[0]) != address(listed[1]), "a pair is listed twice");
        uint256 low;
        uint256 high;
        uint256 deliverable;
        for (uint256 k; k < MARKETS; ++k) {
            assertEq(_listed(k), _recorded(k) != 0, "a pair is listed exactly while the vault records it");
            if (!_listed(k)) continue;
            (uint256 value, bool exact) = _countedValue(k);
            low += value;
            high += exact ? value : value + 1;
            uint256 pairDeliverable = adapter.deliverableAssets(markets[k]);
            assertLe(pairDeliverable, exact ? value : value + 1, "a pair delivers more than its counted value");
            deliverable += pairDeliverable;
        }
        uint256 real = adapter.realAssets();
        assertGe(real, low, "realAssets is under the counted value of the listed pairs");
        assertLe(real, high, "realAssets is over the counted value of the listed pairs");
        assertEq(adapter.deliverableAssets(), deliverable, "the summed deliverable is not the listed pairs'");
    }

    function _assertExitsFollowTheDeliverable() internal view {
        assertEq(
            exitsRefusedWithinTheDeliverable,
            0,
            string.concat("an exit within the deliverable was refused: ", vm.toString(bytes32(lastExitRefusal)))
        );
        assertEq(exitsAdmittedAboveTheDeliverable, 0, "an exit above the deliverable was admitted");
        assertEq(refusedExitsThatMovedTheCount, 0, "a refused exit moved the count or the record");
    }

    function invariant_realAssetsFallsOnlyByAnExitOrAWriteOffAndAGiftNeverMovesIt() public view {
        _assertTheValueFallsOnlyByAnExitOrAWriteOff();
    }

    function invariant_theVaultsRecordIsTheCountedValueAfterEverySettlementAndItsIdleCashMovesByTheAssetsNamed()
        public
        view
    {
        _assertTheRecordFollowsThePosition();
    }

    function invariant_theCountsNeverExceedThePositionAndNothingRestsInTheAdapter() public view {
        _assertTheCountsAreCoveredAndNothingRests();
    }

    function invariant_theListHoldsExactlyThePairsTheVaultRecordsAndRealAssetsIsTheirCountedValue() public view {
        _assertTheListIsTheRecordedPairsAndTheirCountedValue();
    }

    function invariant_anExitWithinTheDeliverableIsAdmittedAndOneAboveItIsRefusedWhole() public view {
        _assertExitsFollowTheDeliverable();
    }

    function _assertEveryProperty() internal view {
        _assertTheValueFallsOnlyByAnExitOrAWriteOff();
        _assertTheRecordFollowsThePosition();
        _assertTheCountsAreCoveredAndNothingRests();
        _assertTheListIsTheRecordedPairsAndTheirCountedValue();
        _assertExitsFollowTheDeliverable();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_adapterCampaign_aFixedTourOfEveryActionKeepsEveryProperty() public {
        actDeposit(200_000e18);
        actAllocate(0, 150_000e18);
        actAllocate(1, 100_000e18);
        _assertEveryProperty();

        actGift(0, 5000e18);
        actBorrow(0, uint256(20_000e18) << 8);
        actBorrow(1, uint256(20_000e18) << 8);
        actNextBlock(10 days);
        uint256 recordedBefore = _recorded(0);
        actAllocate(0, 0);
        assertGt(_recorded(0), recordedBefore, "a settlement books the interest of ten days");
        actSwap(0, uint256(10_000e18) << 1);
        actSwap(1, uint256(10_000e18) << 1 | 1);
        actSetRate(0, 1);
        actNextBlock(20 days);
        actLiquidate(0);
        actSetRate(0, 0);
        assertGt(liquidations, 0, "the hot rate brought a loan to liquidation");
        _assertEveryProperty();

        actDeallocate(0, 40_000e18, false);
        actDeallocate(0, 0, true);
        actForceDeallocate(1, 10_000e18);
        _assertEveryProperty();

        actWriteOff(0, adapter.getSupplyShares(markets[0]) / 4);
        actRestore(0, adapter.getWrittenOffShares(markets[0]), false);
        actRestore(0, 0, true);
        _assertEveryProperty();

        uint128 everyShare = adapter.getSupplyShares(markets[1]);
        actWriteOff(1, everyShare);
        assertEq(adapter.getPairs().length, 2, "a pair written off whole stays listed until it is settled");
        actDeallocate(1, 0, false);
        assertEq(adapter.getPairs().length, 1, "the settlement drops it");
        actRestore(1, everyShare, false);
        (uint256 kept,) = _countedValue(0);
        assertGe(adapter.realAssets(), kept, "the pair still listed is valued");
        assertLe(adapter.realAssets(), kept + 1, "a restored pair that was dropped is not valued yet");
        actAllocate(1, 0);
        assertEq(adapter.getPairs().length, 2, "the next allocation lists and values it again");
        actWithdraw(1000e18);
        _assertEveryProperty();

        assertEq(deposits, 3, "deposits");
        assertEq(allocations, 6, "allocations");
        assertEq(gifts, 1, "gifts");
        assertEq(loans, 2, "loans");
        assertEq(swaps, 2, "swaps");
        assertEq(deallocations, 2, "deallocations");
        assertEq(overExitsRefused, 1, "exits refused above the deliverable");
        assertEq(forcedExits, 1, "forced exits");
        assertEq(writeOffs, 2, "write-offs");
        assertEq(restores, 2, "restores");
        assertEq(pastRestoresRefused, 1, "restores refused past the written-off shares");
        assertEq(listAdds, 3, "pairs listed");
        assertEq(listDrops, 1, "pairs dropped");
        assertEq(withdrawals, 1, "withdrawals");
    }
}
