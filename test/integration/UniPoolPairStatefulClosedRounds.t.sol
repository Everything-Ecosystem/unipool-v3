// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { console } from "forge-std/console.sol";

import { SealableMintToken } from "../utils/SealableMintToken.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";
import { ClosedBaseline, ClosedGain, ClosedSystemActions } from "./UniPoolPairStatefulClosedSystem.t.sol";
import { UniPoolPairInvariantHandler } from "./UniPoolPairStatefulInvariants.t.sol";
import { UniPoolPairStatefulWalk } from "./UniPoolPairStatefulWalk.t.sol";
import { UniPoolPairFillHarness } from "./UniPoolPairSwapFill.t.sol";

abstract contract ClosedRoundJudge is ClosedSystemActions {
    uint256 public liquidationRoundsJudged;
    uint256 public liquidationRoundsThatLeftTheUsersRicher;
    uint256 public liquidationRoundsSwappedBack;
    uint256 public liquidationRoundsLargestLossWad;
    uint256 public liquidationRoundsAcrossARepeg;
    uint256 public repegRoundsSeen;
    uint256 public repegRoundsThatLeftTheUsersRicher;
    uint256 public repegRoundsLargestGainWad;
    ClosedGain internal firstLiquidationGain;

    function windDownAndJudgeEveryRound(uint256) external {
        _windDownAndJudge();
    }

    function liquidationRound(bool isToken0, uint256 amountSeed, uint256 tickSeed, uint256 backSeed) external {
        this.openLoan(isToken0, amountSeed, tickSeed);
        this.crashPastTheLowestLoan(isToken0);
        this.liquidateSome(25);
        if (backSeed % 3 != 0) {
            this.swapExactIn(!isToken0, backSeed);
            liquidationRoundsSwappedBack++;
        }
        _windDownAndJudge();
    }

    function firstLiquidationGainOf() external view returns (ClosedGain memory gain_) {
        gain_ = firstLiquidationGain;
    }

    function _windDownAndJudge() internal {
        ClosedBaseline memory base = closedBaseline;
        uint256 incomplete = closedRoundsIncomplete;
        this.windDown(0);
        if (!base.set || closedRoundsIncomplete != incomplete) return;
        bool liquidated = closedLiquidations() != base.liquidations;
        bool repegged = closedBaseline.priceScale != base.priceScale;
        if (!liquidated && !repegged) return;
        int256 gain = _gainAtTheBaselineSpot(base);
        if (!liquidated) {
            repegRoundsSeen++;
            if (gain > 0) {
                repegRoundsThatLeftTheUsersRicher++;
                if (uint256(gain) / WAD > repegRoundsLargestGainWad) repegRoundsLargestGainWad = uint256(gain) / WAD;
            }
            return;
        }
        liquidationRoundsJudged++;
        if (repegged) liquidationRoundsAcrossARepeg++;
        if (gain <= 0) {
            if (uint256(-gain) / WAD > liquidationRoundsLargestLossWad) {
                liquidationRoundsLargestLossWad = uint256(-gain) / WAD;
            }
            return;
        }
        if (liquidationRoundsThatLeftTheUsersRicher == 0) {
            firstLiquidationGain = ClosedGain({
                round: closedRounds,
                held0Before: base.held0,
                held1Before: base.held1,
                held0After: closedBaseline.held0,
                held1After: closedBaseline.held1,
                spot: base.spot
            });
        }
        liquidationRoundsThatLeftTheUsersRicher++;
    }

    function closedLiquidations() public view returns (uint256 liquidations_) {
        liquidations_ = _closedLiquidations();
    }

    function _gainAtTheBaselineSpot(ClosedBaseline memory base) internal view returns (int256 gain_) {
        gain_ = (int256(closedBaseline.held0) - int256(base.held0)) * int256(PRECISION0 * WAD)
            + (int256(closedBaseline.held1) - int256(base.held1)) * int256(PRECISION1 * base.spot);
    }
}

contract ClosedRoundJudgeHandler is ClosedRoundJudge {
    constructor(UniPoolPairFillHarness harness, MockERC20 mockToken0, MockERC20 mockToken1)
        UniPoolPairInvariantHandler(harness, mockToken0, mockToken1)
    { }
}

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 64
/// forge-config: ci.invariant.runs = 32
/// forge-config: ci.invariant.depth = 64
contract UniPoolPairStatefulClosedRoundsTest is UniPoolPairStatefulWalk {
    uint256 internal constant FUNDING = 1e33;

    ClosedRoundJudgeHandler internal rounds;
    uint256 internal sealedSupply0;
    uint256 internal sealedSupply1;

    function setUp() public override {
        super.setUp();
        _register(ClosedRoundJudge.windDownAndJudgeEveryRound.selector, "u");
        _register(ClosedRoundJudge.liquidationRound.selector, "buuu");
        token0.mint(address(rounds), FUNDING);
        token1.mint(address(rounds), FUNDING);
        SealableMintToken(address(token0)).seal();
        SealableMintToken(address(token1)).seal();
        sealedSupply0 = token0.totalSupply();
        sealedSupply1 = token1.totalSupply();
        rounds.windDownAndJudgeEveryRound(0);
    }

    function invariant_noRoundAcrossALiquidationLeavesTheUsersRicherAtItsBaselineSpot() public view {
        _assertEveryStatefulIdentity();
        _assertTheSealHolds();
        _assertNoJudgedRoundLeftTheUsersRicher();
    }

    function afterInvariant() external view override {
        console.log(
            "liquidation rounds judged / swapped back:",
            rounds.liquidationRoundsJudged(),
            rounds.liquidationRoundsSwappedBack()
        );
        console.log("largest loss of a liquidation round (token0 value):", rounds.liquidationRoundsLargestLossWad());
        console.log("of them across a repeg:", rounds.liquidationRoundsAcrossARepeg());
        console.log(
            "repeg rounds / richer at the baseline spot:",
            rounds.repegRoundsSeen(),
            rounds.repegRoundsThatLeftTheUsersRicher()
        );
        console.log("largest gain of a repeg round (token0 value):", rounds.repegRoundsLargestGainWad());
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_liquidationRound_eachSideWithAndWithoutASwapBack_theUsersHoldLessAtTheBaselineSpot() public {
        rounds.liquidationRound(false, 200_001e18, 40, 3);
        rounds.liquidationRound(false, 200_001e18, 40, 60_001e18);
        rounds.liquidationRound(true, 200_000e18, 40, 3);
        rounds.liquidationRound(true, 200_000e18, 40, 30_001e18);

        console.log("rounds / incomplete:", rounds.closedRounds(), rounds.closedRoundsIncomplete());
        console.log("loans opened / liquidation ticks:", rounds.loansOpened(), rounds.closedLiquidations());
        console.log(
            "liquidation rounds / repeg-only rounds:", rounds.liquidationRoundsJudged(), rounds.repegRoundsSeen()
        );
        assertEq(rounds.closedRoundsIncomplete(), 0, "an exit of a wind-down was refused");
        assertGe(rounds.liquidationRoundsJudged(), 2, "the liquidation rounds were judged");
        assertGt(rounds.liquidationRoundsLargestLossWad(), 0, "a liquidation round cost its users nothing");
        _assertNoJudgedRoundLeftTheUsersRicher();
        _assertTheSealHolds();
        _assertEveryStatefulIdentity();
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_firstSeed_noLiquidationRoundLeavesTheUsersRicher() public {
        _walk(31, 96, 16);
        rounds.windDownAndJudgeEveryRound(0);
        _assertAlongTheWalk();
        assertGt(rounds.liquidationRoundsJudged(), 0, "the walk judged no liquidation round");
    }

    /// forge-config: default.isolate = true
    /// forge-config: ci.isolate = true
    function test_walk_secondSeed_noLiquidationRoundLeavesTheUsersRicher() public {
        _walk(32, 96, 16);
        rounds.windDownAndJudgeEveryRound(0);
        _assertAlongTheWalk();
        assertGt(rounds.liquidationRoundsJudged(), 0, "the walk judged no liquidation round");
    }

    function _genesisTokens() internal override returns (MockERC20 a_, MockERC20 b_) {
        a_ = MockERC20(address(new SealableMintToken("Rounds A", "RNDA", 18)));
        b_ = MockERC20(address(new SealableMintToken("Rounds B", "RNDB", 18)));
    }

    function _newHandler() internal override returns (UniPoolPairInvariantHandler handler_) {
        rounds = new ClosedRoundJudgeHandler(pair, token0, token1);
        handler_ = rounds;
    }

    function _handlerSelectors() internal view override returns (bytes4[] memory selectors_) {
        bytes4[] memory base = super._handlerSelectors();
        selectors_ = new bytes4[](base.length + 5);
        for (uint256 i; i < base.length; ++i) {
            selectors_[i] = base[i];
        }
        selectors_[base.length] = ClosedRoundJudge.windDownAndJudgeEveryRound.selector;
        selectors_[base.length + 1] = ClosedRoundJudge.windDownAndJudgeEveryRound.selector;
        selectors_[base.length + 2] = ClosedRoundJudge.liquidationRound.selector;
        selectors_[base.length + 3] = ClosedRoundJudge.liquidationRound.selector;
        selectors_[base.length + 4] = ClosedRoundJudge.liquidationRound.selector;
    }

    function _assertAlongTheWalk() internal override {
        _assertEveryStatefulIdentity();
        _assertTheSealHolds();
        _assertNoJudgedRoundLeftTheUsersRicher();
    }

    function _assertTheSealHolds() internal view {
        assertEq(token0.totalSupply(), sealedSupply0, "token0 was created or destroyed after the seal");
        assertEq(token1.totalSupply(), sealedSupply1, "token1 was created or destroyed after the seal");
        assertEq(_heldByTheKnownHolders(token0), sealedSupply0, "token0 left the sealed system");
        assertEq(_heldByTheKnownHolders(token1), sealedSupply1, "token1 left the sealed system");
    }

    function _heldByTheKnownHolders(MockERC20 token) internal view returns (uint256 held_) {
        held_ = token.balanceOf(address(pair)) + token.balanceOf(feeCollector) + token.balanceOf(owner)
            + token.balanceOf(lp);
        for (uint256 a; a < 3; ++a) {
            held_ += token.balanceOf(rounds.liquidityActor(a));
        }
    }

    function _assertNoJudgedRoundLeftTheUsersRicher() internal view {
        if (rounds.liquidationRoundsThatLeftTheUsersRicher() != 0) {
            ClosedGain memory gain = rounds.firstLiquidationGainOf();
            console.log("first liquidation round that left the users richer:", gain.round);
            console.log("token0 held before / after:", gain.held0Before, gain.held0After);
            console.log("token1 held before / after:", gain.held1Before, gain.held1After);
            console.log("valued at the spot:", gain.spot);
        }
        assertEq(
            rounds.liquidationRoundsThatLeftTheUsersRicher(),
            0,
            "a round across a liquidation left the users richer at its baseline spot"
        );
        assertEq(rounds.closedRoundsThatLeftTheUsersRicher(), 0, "a round on a fixed curve left the users richer");
    }
}
