// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { UniPoolPairStatefulInvariantsTest } from "../integration/UniPoolPairStatefulInvariants.t.sol";
import { CurveRampHandler } from "../utils/CurveMatrix.sol";
import { MatrixPreset } from "./MatrixPreset.sol";

/// forge-config: default.invariant.runs = 32
/// forge-config: default.invariant.depth = 48
/// forge-config: default.isolate = true
/// forge-config: ci.isolate = true
contract UniPoolPairStatefulInvariantsMatrix is UniPoolPairStatefulInvariantsTest, MatrixPreset {
    string internal constant NO_LOAN_PAST_THE_BUFFER = "max A and gamma open no loan past the 0.3 % grid's buffer";

    function setUp() public override {
        _enterMatrix("core fuzz wide extremes", "UniPoolPairStatefulInvariants");
        super.setUp();
        if (_matrixRandom) {
            _applyRandomFees(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner);
            targetContract(
                address(new CurveRampHandler(IUniPoolFactory(address(factory)), IUniPoolPair(address(pair)), owner))
            );
        }
    }

    function _tier() internal view override returns (uint24 tier_) {
        tier_ = _presetTier(super._tier());
    }

    function _pairConfig() internal view override returns (PairCreationConfig memory config_) {
        config_ = _presetPairConfig(super._pairConfig());
    }

    function test_handlerDrivesLiquidityTransfers() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_handlerDrivesLiquidityTransfers();
    }

    function test_handlerDrivesDelegatedBurn() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        super.test_handlerDrivesDelegatedBurn();
    }

    function test_handlerDrivesCoreFlows() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (!_onPreset("MaxAMaxGamma@3000")) {
            super.test_handlerDrivesCoreFlows();
            return;
        }
        _driveCoreFlows();
        assertEq(handler.loansOpened(), 0, "the curve lends at no tick past the 0.3 % grid's buffer");
        assertEq(
            uint256(pair.ledger0().lentOrderTotal) + pair.ledger1().lentOrderTotal, 0, "nor admits a lent order past it"
        );
        assertGe(handler.ordersPlaced(), 1, "smoke: the plain order was placed");
        _assertBackingIdentity(true);
        _assertBackingIdentity(false);
        _assertWedgeBoth();
        invariant_lpBalancesSumToTheSupply();
    }

    function test_handlerDrivesLoanMoves() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@1000")) vm.skip(true, "max A and gamma on the 0.1 % grid leave the moves no room");
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_handlerDrivesLoanMoves();
    }

    function test_lowestTick_returnsToNoneOnceEveryLoanIsRepaid() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_lowestTick_returnsToNoneOnceEveryLoanIsRepaid();
    }

    function test_driverBooksAnUnrealizedInterestCut() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_driverBooksAnUnrealizedInterestCut();
    }

    function test_driverReachesBothLentClasses() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_driverReachesBothLentClasses();
    }

    function test_handlerDrivesLoanDelegationFlows() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_handlerDrivesLoanDelegationFlows();
    }

    function test_handlerDrivesOrderTransfers() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) vm.skip(true, "no lent order of this curve fills within the walk");
        super.test_handlerDrivesOrderTransfers();
    }

    function test_handlerOpensLoanBatches() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_handlerOpensLoanBatches();
    }

    function test_repay_delegationAuthBoundaries() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_repay_delegationAuthBoundaries();
    }

    function test_transferLoan_delegationAuthBoundaries() public override {
        if (_matrixRandom) vm.skip(true, RANDOM_DRAW_SKIPS_THE_WALK);
        if (_onPreset("MaxAMaxGamma@3000")) _assertTheCurveOpensNoLoan(NO_LOAN_PAST_THE_BUFFER);
        else super.test_transferLoan_delegationAuthBoundaries();
    }
}
