// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { OwnableUpgradeable } from "@openzeppelin-contracts-upgradeable-5/access/OwnableUpgradeable.sol";
import { Initializable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/Initializable.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { IWETH9 } from "@uniswap/v4-periphery/src/interfaces/external/IWETH9.sol";
import { IAllowanceTransfer } from "permit2/src/interfaces/IAllowanceTransfer.sol";

import { Commands } from "../../../src/UniPoolRouter/Commands.sol";
import { UniPoolRouter } from "../../../src/UniPoolRouter/UniPoolRouter.sol";
import { IMorpho } from "../../../src/interfaces/IMorpho.sol";
import { IUniPoolFactory } from "../../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolRouter } from "../../../src/interfaces/IUniPoolRouter.sol";
import {
    deployRouter,
    deployRouterProxy,
    deployRouterProxyWithKyber,
    deployUniPoolRouter
} from "../../utils/RouterProxy.sol";
import { MockAggregator, MockMorpho } from "./utils/Mocks.sol";
import { UniPoolRouterFixture } from "./utils/RouterFixture.sol";

contract UniPoolRouterUupsTest is UniPoolRouterFixture {
    address internal stranger = address(0x5EED);

    function test_initialize_wiresTheFourAddressesAndTheOwner() public view {
        assertEq(router.owner(), owner, "owner");
        assertEq(address(router.getFactory()), address(factory), "factory");
        assertEq(address(router.getPermit2()), address(permit2), "permit2");
        assertEq(address(router.getWeth9()), address(weth), "weth9");
        assertEq(router.getEnso(), address(enso), "enso");
        assertEq(address(router.getMorpho()), address(0), "a zero morpho at init leaves it unwired");
        assertEq(router.getNordstern(), address(0), "a zero nordstern at init leaves it unwired");
        assertEq(router.getKyber(), address(0), "initialize leaves kyber unwired");
    }

    function test_initializeWithKyber_wiresEveryVenueAndTheOwner_andEmits() public {
        MockMorpho nextMorpho = new MockMorpho();
        MockAggregator nextNordstern = new MockAggregator();
        MockAggregator kyber = new MockAggregator();
        address implementation = _freshImplementation();

        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.EnsoUpdated(address(enso));
        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.MorphoUpdated(address(nextMorpho));
        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.NordsternUpdated(address(nextNordstern));
        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.KyberUpdated(address(kyber));
        UniPoolRouter wired = UniPoolRouter(
            payable(deployRouterProxyWithKyber(
                    implementation, owner, address(enso), address(nextMorpho), address(nextNordstern), address(kyber)
                ))
        );

        assertEq(wired.owner(), owner, "owner");
        assertEq(address(wired.getFactory()), address(factory), "factory");
        assertEq(wired.getEnso(), address(enso), "enso");
        assertEq(address(wired.getMorpho()), address(nextMorpho), "morpho");
        assertEq(wired.getNordstern(), address(nextNordstern), "nordstern");
        assertEq(wired.getKyber(), address(kyber), "kyber wired at init");

        token0.mint(address(wired), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(token0),
            address(token1),
            uint256(0),
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, trader))
        );
        vm.prank(trader);
        wired.execute(abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP))), inputs);
        assertEq(token1.balanceOf(trader), 4e18, "the first KYBER_SWAP delivered with no owner call");
    }

    function test_initializeWithKyber_zeroKyberOrZeroEnso_revertsZeroAddress() public {
        address implementation = _freshImplementation();

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        deployRouterProxyWithKyber(implementation, owner, address(enso), address(0), address(0), address(0));

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        deployRouterProxyWithKyber(implementation, owner, address(0), address(0), address(0), address(0x6131));
    }

    function test_initializeWithKyber_cannotRunTwice_norAfterInitialize_norOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        router.initializeWithKyber(owner, address(enso), IMorpho(address(0)), address(0), address(0x6131));

        UniPoolRouter wired = UniPoolRouter(
            payable(deployRouterProxyWithKyber(
                    _freshImplementation(), owner, address(enso), address(0), address(0), address(0x6131)
                ))
        );
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        wired.initializeWithKyber(owner, address(enso), IMorpho(address(0)), address(0), address(0x6132));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        wired.initialize(stranger, address(enso), IMorpho(address(0)), address(0));

        UniPoolRouter implementation = _implementation(address(factory), address(permit2), address(weth));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initializeWithKyber(owner, address(enso), IMorpho(address(0)), address(0), address(0x6131));
        assertEq(wired.getKyber(), address(0x6131), "the first initializer's kyber stands");
        assertEq(wired.owner(), owner, "the first initializer's owner stands");
    }

    function test_initialize_nonZeroMorphoAndNordstern_wiresBothAndEmits() public {
        MockMorpho nextMorpho = new MockMorpho();
        MockAggregator nextNordstern = new MockAggregator();

        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.MorphoUpdated(address(nextMorpho));
        vm.expectEmit(true, false, false, false);
        emit IUniPoolRouter.NordsternUpdated(address(nextNordstern));
        UniPoolRouter wired = deployRouter(
            owner,
            address(factory),
            address(permit2),
            address(weth),
            address(enso),
            address(nextMorpho),
            address(nextNordstern)
        );

        assertEq(address(wired.getMorpho()), address(nextMorpho), "morpho wired at init");
        assertEq(wired.getNordstern(), address(nextNordstern), "nordstern wired at init");
    }

    function test_initialize_wiredMorpho_flashRoundTrips() public {
        MockMorpho nextMorpho = new MockMorpho();
        token1.mint(address(nextMorpho), 1_000_000e18);
        UniPoolRouter wired = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(nextMorpho), address(0)
        );

        uint256 morphoBefore = token1.balanceOf(address(nextMorpho));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(nextMorpho), address(token1), uint256(20_000e18), bytes(""), new bytes[](0));
        wired.execute(abi.encodePacked(bytes1(uint8(Commands.UNIPOOL_FLASH))), inputs);

        assertEq(token1.balanceOf(address(nextMorpho)), morphoBefore, "morpho is whole again");
        assertEq(nextMorpho.calls(), 1, "the source was called exactly once");
    }

    function test_initialize_wiredNordstern_swapDeliversOutput() public {
        MockAggregator nextNordstern = new MockAggregator();
        UniPoolRouter wired = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(0), address(nextNordstern)
        );

        token0.mint(address(wired), 10e18);
        token1.mint(address(nextNordstern), 4e18);
        bytes memory data =
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, trader));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(address(token0), address(token1), uint256(0), data);

        vm.prank(trader);
        wired.execute(abi.encodePacked(bytes1(uint8(Commands.NORDSTERN_SWAP))), inputs);

        assertEq(token1.balanceOf(trader), 4e18, "the output landed on the user");
    }

    function test_initialize_cannotRunTwice_norOnTheImplementation() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        router.initialize(owner, address(enso), IMorpho(address(0)), address(0));

        UniPoolRouter implementation = _implementation(address(factory), address(permit2), address(weth));
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        implementation.initialize(owner, address(enso), IMorpho(address(0)), address(0));
    }

    function test_constructor_rejectsAZeroPermit2OrWeth9_acceptsAZeroFactory() public {
        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        _implementation(address(factory), address(0), address(weth));

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        _implementation(address(factory), address(permit2), address(0));

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        _implementation(address(0), address(0), address(weth));

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        _implementation(address(0), address(permit2), address(0));

        assertEq(
            address(_implementation(address(0), address(permit2), address(weth)).getFactory()),
            address(0),
            "a zero factory builds a router without pool commands"
        );
    }

    function test_upgrade_toAnotherFactoryOrToNone_revertsRepointsFactory_afterTheOwnerCheck() public {
        address live = address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT))));
        address other = address(0xFAC7);
        address repointing = address(_implementation(other, address(permit2), address(weth)));
        address dropping = address(_implementation(address(0), address(permit2), address(weth)));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        UUPSUpgradeable(address(router)).upgradeToAndCall(repointing, "");

        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsFactory.selector, address(factory), other)
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(repointing, "");

        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsFactory.selector, address(factory), address(0))
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(dropping, "");

        assertEq(
            address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            live,
            "the proxy keeps its implementation"
        );
        assertEq(address(router.getFactory()), address(factory), "factory");
    }

    function test_upgrade_toAnotherPermit2OrWeth9_revertsRepointsPermit2OrWeth9() public {
        address live = address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT))));
        address otherPermit2 = address(_implementation(address(factory), address(0x9E2), address(weth)));
        address otherWeth = address(_implementation(address(factory), address(permit2), address(0x3E7)));

        vm.expectRevert(
            abi.encodeWithSelector(
                IUniPoolRouter.RouterUpgradeRepointsPermit2.selector, address(permit2), address(0x9E2)
            )
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(otherPermit2, "");

        vm.expectRevert(
            abi.encodeWithSelector(IUniPoolRouter.RouterUpgradeRepointsWeth9.selector, address(weth), address(0x3E7))
        );
        UUPSUpgradeable(address(router)).upgradeToAndCall(otherWeth, "");

        assertEq(
            address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            live,
            "the proxy keeps its implementation"
        );
        assertEq(address(router.getPermit2()), address(permit2), "permit2");
        assertEq(address(router.getWeth9()), address(weth), "weth9");
    }

    function test_upgrade_ownerOnly_andKeepsTheWiring() public {
        address next = address(_implementation(address(factory), address(permit2), address(weth)));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        UUPSUpgradeable(address(router)).upgradeToAndCall(next, "");

        UUPSUpgradeable(address(router)).upgradeToAndCall(next, "");

        assertEq(
            address(uint160(uint256(vm.load(address(router), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy points at the new implementation"
        );
        assertEq(address(router.getFactory()), address(factory), "the wiring survives the switch");
        assertEq(router.getEnso(), address(enso), "the wiring survives the switch");
    }

    function test_setMorpho_ownerOnly_nonZero_emits() public {
        address nextMorpho = address(0x1409);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        router.setMorpho(nextMorpho);

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.setMorpho(address(0));

        vm.expectEmit(address(router));
        emit IUniPoolRouter.MorphoUpdated(nextMorpho);
        router.setMorpho(nextMorpho);
        assertEq(address(router.getMorpho()), nextMorpho, "the flash source now accepts morpho");
    }

    function test_setEnso_ownerOnly_nonZero_emits() public {
        address nextEnso = address(0xE250);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        router.setEnso(nextEnso);

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.setEnso(address(0));

        vm.expectEmit(address(router));
        emit IUniPoolRouter.EnsoUpdated(nextEnso);
        router.setEnso(nextEnso);
        assertEq(router.getEnso(), nextEnso, "the swap leg now targets the new venue");
    }

    function test_setNordstern_ownerOnly_nonZero_emits() public {
        address nextNordstern = address(0x707D);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        router.setNordstern(nextNordstern);

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.setNordstern(address(0));

        vm.expectEmit(address(router));
        emit IUniPoolRouter.NordsternUpdated(nextNordstern);
        router.setNordstern(nextNordstern);
        assertEq(router.getNordstern(), nextNordstern, "NORDSTERN_SWAP now targets the new venue");
    }

    function test_setKyber_ownerOnly_nonZero_emits() public {
        address nextKyber = address(0x6131);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        router.setKyber(nextKyber);

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        router.setKyber(address(0));
        assertEq(router.getKyber(), address(0), "a refused setKyber leaves kyber unwired");

        vm.expectEmit(address(router));
        emit IUniPoolRouter.KyberUpdated(nextKyber);
        router.setKyber(nextKyber);
        assertEq(router.getKyber(), nextKyber, "KYBER_SWAP now targets the new venue");
    }

    function test_upgrade_keepsTheOwnerAndTheWiredVenues_andLeavesKyberUnwiredUntilSetKyber() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();
        MockAggregator kyber = new MockAggregator();
        UniPoolRouter live = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(morpho), address(nordstern)
        );
        address next = address(_implementation(address(factory), address(permit2), address(weth)));

        UUPSUpgradeable(address(live)).upgradeToAndCall(next, "");

        assertEq(live.owner(), owner, "owner");
        assertEq(live.getEnso(), address(enso), "enso");
        assertEq(address(live.getMorpho()), address(morpho), "morpho");
        assertEq(live.getNordstern(), address(nordstern), "nordstern");
        assertEq(live.getKyber(), address(0), "kyber stays unwired across the upgrade");

        token0.mint(address(live), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(token0),
            address(token1),
            uint256(0),
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, trader))
        );
        bytes memory kyberSwap = abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP)));
        vm.expectRevert(IUniPoolRouter.RouterKyberNotWired.selector);
        vm.prank(trader);
        live.execute(kyberSwap, inputs);

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        live.setKyber(address(kyber));

        live.setKyber(address(kyber));
        vm.prank(trader);
        live.execute(kyberSwap, inputs);

        assertEq(live.getKyber(), address(kyber), "kyber wired by the owner after the upgrade");
        assertEq(token1.balanceOf(trader), 4e18, "the first KYBER_SWAP after setKyber delivered");
        assertEq(live.getNordstern(), address(nordstern), "setKyber left nordstern alone");
        assertEq(live.getEnso(), address(enso), "setKyber left enso alone");
    }

    function test_upgradeToAndCall_setKyber_wiresKyberInTheSwitch_ownerOnly() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();
        MockAggregator kyber = new MockAggregator();
        UniPoolRouter live = deployRouter(
            owner, address(factory), address(permit2), address(weth), address(enso), address(morpho), address(nordstern)
        );
        address previous = address(uint160(uint256(vm.load(address(live), ERC1967Utils.IMPLEMENTATION_SLOT))));
        address next = address(_implementation(address(factory), address(permit2), address(weth)));
        bytes memory wireKyber = abi.encodeCall(IUniPoolRouter.setKyber, (address(kyber)));

        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(OwnableUpgradeable.OwnableUnauthorizedAccount.selector, stranger));
        UUPSUpgradeable(address(live)).upgradeToAndCall(next, wireKyber);
        assertEq(
            address(uint160(uint256(vm.load(address(live), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            previous,
            "a refused switch leaves the implementation"
        );
        assertEq(live.getKyber(), address(0), "a refused switch leaves kyber unwired");

        vm.expectEmit(address(live));
        emit IUniPoolRouter.KyberUpdated(address(kyber));
        UUPSUpgradeable(address(live)).upgradeToAndCall(next, wireKyber);

        assertEq(
            address(uint160(uint256(vm.load(address(live), ERC1967Utils.IMPLEMENTATION_SLOT)))),
            next,
            "the proxy points at the new implementation"
        );
        assertEq(live.getKyber(), address(kyber), "the switch wired kyber");
        assertEq(live.owner(), owner, "owner");
        assertEq(address(live.getFactory()), address(factory), "the same factory");
        assertEq(live.getEnso(), address(enso), "enso");
        assertEq(address(live.getMorpho()), address(morpho), "morpho");
        assertEq(live.getNordstern(), address(nordstern), "nordstern");

        token0.mint(address(live), 10e18);
        token1.mint(address(kyber), 4e18);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(
            address(token0),
            address(token1),
            uint256(0),
            abi.encodeCall(MockAggregator.mockSwap, (address(token0), 10e18, address(token1), 4e18, trader))
        );
        vm.prank(trader);
        live.execute(abi.encodePacked(bytes1(uint8(Commands.KYBER_SWAP))), inputs);
        assertEq(token1.balanceOf(trader), 4e18, "the first KYBER_SWAP after the switch delivered");
    }

    function test_receive_admitsOnlyWeth9() public {
        vm.deal(stranger, 1);
        vm.prank(stranger);
        (bool ok,) = address(router).call{ value: 1 }("");
        assertFalse(ok, "plain ETH is refused");

        vm.deal(address(weth), 1);
        vm.prank(address(weth));
        (ok,) = address(router).call{ value: 1 }("");
        assertTrue(ok, "WETH9 may push ETH during an unwrap");
    }

    function _implementation(address nextFactory, address nextPermit2, address nextWeth)
        internal
        returns (UniPoolRouter implementation_)
    {
        implementation_ = deployUniPoolRouter(
            IUniPoolFactory(nextFactory), IAllowanceTransfer(nextPermit2), IWETH9(nextWeth)
        );
    }

    function test_commandTable_isContiguousPerBand() public pure {
        assertEq(Commands.UNIPOOL_SWAP_EXACT_IN, 0x00);
        assertEq(Commands.UNIPOOL_SWAP_EXACT_OUT, 0x01);
        assertEq(Commands.UNIPOOL_ADD_LIQUIDITY, 0x02);
        assertEq(Commands.UNIPOOL_REMOVE_LIQUIDITY, 0x03);
        assertEq(Commands.UNIPOOL_SWAP_EXACT_IN_HINTED, 0x04);
        assertEq(Commands.UNIPOOL_SWAP_EXACT_OUT_HINTED, 0x05);
        assertEq(Commands.FIRST_IF_BOUNDARY, 0x10);
        assertEq(Commands.UNIPOOL_BORROW_MULTIPLE, 0x10);
        assertEq(Commands.UNIPOOL_EXECUTE_FOR, 0x11);
        assertEq(Commands.UNIPOOL_LIQUIDATE, 0x12);
        assertEq(Commands.UNIPOOL_FLASH, 0x13);
        assertEq(Commands.UNIPOOL_LEND, 0x14);
        assertEq(Commands.UNIPOOL_PLACE_ORDER, 0x15);
        assertEq(Commands.UNIPOOL_PLACE_LIQUIDITY, 0x16);
        assertEq(Commands.UNIPOOL_FILL_TICK, 0x17);
        assertEq(Commands.SECOND_IF_BOUNDARY, 0x20);
        assertEq(Commands.SWEEP, 0x20);
        assertEq(Commands.TRANSFER, 0x21);
        assertEq(Commands.WRAP_ETH, 0x22);
        assertEq(Commands.UNWRAP_ETH, 0x23);
        assertEq(Commands.PERMIT2_PERMIT, 0x24);
        assertEq(Commands.PERMIT2_PERMIT_BATCH, 0x25);
        assertEq(Commands.PERMIT2_TRANSFER_FROM, 0x26);
        assertEq(Commands.PERMIT2_TRANSFER_FROM_BATCH, 0x27);
        assertEq(Commands.PERMIT2_TOP_UP, 0x28);
        assertEq(Commands.THIRD_IF_BOUNDARY, 0x30);
        assertEq(Commands.ENSO_SWAP, 0x30);
        assertEq(Commands.NORDSTERN_SWAP, 0x31);
        assertEq(Commands.KYBER_SWAP, 0x32);
        assertEq(Commands.UNIPOOL_PLACE_ORDERS, 0x18);
    }

    function test_unusedOpcodes_revertInvalidCommandType() public {
        uint8[8] memory unused = [0x06, 0x0f, 0x1b, 0x1f, 0x29, 0x2f, 0x33, 0x3f];
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = "";
        for (uint256 i; i < unused.length; ++i) {
            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(unused[i])));
            router.execute(abi.encodePacked(bytes1(unused[i])), inputs);

            vm.expectRevert(abi.encodeWithSelector(IUniPoolRouter.InvalidCommandType.selector, uint256(unused[i])));
            router.execute(abi.encodePacked(bytes1(unused[i]) | Commands.FLAG_ALLOW_REVERT), inputs);
        }
    }

    function test_initialize_zeroEnsoRevertsZeroAddressWhereANonZeroOneWires() public {
        address implementation = _freshImplementation();

        vm.expectRevert(IUniPoolRouter.RouterZeroAddress.selector);
        deployRouterProxy(implementation, owner, address(0), address(0), address(0));

        UniPoolRouter wired =
            UniPoolRouter(payable(deployRouterProxy(implementation, owner, address(enso), address(0), address(0))));
        assertEq(wired.getEnso(), address(enso), "a non-zero enso is wired at init");
    }

    function test_initialize_emitsEnsoUpdated() public {
        address implementation = _freshImplementation();

        vm.expectEmit(true, true, true, true);
        emit IUniPoolRouter.EnsoUpdated(address(enso));
        deployRouterProxy(implementation, owner, address(enso), address(0), address(0));
    }

    function _freshImplementation() internal returns (address implementation_) {
        implementation_ = address(
            deployUniPoolRouter(
                IUniPoolFactory(address(factory)), IAllowanceTransfer(address(permit2)), IWETH9(address(weth))
            )
        );
    }
}
