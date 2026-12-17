// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";

import { UniPoolMorphoSupplyAdapter } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapter.sol";
import { UniPoolMorphoSupplyAdapterFactory } from "../../../src/adapters/morpho/UniPoolMorphoSupplyAdapterFactory.sol";
import { IMorphoVaultV2 } from "../../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { MockERC20 } from "../../integration/UniPoolPairOrders.t.sol";
import { UniPoolPairSupplyExitDriver } from "../../integration/UniPoolPairSupplyExitDriver.t.sol";
import { deployUniPoolMorphoSupplyAdapterFactory } from "../../utils/MorphoSupplyAdapter.sol";
import { createOpenPair } from "../../utils/OpenPair.sol";
import { MockMorphoVaultV2 } from "./MockMorphoVaultV2.sol";

contract UniPoolMorphoSupplyAdapterPairListTest is UniPoolPairSupplyExitDriver {
    uint128 internal constant GENESIS = 1_000_000e18;
    uint256 internal constant HALF_A_TRANSACTIONS_GAS = 1 << 23;

    address internal curator = address(0xC04A);

    MockMorphoVaultV2 internal vault;
    UniPoolMorphoSupplyAdapter internal adapter;
    IUniPoolPair internal p;

    function setUp() public override {
        super.setUp();
        vault = new MockMorphoVaultV2(address(token0), curator);
        UniPoolMorphoSupplyAdapterFactory adapterFactory =
            deployUniPoolMorphoSupplyAdapterFactory(factory, IMorphoVaultV2Factory(makeAddr("vaultFactory")), 0);
        adapter = UniPoolMorphoSupplyAdapter(address(adapterFactory.createAdapter(IMorphoVaultV2(address(vault)))));
        p = IUniPoolPair(address(pair));
        token0.mint(address(vault), 10_000_000e18);
    }

    function _newPair() internal returns (IUniPoolPair other_) {
        MockERC20 counter = new MockERC20("Counter", "CTR");
        counter.mint(owner, GENESIS);
        counter.approve(address(factory), GENESIS);
        token0.mint(owner, GENESIS);
        (address low, address high) = address(counter) < address(token0)
            ? (address(counter), address(token0))
            : (address(token0), address(counter));
        (other_,) = createOpenPair(factory, low, high, 10_000, GENESIS, GENESIS, lp);
    }

    function _allocate(IUniPoolPair target, uint256 assets) internal {
        vault.allocate(adapter, abi.encode(target), assets);
    }

    function _deallocate(IUniPoolPair target, uint256 assets) internal {
        vault.deallocate(adapter, abi.encode(target), assets);
    }

    function _valueOn(IUniPoolPair target) internal view returns (uint256 value_) {
        (IERC20 pairToken0,) = target.getTokens();
        (,, value_) = target.getSupplyPosition(address(adapter), address(pairToken0) == address(token0));
    }

    function _empty(IUniPoolPair target) internal {
        _deallocate(target, _valueOn(target));
        assertEq(_valueOn(target), 0, "the position is closed");
    }

    function _list(IUniPoolPair a) internal pure returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](1);
        list_[0] = a;
    }

    function _list(IUniPoolPair a, IUniPoolPair b) internal pure returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](2);
        (list_[0], list_[1]) = (a, b);
    }

    function _list(IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) internal pure returns (IUniPoolPair[] memory list_) {
        list_ = new IUniPoolPair[](3);
        (list_[0], list_[1], list_[2]) = (a, b, c);
    }

    function _assertListedAndValued(IUniPoolPair[] memory expected) internal view {
        IUniPoolPair[] memory listed = adapter.getPairs();
        assertEq(listed.length, expected.length, "the list length");
        uint256 sum;
        uint256 deliverable;
        for (uint256 i; i < expected.length; ++i) {
            assertEq(address(listed[i]), address(expected[i]), "the list order");
            uint256 value = _valueOn(expected[i]);
            assertGt(value, 0, "a listed pair holds a position");
            assertEq(vault.allocation(adapter.getPairId(expected[i])), value, "the vault's record of the pair");
            sum += value;
            deliverable += adapter.deliverableAssets(expected[i]);
        }
        assertEq(adapter.realAssets(), sum, "realAssets is the sum over the listed pairs");
        assertEq(adapter.deliverableAssets(), deliverable, "deliverableAssets is the sum over the listed pairs");
        assertEq(vault.allocation(adapter.getAdapterId()), sum, "the vault's record of the adapter");
    }

    function _three() internal returns (IUniPoolPair a_, IUniPoolPair b_, IUniPoolPair c_) {
        (a_, b_, c_) = (p, _newPair(), _newPair());
        _allocate(a_, 10_000e18);
        _allocate(b_, 5000e18);
        _allocate(c_, 2500e18);
        _assertListedAndValued(_list(a_, b_, c_));
    }

    function test_deallocate_droppingTheFirstOfTwoPairsKeepsTheSecondListedAndValued() public {
        IUniPoolPair second = _newPair();
        _allocate(p, 10_000e18);
        _allocate(second, 5000e18);
        _assertListedAndValued(_list(p, second));

        _empty(p);

        _assertListedAndValued(_list(second));
        assertEq(adapter.realAssets(), 5000e18, "the second pair's position is the whole of realAssets");
        assertEq(adapter.deliverableAssets(p), 0, "the dropped pair delivers nothing");
        assertEq(vault.allocation(adapter.getPairId(p)), 0, "the vault's record of the dropped pair");
        assertTrue(adapter.getPairInfo(p).known, "a dropped pair stays admitted");

        _deallocate(second, 2000e18);
        _assertListedAndValued(_list(second));
        assertEq(adapter.realAssets(), 3000e18, "the second pair is still valued after its own partial exit");
    }

    function test_allocate_intoADroppedPairAppendsItBehindThePairsStillListed() public {
        IUniPoolPair second = _newPair();
        _allocate(p, 10_000e18);
        _allocate(second, 5000e18);
        _empty(p);

        _allocate(p, 1234e18);

        _assertListedAndValued(_list(second, p));
    }

    function test_deallocate_droppingTheMiddleOfThreePairsMovesTheLastIntoItsSlot() public {
        (IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) = _three();

        _empty(b);

        _assertListedAndValued(_list(a, c));
    }

    function test_deallocate_droppingTheFirstOfThreePairsMovesTheLastIntoItsSlot() public {
        (IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) = _three();

        _empty(a);

        _assertListedAndValued(_list(c, b));
    }

    function test_deallocate_droppingTheLastOfThreePairsKeepsTheOthersInPlace() public {
        (IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) = _three();

        _empty(c);

        _assertListedAndValued(_list(a, b));
    }

    function test_deallocate_droppingEveryPairOneByOneEmptiesTheListAndRealAssets() public {
        (IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) = _three();

        _empty(a);
        _assertListedAndValued(_list(c, b));
        _empty(c);
        _assertListedAndValued(_list(b));
        _empty(b);

        assertEq(adapter.getPairs().length, 0, "the list is empty");
        assertEq(adapter.realAssets(), 0, "nothing is valued");
        assertEq(adapter.deliverableAssets(), 0, "nothing is deliverable");
        assertEq(vault.allocation(adapter.getAdapterId()), 0, "the vault's record of the adapter");
    }

    function test_deallocate_ofAPartOfTheFirstPairLeavesTheListAsItWas() public {
        (IUniPoolPair a, IUniPoolPair b, IUniPoolPair c) = _three();

        _deallocate(a, 9999e18);

        _assertListedAndValued(_list(a, b, c));
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_allocate_fillsTheListToItsLimitWithRealPairs_andValuingTheFullListCostsUnderHalfATransactionsGas()
        public
    {
        uint256 limit = adapter.getMaxPairs();
        IUniPoolPair[] memory pairs = new IUniPoolPair[](limit);
        pairs[0] = p;
        _allocate(p, 1000e18);
        for (uint256 i = 1; i < limit; ++i) {
            pairs[i] = _newPair();
            _allocate(pairs[i], 1000e18 + i * 1e18);
        }
        _assertListedAndValued(pairs);

        uint256 gasBefore = gasleft();
        uint256 real = adapter.realAssets();
        uint256 used = gasBefore - gasleft();
        assertEq(real, limit * 1000e18 + (limit * (limit - 1) / 2) * 1e18, "every real pair is valued");
        assertLt(used, HALF_A_TRANSACTIONS_GAS, "valuing a full list costs over half of what a transaction may spend");

        IUniPoolPair extra = _newPair();
        vm.expectRevert(IUniPoolMorphoSupplyAdapter.UniPoolMorphoSupplyAdapterPairLimitReached.selector);
        vault.allocate(adapter, abi.encode(extra), 1000e18);

        _empty(p);
        IUniPoolPair[] memory listed = adapter.getPairs();
        assertEq(listed.length, limit - 1, "the dropped pair left the list");
        assertEq(address(listed[0]), address(pairs[limit - 1]), "the last pair took the first slot");

        _allocate(extra, 1000e18);
        listed = adapter.getPairs();
        assertEq(listed.length, limit, "the freed slot is taken");
        assertEq(address(listed[limit - 1]), address(extra), "the new pair is appended");
    }
}
