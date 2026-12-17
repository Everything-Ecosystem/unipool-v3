// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { InitPairParams, PairCreationConfig } from "../../src/UniPoolTypes.sol";
import { ICapacityModel } from "../../src/interfaces/ICapacityModel.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    beaconProxyCreationCode,
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon, lpOf } from "../utils/LPToken.sol";
import { createOpenPair, createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { MockERC20 } from "./UniPoolPairOrders.t.sol";

/// @notice The per-token-pair creation counter: every `createPairWithConfig` call mints the token pair's next
/// generation under a CREATE2 salt equal to `pairCount` (0 first, incremented automatically) and registers it under
/// that salt, next to the earlier generations.
contract UniPoolFactoryPairCounterTest is Test {
    /// @dev Mirrors `UniPoolFactoryUtils.FACTORY_STORAGE_MAIN` (private there); the `*_FIELD` constants are the
    /// positions of the `IUniPoolFactory.Storage` fields, pinned by `test_storageLayout_isPinned`.
    // forgefmt: disable-next-line
    bytes32 internal constant FACTORY_STORAGE_MAIN = 0x3ca63e995ef85f89a7542c14b9ac6016885a95218527f91ca3d12e0038dfc900;
    uint256 internal constant ALL_PAIRS_FIELD = 0;
    uint256 internal constant PAIR_BEACON_FIELD = 1;
    uint256 internal constant SUPPLY_TOKEN_BEACON_FIELD = 2;
    uint256 internal constant LP_TOKEN_BEACON_FIELD = 3;
    uint256 internal constant CAPACITY_MODEL_FIELD = 4;
    uint256 internal constant FEE_COLLECTOR_FIELD = 5;
    uint256 internal constant PAIR_COUNT_FIELD = 6;
    uint256 internal constant PAIR_BY_SALT_FIELD = 7;
    uint256 internal constant IS_PAIR_FIELD = 8;
    uint256 internal constant PAIR_TIER_FIELD = 9;
    uint256 internal constant CORRECTION_DELAY_FIELD = 10;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);
    address internal attacker = address(0xBAD);

    MockERC20 internal token0;
    MockERC20 internal token1;

    UpgradeableBeacon internal beacon;
    UniPoolFactory internal factory;
    UniPoolPair internal pair;

    function setUp() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");

        UniPoolPair pairImpl = deployUniPoolPair(address(deployUniPoolPairViews()));
        beacon = deployUpgradeableBeacon(address(pairImpl), owner);

        UniPoolFactory factoryImpl = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(factoryImpl),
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

        (IUniPoolPair p,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        pair = UniPoolPair(address(p));
    }

    /* -------------------------------------------------------------------------- */
    /*                                   Helpers                                  */
    /* -------------------------------------------------------------------------- */

    function _newToken(string memory symbol) internal returns (MockERC20 token) {
        token = new MockERC20(string.concat("Mock ", symbol), symbol);
        token.mint(owner, 10_000_000e18);
        token.approve(address(factory), type(uint256).max);
    }

    /// @dev Storage slot of `pairCount[a][b]` (written under both orderings) under the factory's fixed main slot.
    function _pairCountSlot(address a, address b) internal pure returns (bytes32 slot) {
        bytes32 outer = keccak256(abi.encode(a, uint256(FACTORY_STORAGE_MAIN) + PAIR_COUNT_FIELD));
        slot = keccak256(abi.encode(b, outer));
    }

    /// @dev Storage slot of `pairBySalt[a][b][salt]` (written under both orderings) under the factory's fixed main
    /// slot.
    function _pairBySaltSlot(address a, address b, uint256 salt) internal pure returns (bytes32 slot) {
        bytes32 outer = keccak256(abi.encode(a, uint256(FACTORY_STORAGE_MAIN) + PAIR_BY_SALT_FIELD));
        bytes32 middle = keccak256(abi.encode(b, outer));
        slot = keccak256(abi.encode(salt, middle));
    }

    function _loadAddress(bytes32 slot) internal view returns (address value) {
        value = address(uint160(uint256(vm.load(address(factory), slot))));
    }

    function _loadUint(bytes32 slot) internal view returns (uint256 value) {
        value = uint256(vm.load(address(factory), slot));
    }

    function _predictPairAddress(address tokenX, address tokenY, uint256 salt, PairCreationConfig memory config)
        internal
        returns (address predicted)
    {
        InitPairParams memory params = InitPairParams({
            token0: IERC20(tokenX),
            token1: IERC20(tokenY),
            factory: IUniPoolFactory(address(factory)),
            capacityModel: ICapacityModel(factory.getCapacityModel()),
            feeCollector: feeCollector,
            config: config,
            tier: 10_000
        });
        bytes32 initCodeHash = keccak256(
            abi.encodePacked(
                beaconProxyCreationCode(),
                abi.encode(address(beacon), abi.encodeCall(IUniPoolPairCore.initialize, (params)))
            )
        );
        predicted = computeCreate2Address(keccak256(abi.encode(tokenX, tokenY, salt)), initCodeHash, address(factory));
    }

    /* -------------------------------------------------------------------------- */
    /*                              first generation                              */
    /* -------------------------------------------------------------------------- */

    /// @notice The first pair of a token pair is generation 0: the counter reads 1 afterwards, in either token order.
    function test_createPairWithConfig_isGenerationZero() public view {
        assertEq(factory.getPairCount(address(token0), address(token1)), 1);
        assertEq(factory.getPairCount(address(token1), address(token0)), 1);
        assertEq(factory.getPairBySalt(address(token0), address(token1), 0), address(pair));
        assertEq(factory.getPairBySalt(address(token1), address(token0), 0), address(pair));
        assertEq(factory.getAllPairsLength(), 1);
    }

    /// @notice `getPairCount` is 0 for a token pair that was never created.
    function test_getPairCount_isZeroForUnknownPair() public {
        MockERC20 tokenC = _newToken("MCKC");
        assertEq(factory.getPairCount(address(token0), address(tokenC)), 0);
        assertEq(factory.getPairCount(address(tokenC), address(token0)), 0);
    }

    /// @notice The first generation deploys under salt 0, at the CREATE2 address predictable from the init params.
    function test_createPairWithConfig_deploysGenerationZeroAtDeterministicAddress() public {
        MockERC20 tokenC = _newToken("MCKC");
        PairCreationConfig memory config = defaultPairCreationConfig();
        address predicted = _predictPairAddress(address(token0), address(tokenC), 0, config);

        vm.expectEmit(true, true, true, true, address(factory));
        emit IUniPoolFactory.PairCreated(address(token0), address(tokenC), predicted, 10_000, 0, 2);
        (IUniPoolPair created,) = createOpenPairWithConfig(
            factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );

        assertEq(address(created), predicted);
        assertEq(factory.getPairCount(address(token0), address(tokenC)), 1);
    }

    /// @notice The creation entry point is not callable without the pair-creator role.
    function test_createPairWithConfig_revertsWhenNotPairCreator() public {
        bytes memory denied = abi.encodeWithSelector(
            IAccessControl.AccessControlUnauthorizedAccount.selector, attacker, keccak256("PAIR_CREATOR_ROLE")
        );
        vm.startPrank(attacker);
        vm.expectRevert(denied);
        factory.createPairWithConfig(
            address(token0), address(token1), 10_000, 1e18, 1e18, lp, defaultPairCreationConfig()
        );
        vm.stopPrank();
        assertEq(factory.getPairCount(address(token0), address(token1)), 1, "a refused creation must not count");
    }

    /* -------------------------------------------------------------------------- */
    /*                              next generations                              */
    /* -------------------------------------------------------------------------- */

    /// @notice Creating again on a live token pair mints generation 1 next to generation 0, in both token orders,
    /// appends to `allPairs` and leaves the first pair intact at its own address.
    function test_createPairWithConfig_mintsNextGenerationNextToTheFirst() public {
        (IUniPoolPair replacement,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);

        assertTrue(address(replacement) != address(pair));
        assertEq(factory.getPairBySalt(address(token0), address(token1), 0), address(pair));
        assertEq(factory.getPairBySalt(address(token1), address(token0), 0), address(pair));
        assertEq(factory.getPairBySalt(address(token0), address(token1), 1), address(replacement));
        assertEq(factory.getPairBySalt(address(token1), address(token0), 1), address(replacement));
        assertEq(factory.getPairCount(address(token0), address(token1)), 2);
        assertEq(factory.getPairCount(address(token1), address(token0)), 2);
        assertEq(factory.getAllPairsLength(), 2);
        assertEq(factory.getPairAtIndex(0), address(pair));
        assertEq(factory.getPairAtIndex(1), address(replacement));
        assertGt(lpOf(address(pair)).totalSupply(), 0, "the first pair keeps its LP supply");
        assertGt(lpOf(address(replacement)).totalSupply(), 0);
    }

    /// @notice Successive creations deploy under salts 1, 2, ... at their predicted CREATE2 addresses, whatever the
    /// token order passed; every generation stays listed.
    function test_createPairWithConfig_emitsIncrementingSalts() public {
        PairCreationConfig memory config = defaultPairCreationConfig();

        address predicted1 = _predictPairAddress(address(token0), address(token1), 1, config);
        vm.expectEmit(true, true, true, true, address(factory));
        emit IUniPoolFactory.PairCreated(address(token0), address(token1), predicted1, 10_000, 1, 2);
        (IUniPoolPair second,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );
        assertEq(address(second), predicted1);

        address predicted2 = _predictPairAddress(address(token1), address(token0), 2, config);
        vm.expectEmit(true, true, true, true, address(factory));
        emit IUniPoolFactory.PairCreated(address(token1), address(token0), predicted2, 10_000, 2, 3);
        (IUniPoolPair third,) = createOpenPairWithConfig(
            factory, address(token1), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );
        assertEq(address(third), predicted2);

        assertEq(factory.getPairCount(address(token0), address(token1)), 3);
        address[] memory pairs = factory.getPairsOf(address(token0), address(token1));
        assertEq(pairs[0], address(pair));
        assertEq(pairs[1], address(second));
        assertEq(pairs[2], address(third));
        assertEq(factory.getAllPairsLength(), 3);
    }

    /// @notice The next generation's configuration reaches the new pair; the first pair's is untouched.
    function test_createPairWithConfig_nextGenerationWiresCustomConfig() public {
        PairCreationConfig memory config = defaultPairCreationConfig();
        config.orders.maxFillTicks = 23;
        (IUniPoolPair replacement,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp, config
        );

        (, uint16 maxFillTicks) = replacement.getFillTicks();
        assertEq(maxFillTicks, 23);
        (, uint16 firstMaxFillTicks) = IUniPoolPair(address(pair)).getFillTicks();
        assertEq(firstMaxFillTicks, DefaultPairConfig.MAX_FILL_TICKS, "the first pair is untouched");
    }

    /* -------------------------------------------------------------------------- */
    /*                               storage layout                               */
    /* -------------------------------------------------------------------------- */

    /// @notice Pins the `Storage` layout the fresh deployment is born with — `allPairs`, the three beacons
    /// `pairBeacon`, `supplyTokenBeacon`, `lpTokenBeacon`, then `capacityModel`, `feeCollector`, then the registry
    /// mappings `pairCount`, `pairBySalt` (each written under both token orderings) and `isPair` — so a later
    /// upgrade can only append.
    function test_storageLayout_isPinned() public view {
        uint256 base = uint256(FACTORY_STORAGE_MAIN);
        assertEq(uint256(vm.load(address(factory), bytes32(base + ALL_PAIRS_FIELD))), 1, "allPairs.length");
        assertEq(_loadAddress(bytes32(base + PAIR_BEACON_FIELD)), address(beacon), "pairBeacon");
        assertEq(
            _loadAddress(bytes32(base + SUPPLY_TOKEN_BEACON_FIELD)), factory.getSupplyTokenBeacon(), "supplyTokenBeacon"
        );
        assertEq(_loadAddress(bytes32(base + LP_TOKEN_BEACON_FIELD)), factory.getLPTokenBeacon(), "lpTokenBeacon");
        assertEq(_loadAddress(bytes32(base + CAPACITY_MODEL_FIELD)), factory.getCapacityModel(), "capacityModel");
        assertEq(_loadAddress(bytes32(base + FEE_COLLECTOR_FIELD)), feeCollector, "feeCollector");
        assertEq(_loadUint(_pairCountSlot(address(token0), address(token1))), 1, "pairCount[t0][t1]");
        assertEq(_loadUint(_pairCountSlot(address(token1), address(token0))), 1, "pairCount[t1][t0]");
        assertEq(
            _loadAddress(_pairBySaltSlot(address(token0), address(token1), 0)), address(pair), "pairBySalt[t0][t1]"
        );
        assertEq(
            _loadAddress(_pairBySaltSlot(address(token1), address(token0), 0)), address(pair), "pairBySalt[t1][t0]"
        );
        assertEq(_loadUint(keccak256(abi.encode(address(pair), base + IS_PAIR_FIELD))), 1, "isPair[pair]");
        assertEq(_loadUint(keccak256(abi.encode(address(pair), base + PAIR_TIER_FIELD))), 10_000, "pairTier[pair]");
    }

    function test_storageLayout_appendsTheCorrectionDelayAfterPairTier() public {
        uint256 base = uint256(FACTORY_STORAGE_MAIN);
        assertEq(_loadUint(bytes32(base + CORRECTION_DELAY_FIELD)), DefaultPairConfig.CORRECTION_DELAY, "initialize's");
        factory.setCorrectionDelay(2);
        assertEq(_loadUint(bytes32(base + CORRECTION_DELAY_FIELD)), 2, "correctionDelay");
    }

    /* -------------------------------------------------------------------------- */
    /*                                 getPairsOf                                 */
    /* -------------------------------------------------------------------------- */

    /// @notice `getPairsOf` lists every generation of a token pair oldest first, skipping other token pairs created
    /// in between, in either token order.
    function test_getPairsOf_listsEveryGenerationInCreationOrder() public {
        MockERC20 tokenC = _newToken("MCKC");
        (IUniPoolPair pairC,) =
            createOpenPair(factory, address(token0), address(tokenC), 10_000, 1_000_000e18, 1_000_000e18, lp);
        (IUniPoolPair second,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        (IUniPoolPair third,) =
            createOpenPair(factory, address(token1), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp);

        address[] memory pairs = factory.getPairsOf(address(token0), address(token1));
        assertEq(pairs.length, 3);
        assertEq(pairs[0], address(pair));
        assertEq(pairs[1], address(second));
        assertEq(pairs[2], address(third));

        address[] memory reversed = factory.getPairsOf(address(token1), address(token0));
        assertEq(keccak256(abi.encode(reversed)), keccak256(abi.encode(pairs)), "token order must not matter");

        address[] memory pairsC = factory.getPairsOf(address(token0), address(tokenC));
        assertEq(pairsC.length, 1);
        assertEq(pairsC[0], address(pairC));
        assertEq(factory.getAllPairsLength(), 4);
    }

    /// @notice `getPairsOf` is empty for a token pair that was never created.
    function test_getPairsOf_isEmptyForUnknownPair() public {
        MockERC20 tokenC = _newToken("MCKC");
        assertEq(factory.getPairsOf(address(token0), address(tokenC)).length, 0);
        assertEq(factory.getPairsOf(address(tokenC), address(token0)).length, 0);
        assertEq(factory.getPairBySalt(address(token0), address(tokenC), 0), address(0));
    }

    /// @notice `getPairBySalt` returns the pair deployed under each salt, in either token order, and zero past the
    /// last generation.
    function test_getPairBySalt_returnsEachGeneration() public {
        (IUniPoolPair second,) =
            createOpenPair(factory, address(token0), address(token1), 10_000, 1_000_000e18, 1_000_000e18, lp);
        (IUniPoolPair third,) =
            createOpenPair(factory, address(token1), address(token0), 10_000, 1_000_000e18, 1_000_000e18, lp);

        assertEq(factory.getPairBySalt(address(token0), address(token1), 0), address(pair));
        assertEq(factory.getPairBySalt(address(token0), address(token1), 1), address(second));
        assertEq(factory.getPairBySalt(address(token0), address(token1), 2), address(third));
        assertEq(factory.getPairBySalt(address(token1), address(token0), 2), address(third));
        assertEq(factory.getPairBySalt(address(token0), address(token1), 3), address(0));
    }

    function test_getPair_isGoneFromTheFactory() public {
        (bool ok,) =
            address(factory).call(abi.encodeWithSignature("getPair(address,address)", address(token0), address(token1)));
        assertFalse(ok);
    }

    function test_getPairTier_tellsTheGenerationsOfATokenPairApart() public {
        (IUniPoolPair fine,) =
            createOpenPair(factory, address(token0), address(token1), 100, 1_000_000e18, 1_000_000e18, lp);

        address[] memory pairs = factory.getPairsOf(address(token0), address(token1));
        assertEq(pairs.length, 2);
        assertEq(pairs[0], address(pair));
        assertEq(pairs[1], address(fine));
        assertEq(factory.getPairTier(pairs[0]), 10_000);
        assertEq(factory.getPairTier(pairs[1]), 100);
        assertEq(factory.getPairBySalt(address(token1), address(token0), 1), address(fine));
        assertEq(factory.getPairCount(address(token1), address(token0)), 2);
        assertTrue(factory.isPair(address(pair)));
        assertTrue(factory.isPair(address(fine)));
    }
}
