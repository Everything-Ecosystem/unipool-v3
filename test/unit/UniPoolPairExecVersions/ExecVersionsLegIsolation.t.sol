// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Test } from "forge-std/Test.sol";

import { UniPoolPairExecVersions as ExecVersions } from "../../../src/libraries/UniPoolPairExecVersions.sol";
import { ExecVersionsHarness } from "./ExecVersionsSlot.t.sol";

contract ExecVersionsLegIsolationTest is Test {
    struct Leg {
        bool isToken0;
        int24 tick;
        bool isLent;
        uint256 version;
        uint8 tag;
    }

    ExecVersionsHarness internal harness;

    function setUp() public {
        harness = new ExecVersionsHarness();
    }

    function test_bump_clearsATaggedLegAndKeepsTheOtherThreeLegsAndTheNeighbouringSlots() public {
        int24[3] memory evens = [int24(-2), int24(0), int24(10)];
        for (uint256 e; e < evens.length; ++e) {
            Leg[] memory legs = _writeAround(evens[e]);
            for (uint256 j; j < 4; ++j) {
                uint256 snap = vm.snapshotState();
                Leg memory target = legs[4 + j];
                harness.bump(target.isToken0, target.tick, target.isLent);
                (uint232 version, uint8 tag) = harness.read(target.isToken0, target.tick, target.isLent);
                assertEq(version, target.version + 1, "a bump moves its leg to the next version");
                assertEq(tag, 0, "a bump clears its leg's set tag");
                _assertAllBut(legs, 4 + j, "a bump writes only its own leg");
                vm.revertToState(snap);
            }
        }
    }

    function test_setTag_writesOnlyItsOwnLegOfASharedSlot() public {
        int24[3] memory evens = [int24(-2), int24(0), int24(10)];
        uint8[3] memory retags = [uint8(0), uint8(0xF), uint8(0x6)];
        for (uint256 e; e < evens.length; ++e) {
            Leg[] memory legs = _writeAround(evens[e]);
            for (uint256 j; j < 4; ++j) {
                for (uint256 r; r < retags.length; ++r) {
                    uint256 snap = vm.snapshotState();
                    Leg memory target = legs[4 + j];
                    harness.setTag(target.isToken0, target.tick, target.isLent, retags[r]);
                    (uint232 version, uint8 tag) = harness.read(target.isToken0, target.tick, target.isLent);
                    assertEq(version, target.version, "a tag write keeps its leg's version");
                    assertEq(tag, retags[r], "a tag write sets its leg's tag");
                    _assertAllBut(legs, 4 + j, "a tag write touches only its own leg");
                    vm.revertToState(snap);
                }
            }
        }
    }

    function test_bump_toTheLastVersionStaysInsideItsLeg() public {
        Leg[] memory legs = _writeAround(-2);
        for (uint256 j; j < 4; ++j) {
            uint256 snap = vm.snapshotState();
            Leg memory target = legs[4 + j];
            harness.bumpFrom(target.isToken0, target.tick, target.isLent, ExecVersions.MAX_VERSION - 1);
            (uint232 version, uint8 tag) = harness.read(target.isToken0, target.tick, target.isLent);
            assertEq(version, ExecVersions.MAX_VERSION, "the last version fills its leg's sixty bits");
            assertEq(tag, 0, "and leaves its tag clear");
            _assertAllBut(legs, 4 + j, "a full-width version stays inside its own leg");
            vm.revertToState(snap);
        }
    }

    function _writeAround(int24 even) internal returns (Leg[] memory legs_) {
        legs_ = new Leg[](16);
        int24[3] memory firsts = [even - 2, even, even + 2];
        uint8[4] memory tags = [uint8(0x9), uint8(0x6), uint8(0xA), uint8(0x5)];
        uint256 n;
        for (uint256 s; s < 3; ++s) {
            for (uint256 i; i < 4; ++i) {
                legs_[n] = Leg({
                    isToken0: true,
                    tick: firsts[s] + (i < 2 ? int24(0) : int24(1)),
                    isLent: i % 2 == 0,
                    version: (ExecVersions.MAX_VERSION >> (1 + n)) - n,
                    tag: tags[(i + s) % 4]
                });
                ++n;
            }
        }
        for (uint256 i; i < 4; ++i) {
            legs_[n] = Leg({
                isToken0: false,
                tick: even + (i < 2 ? int24(0) : int24(1)),
                isLent: i % 2 == 0,
                version: 0xA5A5 + n,
                tag: tags[3 - i]
            });
            ++n;
        }
        for (uint256 k; k < legs_.length; ++k) {
            Leg memory leg = legs_[k];
            harness.bumpFrom(leg.isToken0, leg.tick, leg.isLent, leg.version - 1);
            harness.setTag(leg.isToken0, leg.tick, leg.isLent, leg.tag);
        }
        _assertAllBut(legs_, type(uint256).max, "every leg reads as written");
    }

    function _assertAllBut(Leg[] memory legs, uint256 skip, string memory what) internal view {
        for (uint256 k; k < legs.length; ++k) {
            if (k == skip) continue;
            Leg memory leg = legs[k];
            (uint232 version, uint8 tag) = harness.read(leg.isToken0, leg.tick, leg.isLent);
            assertEq(version, leg.version, string.concat(what, ": version"));
            assertEq(tag, leg.tag, string.concat(what, ": tag"));
        }
    }
}
