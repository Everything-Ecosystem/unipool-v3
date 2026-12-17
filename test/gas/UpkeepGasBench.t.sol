// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { IERC165 } from "@openzeppelin-contracts-5/utils/introspection/IERC165.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolFlashBorrower } from "../../src/interfaces/IUniPoolFlashBorrower.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { GasBenchFixture } from "./fixtures/GasBenchFixture.sol";

contract GasBenchFlashBorrower is IUniPoolFlashBorrower, IERC165 {
    function flash(IUniPoolPair pair, address token, uint256 amount) external {
        pair.flashLoan(token, amount, "");
    }

    function onUniPoolFlashLoan(address token, uint256 amount, uint256 fee, bytes calldata) external {
        IERC20(token).approve(msg.sender, amount + fee);
    }

    function supportsInterface(bytes4 id) external pure returns (bool) {
        return id == type(IERC165).interfaceId;
    }
}

contract UpkeepGasBenchTest is GasBenchFixture {
    function _measureUpdate(string memory variant) internal {
        _recordCall("UPKEEP-01", variant, address(pair), abi.encodeCall(IUniPoolPairCore.updateState, ()));
    }

    function _elapsed(bool withDebt) internal {
        if (withDebt) _seedHealthyLoans(3, 2);
        stateName = withDebt ? "loans" : "empty";
        uint256 root = vm.snapshotState();
        pair.updateState();
        _measureUpdate("same block");
        uint256[4] memory ages = [uint256(1), 1 hours, 1 days, 30 days];
        string[4] memory labels = ["+1 s", "+1 h", "+1 d", "+30 d"];
        for (uint256 i; i < ages.length; ++i) {
            vm.revertToState(root);
            vm.warp(vm.getBlockTimestamp() + ages[i]);
            _measureUpdate(labels[i]);
        }
    }

    function test_gas_updateState_elapsedNoDebt_empty() public {
        _elapsed(false);
    }

    function test_gas_updateState_elapsedWithDebt_loans() public {
        _elapsed(true);
    }

    function test_gas_updateState_seasoned_seasoned() public {
        _enterState(State.Seasoned);
        pair.updateState();
        uint256 root = vm.snapshotState();
        _measureUpdate("same block");
        uint256[3] memory ages = [uint256(1), 1 hours, 1 days];
        string[3] memory labels = ["+1 s", "+1 h", "+1 d"];
        for (uint256 i; i < ages.length; ++i) {
            vm.revertToState(root);
            vm.warp(vm.getBlockTimestamp() + ages[i]);
            _measureUpdate(labels[i]);
        }
    }

    function test_gas_distributeProtocolFees_due() public {
        for (uint256 i; i < 4; ++i) {
            _swap(taker2, i % 2 == 0, 50_000e18);
        }
        _enterState(State.Due);
        _recordCall(
            "UPKEEP-04", "after 4 swaps", address(pair), abi.encodeCall(IUniPoolPairCore.distributeProtocolFees, ())
        );
    }

    function test_gas_updateState_dueBacklog_due() public {
        _enterState(State.Due);
        _measureUpdate("+30 d, 6 due");
    }

    function _stabilize(State state) internal {
        _enterState(state);
        _recordCall("UPKEEP-03", "", address(pair), abi.encodeCall(IUniPoolPairCore.stabilize, ()));
    }

    function test_gas_stabilize_empty() public {
        _stabilize(State.Empty);
    }

    function test_gas_stabilize_loans() public {
        _stabilize(State.Loans);
    }

    function test_gas_stabilize_due() public {
        _stabilize(State.Due);
    }

    function test_gas_distributeProtocolFees_loans() public {
        for (uint256 i; i < 4; ++i) {
            _swap(taker2, i % 2 == 0, 50_000e18);
        }
        _enterState(State.Loans);
        (uint256 fees0, uint256 fees1) = pair.getAccumulatedProtocolFees();
        assertGt(fees0 + fees1, 0, "UPKEEP-04: fees accrued");
        _recordCall(
            "UPKEEP-04", "after 4 swaps", address(pair), abi.encodeCall(IUniPoolPairCore.distributeProtocolFees, ())
        );
    }

    function test_gas_repegDonate_loans() public {
        factory.setFees(2000, 500, 0, 0, 0, 0, 0, _pairs());
        _swap(taker2, false, _amountMovingPrice(false, 300_000e18, 25));
        for (uint256 i; i < 10; ++i) {
            vm.warp(vm.getBlockTimestamp() + 1 hours);
            _swap(taker2, false, 1e18);
        }
        _enterState(State.Loans);
        (,,,,, uint256 required0,) = pair.previewRepeg();
        assertGt(required0, 0, "UPKEEP-05: a donation is needed");
        assertLt(required0, type(uint128).max, "UPKEEP-05: the preview prices the donation");
        bytes memory data = abi.encodeCall(IUniPoolPairCore.repegDonate, (uint128(required0), 0));
        vm.prank(maker2);
        (uint256 used, bytes memory ret) = _measureCall(address(pair), data);
        assertTrue(abi.decode(ret, (bool)), "UPKEEP-05: the donation repegs");
        _record("UPKEEP-05", "token0, the previewed amount", used);
    }

    function test_gas_flashLoan_empty() public {
        _onReferenceOnly();
        GasBenchFlashBorrower flasher = new GasBenchFlashBorrower();
        token0.mint(address(flasher), 10e18);
        _recordCall(
            "UPKEEP-06",
            "100k token0",
            address(flasher),
            abi.encodeCall(GasBenchFlashBorrower.flash, (pair, address(token0), 100_000e18))
        );
    }

    function test_gas_skimSurplus_empty() public {
        _onReferenceOnly();
        token0.mint(address(pair), 1_000_003);
        token1.mint(address(pair), 1e15 + 3);
        uint256 root = vm.snapshotState();
        assertGt(_skim("token0", true), 0, "UPKEEP-07: token0 skimmed");
        assertEq(_skim("nothing to skim", true), 0, "UPKEEP-07: nothing left");
        vm.revertToState(root);
        assertGt(_skim("token1", false), 0, "UPKEEP-07: token1 skimmed");
    }

    function _skim(string memory variant, bool isToken0) internal returns (uint256 skimmed_) {
        bytes memory ret = _recordCall(
            "UPKEEP-07",
            variant,
            address(factory),
            abi.encodeCall(UniPoolFactory.skimSurplus, (pair, isToken0, feeCollector, type(uint256).max))
        );
        skimmed_ = abi.decode(ret, (uint256));
    }
}
