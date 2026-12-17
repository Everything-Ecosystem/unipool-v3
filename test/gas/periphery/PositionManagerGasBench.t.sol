// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";
import { PermitHash } from "permit2/src/libraries/PermitHash.sol";
import { DeployPermit2 } from "permit2/test/utils/DeployPermit2.sol";

import { UniPoolLiquidityPositionManager } from "../../../src/UniPoolLiquidityPositionManager.sol";
import { FillTickParams } from "../../../src/UniPoolTypes.sol";
import { IUniPoolLiquidityPositionManager } from "../../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { deployLiquidityPositionManager } from "../../utils/LiquidityPositionManagerProxy.sol";
import { MockERC20Flex } from "../../utils/MockERC20Flex.sol";
import { GasBenchFixture } from "../fixtures/GasBenchFixture.sol";

contract PositionManagerGasBenchTest is GasBenchFixture {
    uint128 internal constant LEG = 1000e18;
    uint128 internal constant LEG_FILL_IN = 300e18;
    uint160 internal constant PERMIT_AMOUNT = 1000e18;

    IAllowanceTransfer internal permit2;
    UniPoolLiquidityPositionManager internal manager;
    address internal signer;
    uint256 internal signerKey;

    function setUp() public override {
        super.setUp();
        permit2 = IAllowanceTransfer(new DeployPermit2().deployPermit2());
        manager = deployLiquidityPositionManager(owner, address(factory), address(permit2));
        (signer, signerKey) = makeAddrAndKey("lpm signer");
        MockERC20Flex[2] memory tokens = [token0, token1];
        vm.startPrank(lp2);
        for (uint256 i; i < tokens.length; ++i) {
            tokens[i].approve(address(permit2), type(uint256).max);
            permit2.approve(address(tokens[i]), address(manager), type(uint160).max, type(uint48).max);
        }
        vm.stopPrank();
    }

    function _runsOnEveryPairType() internal pure override returns (bool every_) {
        every_ = false;
    }

    function _legs(uint256 n)
        internal
        view
        returns (
            IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits_,
            IUniPoolLiquidityPositionManager.LegClose[] memory closes_
        )
    {
        int24 st = _spotTick();
        deposits_ = new IUniPoolLiquidityPositionManager.LegDeposit[](n);
        closes_ = new IUniPoolLiquidityPositionManager.LegClose[](n);
        for (uint256 i; i < n; ++i) {
            int24 tick = st - 1 - int24(int256(i));
            deposits_[i] = IUniPoolLiquidityPositionManager.LegDeposit({
                tick: tick, amount0Max: LEG, amount1Max: 0, minShares: 0
            });
            closes_[i] = IUniPoolLiquidityPositionManager.LegClose({ tick: tick, fractionWad: WAD });
        }
    }

    function _legCount(uint256 tokenId) internal view returns (uint256 count_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        count_ = legs.length;
    }

    function _legShares(uint256 tokenId, int24 tick) internal view returns (uint128 shares_) {
        (, IUniPoolLiquidityPositionManager.LegView[] memory legs) = manager.getPosition(tokenId);
        for (uint256 i; i < legs.length; ++i) {
            if (legs[i].tick == tick) shares_ = legs[i].shares;
        }
    }

    function _mintPosition(uint256 n) internal returns (uint256 tokenId_) {
        (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits,) = _legs(n);
        vm.prank(lp2);
        (tokenId_,,) = manager.mint(address(pair), deposits, lp2, vm.getBlockTimestamp());
    }

    function _fillLegs(uint256 n) internal {
        (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits,) = _legs(n);
        vm.startPrank(taker);
        for (uint256 i; i < n; ++i) {
            pair.fillTick(
                FillTickParams({
                    isToken0Out: true, tick: deposits[i].tick, amountIn: LEG_FILL_IN, amountOut: 0, to: taker
                })
            );
        }
        vm.stopPrank();
    }

    function test_gas_lpmMint_legs_empty() public {
        uint256[5] memory ns = [uint256(1), 8, 16, 32, 64];
        for (uint256 i; i < ns.length; ++i) {
            uint256 root = vm.snapshotState();
            (IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits,) = _legs(ns[i]);
            _enterState(State.Empty);
            bytes memory data = abi.encodeCall(
                IUniPoolLiquidityPositionManager.mint, (address(pair), deposits, lp2, vm.getBlockTimestamp())
            );
            vm.prank(lp2);
            (uint256 used, bytes memory ret) = _measureCall(address(manager), data);
            (uint256 tokenId,,) = abi.decode(ret, (uint256, uint256, uint256));
            assertEq(manager.ownerOf(tokenId), lp2, "POSITION-MANAGER-01: the token is the holder's");
            assertEq(_legCount(tokenId), ns[i], "POSITION-MANAGER-01: every leg is held");
            _record(
                "POSITION-MANAGER-01",
                string.concat(vm.toString(ns[i]), ns[i] == 1 ? " one-sided leg" : " one-sided legs"),
                used
            );
            vm.revertToState(root);
        }
    }

    function _increase(uint256 tokenId, int24 tick) internal returns (uint256 gas_) {
        IUniPoolLiquidityPositionManager.LegDeposit[] memory deposits =
            new IUniPoolLiquidityPositionManager.LegDeposit[](1);
        deposits[0] =
            IUniPoolLiquidityPositionManager.LegDeposit({ tick: tick, amount0Max: LEG, amount1Max: 0, minShares: 0 });
        bytes memory data =
            abi.encodeCall(IUniPoolLiquidityPositionManager.increase, (tokenId, deposits, vm.getBlockTimestamp()));
        vm.prank(lp2);
        (gas_,) = _measureCall(address(manager), data);
    }

    function test_gas_lpmIncrease_existingAndNewLeg_empty() public {
        uint256 tokenId = _mintPosition(1);
        int24 tick = _spotTick() - 1;
        uint128 shares = _legShares(tokenId, tick);
        _enterState(State.Empty);
        uint256 root = vm.snapshotState();
        uint256 used = _increase(tokenId, tick);
        assertGt(_legShares(tokenId, tick), shares, "POSITION-MANAGER-02: the existing leg grew");
        _record("POSITION-MANAGER-02", "increase, existing leg", used);
        vm.revertToState(root);
        used = _increase(tokenId, tick - 1);
        assertEq(_legCount(tokenId), 2, "POSITION-MANAGER-02: the new leg is held");
        _record("POSITION-MANAGER-02", "increase, new leg", used);
    }

    function _close(uint256 tokenId, IUniPoolLiquidityPositionManager.LegClose[] memory closes)
        internal
        returns (uint256 gas_, uint256 paid0_, uint256 paid1_)
    {
        bytes memory data = abi.encodeCall(
            IUniPoolLiquidityPositionManager.close, (tokenId, closes, lp2, vm.getBlockTimestamp())
        );
        vm.prank(lp2);
        bytes memory ret;
        (gas_, ret) = _measureCall(address(manager), data);
        (paid0_, paid1_) = abi.decode(ret, (uint256, uint256));
    }

    function _closeLegs(uint256 n, uint256 fractionWad, bool filled, string memory variant) internal {
        uint256 root = vm.snapshotState();
        uint256 tokenId = _mintPosition(n);
        if (filled) _fillLegs(n);
        (, IUniPoolLiquidityPositionManager.LegClose[] memory closes) = _legs(n);
        for (uint256 i; i < n; ++i) {
            closes[i].fractionWad = fractionWad;
        }
        _enterState(State.Empty);
        (uint256 used, uint256 paid0, uint256 paid1) = _close(tokenId, closes);
        assertGt(paid0, 0, "POSITION-MANAGER-02: the close paid token0");
        if (filled) assertGt(paid1, 0, "POSITION-MANAGER-02: the close paid the filled token1");
        assertEq(_legCount(tokenId), fractionWad == WAD ? 0 : n, "POSITION-MANAGER-02: the closed legs left");
        _record("POSITION-MANAGER-02", variant, used);
        vm.revertToState(root);
    }

    function test_gas_lpmClose_wholeHalfAndTwoSided_empty() public {
        _closeLegs(1, WAD, false, "close, 1 leg whole");
        _closeLegs(1, WAD / 2, false, "close, 1 leg half");
        _closeLegs(1, WAD, true, "close, 1 leg whole, two-sided after a fill");
        _closeLegs(8, WAD, true, "close, 8 legs whole, two-sided after a fill");
    }

    function _closeAndValue(uint256 n) internal returns (uint256 close_, uint256 value_) {
        uint256 root = vm.snapshotState();
        uint256 tokenId = _mintPosition(n);
        _fillLegs(n);
        (, IUniPoolLiquidityPositionManager.LegClose[] memory closes) = _legs(n);
        _enterState(State.Empty);
        bytes memory data = abi.encodeCall(IUniPoolLiquidityPositionManager.positionAmounts, (tokenId));
        (value_,) = _measureCall(address(manager), data);
        (close_,,) = _close(tokenId, closes);
        vm.revertToState(root);
    }

    function test_gas_lpmClose_perLegCostIsLinear_empty() public {
        (uint256 closeOne, uint256 valueOne) = _closeAndValue(1);
        (uint256 closeMany, uint256 valueMany) = _closeAndValue(33);
        uint256 closePerLeg = (closeMany - closeOne) / 32;
        uint256 valuePerLeg = (valueMany - valueOne) / 32;
        assertLt(closePerLeg, 200_000, "POSITION-MANAGER-04: a two-sided leg closes for under 200k gas");
        assertLt(valuePerLeg, 130_000, "POSITION-MANAGER-04: a two-sided leg values for under 130k gas");
        _record("POSITION-MANAGER-04", "close, 1 two-sided leg", closeOne);
        _record("POSITION-MANAGER-04", "close, 33 two-sided legs", closeMany);
        _record("POSITION-MANAGER-04", "close, per extra leg", closePerLeg);
        _recordView("POSITION-MANAGER-04", "positionAmounts, 1 two-sided leg", valueOne);
        _recordView("POSITION-MANAGER-04", "positionAmounts, 33 two-sided legs", valueMany);
        _recordView("POSITION-MANAGER-04", "positionAmounts, per extra leg", valuePerLeg);
    }

    function test_gas_lpmUnwrap_wholeLeg_empty() public {
        uint256 tokenId = _mintPosition(1);
        int24 tick = _spotTick() - 1;
        uint128 shares = _legShares(tokenId, tick);
        IUniPoolLiquidityPositionManager.LegShares[] memory moves = new IUniPoolLiquidityPositionManager.LegShares[](1);
        moves[0] = IUniPoolLiquidityPositionManager.LegShares({ tick: tick, shares: shares });
        bytes memory data = abi.encodeCall(IUniPoolLiquidityPositionManager.unwrap, (tokenId, moves, lp2));
        _enterState(State.Empty);
        vm.prank(lp2);
        (uint256 used,) = _measureCall(address(manager), data);
        assertEq(
            pair.getLiquidityPosition(lp2, tick).shares, shares, "POSITION-MANAGER-02: the holder holds the shares"
        );
        assertEq(_legCount(tokenId), 0, "POSITION-MANAGER-02: the leg left the token");
        _record("POSITION-MANAGER-02", "unwrap, 1 leg whole", used);
    }

    function test_gas_lpmBurn_emptied_empty() public {
        uint256 tokenId = _mintPosition(1);
        (, IUniPoolLiquidityPositionManager.LegClose[] memory closes) = _legs(1);
        _close(tokenId, closes);
        _enterState(State.Empty);
        _recordCallAs(
            "POSITION-MANAGER-02",
            "burn, emptied token",
            lp2,
            address(manager),
            abi.encodeCall(IUniPoolLiquidityPositionManager.burn, (tokenId))
        );
        assertEq(manager.balanceOf(lp2), 0, "POSITION-MANAGER-02: the token is burned");
    }

    function _details(address token) internal view returns (IAllowanceTransfer.PermitDetails memory details_) {
        details_ = IAllowanceTransfer.PermitDetails({
            token: token, amount: PERMIT_AMOUNT, expiration: uint48(vm.getBlockTimestamp() + 1 days), nonce: 0
        });
    }

    function _signed(bytes32 structHash) internal view returns (bytes memory sig_) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", permit2.DOMAIN_SEPARATOR(), structHash));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(signerKey, digest);
        sig_ = abi.encodePacked(r, s, v);
    }

    function _allowance(address token) internal view returns (uint160 amount_) {
        (amount_,,) = permit2.allowance(signer, token, address(manager));
    }

    function test_gas_lpmPermit_singleAndBatch_empty() public {
        _enterState(State.Empty);
        uint256 root = vm.snapshotState();
        IAllowanceTransfer.PermitSingle memory single = IAllowanceTransfer.PermitSingle({
            details: _details(address(token0)), spender: address(manager), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        bytes memory data =
            abi.encodeCall(IUniPoolLiquidityPositionManager.permit, (signer, single, _signed(PermitHash.hash(single))));
        vm.prank(signer);
        (uint256 used, bytes memory ret) = _measureCall(address(manager), data);
        assertEq(abi.decode(ret, (bytes)).length, 0, "POSITION-MANAGER-03: the permit landed");
        assertEq(_allowance(address(token0)), PERMIT_AMOUNT, "POSITION-MANAGER-03: the allowance is set");
        _record("POSITION-MANAGER-03", "permit, 1 token", used);
        vm.revertToState(root);

        IAllowanceTransfer.PermitDetails[] memory details = new IAllowanceTransfer.PermitDetails[](2);
        (details[0], details[1]) = (_details(address(token0)), _details(address(token1)));
        IAllowanceTransfer.PermitBatch memory batch = IAllowanceTransfer.PermitBatch({
            details: details, spender: address(manager), sigDeadline: vm.getBlockTimestamp() + 1 hours
        });
        data = abi.encodeCall(
            IUniPoolLiquidityPositionManager.permitBatch, (signer, batch, _signed(PermitHash.hash(batch)))
        );
        vm.prank(signer);
        (used, ret) = _measureCall(address(manager), data);
        assertEq(abi.decode(ret, (bytes)).length, 0, "POSITION-MANAGER-03: the batch permit landed");
        assertEq(_allowance(address(token0)), PERMIT_AMOUNT, "POSITION-MANAGER-03: the token0 allowance is set");
        assertEq(_allowance(address(token1)), PERMIT_AMOUNT, "POSITION-MANAGER-03: the token1 allowance is set");
        _record("POSITION-MANAGER-03", "permitBatch, 2 tokens", used);
    }
}
