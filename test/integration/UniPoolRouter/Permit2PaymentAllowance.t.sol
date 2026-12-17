// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ActionConstants } from "@uniswap/v4-periphery/src/libraries/ActionConstants.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";
import { FixedPointMathLib } from "solady-0.1/utils/FixedPointMathLib.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { BorrowMultipleParams, BorrowParams, LoanParams, PairToken } from "../../../src/UniPoolTypes.sol";
import { IUniPoolModule } from "../../../src/interfaces/IUniPoolModule.sol";
import { IUniPoolPair } from "../../../src/interfaces/IUniPoolPair.sol";
import { deployRouter } from "../../utils/RouterProxy.sol";
import { MockERC20 } from "../UniPoolPairOrders.t.sol";
import { UniPoolRouterFixture, UniPoolRouterHandler } from "./utils/RouterFixture.sol";

contract Permit2PaymentAllowanceTest is UniPoolRouterFixture {
    bytes1 internal constant SWAP_EXACT_IN = bytes1(uint8(Commands.UNIPOOL_SWAP_EXACT_IN));
    bytes1 internal constant ADD_LIQUIDITY = bytes1(uint8(Commands.UNIPOOL_ADD_LIQUIDITY));
    bytes1 internal constant BORROW = bytes1(uint8(Commands.UNIPOOL_BORROW_MULTIPLE));
    bytes1 internal constant LEND = bytes1(uint8(Commands.UNIPOOL_LEND));
    bytes1 internal constant PULL = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM));
    bytes1 internal constant PULL_BATCH = bytes1(uint8(Commands.PERMIT2_TRANSFER_FROM_BATCH));
    bytes1 internal constant TOP_UP = bytes1(uint8(Commands.PERMIT2_TOP_UP));

    uint160 internal constant GRANT = 1_000_000e18;
    uint128 internal constant SWAP_IN = 1000e18;
    uint128 internal constant LEND_ASSETS = 10_000e18;
    uint128 internal constant DEPOSIT = 20_000e18;
    uint128 internal constant BORROWED = 15_000e18;
    uint24 internal constant LOAN_FEE_PIPS = 1000;
    uint160 internal constant FIRST_PULL = 5e18;
    uint160 internal constant SECOND_PULL = 7e18;
    uint256 internal constant ROUTER_HELD = 3e18;
    uint256 internal constant TOP_UP_TARGET = 5e18;
    uint256 internal constant BAND_SLACK = 1e30;

    struct Payment {
        bytes commands;
        bytes[] inputs;
        MockERC20 token;
        uint256 pulled;
        uint256 lastEntry;
    }

    IAllowanceTransfer internal realPermit2;
    uint48 internal expiration;
    address internal payer = makeAddr("payer");
    address internal recipient = makeAddr("recipient");

    function setUp() public override {
        super.setUp();
        realPermit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        router = UniPoolRouterHandler(
            payable(address(
                    deployRouter(
                        owner,
                        address(factory),
                        address(realPermit2),
                        address(weth),
                        address(enso),
                        address(0),
                        address(0)
                    )
                ))
        );
        expiration = uint48(vm.getBlockTimestamp() + 1 days);
        token0.mint(payer, 5_000_000e18);
        token1.mint(payer, 5_000_000e18);
        vm.startPrank(payer);
        token0.approve(address(realPermit2), type(uint256).max);
        token1.approve(address(realPermit2), type(uint256).max);
        vm.stopPrank();
    }

    function test_swapExactIn_debitsThePermit2AllowanceByExactlyTheInput() public {
        _assertDebitsExactlyThePull(_swap());
    }

    function test_swapExactIn_anAllowanceOneWeiShort_revertsInsufficientAllowance_andAnExactOneIsConsumedWhole()
        public
    {
        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(_swap());
    }

    function test_swapExactIn_anExpiredAllowance_revertsAllowanceExpired() public {
        _assertExpiresAfterItsLastSecond(_swap());
    }

    function test_lend_debitsThePermit2AllowanceByExactlyTheAssets() public {
        _assertDebitsExactlyThePull(_lend());
    }

    function test_lend_anAllowanceOneWeiShort_revertsInsufficientAllowance_andAnExactOneIsConsumedWhole() public {
        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(_lend());
    }

    function test_lend_anExpiredAllowance_revertsAllowanceExpired() public {
        _assertExpiresAfterItsLastSecond(_lend());
    }

    function test_borrowMultiple_withALoanFee_debitsTheAllowanceByTheCollateralPlusTheFee() public {
        (Payment memory payment, uint256 collateral, uint256 fee) = _borrow(LOAN_FEE_PIPS);
        assertGt(fee, 0, "setup: the loan books a fee");
        assertEq(payment.pulled, collateral + fee, "the borrow callback pulls two entries");

        _assertDebitsExactlyThePull(payment);
    }

    function test_borrowMultiple_withALoanFee_anAllowanceOneWeiShortOfTheFeeEntry_revertsInsufficientAllowance()
        public
    {
        (Payment memory payment,, uint256 fee) = _borrow(LOAN_FEE_PIPS);
        assertEq(payment.lastEntry, fee, "setup: the fee is the second entry");

        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(payment);
    }

    function test_borrowMultiple_withALoanFee_anAllowanceOneWeiShortOfTheCollateralEntry_revertsInsufficientAllowance()
        public
    {
        (Payment memory payment, uint256 collateral,) = _borrow(LOAN_FEE_PIPS);
        _grant(token1, uint160(collateral - 1), expiration);

        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.InsufficientAllowance.selector, collateral - 1));
        router.execute(payment.commands, payment.inputs);
    }

    function test_borrowMultiple_withALoanFee_anExpiredAllowance_revertsAllowanceExpired() public {
        (Payment memory payment,,) = _borrow(LOAN_FEE_PIPS);

        _assertExpiresAfterItsLastSecond(payment);
    }

    function test_borrowMultiple_withAZeroLoanFee_debitsTheAllowanceByExactlyTheCollateral() public {
        (Payment memory payment, uint256 collateral, uint256 fee) = _borrow(0);
        assertEq(fee, 0, "setup: a zero rate books no fee");
        assertEq(payment.pulled, collateral, "the borrow callback pulls the collateral entry alone");

        _assertDebitsExactlyThePull(payment);
    }

    function test_borrowMultiple_withAZeroLoanFee_anAllowanceOneWeiShortOfTheCollateral_revertsInsufficientAllowance()
        public
    {
        (Payment memory payment, uint256 collateral,) = _borrow(0);
        assertEq(payment.lastEntry, collateral, "setup: the collateral is the only entry");

        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(payment);
    }

    function test_borrowMultiple_withAZeroLoanFee_anExpiredAllowance_revertsAllowanceExpired() public {
        (Payment memory payment,,) = _borrow(0);

        _assertExpiresAfterItsLastSecond(payment);
    }

    function test_addLiquidity_debitsEachTokensAllowanceByExactlyItsDeposit() public {
        (bytes memory commands, bytes[] memory inputs) = _deposit();
        (uint256 basis0, uint256 basis1) = _pair().previewMintBasis();
        uint256 expected1 = FixedPointMathLib.fullMulDiv(DEPOSIT, basis1, basis0);
        uint256[2] memory held = [token0.balanceOf(payer), token1.balanceOf(payer)];
        _grant(token0, GRANT, expiration);
        _grant(token1, GRANT, expiration);

        vm.prank(payer);
        router.execute(commands, inputs);

        assertLt(expected1, DEPOSIT, "setup: the ratio cuts the token1 side");
        assertEq(_left(token0), GRANT - DEPOSIT, "Permit2 debited the token0 entry by the token0 deposit");
        assertEq(_left(token1), GRANT - expected1, "Permit2 debited the token1 entry by the token1 deposit");
        assertEq(held[0] - token0.balanceOf(payer), DEPOSIT, "the payer paid the token0 deposit");
        assertEq(held[1] - token1.balanceOf(payer), expected1, "the payer paid the token1 deposit");
        assertEq(_expirationOf(token0), expiration, "the pull leaves the token0 expiration alone");
        assertEq(_expirationOf(token1), expiration, "the pull leaves the token1 expiration alone");
    }

    function test_addLiquidity_anAllowanceOneWeiShortOnEitherToken_revertsInsufficientAllowance() public {
        (bytes memory commands, bytes[] memory inputs) = _deposit();
        (uint256 amount0, uint256 amount1) = _measuredDeposit(commands, inputs);

        _grant(token0, uint160(amount0 - 1), expiration);
        _grant(token1, uint160(amount1), expiration);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.InsufficientAllowance.selector, amount0 - 1));
        router.execute(commands, inputs);

        _grant(token0, uint160(amount0), expiration);
        _grant(token1, uint160(amount1 - 1), expiration);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.InsufficientAllowance.selector, amount1 - 1));
        router.execute(commands, inputs);

        assertEq(_left(token0), amount0, "the first entry's debit was rolled back with the second");
        _grant(token1, uint160(amount1), expiration);
        vm.prank(payer);
        router.execute(commands, inputs);

        assertEq(_left(token0), 0, "an allowance equal to the token0 deposit is consumed whole");
        assertEq(_left(token1), 0, "an allowance equal to the token1 deposit is consumed whole");
    }

    function test_addLiquidity_anExpiredAllowanceOnEitherToken_revertsAllowanceExpired() public {
        (bytes memory commands, bytes[] memory inputs) = _deposit();
        uint48 lastSecond = uint48(vm.getBlockTimestamp());
        uint256 snapshot = vm.snapshotState();
        _grant(token0, GRANT, lastSecond);
        _grant(token1, GRANT, lastSecond);
        vm.prank(payer);
        router.execute(commands, inputs);
        assertLt(_left(token0), GRANT, "both entries are pulled in the allowances' last second");
        assertLt(_left(token1), GRANT, "both entries are pulled in the allowances' last second");
        vm.revertToState(snapshot);

        vm.warp(lastSecond + 1);
        _grant(token0, GRANT, expiration);
        _grant(token1, GRANT, lastSecond);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.AllowanceExpired.selector, lastSecond));
        router.execute(commands, inputs);

        _grant(token0, GRANT, lastSecond);
        _grant(token1, GRANT, expiration);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.AllowanceExpired.selector, lastSecond));
        router.execute(commands, inputs);

        assertEq(_left(token0), GRANT, "the refused deposit debited no token0 allowance");
        assertEq(_left(token1), GRANT, "the refused deposit debited no token1 allowance");
    }

    function test_permit2TransferFrom_debitsThePermit2AllowanceByExactlyTheAmount() public {
        _assertDebitsExactlyThePull(_pull());
        assertEq(token0.balanceOf(recipient), FIRST_PULL, "the recipient was paid");
    }

    function test_permit2TransferFrom_anAllowanceOneWeiShort_revertsInsufficientAllowance() public {
        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(_pull());
    }

    function test_permit2TransferFrom_anExpiredAllowance_revertsAllowanceExpired() public {
        _assertExpiresAfterItsLastSecond(_pull());
    }

    function test_permit2TransferFromBatch_debitsThePermit2AllowanceByTheSumOfItsEntries() public {
        _assertDebitsExactlyThePull(_pullBatch());
        assertEq(token0.balanceOf(recipient), FIRST_PULL, "the first entry paid its recipient");
        assertEq(token0.balanceOf(address(router)), SECOND_PULL, "the second entry paid the router");
    }

    function test_permit2TransferFromBatch_anAllowanceOneWeiShortOfTheLastEntry_revertsInsufficientAllowance() public {
        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(_pullBatch());
    }

    function test_permit2TransferFromBatch_anExpiredAllowance_revertsAllowanceExpired() public {
        _assertExpiresAfterItsLastSecond(_pullBatch());
    }

    function test_permit2TopUp_debitsThePermit2AllowanceByExactlyTheShortfall() public {
        _assertDebitsExactlyThePull(_topUp());
        assertEq(token0.balanceOf(address(router)), TOP_UP_TARGET, "the router holds the target");
    }

    function test_permit2TopUp_anAllowanceOneWeiShortOfTheShortfall_revertsInsufficientAllowance() public {
        _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(_topUp());
    }

    function test_permit2TopUp_anExpiredAllowance_revertsAllowanceExpired() public {
        _assertExpiresAfterItsLastSecond(_topUp());
    }

    function _assertDebitsExactlyThePull(Payment memory payment) internal {
        uint256 held = payment.token.balanceOf(payer);
        _grant(payment.token, GRANT, expiration);

        vm.prank(payer);
        router.execute(payment.commands, payment.inputs);

        assertGt(payment.pulled, 0, "setup: the command pulls something");
        assertEq(_left(payment.token), GRANT - payment.pulled, "Permit2 debited exactly what the command pulled");
        assertEq(held - payment.token.balanceOf(payer), payment.pulled, "the payer paid what its allowance lost");
        assertEq(_expirationOf(payment.token), expiration, "the pull leaves the expiration alone");
        assertEq(payment.token.allowance(payer, address(router)), 0, "the payer never approved the router itself");
    }

    function _assertOneWeiShortIsRefusedAndAnExactAllowanceIsConsumedWhole(Payment memory payment) internal {
        uint256 held = payment.token.balanceOf(payer);
        _grant(payment.token, uint160(payment.pulled - 1), expiration);

        vm.prank(payer);
        vm.expectRevert(
            abi.encodeWithSelector(IAllowanceTransfer.InsufficientAllowance.selector, payment.lastEntry - 1)
        );
        router.execute(payment.commands, payment.inputs);

        assertEq(_left(payment.token), payment.pulled - 1, "the refused pull debited nothing");
        assertEq(payment.token.balanceOf(payer), held, "the refused pull moved nothing");

        _grant(payment.token, uint160(payment.pulled), expiration);
        vm.prank(payer);
        router.execute(payment.commands, payment.inputs);

        assertEq(_left(payment.token), 0, "an allowance equal to the pull is consumed whole");
        assertEq(held - payment.token.balanceOf(payer), payment.pulled, "the payer paid the pull");
    }

    function _assertExpiresAfterItsLastSecond(Payment memory payment) internal {
        uint256 held = payment.token.balanceOf(payer);
        uint48 lastSecond = uint48(vm.getBlockTimestamp());
        _grant(payment.token, GRANT, lastSecond);
        uint256 snapshot = vm.snapshotState();
        vm.prank(payer);
        router.execute(payment.commands, payment.inputs);
        assertEq(_left(payment.token), GRANT - payment.pulled, "the allowance is spendable in its last second");
        vm.revertToState(snapshot);

        vm.warp(lastSecond + 1);
        vm.prank(payer);
        vm.expectRevert(abi.encodeWithSelector(IAllowanceTransfer.AllowanceExpired.selector, lastSecond));
        router.execute(payment.commands, payment.inputs);

        assertEq(_left(payment.token), GRANT, "the refused pull debited nothing");
        assertEq(payment.token.balanceOf(payer), held, "the refused pull moved nothing");
    }

    function _swap() internal view returns (Payment memory payment_) {
        payment_ = _single(
            SWAP_EXACT_IN,
            abi.encode(
                uint256(SWAP_IN),
                uint128(0),
                _path(address(token0), address(token1)),
                payer,
                IUniPoolModule.PaymentType.Permit2
            ),
            SWAP_IN
        );
    }

    function _lend() internal view returns (Payment memory payment_) {
        payment_ = _single(
            LEND,
            abi.encode(
                address(pair),
                true,
                uint256(LEND_ASSETS),
                ActionConstants.MSG_SENDER,
                IUniPoolModule.PaymentType.Permit2
            ),
            LEND_ASSETS
        );
    }

    function _pull() internal view returns (Payment memory payment_) {
        payment_ = _single(PULL, abi.encode(address(token0), recipient, FIRST_PULL), FIRST_PULL);
    }

    function _pullBatch() internal view returns (Payment memory payment_) {
        IAllowanceTransfer.AllowanceTransferDetails[] memory entries =
            new IAllowanceTransfer.AllowanceTransferDetails[](2);
        entries[0] = IAllowanceTransfer.AllowanceTransferDetails({
            from: payer, to: recipient, amount: FIRST_PULL, token: address(token0)
        });
        entries[1] = IAllowanceTransfer.AllowanceTransferDetails({
            from: payer, to: address(router), amount: SECOND_PULL, token: address(token0)
        });
        payment_ = _single(PULL_BATCH, abi.encode(entries), uint256(FIRST_PULL) + SECOND_PULL);
        payment_.lastEntry = SECOND_PULL;
    }

    function _topUp() internal returns (Payment memory payment_) {
        token0.mint(address(router), ROUTER_HELD);
        payment_ = _single(
            TOP_UP, abi.encode(address(token0), TOP_UP_TARGET, uint160(TOP_UP_TARGET)), TOP_UP_TARGET - ROUTER_HELD
        );
    }

    function _borrow(uint24 loanFeePips) internal returns (Payment memory payment_, uint256 collateral_, uint256 fee_) {
        PairToken[] memory sides = new PairToken[](2);
        sides[0] = PairToken({ pair: _pair(), isToken0: true });
        sides[1] = PairToken({ pair: _pair(), isToken0: false });
        factory.setProtocolLoanFeePips(loanFeePips, sides);
        BorrowParams memory single = _buildToken0Borrow(payer, BORROWED, 6);
        LoanParams[] memory loans = new LoanParams[](1);
        loans[0] = single.loanParams;
        payment_ = _single(
            BORROW,
            abi.encode(
                address(pair),
                BorrowMultipleParams({ isToken0: true, loanParams: loans, owner: payer, to: payer, callbackData: "" }),
                IUniPoolModule.PaymentType.Permit2
            ),
            0
        );
        payment_.token = token1;
        (collateral_, fee_) = _measuredBorrow(payment_);
        payment_.pulled = collateral_ + fee_;
        payment_.lastEntry = fee_ == 0 ? collateral_ : fee_;
    }

    function _measuredBorrow(Payment memory payment) internal returns (uint256 collateral_, uint256 fee_) {
        uint256 snapshot = vm.snapshotState();
        (uint256 escrowBefore, uint256 feesBefore) = _token1EscrowAndFees();
        _grant(token1, GRANT, expiration);
        vm.prank(payer);
        router.execute(payment.commands, payment.inputs);
        (uint256 escrowAfter, uint256 feesAfter) = _token1EscrowAndFees();
        (collateral_, fee_) = (escrowAfter - escrowBefore, feesAfter - feesBefore);
        vm.revertToState(snapshot);
        assertGt(collateral_, 0, "setup: the loan escrows collateral");
    }

    function _token1EscrowAndFees() internal view returns (uint256 escrow_, uint256 fees_) {
        (, escrow_,,,,) = _pair().getSideLedger(false);
        (, fees_) = _pair().getAccumulatedProtocolFees();
    }

    function _deposit() internal view returns (bytes memory commands_, bytes[] memory inputs_) {
        commands_ = abi.encodePacked(ADD_LIQUIDITY);
        inputs_ = new bytes[](1);
        inputs_[0] = abi.encode(
            IUniPoolModule.AddLiquidityParams({
                pair: address(pair),
                tokenA: address(token0),
                tokenB: address(token1),
                amountADesired: DEPOSIT,
                amountBDesired: DEPOSIT,
                amountAMin: 0,
                amountBMin: 0,
                vrAMaxDelta: BAND_SLACK,
                vrBMaxDelta: BAND_SLACK,
                to: payer
            }),
            IUniPoolModule.PaymentType.Permit2
        );
    }

    function _measuredDeposit(bytes memory commands, bytes[] memory inputs)
        internal
        returns (uint256 amount0_, uint256 amount1_)
    {
        uint256 snapshot = vm.snapshotState();
        _grant(token0, GRANT, expiration);
        _grant(token1, GRANT, expiration);
        vm.prank(payer);
        router.execute(commands, inputs);
        (amount0_, amount1_) = (GRANT - _left(token0), GRANT - _left(token1));
        vm.revertToState(snapshot);
        assertGt(amount0_, 0, "setup: the deposit pulls token0");
        assertGt(amount1_, 0, "setup: the deposit pulls token1");
    }

    function _single(bytes1 command, bytes memory input, uint256 pulled)
        internal
        view
        returns (Payment memory payment_)
    {
        payment_.commands = abi.encodePacked(command);
        payment_.inputs = new bytes[](1);
        payment_.inputs[0] = input;
        payment_.token = token0;
        payment_.pulled = pulled;
        payment_.lastEntry = pulled;
    }

    function _grant(MockERC20 token, uint160 amount, uint48 expiresAt) internal {
        vm.prank(payer);
        realPermit2.approve(address(token), address(router), amount, expiresAt);
    }

    function _left(MockERC20 token) internal view returns (uint256 left_) {
        (left_,,) = realPermit2.allowance(payer, address(token), address(router));
    }

    function _expirationOf(MockERC20 token) internal view returns (uint256 expiration_) {
        (, expiration_,) = realPermit2.allowance(payer, address(token), address(router));
    }

    function _pair() internal view returns (IUniPoolPair pair_) {
        pair_ = IUniPoolPair(address(pair));
    }
}
