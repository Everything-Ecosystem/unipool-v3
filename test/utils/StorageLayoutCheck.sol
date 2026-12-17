// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

uint256 constant PROBE_ID = 0x1d;
address constant PROBE_OWNER = address(0xA11CE);
int24 constant PROBE_TICK = -7;

interface IStorageLayoutProbe {
    error UnknownMember(bytes32 member);

    function clear(bytes32 member) external;

    function clearAll() external;

    function slotOf(bytes32 member) external view returns (uint256 slot_);

    function size() external view returns (uint256 slots_);
}

abstract contract FlatStorageLayoutProbe is IStorageLayoutProbe {
    function slotOf(bytes32 member) external pure returns (uint256 slot_) {
        revert UnknownMember(member);
    }
}

contract WholeStructDeleteProbe {
    struct Padded {
        uint64 low;
        uint64 high;
    }

    Padded internal _padded;

    function clear() external {
        delete _padded;
    }
}

abstract contract StorageLayoutCheck is Test {
    bytes32 private constant FULL = bytes32(type(uint256).max);

    address private _probe;
    address private _wholeStructDeleteProbe;
    bool private _wholeStructDeleteZeroesPadding;
    string private _label;
    uint256 private _layout;
    mapping(uint256 layout => mapping(uint256 slot => uint256 mask)) private _occupied;
    mapping(uint256 layout => uint256[] slots) private _nestedFrom;
    mapping(uint256 layout => uint256[] slots) private _nestedTo;
    mapping(uint256 layout => mapping(uint256 slot => bool)) private _isDynamic;

    function _open(IStorageLayoutProbe probe, string memory label) internal {
        _probe = address(probe);
        _label = label;
        ++_layout;
    }

    function _value(bytes32 member, uint256 slot, uint256 offset, uint256 width) internal {
        _assertClears(member, slot, offset, width);
        _occupied[_layout][slot] |= _mask(offset, width);
    }

    function _words(bytes32 member, uint256 slot, uint256 count) internal {
        for (uint256 i; i < count; ++i) {
            vm.store(_probe, bytes32(slot + i), FULL);
        }
        (uint256 lowest, uint256 highest) = _clear(member);
        assertEq(lowest, slot, _message(member, "slot"));
        assertEq(highest - lowest + 1, count, _message(member, "length in slots"));
        for (uint256 i; i < count; ++i) {
            assertEq(vm.load(_probe, bytes32(slot + i)), bytes32(0), _message(member, "word width"));
            _occupied[_layout][slot + i] = type(uint256).max;
        }
    }

    function _nested(bytes32 member, uint256 slot, uint256 slots) internal {
        assertEq(IStorageLayoutProbe(_probe).slotOf(member), slot, _message(member, "slot"));
        _nestedFrom[_layout].push(slot);
        _nestedTo[_layout].push(slot + slots);
    }

    function _mapping(bytes32 member, uint256 entry, uint256 entrySlots, uint256 entryWidth) internal {
        for (uint256 i; i < entrySlots; ++i) {
            vm.store(_probe, bytes32(entry + i), FULL);
        }
        (uint256 lowest, uint256 highest) = _clear(member);
        assertEq(lowest, entry, _message(member, "entry slot"));
        assertEq(highest - lowest + 1, entrySlots, _message(member, "entry size in slots"));
        uint256 width = _width(~uint256(vm.load(_probe, bytes32(entry))));
        if (_aWholeStructDeleteZeroesPadding()) assertGe(width, entryWidth, _message(member, "entry width"));
        else assertEq(width, entryWidth, _message(member, "entry width"));
        for (uint256 i; i < entrySlots; ++i) {
            vm.store(_probe, bytes32(entry + i), 0);
        }
    }

    function _element(bytes32 member, uint256 slot, uint256 offset, uint256 width) internal {
        _assertClears(member, slot, offset, width);
    }

    function _dynamic(bytes32 member, uint256 slot) internal {
        vm.store(_probe, bytes32(slot), bytes32(uint256(1)));
        (uint256 lowest,) = _clear(member);
        assertEq(lowest, slot, _message(member, "slot"));
        assertEq(vm.load(_probe, bytes32(slot)), bytes32(0), _message(member, "length word"));
        _occupied[_layout][slot] = type(uint256).max;
        _isDynamic[_layout][slot] = true;
    }

    function _close(uint256 slots) internal {
        assertEq(IStorageLayoutProbe(_probe).size(), slots, string.concat(_label, " size in slots"));
        for (uint256 slot; slot < slots; ++slot) {
            vm.store(_probe, bytes32(slot), _isDynamic[_layout][slot] ? bytes32(uint256(1)) : FULL);
        }
        IStorageLayoutProbe(_probe).clearAll();
        uint256[] storage from = _nestedFrom[_layout];
        uint256[] storage to = _nestedTo[_layout];
        bool paddingZeroed = _aWholeStructDeleteZeroesPadding();
        uint256 next;
        for (uint256 slot; slot < slots; ++slot) {
            if (next < from.length && slot == from[next]) {
                slot = to[next++] - 1;
                continue;
            }
            uint256 listed = _occupied[_layout][slot];
            uint256 held = ~uint256(vm.load(_probe, bytes32(slot)));
            assertEq(
                bytes32(paddingZeroed ? held & listed : held),
                bytes32(listed),
                string.concat(_label, " slot ", vm.toString(slot), " bytes held by the listed members")
            );
        }
    }

    function _at(uint256 slot, uint256 key) internal pure returns (uint256 entry_) {
        entry_ = uint256(keccak256(abi.encode(key, slot)));
    }

    function _at(uint256 slot, int256 key) internal pure returns (uint256 entry_) {
        entry_ = uint256(keccak256(abi.encode(key, slot)));
    }

    function _at(uint256 slot, address key) internal pure returns (uint256 entry_) {
        entry_ = uint256(keccak256(abi.encode(key, slot)));
    }

    function _at(uint256 slot, bool key) internal pure returns (uint256 entry_) {
        entry_ = uint256(keccak256(abi.encode(key, slot)));
    }

    function _aWholeStructDeleteZeroesPadding() private returns (bool zeroes_) {
        if (_wholeStructDeleteProbe == address(0)) {
            WholeStructDeleteProbe probe = new WholeStructDeleteProbe();
            vm.store(address(probe), bytes32(0), FULL);
            probe.clear();
            _wholeStructDeleteProbe = address(probe);
            _wholeStructDeleteZeroesPadding = vm.load(address(probe), bytes32(0)) == bytes32(0);
        }
        zeroes_ = _wholeStructDeleteZeroesPadding;
    }

    function _assertClears(bytes32 member, uint256 slot, uint256 offset, uint256 width) private {
        vm.store(_probe, bytes32(slot), FULL);
        (uint256 lowest, uint256 highest) = _clear(member);
        assertEq(lowest, slot, _message(member, "slot"));
        assertEq(highest, slot, _message(member, "slot"));
        uint256 cleared = ~uint256(vm.load(_probe, bytes32(slot)));
        assertEq(_offset(cleared), offset, _message(member, "offset"));
        assertEq(_width(cleared), width, _message(member, "width"));
        assertEq(cleared, _mask(offset, width), _message(member, "bytes"));
        vm.store(_probe, bytes32(slot), 0);
    }

    function _clear(bytes32 member) private returns (uint256 lowest_, uint256 highest_) {
        vm.record();
        IStorageLayoutProbe(_probe).clear(member);
        (, bytes32[] memory writes) = vm.accesses(_probe);
        assertGt(writes.length, 0, _message(member, "writes"));
        lowest_ = type(uint256).max;
        for (uint256 i; i < writes.length; ++i) {
            uint256 slot = uint256(writes[i]);
            if (slot < lowest_) lowest_ = slot;
            if (slot > highest_) highest_ = slot;
        }
    }

    function _message(bytes32 member, string memory what) private view returns (string memory message_) {
        uint256 length;
        while (length < 32 && member[length] != 0) {
            ++length;
        }
        bytes memory name = new bytes(length);
        for (uint256 i; i < length; ++i) {
            name[i] = member[i];
        }
        message_ = string.concat(_label, ".", string(name), " ", what);
    }

    function _mask(uint256 offset, uint256 width) private pure returns (uint256 mask_) {
        mask_ = width == 32 ? type(uint256).max : ((1 << (8 * width)) - 1) << (8 * offset);
    }

    function _offset(uint256 bits) private pure returns (uint256 offset_) {
        while (offset_ < 32 && (bits >> (8 * offset_)) & 0xff == 0) {
            ++offset_;
        }
    }

    function _width(uint256 bits) private pure returns (uint256 width_) {
        for (uint256 i; i < 32; ++i) {
            if ((bits >> (8 * i)) & 0xff != 0) ++width_;
        }
    }
}
