// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UniPoolPairInvariantHandler, UniPoolPairStatefulInvariantsBase } from "./UniPoolPairStatefulInvariants.t.sol";

abstract contract UniPoolPairStatefulWalk is UniPoolPairStatefulInvariantsBase {
    bytes1 internal constant WORD = "u";
    bytes1 internal constant FLAG = "b";
    bytes1 internal constant SMALL = "s";

    mapping(bytes4 => bytes) internal walkArguments;
    mapping(bytes4 => bool) internal walkKnows;
    mapping(bytes4 => uint256) public walkCalls;
    uint256 public walkLength;

    function setUp() public virtual override {
        super.setUp();
        _registerBaseActions();
    }

    function _registerBaseActions() internal {
        _register(UniPoolPairInvariantHandler.warpAndAccrue.selector, "u");
        _register(UniPoolPairInvariantHandler.swapExactIn.selector, "bu");
        _register(UniPoolPairInvariantHandler.placeLimitOrder.selector, "bbuu");
        _register(UniPoolPairInvariantHandler.cancelLimitOrder.selector, "uu");
        _register(UniPoolPairInvariantHandler.placeLimitOrderBatch.selector, "u");
        _register(UniPoolPairInvariantHandler.exitLimitOrderBatch.selector, "u");
        _register(UniPoolPairInvariantHandler.collectLimitOrder.selector, "u");
        _register(UniPoolPairInvariantHandler.transferOrderToDelegate.selector, "u");
        _register(UniPoolPairInvariantHandler.transferOrderDelegated.selector, "u");
        _register(UniPoolPairInvariantHandler.fillWall.selector, "uu");
        _register(UniPoolPairInvariantHandler.openLoan.selector, "buu");
        _register(UniPoolPairInvariantHandler.openLoanBatch.selector, "buus");
        _register(UniPoolPairInvariantHandler.repayLoan.selector, "uu");
        _register(UniPoolPairInvariantHandler.toggleCollateralLend.selector, "u");
        _register(UniPoolPairInvariantHandler.moveLoan.selector, "uu");
        _register(UniPoolPairInvariantHandler.moveLoanDelegated.selector, "uu");
        _register(UniPoolPairInvariantHandler.transferLoanToDelegate.selector, "u");
        _register(UniPoolPairInvariantHandler.transferLoanDelegated.selector, "u");
        _register(UniPoolPairInvariantHandler.repayLoanDelegated.selector, "uu");
        _register(UniPoolPairInvariantHandler.supplyLend.selector, "bu");
        _register(UniPoolPairInvariantHandler.supplyUnlend.selector, "bu");
        _register(UniPoolPairInvariantHandler.supplyUnlendAssets.selector, "bu");
        _register(UniPoolPairInvariantHandler.supplyLendShares.selector, "bu");
        _register(UniPoolPairInvariantHandler.crashPastTheLowestLoan.selector, "b");
        _register(UniPoolPairInvariantHandler.liquidateSome.selector, "u");
        _register(UniPoolPairInvariantHandler.mintLiquidity.selector, "u");
        _register(UniPoolPairInvariantHandler.burnLiquidity.selector, "u");
        _register(UniPoolPairInvariantHandler.burnLiquidityDelegated.selector, "u");
        _register(UniPoolPairInvariantHandler.distributeFees.selector, "u");
        _register(UniPoolPairInvariantHandler.placeLiquidityPosition.selector, "uuu");
        _register(UniPoolPairInvariantHandler.closeLiquidityPosition.selector, "uuu");
        _register(UniPoolPairInvariantHandler.transferLiquidityPosition.selector, "uuuu");
    }

    function _register(bytes4 action, bytes memory kinds) internal {
        walkArguments[action] = kinds;
        walkKnows[action] = true;
    }

    function _walk(uint256 seed, uint256 calls, uint256 checkEvery) internal {
        for (uint256 i; i < calls; ++i) {
            uint256 word = uint256(keccak256(abi.encode(seed, i)));
            (address target, bytes4 action) = _pick(word);
            _act(target, action, word);
            if ((i + 1) % checkEvery == 0) _assertAlongTheWalk();
        }
        _assertAlongTheWalk();
    }

    function _pick(uint256 word) internal view virtual returns (address target_, bytes4 action_) {
        bytes4[] memory actions = _handlerSelectors();
        (target_, action_) = (address(handler), actions[word % actions.length]);
    }

    function _act(address target, bytes4 action, uint256 word) internal {
        assertTrue(walkKnows[action], "the walk meets an action whose arguments it was not told");
        bytes memory kinds = walkArguments[action];
        bytes memory data = abi.encodePacked(action);
        for (uint256 k; k < kinds.length; ++k) {
            uint256 argument = uint256(keccak256(abi.encode(word, k)));
            if (kinds[k] == FLAG) argument &= 1;
            else if (kinds[k] == SMALL) argument &= 0xff;
            data = abi.encodePacked(data, argument);
        }
        (bool ok, bytes memory returned) = target.call(data);
        if (!ok) {
            assembly ("memory-safe") {
                revert(add(returned, 0x20), mload(returned))
            }
        }
        walkCalls[action]++;
        walkLength++;
    }

    function _assertAlongTheWalk() internal virtual {
        _assertEveryStatefulIdentity();
    }
}
