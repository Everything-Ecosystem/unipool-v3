// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolRouterUtils as RouterUtils } from "../../../src/UniPoolRouter/libraries/UniPoolRouterUtils.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolPairCore } from "../../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolQuoter } from "../../../src/interfaces/IUniPoolQuoter.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import { UniPoolFactoryUtils as FactoryUtils } from "../../../src/libraries/UniPoolFactoryUtils.sol";
import {
    UniPoolLiquidityPositionManagerUtils as PositionManagerUtils
} from "../../../src/libraries/UniPoolLiquidityPositionManagerUtils.sol";
import { UniPoolPairState as State } from "../../../src/libraries/UniPoolPairState.sol";
import { UniPoolPairUtils as Utils } from "../../../src/libraries/UniPoolPairUtils.sol";
import { UniPoolQuoterUtils as QuoterUtils } from "../../../src/libraries/UniPoolQuoterUtils.sol";

contract StorageSlotDerivationHarness {
    address internal constant FLASH_TOKEN = address(0xF1A5);
    uint256 internal constant FLASH_AMOUNT = 0xA11;
    address internal constant ACTOR = address(0xAC7);

    function pairMainSlot() external pure returns (bytes32 slot_) {
        IUniPoolPairCore.Storage storage s = Utils._getMainStorage();
        assembly ("memory-safe") {
            slot_ := s.slot
        }
    }

    function factoryMainSlot() external pure returns (bytes32 slot_) {
        IUniPoolFactory.Storage storage s = FactoryUtils._getMainStorage();
        assembly ("memory-safe") {
            slot_ := s.slot
        }
    }

    function quoterMainSlot() external pure returns (bytes32 slot_) {
        IUniPoolQuoter.Storage storage s = QuoterUtils._getMainStorage();
        assembly ("memory-safe") {
            slot_ := s.slot
        }
    }

    function routerMainSlot() external pure returns (bytes32 slot_) {
        IUniPoolRouter.Storage storage s = RouterUtils._getMainStorage();
        assembly ("memory-safe") {
            slot_ := s.slot
        }
    }

    function positionManagerMainSlot() external pure returns (bytes32 slot_) {
        IUniPoolLiquidityPositionManager.Storage storage s = PositionManagerUtils._getMainStorage();
        assembly ("memory-safe") {
            slot_ := s.slot
        }
    }

    function writeEveryPairTransientThenLoad(bytes32[6] calldata slots) external returns (uint256[6] memory words_) {
        assembly ("memory-safe") {
            tstore(calldataload(add(slots, 0x80)), 0x200)
            tstore(calldataload(add(slots, 0xa0)), 0x100)
        }
        Utils._setFlashOutstanding(FLASH_TOKEN, FLASH_AMOUNT);
        Utils._setActor(ACTOR);
        Utils._setParked(false, true);
        Utils._markDebtBooked(true);
        State._tagSync(0x5a);
        for (uint256 i; i < slots.length; ++i) {
            bytes32 slot = slots[i];
            uint256 word;
            assembly ("memory-safe") {
                word := tload(slot)
            }
            words_[i] = word;
        }
    }

    function storeEveryPairTransientThenRead(bytes32[5] calldata slots)
        external
        returns (uint256 flashOut_, address actor_, bool parked0_, bool parked1_, bool booked1_)
    {
        assembly ("memory-safe") {
            tstore(calldataload(slots), 0xF1A5)
            tstore(calldataload(add(slots, 0x20)), 0xA11)
            tstore(calldataload(add(slots, 0x40)), 0xAC7)
            tstore(calldataload(add(slots, 0x60)), 2)
            tstore(calldataload(add(slots, 0x80)), 2)
        }
        flashOut_ = Utils._flashOutstanding(FLASH_TOKEN);
        actor_ = Utils._actor();
        parked0_ = Utils._parked(true);
        parked1_ = Utils._parked(false);
        booked1_ = Utils._debtBookedOn(false);
    }
}

contract StorageSlotDerivationTest is Test {
    StorageSlotDerivationHarness internal harness;

    function setUp() public {
        harness = new StorageSlotDerivationHarness();
    }

    function _erc7201(string memory id) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff));
    }

    function _transient(string memory name) internal pure returns (bytes32 slot_) {
        slot_ = keccak256(bytes(string.concat("unipool-v3.transient.", name)));
    }

    function _pushes(bytes memory code, bytes32 word) internal pure returns (bool found_) {
        uint256 n = code.length;
        for (uint256 i; i + 33 <= n; ++i) {
            if (uint8(code[i]) != 0x7f) continue;
            bytes32 immediate;
            assembly ("memory-safe") {
                immediate := mload(add(add(code, 0x21), i))
            }
            if (immediate == word) return true;
        }
    }

    function _assertPushedBy(string memory artifact, string memory name, bytes32 slot) internal view {
        assertTrue(_pushes(vm.getDeployedCode(artifact), slot), string.concat(artifact, " uses ", name));
    }

    function test_mainSlots_areTheErc7201SlotsOfTheirNamespaces() public view {
        assertEq(harness.pairMainSlot(), _erc7201("UniPoolPair.storage.main"), "pair");
        assertEq(harness.factoryMainSlot(), _erc7201("UniPoolFactory.storage.main"), "factory");
        assertEq(harness.quoterMainSlot(), _erc7201("UniPoolQuoter.storage.main"), "quoter");
        assertEq(harness.routerMainSlot(), _erc7201("UniPoolRouter.storage.main"), "router");
        assertEq(
            harness.positionManagerMainSlot(),
            _erc7201("UniPoolLiquidityPositionManager.storage.main"),
            "liquidity position manager"
        );
    }

    function test_mainSlots_ofTheTokensAreTheErc7201SlotsOfTheirNamespaces() public view {
        _assertPushedBy("UniPoolLPToken.sol:UniPoolLPToken", "its main slot", _erc7201("UniPoolLPToken.storage.main"));
        _assertPushedBy(
            "UniPoolSupplyToken.sol:UniPoolSupplyToken", "its main slot", _erc7201("UniPoolSupplyToken.storage.main")
        );
    }

    function test_pairTransientSlots_writersStoreAtTheHashesOfTheirNames() public {
        bytes32[6] memory slots = [
            _transient("flash-out-token"),
            _transient("flash-out-amount"),
            _transient("actor"),
            _transient("parked"),
            _transient("debt-booked"),
            _transient("sync-dirty-bitmap")
        ];
        uint256[6] memory words = harness.writeEveryPairTransientThenLoad(slots);
        assertEq(words[0], 0xF1A5, "the flash-out token");
        assertEq(words[1], 0xA11, "the flash-out amount");
        assertEq(words[2], 0xAC7, "the actor");
        assertEq(words[3], 2, "the parked verdict");
        assertEq(words[4], 0x201, "the debt-booked bits, ORed into the slot's word");
        assertEq(words[5], 0x15a, "the sync bitmap, ORed into the slot's word");
    }

    function test_pairTransientSlots_readersLoadFromTheHashesOfTheirNames() public {
        bytes32[5] memory slots = [
            _transient("flash-out-token"),
            _transient("flash-out-amount"),
            _transient("actor"),
            _transient("parked"),
            _transient("debt-booked")
        ];
        (uint256 flashOut, address actor, bool parked0, bool parked1, bool booked1) =
            harness.storeEveryPairTransientThenRead(slots);
        assertEq(flashOut, 0xA11, "the flash-out amount of the flash-out token");
        assertEq(actor, address(0xAC7), "the actor");
        assertFalse(parked0, "token0 not parked");
        assertTrue(parked1, "token1 parked");
        assertTrue(booked1, "token1 debt booked");
    }

    function test_privateTransientSlots_areTheHashesOfTheirNames() public view {
        _assertPushedBy("UniPoolPairState.sol:UniPoolPairState", "accrual-band-spot", _transient("accrual-band-spot"));
        _assertPushedBy("UniPoolPairPriceEma.sol:UniPoolPairPriceEma", "spot-cache-key", _transient("spot-cache-key"));
        _assertPushedBy(
            "UniPoolPairPriceEma.sol:UniPoolPairPriceEma", "spot-cache-status", _transient("spot-cache-status")
        );
        _assertPushedBy("UniPoolPairPriceEma.sol:UniPoolPairPriceEma", "spot-cache-d", _transient("spot-cache-d"));
        _assertPushedBy("UniPoolPairPriceEma.sol:UniPoolPairPriceEma", "spot-cache-getp", _transient("spot-cache-getp"));
        _assertPushedBy(
            "UniPoolPairLimitOrderExit.sol:UniPoolPairLimitOrderExit",
            "order-exit-recipient",
            _transient("order-exit-recipient")
        );
        _assertPushedBy("UniPoolPairFlash.sol:UniPoolPairFlash", "flash-active", _transient("flash-active"));
        _assertPushedBy(
            "UniPoolCapacityModelCurve.sol:UniPoolCapacityModelCurve", "capacity-hints", _transient("capacity-hints")
        );
        _assertPushedBy(
            "UniPoolSupplyToken.sol:UniPoolSupplyToken", "supply-token.payer", _transient("supply-token.payer")
        );
        _assertPushedBy("UniPoolLib.sol:UniPoolLib", "router-pair-call", _transient("router-pair-call"));
        _assertPushedBy("UniPoolLib.sol:UniPoolLib", "router-flash-marker", _transient("router-flash-marker"));
    }
}
