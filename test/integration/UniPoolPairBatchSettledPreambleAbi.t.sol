// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { Action, LoanId } from "../../src/UniPoolTypes.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolPairViews } from "../../src/interfaces/IUniPoolPairViews.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { BuildArtifact } from "../utils/BuildArtifact.sol";
import { deployUniPoolPairViews } from "../utils/DeployArtifact.sol";
import { LoanBook } from "../utils/LoanBook.sol";
import { BatchCell, UniPoolPairBatchSettledPreambleFixture } from "./UniPoolPairBatchSettledPreambleFixture.t.sol";

using LoanBook for IUniPoolPair;

library GenericCalldata {
    struct Context {
        uint256 profile;
        address pair;
        address self;
    }

    function encode(string memory signature, uint256 profile, address pair, address self)
        internal
        pure
        returns (bytes memory data_)
    {
        bytes memory s = bytes(signature);
        uint256 open;
        while (s[open] != "(") {
            ++open;
        }
        (bytes memory args,) = _list(s, open + 1, s.length - 1, Context({ profile: profile, pair: pair, self: self }));
        data_ = bytes.concat(bytes4(keccak256(s)), args);
    }

    function _list(bytes memory s, uint256 start, uint256 end, Context memory c)
        private
        pure
        returns (bytes memory enc_, bool dynamic_)
    {
        if (start >= end) return (enc_, false);
        uint256 n = 1;
        uint256 depth;
        for (uint256 i = start; i < end; ++i) {
            if (s[i] == "(") ++depth;
            else if (s[i] == ")") --depth;
            else if (s[i] == "," && depth == 0) ++n;
        }
        bytes[] memory parts = new bytes[](n);
        bool[] memory dynamics = new bool[](n);
        uint256 k;
        uint256 from = start;
        depth = 0;
        for (uint256 i = start; i <= end; ++i) {
            if (i < end && s[i] == "(") ++depth;
            else if (i < end && s[i] == ")") --depth;
            if (i == end || (s[i] == "," && depth == 0)) {
                (parts[k], dynamics[k]) = _value(s, from, i, c);
                ++k;
                from = i + 1;
            }
        }
        (enc_, dynamic_) = _combine(parts, dynamics);
    }

    function _combine(bytes[] memory parts, bool[] memory dynamics)
        private
        pure
        returns (bytes memory enc_, bool dynamic_)
    {
        uint256 head;
        for (uint256 i; i < parts.length; ++i) {
            head += dynamics[i] ? 32 : parts[i].length;
            dynamic_ = dynamic_ || dynamics[i];
        }
        bytes memory heads;
        bytes memory tails;
        for (uint256 i; i < parts.length; ++i) {
            if (dynamics[i]) {
                heads = bytes.concat(heads, abi.encode(head + tails.length));
                tails = bytes.concat(tails, parts[i]);
            } else {
                heads = bytes.concat(heads, parts[i]);
            }
        }
        enc_ = bytes.concat(heads, tails);
    }

    function _value(bytes memory s, uint256 start, uint256 end, Context memory c)
        private
        pure
        returns (bytes memory enc_, bool dynamic_)
    {
        if (s[end - 1] == "]") {
            uint256 bracket = end - 1;
            while (s[bracket] != "[") {
                --bracket;
            }
            if (bracket + 1 == end - 1) {
                uint256 n = c.profile == 0 ? 0 : c.profile == 2 ? 2 : 1;
                (bytes memory items,) = _repeat(s, start, bracket, n, c);
                return (bytes.concat(abi.encode(n), items), true);
            }
            return _repeat(s, start, bracket, _number(s, bracket + 1, end - 1), c);
        }
        if (s[start] == "(") return _list(s, start + 1, end - 1, c);
        if (_is(s, start, end, "bytes") || _is(s, start, end, "string")) {
            return (c.profile == 0 ? abi.encode(uint256(0)) : abi.encode(uint256(1), bytes32(bytes1(0x01))), true);
        }
        enc_ = abi.encode(_word(s, start, end, c));
    }

    function _repeat(bytes memory s, uint256 start, uint256 end, uint256 n, Context memory c)
        private
        pure
        returns (bytes memory enc_, bool dynamic_)
    {
        bytes[] memory parts = new bytes[](n);
        bool[] memory dynamics = new bool[](n);
        for (uint256 i; i < n; ++i) {
            (parts[i], dynamics[i]) = _value(s, start, end, c);
        }
        (enc_, dynamic_) = _combine(parts, dynamics);
    }

    function _word(bytes memory s, uint256 start, uint256 end, Context memory c) private pure returns (bytes32 word_) {
        if (c.profile == 0) return bytes32(0);
        if (_is(s, start, end, "address")) {
            return bytes32(uint256(uint160(c.profile == 2 ? c.self : c.pair)));
        }
        if (_is(s, start, end, "bool")) return bytes32(uint256(1));
        if (_prefix(s, start, end, "bytes")) return bytes32(bytes1(0x01));
        bool signed = _prefix(s, start, end, "int");
        uint256 bits = _number(s, start + (signed ? 3 : 4), end);
        if (bits == 0) bits = 256;
        if (c.profile == 1) return bytes32(uint256(1));
        if (c.profile == 2) return signed ? bytes32(type(uint256).max) : bytes32(_max(bits));
        word_ = bytes32(_max(bits) >> (bits / 2));
    }

    function _max(uint256 bits) private pure returns (uint256 max_) {
        max_ = bits == 256 ? type(uint256).max : (uint256(1) << bits) - 1;
    }

    function _number(bytes memory s, uint256 start, uint256 end) private pure returns (uint256 n_) {
        for (uint256 i = start; i < end; ++i) {
            n_ = n_ * 10 + (uint8(s[i]) - 48);
        }
    }

    function _is(bytes memory s, uint256 start, uint256 end, string memory what) private pure returns (bool is_) {
        is_ = end - start == bytes(what).length && _prefix(s, start, end, what);
    }

    function _prefix(bytes memory s, uint256 start, uint256 end, string memory what)
        private
        pure
        returns (bool prefix_)
    {
        bytes memory w = bytes(what);
        if (end - start < w.length) return false;
        for (uint256 i; i < w.length; ++i) {
            if (s[start + i] != w[i]) return false;
        }
        prefix_ = true;
    }
}

abstract contract UniPoolPairBatchSettledPreambleAbiScenarios is UniPoolPairBatchSettledPreambleFixture {
    uint256 internal constant PROFILES = 4;

    function _signatures(string memory artifact) internal returns (string[] memory signatures_) {
        signatures_ = _abiOf(artifact);
    }

    function _sensitiveLoans() internal returns (LoanId[] memory ids_) {
        _age();
        LoanId[] memory side0 = _ladder(address(this), true, 5, 1, 1);
        LoanId[] memory side1 = _ladder(address(this), false, 4, 1, 1);
        if (!_hosted(side0) || !_hosted(side1)) return ids_;
        ids_ = new LoanId[](9);
        for (uint256 i; i < 5; ++i) {
            ids_[i] = side0[i];
        }
        for (uint256 i; i < 4; ++i) {
            ids_[5 + i] = side1[i];
        }
    }

    function _sensitiveBatch(LoanId[] memory ids) internal returns (Action[] memory actions_) {
        actions_ = new Action[](9);
        actions_[0] = _repayPart(ids[0], 1, false);
        actions_[1] = _repayPart(ids[5], 1, false);
        actions_[2] = _toggle(ids[1]);
        actions_[3] = _transfer(ids[2], address(receiver));
        int24 lowest = _lowestAdmittedTick(ids[3]);
        actions_[4] = _move(ids[3], lowest == type(int24).min ? pair.getLoan(ids[3]).tick + 1 : lowest);
        actions_[5] = _repayPart(ids[6], 0, false);
        actions_[6] = _toggle(ids[7]);
        actions_[7] = _repayPart(ids[4], 0, false);
        actions_[8] = _repayPart(ids[8], 1, true);
    }

    function _scheduleGeneric(string memory signature, address target) internal {
        for (uint256 p; p < PROFILES; ++p) {
            bytes memory data = GenericCalldata.encode(signature, p, address(pair), address(this));
            _schedule(1, address(this), target, data);
            _schedule(1, stranger, target, data);
            if (target == address(pair)) _schedule(3, address(this), target, data);
        }
    }

    function _everyFunctionOf(string memory artifact, address target, Action[] memory actions, uint256 root) internal {
        string[] memory signatures = _signatures(artifact);
        for (uint256 i; i < signatures.length; ++i) {
            _clearScript();
            _scheduleGeneric(signatures[i], target);
            _compare(string.concat(artifact, " ", signatures[i]), address(this), actions);
            vm.revertToState(root);
        }
        _clearScript();
    }

    function test_batch_everyPairFunctionCalledFromTheCallbacksMatchesItsSplit() public {
        _scenario("every pair function");
        LoanId[] memory ids = _sensitiveLoans();
        if (ids.length == 0) return;
        _bothSidesToTheEdge();
        Action[] memory actions = _sensitiveBatch(ids);
        uint256 root = vm.snapshotState();
        _everyFunctionOf("UniPoolPair", address(pair), actions, root);
    }

    function test_batch_everyFactoryFunctionCalledFromTheCallbacksMatchesItsSplit() public {
        _scenario("every factory function");
        LoanId[] memory ids = _sensitiveLoans();
        if (ids.length == 0) return;
        _bothSidesToTheEdge();
        Action[] memory actions = _sensitiveBatch(ids);
        uint256 root = vm.snapshotState();
        _everyFunctionOf("UniPoolFactory", address(factory), actions, root);
    }

    function test_batch_everyPairViewCalledFromTheCallbacksMatchesItsSplit() public {
        _scenario("every pair view");
        LoanId[] memory ids = _sensitiveLoans();
        if (ids.length == 0) return;
        _bothSidesToTheEdge();
        Action[] memory actions = _sensitiveBatch(ids);
        string[] memory signatures = _signatures("UniPoolPairViews");
        _clearScript();
        for (uint256 i; i < signatures.length; ++i) {
            _scheduleGeneric(signatures[i], address(pair));
        }
        _compare("every view", address(this), actions);
        _clearScript();
    }

    function test_batch_everyPairSetterCalledAsTheFactoryFromTheCallbacksMatchesItsSplit() public {
        _scenario("every pair setter as the factory");
        LoanId[] memory ids = _sensitiveLoans();
        if (ids.length == 0) return;
        _bothSidesToTheEdge();
        Action[] memory actions = _sensitiveBatch(ids);
        uint256 root = vm.snapshotState();
        bytes[] memory calls = _factorySetterCalls();
        for (uint256 i; i < calls.length; ++i) {
            for (uint256 at = 1; at <= 5; at += 2) {
                _clearScript();
                _schedule(at, address(factory), address(pair), calls[i]);
                _compare(
                    string.concat("as the factory ", vm.toString(bytes4(calls[i])), " at ", vm.toString(at)),
                    address(this),
                    actions
                );
                vm.revertToState(root);
            }
        }
        _clearScript();
    }

    function _factorySetterCalls() internal view returns (bytes[] memory calls_) {
        (uint64 ann, uint64 gamma,,,,) = pair.getCurveParams();
        calls_ = new bytes[](27);
        calls_[0] = abi.encodeCall(IUniPoolPairCore.setCapacityModel, (pair.getCapacityModel()));
        calls_[1] = abi.encodeCall(IUniPoolPairCore.setFeeCollector, (address(this)));
        calls_[2] = abi.encodeCall(IUniPoolPairCore.setFees, (2500, 500, 100, 0));
        calls_[3] = abi.encodeCall(IUniPoolPairCore.setDynamicFee, (5000, 5e15));
        calls_[4] = abi.encodeCall(IUniPoolPairCore.setMakerFees, (30_000, 15_000));
        calls_[5] = abi.encodeCall(IUniPoolPairCore.setUtilizationFee, (20_000, 12_000));
        calls_[6] = abi.encodeCall(IUniPoolPairCore.setProtocolLoanFeePips, (10_000, true));
        calls_[7] = abi.encodeCall(IUniPoolPairCore.setInterestRates, (_params(90_000), false));
        calls_[8] = abi.encodeCall(IUniPoolPairCore.setLendFactor, (true, 0));
        calls_[9] = abi.encodeCall(IUniPoolPairCore.setBorrowLimitBps, (100));
        calls_[10] = abi.encodeCall(IUniPoolPairCore.setLendBorrowBps, (0));
        calls_[11] = abi.encodeCall(IUniPoolPairCore.setLiquidationPenaltyBps, (5000));
        calls_[12] = abi.encodeCall(IUniPoolPairCore.setMaxBorrowPerTickAndRange, (1, 1));
        calls_[13] = abi.encodeCall(IUniPoolPairCore.setTickBuffer, (0));
        calls_[14] = abi.encodeCall(IUniPoolPairCore.setTickRangeSize, (1));
        calls_[15] = abi.encodeCall(IUniPoolPairCore.setSwapPriceToleranceBps, (1));
        calls_[16] = abi.encodeCall(
            IUniPoolPairCore.rampAGamma, (ann / 2 == 0 ? ann : ann / 2, gamma, uint64(vm.getBlockTimestamp() + 2 days))
        );
        calls_[17] = abi.encodeCall(IUniPoolPairCore.stopRampAGamma, ());
        calls_[18] = abi.encodeCall(IUniPoolPairCore.setRepegParams, (1e15, 1e16, 3600));
        calls_[19] = abi.encodeCall(IUniPoolPairCore.setPriceDecay, (1));
        calls_[20] = abi.encodeCall(IUniPoolPairCore.setMinTokenAmount, (false, _usualAmount(false)));
        calls_[21] = abi.encodeCall(IUniPoolPairCore.setLentOrderFactor, (0));
        calls_[22] = abi.encodeCall(IUniPoolPairCore.setFillTicks, (1, 1));
        calls_[23] = abi.encodeCall(IUniPoolPairCore.setPaused, (PairConstants.PAUSE_ALL, true));
        calls_[24] = abi.encodeCall(IUniPoolPairCore.skimSurplus, (true, address(this), 1));
        calls_[25] = abi.encodeCall(IUniPoolPairCore.forceRepeg, ());
        calls_[26] = abi.encodeCall(IUniPoolPairCore.announceParams, ());
    }

    function test_abi_theArtifactReadIsTheBuildUnderTest() public {
        _scenario("the artifact is the build under test");
        bytes memory creation = type(UniPoolPair).creationCode;
        string memory json = vm.readFile(vm.getArtifactPathByCode(creation));
        string memory object = vm.parseJsonString(json, ".bytecode.object");
        assertTrue(BuildArtifact.sameCode(object, creation), _label("the pair's artifact is the pair as compiled here"));
        // another contract's artifact, or one byte off, is refused
        string memory factory = vm.parseJsonString(
            vm.readFile(vm.getArtifactPathByCode(type(UniPoolFactory).creationCode)), ".bytecode.object"
        );
        assertFalse(BuildArtifact.sameCode(factory, creation), _label("the factory's artifact is not the pair"));
        bytes memory tampered = bytes(object);
        uint256 last = tampered.length - 1;
        tampered[last] = tampered[last] == "0" ? bytes1("1") : bytes1("0");
        assertFalse(BuildArtifact.sameCode(string(tampered), creation), _label("a byte off is refused"));
        // a selector the deployed code does not dispatch is refused
        address views = address(deployUniPoolPairViews());
        assertTrue(
            BuildArtifact.dispatches(views.code, IUniPoolPairViews.getReserves.selector),
            _label("a view the satellite serves")
        );
        assertFalse(
            BuildArtifact.dispatches(views.code, IUniPoolPairCore.executeFor.selector), _label("a door it does not")
        );
    }

    function test_abi_everyPairDoorOpenUnderTheLockHasAFactoryCallbackCase() public {
        _scenario("doors open under the lock");
        string[] memory signatures = _signatures("UniPoolPair");
        bytes[] memory covered = _factorySetterCalls();
        LoanId[] memory ids = _sensitiveLoans();
        if (ids.length == 0) return;
        for (uint256 i; i < signatures.length; ++i) {
            bytes4 selector = bytes4(keccak256(bytes(signatures[i])));
            if (!_openUnderTheLock(signatures[i], ids[0]) || _isView(signatures[i])) continue;
            bool found = selector == IUniPoolPairCore.flashLoan.selector
                || selector == IUniPoolPairCore.invalidateNonces.selector
                || selector == IUniPoolPairCore.setSupplyTokens.selector
                || selector == IUniPoolPairCore.setLPToken.selector || selector == IUniPoolPairCore.initialize.selector;
            for (uint256 j; j < covered.length && !found; ++j) {
                found = bytes4(covered[j]) == selector;
            }
            assertTrue(found, string.concat("a pair door open under the lock needs a callback case: ", signatures[i]));
        }
    }

    function _openUnderTheLock(string memory signature, LoanId loanId) internal returns (bool open_) {
        uint256 snap = vm.snapshotState();
        _clearScript();
        _schedule(
            1, address(factory), address(pair), GenericCalldata.encode(signature, 0, address(pair), address(this))
        );
        callbacks = 0;
        (bool ok,) = _batchCall(address(this), _one(_repayPart(loanId, 1, false)));
        assertEq(callbacks, 1, "the probe call ran in the repay callback");
        assertTrue(ok, "the probe repay goes through");
        open_ = lastScriptedOk || lastScriptedRet.length < 4
            || bytes4(lastScriptedRet) != bytes4(keccak256("ReentrancyGuardReentrantCall()"));
        vm.revertToState(snap);
        _clearScript();
    }

    function _isView(string memory signature) internal pure returns (bool view_) {
        bytes4 selector = bytes4(keccak256(bytes(signature)));
        view_ = selector == IUniPoolPairCore.DOMAIN_SEPARATOR.selector || selector == IUniPoolPairCore.flashFee.selector
            || selector == IUniPoolPairCore.maxFlashLoan.selector
            || selector == IUniPoolPairCore.hashDelegation.selector || selector == bytes4(keccak256("eip712Domain()"));
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleAbiDefaultCurveTest is UniPoolPairBatchSettledPreambleAbiScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 10_000, curve: 4, decimals: 0, fees: 0 });
    }
}

/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairBatchSettledPreambleAbiFinestGridTest is UniPoolPairBatchSettledPreambleAbiScenarios {
    function _cell() internal pure override returns (BatchCell memory cell_) {
        cell_ = BatchCell({ tier: 17, curve: 1, decimals: 1, fees: 5 });
    }
}
