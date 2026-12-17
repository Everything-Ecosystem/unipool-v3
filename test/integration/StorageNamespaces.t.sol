// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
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
import { deployLiquidityPositionManager } from "../utils/LiquidityPositionManagerProxy.sol";
import { MockERC20Flex } from "../utils/MockERC20Flex.sol";
import { createOpenPairWithConfig } from "../utils/OpenPair.sol";
import { DefaultPairConfig, unguardedPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deployQuoter } from "../utils/QuoterProxy.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";

contract StorageNamespacesTest is Test {
    uint256 internal constant PAIR_MAIN = 0x437b3950e7479785ca551c4cb45c62a70cbd1a37f13845eeab0b7f480290cd00;
    uint256 internal constant SUPPLY_TOKEN_MAIN = 0xf7adbbf7405cbd9754b1cae8f7fe7777de3dfb807793c4d2cd493d74c7030200;
    uint256 internal constant LP_TOKEN_MAIN = 0x264f58110ff8625e2a2185378517690eacd9881fc62eee12ecd6197be9c3ba00;
    uint256 internal constant ROUTER_MAIN = 0x12a500ffb6a88b173ec6c9ce21b7299b21cbc3eadb0686cbc78e19c245d17400;
    uint256 internal constant QUOTER_MAIN = 0x2209b37d8ddbf51af10a3687896bbeb30ea6fe5e4d36f7f08b77376634245000;
    uint256 internal constant POSITION_MANAGER_MAIN =
        0x45c7c840e395c6aec84e58a35c10b63297c5efb81048c026a90b1ab9048e3d00;

    uint256 internal constant PAIR_TOKEN0_SLOT = 22;
    uint256 internal constant PAIR_TOKEN1_SLOT = 556;
    uint256 internal constant PAIR_SUPPLY_TOKEN0_SLOT = 1094;
    uint256 internal constant PAIR_SUPPLY_TOKEN1_SLOT = 1095;
    uint256 internal constant PAIR_LP_TOKEN_SLOT = 1096;
    uint256 internal constant PAIR_LP_SUPPLY_SLOT = 1097;

    address internal constant LP = address(0xA11CE);
    address internal constant PERMIT2 = address(0x2222);
    address internal constant WETH = address(0x3333);
    address internal constant ENSO = address(0x4444);
    address internal constant MORPHO = address(0x5555);
    address internal constant NORDSTERN = address(0x6666);
    address internal constant KYBER = address(0x7777);

    MockERC20Flex internal token0;
    MockERC20Flex internal token1;
    UniPoolFactory internal factory;
    IUniPoolPair internal pair;
    UniPoolRouter internal router;
    UniPoolQuoter internal quoter;
    UniPoolLiquidityPositionManager internal manager;

    function setUp() public {
        token0 = new MockERC20Flex("Six", "SIX", 6);
        token1 = new MockERC20Flex("Eighteen", "EIGHTEEN", 18);
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(deployUniPoolFactory()),
                    abi.encodeCall(
                        UniPoolFactory.initialize,
                        (
                            address(this),
                            address(
                                deployUpgradeableBeacon(
                                    address(deployUniPoolPair(address(deployUniPoolPairViews()))), address(this)
                                )
                            ),
                            address(0xFEE),
                            deploySupplyTokenBeacon(address(this)),
                            deployLPTokenBeacon(address(this)),
                            address(deployUniPoolCapacityModelCurve()),
                            DefaultPairConfig.CORRECTION_DELAY
                        )
                    )
                )
            )
        );
        token0.mint(address(this), 2_000_000e6);
        token1.mint(address(this), 1000e18);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
        (pair,) = createOpenPairWithConfig(
            factory, address(token0), address(token1), 10_000, 2_000_000e6, 1000e18, LP, unguardedPairCreationConfig()
        );
        router = deployRouter(address(this), address(factory), PERMIT2, WETH, ENSO, MORPHO, NORDSTERN);
        router.setKyber(KYBER);
        quoter = deployQuoter(address(this), address(factory));
        manager = deployLiquidityPositionManager(address(this), address(factory), PERMIT2);
    }

    function test_storageNamespace_everyMainSlotIsTheErc7201LocationOfItsName() public pure {
        assertEq(_erc7201("UniPoolPair.storage.main"), PAIR_MAIN, "pair");
        assertEq(_erc7201("UniPoolSupplyToken.storage.main"), SUPPLY_TOKEN_MAIN, "supply token");
        assertEq(_erc7201("UniPoolLPToken.storage.main"), LP_TOKEN_MAIN, "LP token");
        assertEq(_erc7201("UniPoolRouter.storage.main"), ROUTER_MAIN, "router");
        assertEq(_erc7201("UniPoolQuoter.storage.main"), QUOTER_MAIN, "quoter");
        assertEq(_erc7201("UniPoolLiquidityPositionManager.storage.main"), POSITION_MANAGER_MAIN, "position manager");
    }

    function test_storageNamespace_aLivePairKeepsItsStateUnderItsMainSlot() public view {
        (address supplyToken0, address supplyToken1) = pair.getSupplyTokens();
        uint256 lpWord = _load(address(pair), PAIR_MAIN + PAIR_LP_TOKEN_SLOT);

        assertEq(_address(_load(address(pair), PAIR_MAIN)), address(factory), "factory");
        assertEq(_address(_load(address(pair), PAIR_MAIN + PAIR_TOKEN0_SLOT)), address(token0), "token0.tokenAddress");
        assertEq(_address(_load(address(pair), PAIR_MAIN + PAIR_TOKEN1_SLOT)), address(token1), "token1.tokenAddress");
        assertEq(_address(_load(address(pair), PAIR_MAIN + PAIR_SUPPLY_TOKEN0_SLOT)), supplyToken0, "supplyToken0");
        assertEq(_address(_load(address(pair), PAIR_MAIN + PAIR_SUPPLY_TOKEN1_SLOT)), supplyToken1, "supplyToken1");
        assertEq(_address(lpWord), pair.getLPToken(), "lpToken");
        assertEq(lpWord >> 160, pair.getLockedLiquidity(), "lockedLiquidity");
        assertGt(pair.getLockedLiquidity(), 0, "the genesis lock is set");
        assertEq(_load(address(pair), PAIR_MAIN + PAIR_LP_SUPPLY_SLOT), pair.getLPSupply(), "lpSupply");
        assertGt(pair.getLPSupply(), 0, "the genesis mint is booked");
        assertTrue(supplyToken0 != address(0) && supplyToken1 != address(0), "the satellites are wired");
    }

    function test_storageNamespace_theSupplyTokensKeepTheirStateUnderTheirMainSlot() public view {
        (address supplyToken0, address supplyToken1) = pair.getSupplyTokens();
        uint256 word0 = _load(supplyToken0, SUPPLY_TOKEN_MAIN);
        uint256 word1 = _load(supplyToken1, SUPPLY_TOKEN_MAIN);

        assertEq(_address(word0), address(pair), "token0 side pair");
        assertEq((word0 >> 160) & 0xff, 1, "token0 side isToken0");
        assertEq((word0 >> 168) & 0xff, 6, "token0 side decimals");
        assertEq(word0 >> 176, 0, "token0 side unused bytes");
        assertEq(_address(word1), address(pair), "token1 side pair");
        assertEq((word1 >> 160) & 0xff, 0, "token1 side isToken0");
        assertEq((word1 >> 168) & 0xff, 18, "token1 side decimals");
        assertEq(word1 >> 176, 0, "token1 side unused bytes");
    }

    function test_storageNamespace_theLpTokenKeepsItsStateUnderItsMainSlot() public view {
        address lpToken = pair.getLPToken();
        uint256 balance = IERC20(lpToken).balanceOf(LP);

        assertEq(_address(_load(lpToken, LP_TOKEN_MAIN)), address(pair), "pair");
        assertGt(balance, 0, "the genesis mint reached the provider");
        assertEq(_load(lpToken, uint256(keccak256(abi.encode(LP, LP_TOKEN_MAIN + 1)))), balance, "balances[LP]");
    }

    function test_storageNamespace_theRouterKeepsItsStateUnderItsMainSlot() public view {
        assertEq(_address(_load(address(router), ROUTER_MAIN)), MORPHO, "morpho");
        assertEq(_address(_load(address(router), ROUTER_MAIN + 1)), ENSO, "enso");
        assertEq(_address(_load(address(router), ROUTER_MAIN + 2)), NORDSTERN, "nordstern");
        assertEq(_address(_load(address(router), ROUTER_MAIN + 3)), KYBER, "kyber");
    }

    function test_storageNamespace_theQuoterKeepsItsStateUnderItsMainSlot() public view {
        assertEq(_address(_load(address(quoter), QUOTER_MAIN)), address(factory), "factory");
    }

    function test_storageNamespace_thePositionManagerKeepsItsStateUnderItsMainSlot() public view {
        assertEq(_address(_load(address(manager), POSITION_MANAGER_MAIN)), address(factory), "factory");
        assertEq(_address(_load(address(manager), POSITION_MANAGER_MAIN + 1)), PERMIT2, "permit2");
    }

    function _load(address target, uint256 slot) internal view returns (uint256 word_) {
        word_ = uint256(vm.load(target, bytes32(slot)));
    }

    function _address(uint256 word) internal pure returns (address account_) {
        account_ = address(uint160(word));
    }

    function _erc7201(string memory id) internal pure returns (uint256 location_) {
        location_ = uint256(keccak256(abi.encode(uint256(keccak256(bytes(id))) - 1)) & ~bytes32(uint256(0xff)));
    }
}
