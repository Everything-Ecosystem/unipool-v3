// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";

import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore as Errors } from "../../src/interfaces/IUniPoolPairCore.sol";
import { UniPoolPairConstants as Constants } from "../../src/libraries/UniPoolPairConstants.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

struct UnlistedRefusal {
    bytes4 action;
    bytes4 refusal;
    uint256 panicCode;
    uint256 count;
}

contract RefusalListHandler is UniPoolPairInvariantHandler {
    bytes4 internal constant PANIC = 0x4e487b71;

    mapping(bytes4 => mapping(bytes4 => bool)) internal admitted;
    mapping(bytes4 => mapping(bytes4 => uint256)) internal unlistedIndex;
    UnlistedRefusal[] internal unlisted;

    uint256 public listedRefusals;
    uint256 public unlistedRefusals;
    mapping(bytes4 => mapping(bytes4 => uint256)) public refusalsSeen;

    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    {
        _admitTheDesignedRefusals();
    }

    function probe(bytes calldata err) external {
        _acceptTypedRevert(err);
    }

    function unlistedCount() external view returns (uint256 count_) {
        count_ = unlisted.length;
    }

    function unlistedAt(uint256 index) external view returns (UnlistedRefusal memory refusal_) {
        refusal_ = unlisted[index];
    }

    function isAdmitted(bytes4 action, bytes4 refusal) external view returns (bool admitted_) {
        admitted_ = admitted[action][refusal];
    }

    function _acceptTypedRevert(bytes memory err) internal override {
        bytes4 refusal = err.length >= 4 ? bytes4(err) : bytes4(0);
        refusalsSeen[msg.sig][refusal]++;
        if (admitted[msg.sig][refusal]) {
            listedRefusals++;
            return;
        }
        unlistedRefusals++;
        uint256 index = unlistedIndex[msg.sig][refusal];
        if (index != 0) {
            unlisted[index - 1].count++;
            return;
        }
        uint256 panicCode;
        if (refusal == PANIC && err.length == 36) {
            assembly ("memory-safe") {
                panicCode := mload(add(err, 0x24))
            }
        }
        unlisted.push(UnlistedRefusal({ action: msg.sig, refusal: refusal, panicCode: panicCode, count: 1 }));
        unlistedIndex[msg.sig][refusal] = unlisted.length;
    }

    function _admit(bytes4 action, bytes memory refusals) internal {
        for (uint256 i; i < refusals.length; i += 4) {
            bytes4 refusal;
            assembly ("memory-safe") {
                refusal := mload(add(add(refusals, 0x20), i))
            }
            admitted[action][refusal] = true;
        }
    }

    function _admitTheDesignedRefusals() internal {
        _admit(
            UniPoolPairInvariantHandler.swapExactIn.selector,
            abi.encodePacked(
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairInsufficientSwapLiquidity.selector,
                Errors.UniPoolPairExcessiveSpread.selector,
                Errors.UniPoolPairInsufficientOutput.selector,
                Errors.UniPoolPairFeeCommitUnpriceable.selector,
                Errors.UniPoolPairVirtualPriceDecreased.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.placeLimitOrder.selector,
            abi.encodePacked(
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairOrderWouldCross.selector,
                Errors.UniPoolPairOrderBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.cancelLimitOrder.selector,
            abi.encodePacked(
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairOrderFilled.selector,
                Errors.UniPoolPairOrderBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.placeLimitOrderBatch.selector,
            abi.encodePacked(
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairLendBudgetExhausted.selector,
                Errors.UniPoolPairOrderWouldCross.selector,
                Errors.UniPoolPairExceedsMaxLentOrder.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.exitLimitOrderBatch.selector,
            abi.encodePacked(
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairOrderFilled.selector,
                Errors.UniPoolPairNothingToCollect.selector,
                Errors.UniPoolPairOrderBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.collectLimitOrder.selector,
            abi.encodePacked(Errors.UniPoolPairNothingToCollect.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.fillWall.selector,
            abi.encodePacked(Errors.UniPoolPairExcessiveSpread.selector, Errors.UniPoolPairInsufficientOutput.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.openLoan.selector,
            abi.encodePacked(
                Errors.UniPoolPairLendBudgetExhausted.selector,
                Errors.UniPoolPairBorrowCostBelowSwap.selector,
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairBorrowBelowMinimum.selector,
                Errors.UniPoolPairCollateralBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.openLoanBatch.selector,
            abi.encodePacked(
                Errors.UniPoolPairBorrowCostBelowSwap.selector,
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairBorrowBelowMinimum.selector,
                Errors.UniPoolPairCollateralBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.repayLoan.selector,
            abi.encodePacked(Errors.UniPoolPairBorrowBelowMinimum.selector, Errors.UniPoolPairInvalidAmount.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.toggleCollateralLend.selector,
            abi.encodePacked(Errors.UniPoolPairLoanLiquidated.selector, Errors.UniPoolPairLendBudgetExhausted.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.moveLoan.selector,
            abi.encodePacked(
                Errors.UniPoolPairBorrowCostBelowSwap.selector,
                Errors.UniPoolPairExceedsMaxBorrowable.selector,
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairLendBudgetExhausted.selector,
                Errors.UniPoolPairInvalidTick.selector,
                Errors.UniPoolPairLoanLiquidated.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.moveLoanDelegated.selector,
            abi.encodePacked(
                Errors.UniPoolPairExceedsMaxBorrowable.selector,
                Errors.UniPoolPairInvalidTick.selector,
                Errors.UniPoolPairLoanLiquidated.selector,
                Errors.UniPoolPairLoanCollateralLent.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.transferLoanToDelegate.selector,
            abi.encodePacked(Errors.UniPoolPairLoanLiquidated.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.transferLoanDelegated.selector,
            abi.encodePacked(Errors.UniPoolPairLoanLiquidated.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.repayLoanDelegated.selector,
            abi.encodePacked(
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairBorrowBelowMinimum.selector,
                Errors.UniPoolPairLoanLiquidated.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.supplyLend.selector,
            abi.encodePacked(
                Errors.UniPoolPairLiquidationParked.selector, Errors.UniPoolPairLendBudgetExhausted.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.supplyUnlend.selector,
            abi.encodePacked(Errors.UniPoolPairInsufficientLiquidity.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.supplyLendShares.selector,
            abi.encodePacked(
                Errors.UniPoolPairLiquidationParked.selector, Errors.UniPoolPairLendBudgetExhausted.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.mintLiquidity.selector,
            abi.encodePacked(Errors.UniPoolPairLiquidationParked.selector)
        );
        _admit(
            UniPoolPairInvariantHandler.burnLiquidity.selector,
            abi.encodePacked(
                Errors.UniPoolPairStateBorrowedExceedsMax.selector,
                Errors.UniPoolPairLiquidationParked.selector,
                Errors.UniPoolPairInsufficientBurnedLiquidity.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.burnLiquidityDelegated.selector,
            abi.encodePacked(
                Errors.UniPoolPairLiquidationParked.selector, Errors.UniPoolPairInsufficientBurnedLiquidity.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.placeLiquidityPosition.selector,
            abi.encodePacked(
                Errors.UniPoolPairInvalidAmount.selector,
                Errors.UniPoolPairOrderWouldCross.selector,
                Errors.UniPoolPairOrderBelowMinimum.selector
            )
        );
        _admit(
            UniPoolPairInvariantHandler.closeLiquidityPosition.selector,
            abi.encodePacked(Errors.UniPoolPairInvalidAmount.selector)
        );
    }
}

/// forge-config: default.invariant.runs = 64
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 64
/// forge-config: ci.invariant.depth = 64
contract UniPoolPairStatefulRefusalsTest is UniPoolPairStatefulWalk {
    RefusalListHandler internal lists;

    function invariant_noActionIsRefusedWithASelectorItsListDoesNotName() public view {
        _assertEveryStatefulIdentity();
        _assertNoUnlistedRefusal();
    }

    function afterInvariant() external view override {
        console.log("refusals listed / unlisted:", lists.listedRefusals(), lists.unlistedRefusals());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_everyRefusalIsOnItsActionsList() public {
        _walk(1, 96, 16);
        _assertTheWalkMetRefusals();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_everyRefusalIsOnItsActionsList() public {
        _walk(2, 96, 16);
        _assertTheWalkMetRefusals();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_thirdSeed_everyRefusalIsOnItsActionsList() public {
        _walk(3, 96, 16);
        _assertTheWalkMetRefusals();
    }

    function test_refusal_listedForItsAction_isCountedAndLeavesNoRecord() public {
        lists.placeLimitOrder(true, false, 5, 10_000e18);
        assertEq(lists.ordersPlaced(), 1, "the order rests");

        lists.collectLimitOrder(0);

        bytes4 action = UniPoolPairInvariantHandler.collectLimitOrder.selector;
        assertEq(lists.refusalsSeen(action, Errors.UniPoolPairNothingToCollect.selector), 1, "the refusal met");
        assertEq(lists.listedRefusals(), 1, "a listed refusal is counted");
        assertEq(lists.unlistedCount(), 0, "and leaves no record");
        _assertNoUnlistedRefusal();
    }

    function test_refusal_notOnItsActionsList_isRecordedWithTheActionAndTheSelector() public {
        factory.pause(Constants.PAUSE_SWAP, _onlyPair());

        lists.swapExactIn(true, 1000e18);
        lists.swapExactIn(false, 1000e18);

        assertEq(lists.unlistedCount(), 1, "one record for the pair of action and selector");
        assertEq(lists.unlistedRefusals(), 2, "both refusals counted");
        assertEq(lists.unlistedAt(0).action, UniPoolPairInvariantHandler.swapExactIn.selector, "the action");
        assertEq(lists.unlistedAt(0).refusal, Errors.UniPoolPairPaused.selector, "the selector");
        assertEq(lists.unlistedAt(0).count, 2, "the record counts both");
        assertEq(lists.listedRefusals(), 0, "nothing listed was met");
    }

    function test_refusal_listedForAnotherActionOnly_isUnlistedHere() public view {
        bytes4 collect = UniPoolPairInvariantHandler.collectLimitOrder.selector;
        bytes4 swap = UniPoolPairInvariantHandler.swapExactIn.selector;
        assertTrue(lists.isAdmitted(collect, Errors.UniPoolPairNothingToCollect.selector), "listed for the collect");
        assertFalse(lists.isAdmitted(swap, Errors.UniPoolPairNothingToCollect.selector), "not for the swap");
        assertFalse(lists.isAdmitted(collect, Errors.UniPoolPairExcessiveSpread.selector), "nor the swap's for it");
    }

    function test_refusal_aPanicIsRecordedWithItsCode_neverAdmitted() public {
        lists.probe(abi.encodeWithSignature("Panic(uint256)", 0x11));
        lists.probe(abi.encodeWithSignature("Panic(uint256)", 0x12));

        assertEq(lists.unlistedCount(), 1, "a panic is unlisted on every action");
        assertEq(lists.unlistedAt(0).refusal, bytes4(0x4e487b71), "the panic selector");
        assertEq(lists.unlistedAt(0).panicCode, 0x11, "the first panic's code is kept");
        assertEq(lists.unlistedAt(0).count, 2, "both panics counted");
    }

    function test_refusal_anEmptyRevertIsRecordedUnderTheZeroSelector() public {
        lists.probe("");

        assertEq(lists.unlistedCount(), 1, "a revert with no data is unlisted");
        assertEq(lists.unlistedAt(0).refusal, bytes4(0), "under the zero selector");
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        lists = new RefusalListHandler(pair, token0, token1);
        handler_ = lists;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        _assertNoUnlistedRefusal();
    }

    function _assertNoUnlistedRefusal() internal view {
        uint256 count = lists.unlistedCount();
        if (count == 0) return;
        string memory found;
        for (uint256 i; i < count && i < 8; ++i) {
            UnlistedRefusal memory entry = lists.unlistedAt(i);
            found = string.concat(
                found,
                " [action ",
                vm.toString(abi.encodePacked(entry.action)),
                " refusal ",
                vm.toString(abi.encodePacked(entry.refusal)),
                entry.panicCode == 0 ? "" : string.concat(" panic ", vm.toString(entry.panicCode)),
                " x",
                vm.toString(entry.count),
                "]"
            );
        }
        assertEq(count, 0, string.concat("refusals no action's list names:", found));
    }

    function _assertTheWalkMetRefusals() internal view {
        assertGt(lists.listedRefusals(), 0, "the walk met no designed refusal: the lists were not exercised");
        assertGt(lists.loansOpened(), 0, "the walk opened no loan");
        assertGt(lists.ordersPlaced(), 0, "the walk placed no order");
    }

    function _onlyPair() internal view returns (IUniPoolPair[] memory pairs_) {
        pairs_ = new IUniPoolPair[](1);
        pairs_[0] = IUniPoolPair(address(pair));
    }
}
