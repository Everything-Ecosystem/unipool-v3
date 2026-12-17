// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { createOpenPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

contract PairShaped {
    address internal immutable TOKEN0;
    address internal immutable TOKEN1;

    constructor(address token0, address token1) {
        TOKEN0 = token0;
        TOKEN1 = token1;
    }

    function getTokens() external view returns (IERC20 token0_, IERC20 token1_) {
        return (IERC20(TOKEN0), IERC20(TOKEN1));
    }
}

contract UniPoolFactoryIsPairTest is Test {
    // forgefmt: disable-next-line
    bytes32 internal constant FACTORY_STORAGE_MAIN = 0x3ca63e995ef85f89a7542c14b9ac6016885a95218527f91ca3d12e0038dfc900;
    uint256 internal constant IS_PAIR_FIELD = 8;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal eoa = address(0xE0A);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UpgradeableBeacon internal beacon;
    UniPoolFactory internal factory;
    IUniPoolPair internal generation0;
    IUniPoolPair internal generation1;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        beacon = deployUpgradeableBeacon(address(deployUniPoolPair(address(deployUniPoolPairViews()))), owner);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            owner,
                            address(beacon),
                            feeCollector,
                            deploySupplyTokenBeacon(owner),
                            deployLPTokenBeacon(owner),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );

        (token0, token1) = address(tokenA) < address(tokenB) ? (tokenA, tokenB) : (tokenB, tokenA);
        token0.mint(owner, 10_000_000e18);
        token1.mint(owner, 10_000_000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);

        (generation0,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        (generation1,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
    }

    function test_isPair_namesEveryGenerationOfATokenPair() public view {
        assertTrue(address(generation0) != address(generation1));
        assertTrue(factory.isPair(address(generation0)));
        assertTrue(factory.isPair(address(generation1)));
        assertEq(factory.getPairsOf(address(token0), address(token1)).length, 2);
    }

    function test_isPair_staysTrueForAnEarlierGeneration() public {
        (IUniPoolPair generation2,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);

        assertEq(factory.getPairsOf(address(token0), address(token1))[2], address(generation2));
        assertTrue(factory.isPair(address(generation0)));
        assertTrue(factory.isPair(address(generation1)));
        assertTrue(factory.isPair(address(generation2)));
    }

    function test_isPair_namesEveryPairOfEveryTokenPair() public {
        MockERC20 tokenC = new MockERC20("Mock C", "MCKC");
        tokenC.mint(owner, 10_000_000e18);
        tokenC.approve(address(factory), type(uint256).max);
        (IUniPoolPair pairC,) =
            createOpenPair(factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp);

        uint256 length = factory.getAllPairsLength();
        assertEq(length, 3);
        for (uint256 i; i < length; i++) {
            assertTrue(factory.isPair(factory.getPairAtIndex(i)));
        }
        assertTrue(factory.isPair(address(pairC)));
    }

    function test_isPair_isFalseForZero() public view {
        assertFalse(factory.isPair(address(0)));
    }

    function test_isPair_isFalseForAnEoa() public view {
        assertFalse(factory.isPair(eoa));
    }

    function test_isPair_isFalseForANonPairContract() public view {
        assertFalse(factory.isPair(address(token0)));
        assertFalse(factory.isPair(address(factory)));
        assertFalse(factory.isPair(address(beacon)));
    }

    function test_isPair_isFalseForAPairShapedContractTheFactoryDidNotCreate() public {
        PairShaped impostor = new PairShaped(address(token0), address(token1));

        (IERC20 impostorToken0, IERC20 impostorToken1) = impostor.getTokens();
        (IERC20 realToken0, IERC20 realToken1) = generation1.getTokens();
        assertEq(address(impostorToken0), address(realToken0));
        assertEq(address(impostorToken1), address(realToken1));
        assertFalse(factory.isPair(address(impostor)));
    }

    function test_isPair_isFalseForABarePairImplementation() public {
        assertFalse(factory.isPair(address(deployUniPoolPair(address(deployUniPoolPairViews())))));
    }

    function test_isPair_livesAtTheTailOfTheStorageStruct() public view {
        bytes32 slot = keccak256(abi.encode(address(generation0), uint256(FACTORY_STORAGE_MAIN) + IS_PAIR_FIELD));
        assertEq(uint256(vm.load(address(factory), slot)), 1);

        bytes32 unknownSlot = keccak256(abi.encode(eoa, uint256(FACTORY_STORAGE_MAIN) + IS_PAIR_FIELD));
        assertEq(uint256(vm.load(address(factory), unknownSlot)), 0);
    }
}
