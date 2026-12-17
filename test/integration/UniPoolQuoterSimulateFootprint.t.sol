// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { Vm } from "forge-std/Vm.sol";

import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { ArtifactAbi } from "../utils/ArtifactAbi.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { logsHash, netStorageWrites } from "../utils/StateDiff.sol";
import { UniPoolPairSwapWithHintFixture } from "./UniPoolPairSwapWithHintFixture.t.sol";

contract UniPoolQuoterSimulateFootprintTest is UniPoolPairSwapWithHintFixture {
    struct Footprint {
        bytes32 writes;
        uint256 slots;
        bytes32 logs;
        uint256 logCount;
        bytes balances;
        uint256 debt1;
    }

    uint128 internal constant AMOUNT = 50_000e18;

    address internal caller = address(0xCA11);

    function setUp() public override {
        super.setUp();
        _leaveGenesis();
        assertTrue(_borrowFar(), "a loan accrues interest");
        _borrowTight(false, 30_000e18, 2);
        _walls(8, 300_000, true, false);
        assertTrue(_otherSwap(480_000e18, false), "the price moves past the tight loan");
        _nextBlock(600);
        token0.mint(caller, AMOUNT);
        token1.mint(caller, AMOUNT);
    }

    function _balances() internal view returns (bytes memory encoded_) {
        encoded_ = abi.encode(
            token0.balanceOf(address(pair)),
            token1.balanceOf(address(pair)),
            token0.balanceOf(caller),
            token1.balanceOf(caller),
            token0.balanceOf(address(quoter)),
            token1.balanceOf(address(quoter)),
            token0.balanceOf(feeCollector),
            token1.balanceOf(feeCollector),
            address(pair).balance,
            address(quoter).balance,
            caller.balance
        );
    }

    function _footprintOf(address target, bytes memory data) internal returns (Footprint memory footprint_) {
        uint256 snapshot = vm.snapshotState();
        vm.recordLogs();
        vm.startStateDiffRecording();
        vm.prank(caller);
        (bool ok,) = target.call(data);
        Vm.AccountAccess[] memory accesses = vm.stopAndReturnStateDiff();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertTrue(ok, "the call goes through");
        (footprint_.writes, footprint_.slots) = netStorageWrites(accesses);
        footprint_.logs = logsHash(logs);
        footprint_.logCount = logs.length;
        footprint_.balances = _balances();
        footprint_.debt1 = _p().getTotalBorrowed1();
        vm.revertToState(snapshot);
    }

    function _assertTheSimulationRollsBackWhatABareStabilizeCommits(bytes memory quoterCall) internal {
        bytes memory balancesBefore = _balances();
        uint256 debtBefore = _p().getTotalBorrowed1();
        Footprint memory bare = _footprintOf(address(pair), abi.encodeCall(IUniPoolPairCore.stabilize, ()));
        assertLt(bare.debt1, debtBefore, "the preamble liquidates the tight loan");
        assertGt(bare.slots, 0, "the preamble writes the pair");
        assertEq(bare.balances, balancesBefore, "the preamble moves no token");

        Footprint memory simulated = _footprintOf(address(quoter), quoterCall);

        assertEq(simulated.slots, 0, "the preamble is rolled back: no slot is left written, on any account");
        assertEq(simulated.balances, balancesBefore, "no token and no ether moved");
        assertEq(simulated.debt1, debtBefore, "the tight loan is left open");
    }

    function test_simulateAmountOut_rollsBackThePreambleABareStabilizeCommits() public {
        _assertTheSimulationRollsBackWhatABareStabilizeCommits(
            abi.encodeWithSignature(
                "simulateAmountOut(address,address,uint128)", address(pair), address(token1), AMOUNT
            )
        );
    }

    function test_simulateAmountIn_rollsBackThePreambleABareStabilizeCommits() public {
        _assertTheSimulationRollsBackWhatABareStabilizeCommits(
            abi.encodeWithSignature("simulateAmountIn(address,address,uint128)", address(pair), address(token1), AMOUNT)
        );
    }

    function test_previewSwapPlan_rollsBackThePreambleABareStabilizeCommits() public {
        _assertTheSimulationRollsBackWhatABareStabilizeCommits(
            abi.encodeWithSignature("previewSwapPlan(address,address,uint128)", address(pair), address(token1), AMOUNT)
        );
    }

    function test_simulate_onAPairSettledAndUpdatedOnceMoreWritesNothing() public {
        pair.stabilize();
        pair.updateState();
        bytes memory balancesBefore = _balances();
        bytes[3] memory calls = [
            abi.encodeWithSignature(
                "simulateAmountOut(address,address,uint128)", address(pair), address(token0), AMOUNT
            ),
            abi.encodeWithSignature(
                    "simulateAmountIn(address,address,uint128)", address(pair), address(token0), AMOUNT
                ),
            abi.encodeWithSignature("previewSwapPlan(address,address,uint128)", address(pair), address(token0), AMOUNT)
        ];
        for (uint256 i; i < calls.length; ++i) {
            Footprint memory footprint = _footprintOf(address(quoter), calls[i]);
            assertEq(footprint.slots, 0, "a settled pair is left as it was");
            assertEq(footprint.balances, balancesBefore, "no token and no ether moved");
        }
    }

    function test_quoter_theOnlyFunctionsThatAreNotViewsAreTheThreePreambleRunnersTheirSandboxAndTheLifecycle()
        public
        view
    {
        string memory path = vm.getArtifactPathByCode(type(UniPoolQuoter).creationCode);
        string memory json = vm.readFile(path);
        assertTrue(
            BuildArtifact.sameCode(vm.parseJsonString(json, ".bytecode.object"), type(UniPoolQuoter).creationCode), path
        );
        string[] memory writers = ArtifactAbi.functionsWith(json, "nonpayable");
        string[] memory payables = ArtifactAbi.functionsWith(json, "payable");

        string[8] memory expected = [
            "acceptOwnership",
            "initialize",
            "previewSwapPlan",
            "renounceOwnership",
            "settleThenQuote",
            "simulateAmountIn",
            "simulateAmountOut",
            "transferOwnership"
        ];
        assertEq(writers.length, expected.length, "the functions that can write");
        for (uint256 i; i < expected.length; ++i) {
            bool found;
            for (uint256 j; j < writers.length; ++j) {
                found = found || keccak256(bytes(writers[j])) == keccak256(bytes(expected[i]));
            }
            assertTrue(found, expected[i]);
        }
        assertEq(payables.length, 1, "one function takes ether");
        assertEq(payables[0], "upgradeToAndCall", "the implementation switch, the owner's");
    }
}
