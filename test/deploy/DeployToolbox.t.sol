// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.38;

import { WETH9 } from "@aave-v3/contracts/dependencies/weth/WETH9.sol";
import { IAccessControl } from "@openzeppelin-contracts-5/access/IAccessControl.sol";
import { Ownable } from "@openzeppelin-contracts-5/access/Ownable.sol";
import { ERC1967Utils } from "@openzeppelin-contracts-5/proxy/ERC1967/ERC1967Utils.sol";
import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20 } from "@openzeppelin-contracts-5/token/ERC20/IERC20.sol";
import { UUPSUpgradeable } from "@openzeppelin-contracts-upgradeable-5/proxy/utils/UUPSUpgradeable.sol";
import { Test } from "forge-std/Test.sol";

import { Deploy } from "../../script/01_Deploy.s.sol";
import { DeployFactoryImpl } from "../../script/02_DeployFactoryImpl.s.sol";
import { DeployPairImpl } from "../../script/03_DeployPairImpl.s.sol";
import { DeployRouter } from "../../script/04_DeployRouter.s.sol";
import { DeployQuoter } from "../../script/05_DeployQuoter.s.sol";
import { CreatePair } from "../../script/06_CreatePair.s.sol";
import { Upgrade } from "../../script/08_Upgrade.s.sol";
import { DeploySupplyTokenImpl } from "../../script/09_DeploySupplyTokenImpl.s.sol";
import { DeployRouterImpl } from "../../script/10_DeployRouterImpl.s.sol";
import { DeployQuoterImpl } from "../../script/11_DeployQuoterImpl.s.sol";
import { DeployLPTokenImpl } from "../../script/12_DeployLPTokenImpl.s.sol";
import { DeployTestTokens } from "../../script/13_DeployTestTokens.s.sol";
import { DeployMorphoSupplyAdapterFactory } from "../../script/14_DeployMorphoSupplyAdapterFactory.s.sol";
import { DeployLiquidityPositionManager } from "../../script/15_DeployLiquidityPositionManager.s.sol";
import { DeployLiquidityPositionManagerImpl } from "../../script/16_DeployLiquidityPositionManagerImpl.s.sol";
import { OpenPair } from "../../script/17_OpenPair.s.sol";
import { TestERC20 } from "../../script/utils/TestERC20.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolLPToken } from "../../src/UniPoolLPToken.sol";
import { UniPoolLiquidityPositionManager } from "../../src/UniPoolLiquidityPositionManager.sol";
import { UniPoolQuoter } from "../../src/UniPoolQuoter.sol";
import { UniPoolRouter } from "../../src/UniPoolRouter/UniPoolRouter.sol";
import { UniPoolSupplyToken } from "../../src/UniPoolSupplyToken.sol";
import { SwapParams } from "../../src/UniPoolTypes.sol";
import { IMorphoVaultV2 } from "../../src/interfaces/IMorphoVaultV2.sol";
import { IMorphoVaultV2Factory } from "../../src/interfaces/IMorphoVaultV2Factory.sol";
import { IUniPoolFactory } from "../../src/interfaces/IUniPoolFactory.sol";
import { IUniPoolLiquidityPositionManager } from "../../src/interfaces/IUniPoolLiquidityPositionManager.sol";
import { IUniPoolMorphoSupplyAdapter } from "../../src/interfaces/IUniPoolMorphoSupplyAdapter.sol";
import { IUniPoolMorphoSupplyAdapterFactory } from "../../src/interfaces/IUniPoolMorphoSupplyAdapterFactory.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import { IUniPoolQuoter } from "../../src/interfaces/IUniPoolQuoter.sol";
import { IUniPoolRouter } from "../../src/interfaces/IUniPoolRouter.sol";
import { TickMath } from "../../src/libraries/TickMath.sol";
import { UniPoolPairConstants as PairConstants } from "../../src/libraries/UniPoolPairConstants.sol";
import { MockERC20 } from "../integration/UniPoolPairOrders.t.sol";
import { MockAggregator, MockMorpho } from "../integration/UniPoolRouter/utils/Mocks.sol";
import {
    deployArtifact,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews
} from "../utils/DeployArtifact.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deployRouter } from "../utils/RouterProxy.sol";
import { VaultV2Factory } from "../vendor/morpho-vault-v2/VaultV2Factory.sol";

contract DeployToolboxTest is Test {
    uint24 internal constant ONE_PERCENT = 10_000;
    uint24 internal constant BASIS_POINT = 100;
    uint24 internal constant FINEST = 17;
    uint24 internal constant COARSEST = 1_718_281;

    address internal feeCollector = address(0xFEE);

    WETH9 internal weth;
    MockAggregator internal enso;
    MockAggregator internal kyber;

    address internal beacon;
    address internal supplyTokenBeacon;
    address internal lpTokenBeacon;
    IUniPoolFactory internal factory;
    IUniPoolRouter internal router;
    IUniPoolQuoter internal quoter;
    IUniPoolLiquidityPositionManager internal manager;
    IUniPoolMorphoSupplyAdapterFactory internal adapterFactory;

    function setUp() public {
        weth = new WETH9();
        enso = new MockAggregator();
        kyber = new MockAggregator();

        Deploy script = Deploy(deployArtifact("script/01_Deploy.s.sol:Deploy", ""));
        (
            address deployedBeacon,
            IUniPoolFactory deployedFactory,
            IUniPoolRouter deployedRouter,
            IUniPoolQuoter deployedQuoter,
            address deployedSupplyTokenBeacon,
            address deployedLpTokenBeacon,
            IUniPoolLiquidityPositionManager deployedManager,
            IUniPoolMorphoSupplyAdapterFactory deployedAdapterFactory
        ) = script.run(_inputs(address(0), address(0), IMorphoVaultV2Factory(address(0)), 0));
        beacon = deployedBeacon;
        factory = deployedFactory;
        router = deployedRouter;
        quoter = deployedQuoter;
        supplyTokenBeacon = deployedSupplyTokenBeacon;
        lpTokenBeacon = deployedLpTokenBeacon;
        manager = deployedManager;
        adapterFactory = deployedAdapterFactory;
    }

    function _inputs(address morpho, address nordstern, IMorphoVaultV2Factory vaultFactory, uint256 minTimelock)
        internal
        view
        returns (Deploy.Inputs memory)
    {
        return Deploy.Inputs({
            owner: address(this),
            feeCollector: feeCollector,
            correctionDelay: DefaultPairConfig.CORRECTION_DELAY,
            weth: address(weth),
            enso: address(enso),
            morpho: morpho,
            nordstern: nordstern,
            kyber: address(kyber),
            vaultFactory: vaultFactory,
            minTimelock: minTimelock,
            router: IUniPoolRouter(address(0))
        });
    }

    function test_run_deploysWiredProtocol() public view {
        assertEq(UpgradeableBeacon(beacon).owner(), address(this));
        assertTrue(UpgradeableBeacon(beacon).implementation().code.length > 0);
        assertEq(UniPoolFactory(address(factory)).owner(), address(this));
        assertEq(factory.getPairBeacon(), beacon);
        assertEq(UpgradeableBeacon(supplyTokenBeacon).owner(), address(this));
        assertTrue(UpgradeableBeacon(supplyTokenBeacon).implementation().code.length > 0);
        assertEq(factory.getSupplyTokenBeacon(), supplyTokenBeacon);
        assertEq(UpgradeableBeacon(lpTokenBeacon).owner(), address(this));
        assertTrue(UpgradeableBeacon(lpTokenBeacon).implementation().code.length > 0);
        assertEq(factory.getLPTokenBeacon(), lpTokenBeacon);
        assertEq(factory.getFeeCollector(), feeCollector);
        assertEq(factory.getCorrectionDelay(), DefaultPairConfig.CORRECTION_DELAY);
        assertEq(address(quoter.getFactory()), address(factory));
        assertEq(UniPoolQuoter(address(quoter)).owner(), address(this));
        assertEq(UniPoolRouter(payable(address(router))).owner(), address(this));
        assertEq(address(router.getFactory()), address(factory));
        assertEq(address(router.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(address(router.getWeth9()), address(weth));
        assertEq(router.getEnso(), address(enso));
        assertEq(address(router.getMorpho()), address(0), "a zero config.morpho leaves it unwired");
        assertEq(router.getNordstern(), address(0), "a zero config.nordstern leaves it unwired");
        assertEq(router.getKyber(), address(kyber), "config.kyber is wired by the router's initializer");
        assertEq(address(manager.getFactory()), address(factory));
        assertEq(address(manager.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(UniPoolLiquidityPositionManager(address(manager)).owner(), address(this));
        assertEq(address(adapterFactory), address(0), "a zero config.morphoVaultV2Factory deploys no adapter factory");
    }

    function test_run_deploysWithNonZeroMorphoAndNordsternWired() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();

        Deploy script = Deploy(deployArtifact("script/01_Deploy.s.sol:Deploy", ""));
        (,, IUniPoolRouter wiredRouter,,,,,) =
            script.run(_inputs(address(morpho), address(nordstern), IMorphoVaultV2Factory(address(0)), 0));

        assertEq(address(wiredRouter.getMorpho()), address(morpho), "config.morpho wired the flash source");
        assertEq(wiredRouter.getNordstern(), address(nordstern), "config.nordstern wired the swap venue");
    }

    function test_run_deploysTheMorphoAdapterFactoryBoundToTheNewFactory() public {
        VaultV2Factory vaultFactory = new VaultV2Factory();

        Deploy script = Deploy(deployArtifact("script/01_Deploy.s.sol:Deploy", ""));
        (, IUniPoolFactory newFactory,,,,,, IUniPoolMorphoSupplyAdapterFactory newAdapterFactory) =
            script.run(_inputs(address(0), address(0), IMorphoVaultV2Factory(address(vaultFactory)), 3 days));

        assertEq(
            address(newAdapterFactory.getUniPoolFactory()), address(newFactory), "bound to the factory of the same run"
        );
        assertEq(address(newAdapterFactory.getVaultFactory()), address(vaultFactory));
        assertEq(newAdapterFactory.getMinTimelock(), 3 days);

        (IMorphoVaultV2 vault, IUniPoolMorphoSupplyAdapter adapter) =
            newAdapterFactory.createVault(address(weth), bytes32(0), address(this), address(this), new bytes[](0));
        assertTrue(vaultFactory.isVaultV2(address(vault)));
        assertEq(address(adapter.getUniPoolFactory()), address(newFactory), "its adapters accept that factory's pairs");
    }

    function test_createPairWithConfig_seedsGenesisLiquidityAndLeavesThePairPaused() public {
        (IUniPoolPair pair, uint256 lpAmount, MockERC20 tokenA, MockERC20 tokenB) = _createClosedPair();

        assertTrue(lpAmount > 0);
        assertEq(pair.getPausedMask(), PairConstants.PAUSE_ALL);
        (uint24 lpSwapFeePips,,) = pair.getFeesPips();
        assertEq(lpSwapFeePips, DefaultPairConfig.LP_SWAP_FEE_PIPS);
        assertEq(address(pair.getFactory()), address(factory));
        assertEq(factory.getPairBySalt(address(tokenA), address(tokenB), 0), address(pair));

        (uint256 reserve0, uint256 reserve1) = pair.getReserves();
        assertTrue(reserve0 > 0);
        assertTrue(reserve1 > 0);

        uint128 amountOut = quoter.getAmountOut(address(pair), address(tokenA), 1e18);
        assertTrue(amountOut > 0);
    }

    function test_createPairWithConfig_addsAFineTierPairBesideTheOnePercentPairOfTheCouple() public {
        (IUniPoolPair onePercent,, MockERC20 tokenA, MockERC20 tokenB) = _createPair();
        tokenA.mint(address(this), 2_000_000e18);
        tokenB.mint(address(this), 1_000_000e18);

        (IUniPoolPair basisPoint, uint256 lpAmount) = CreatePair(
                deployArtifact("script/06_CreatePair.s.sol:CreatePair", "")
            )
            .run(
                factory,
                tokenA,
                tokenB,
                BASIS_POINT,
                2_000_000e18,
                1_000_000e18,
                address(this),
                defaultPairCreationConfig()
            );

        assertTrue(lpAmount > 0);
        address[] memory pairs = factory.getPairsOf(address(tokenA), address(tokenB));
        assertEq(pairs.length, 2);
        assertEq(pairs[0], address(onePercent));
        assertEq(pairs[1], address(basisPoint));
        assertEq(factory.getPairTier(address(onePercent)), ONE_PERCENT);
        assertEq(factory.getPairTier(address(basisPoint)), BASIS_POINT);

        (uint64 lnBase, int24 minTick, int24 maxTick, uint16 rangeSize) = basisPoint.getTickGrid();
        assertEq(lnBase, 99_995_000_333_308);
        assertEq(minTick, -322_378);
        assertEq(maxTick, 1_353_113);
        assertEq(rangeSize, 10);
        (lnBase, minTick, maxTick, rangeSize) = onePercent.getTickGrid();
        assertEq(lnBase, 9_950_330_853_168_083);
        assertEq(minTick, -3702);
        assertEq(maxTick, 13_598);
        assertEq(rangeSize, 10);

        assertTrue(quoter.getAmountOut(address(onePercent), address(tokenA), 1e18) > 0);
        assertTrue(quoter.getAmountOut(address(basisPoint), address(tokenA), 1e18) > 0);
    }

    function test_createPairWithConfig_revertsOnATierNoGridTakesBeforeItSendsAnything() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        tokenA.mint(address(this), 4e18);
        tokenB.mint(address(this), 4e18);
        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));

        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.run(factory, tokenA, tokenB, FINEST - 1, 1e18, 1e18, address(this), defaultPairCreationConfig());
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.run(factory, tokenA, tokenB, COARSEST + 1, 1e18, 1e18, address(this), defaultPairCreationConfig());
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.run(factory, tokenA, tokenB, 0, 1e18, 1e18, address(this), defaultPairCreationConfig());

        assertEq(factory.getAllPairsLength(), 0);
        assertEq(tokenA.allowance(address(this), address(factory)), 0);
    }

    function test_createPairWithConfig_createsOnTheFinestAndTheCoarsestTier() public {
        MockERC20 tokenA = new MockERC20("Mock A", "MCKA");
        MockERC20 tokenB = new MockERC20("Mock B", "MCKB");
        tokenA.mint(address(this), 4_000_000e18);
        tokenB.mint(address(this), 2_000_000e18);
        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));

        (IUniPoolPair finest,) = script.run(
            factory, tokenA, tokenB, FINEST, 2_000_000e18, 1_000_000e18, address(this), defaultPairCreationConfig()
        );
        (IUniPoolPair coarsest,) = script.run(
            factory, tokenA, tokenB, COARSEST, 2_000_000e18, 1_000_000e18, address(this), defaultPairCreationConfig()
        );

        assertEq(factory.getPairTier(address(finest)), FINEST);
        assertEq(factory.getPairTier(address(coarsest)), COARSEST);
        (uint64 lnBase,,,) = finest.getTickGrid();
        assertEq(lnBase, 16_999_855_501_638);
        (lnBase,,,) = coarsest.getTickGrid();
        assertEq(lnBase, 999_999_695_226_902_962);
    }

    function test_grid_takesEveryTierAPairIsCreatedOn() public {
        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        script.grid(FINEST, DefaultPairConfig.TICK_RANGE_SIZE);
        script.grid(BASIS_POINT, DefaultPairConfig.TICK_RANGE_SIZE);
        script.grid(ONE_PERCENT, DefaultPairConfig.TICK_RANGE_SIZE);
        script.grid(COARSEST, DefaultPairConfig.TICK_RANGE_SIZE);
        script.grid(ONE_PERCENT, 1);
        script.grid(ONE_PERCENT, TickMath.MAX_RANGE_SIZE);
    }

    function test_grid_revertsOnATierNoGridTakes() public {
        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.grid(FINEST - 1, DefaultPairConfig.TICK_RANGE_SIZE);
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.grid(COARSEST + 1, DefaultPairConfig.TICK_RANGE_SIZE);
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.grid(0, DefaultPairConfig.TICK_RANGE_SIZE);
    }

    function test_grid_revertsOnARangeSizeNoGridTakes() public {
        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.grid(ONE_PERCENT, 0);
        vm.expectRevert(TickMath.TickMathInvalidGrid.selector);
        script.grid(ONE_PERCENT, TickMath.MAX_RANGE_SIZE + 1);
    }

    function test_openPair_opensAPairItsCreationLeftPaused() public {
        (IUniPoolPair pair,, MockERC20 tokenA,) = _createClosedPair();
        tokenA.mint(address(this), 1e18);
        tokenA.approve(address(pair), 1e18);
        SwapParams memory swap =
            SwapParams({ amountIn: 1e18, amountOut: 0, isToken0Out: false, to: address(this), callBackData: "" });

        vm.expectRevert(abi.encodeWithSelector(IUniPoolPairCore.UniPoolPairPaused.selector, PairConstants.PAUSE_SWAP));
        pair.swap(swap);

        OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", "")).run(factory, pair);

        assertEq(pair.getPausedMask(), 0);
        pair.swap(swap);
    }

    function test_openPair_revertsOnAPairThatIsNotFullyPaused() public {
        (IUniPoolPair pair,,,) = _createClosedPair();
        OpenPair script = OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", ""));
        IUniPoolPair[] memory pairs = new IUniPoolPair[](1);
        pairs[0] = pair;
        factory.unpause(PairConstants.PAUSE_LIQUIDATION_GROUP, pairs);
        uint64 stillPaused = PairConstants.PAUSE_ALL & ~PairConstants.PAUSE_LIQUIDATION_GROUP;

        vm.expectRevert(abi.encodeWithSelector(OpenPair.NotFullyPaused.selector, address(pair), stillPaused));
        script.run(factory, pair);

        factory.unpause(PairConstants.PAUSE_ALL, pairs);
        vm.expectRevert(abi.encodeWithSelector(OpenPair.NotFullyPaused.selector, address(pair), uint64(0)));
        script.run(factory, pair);
    }

    function test_openPair_revertsOnAnAddressThatIsNotAPair() public {
        OpenPair script = OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", ""));
        vm.expectRevert(abi.encodeWithSelector(OpenPair.NotAPair.selector, address(weth)));
        script.run(factory, IUniPoolPair(address(weth)));
    }

    function test_openPair_revertsWhenTheBroadcasterIsNotAnUnpauser() public {
        (IUniPoolPair pair,,,) = _createClosedPair();
        OpenPair script = OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", ""));
        bytes32 unpauser = factory.UNPAUSER_ROLE();
        IAccessControl(address(factory)).revokeRole(unpauser, address(this));

        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), unpauser)
        );
        script.run(factory, pair);
        assertEq(pair.getPausedMask(), PairConstants.PAUSE_ALL);
    }

    function test_deployFactoryImpl_producesUpgradeableImplementation() public {
        (IUniPoolPair pair,,,) = _createPair();

        DeployFactoryImpl script =
            DeployFactoryImpl(deployArtifact("script/02_DeployFactoryImpl.s.sol:DeployFactoryImpl", ""));
        address factoryImpl = script.run("", "");

        UUPSUpgradeable(address(factory)).upgradeToAndCall(factoryImpl, "");
        assertEq(factory.getPairBeacon(), beacon);
        assertEq(factory.getPairAtIndex(0), address(pair));
    }

    function test_deployPairImpl_producesUpgradeableImplementation() public {
        (IUniPoolPair pair,,,) = _createPair();

        DeployPairImpl script = DeployPairImpl(deployArtifact("script/03_DeployPairImpl.s.sol:DeployPairImpl", ""));
        address pairImpl = script.run("", "");

        UpgradeableBeacon(beacon).upgradeTo(pairImpl);
        (uint256 reserve0,) = pair.getReserves();
        assertTrue(reserve0 > 0);
        assertEq(address(pair.getFactory()), address(factory));
    }

    function test_deploySupplyTokenImpl_producesUpgradeableImplementation() public {
        (IUniPoolPair pair,,,) = _createPair();
        (address supplyToken0,) = pair.getSupplyTokens();
        (IERC20 t0,) = pair.getTokens();
        MockERC20 token0 = MockERC20(address(t0));
        token0.mint(address(this), 1e18);
        token0.approve(address(pair), 1e18);
        pair.lendShares(true, 1e18, address(0));

        DeploySupplyTokenImpl script =
            DeploySupplyTokenImpl(deployArtifact("script/09_DeploySupplyTokenImpl.s.sol:DeploySupplyTokenImpl", ""));
        address supplyTokenImpl = script.run("", "");

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeBeacon(supplyTokenBeacon, supplyTokenImpl);
        assertEq(UpgradeableBeacon(supplyTokenBeacon).implementation(), supplyTokenImpl);
        assertEq(UniPoolSupplyToken(supplyToken0).balanceOf(address(this)), 1e18);
        assertEq(address(UniPoolSupplyToken(supplyToken0).getPair()), address(pair));
    }

    function test_deployLPTokenImpl_producesUpgradeableImplementation() public {
        (IUniPoolPair pair, uint256 lpAmount,,) = _createPair();
        UniPoolLPToken lpToken = UniPoolLPToken(pair.getLPToken());

        DeployLPTokenImpl script =
            DeployLPTokenImpl(deployArtifact("script/12_DeployLPTokenImpl.s.sol:DeployLPTokenImpl", ""));
        address lpTokenImpl = script.run("", "");

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeBeacon(lpTokenBeacon, lpTokenImpl);
        assertEq(UpgradeableBeacon(lpTokenBeacon).implementation(), lpTokenImpl);
        assertEq(lpToken.balanceOf(address(this)), lpAmount);
        assertEq(address(lpToken.getPair()), address(pair));
    }

    function test_upgradeUups_switchesTheFactoryProxy() public {
        (IUniPoolPair pair,,,) = _createPair();
        address factoryImpl = address(deployUniPoolFactory());

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeUups(address(factory), factoryImpl);

        assertEq(_erc1967Implementation(address(factory)), factoryImpl);
        assertEq(factory.getPairBeacon(), beacon);
        assertEq(factory.getPairAtIndex(0), address(pair));
    }

    function test_upgradeUups_revertsWhenSenderIsNotUpgrader() public {
        address factoryImpl = address(deployUniPoolFactory());
        bytes32 upgrader = UniPoolFactory(address(factory)).UPGRADER_ROLE();
        UniPoolFactory(address(factory)).revokeRole(upgrader, address(this));

        Upgrade upgrade = Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", ""));
        vm.expectRevert(
            abi.encodeWithSelector(IAccessControl.AccessControlUnauthorizedAccount.selector, address(this), upgrader)
        );
        upgrade.upgradeUups(address(factory), factoryImpl);
    }

    function test_upgradeBeacon_switchesEveryPair() public {
        (IUniPoolPair pair,,,) = _createPair();
        address pairImpl = address(deployUniPoolPair(address(deployUniPoolPairViews())));

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeBeacon(beacon, pairImpl);

        assertEq(UpgradeableBeacon(beacon).implementation(), pairImpl);
        (uint256 reserve0,) = pair.getReserves();
        assertTrue(reserve0 > 0);
        assertEq(address(pair.getFactory()), address(factory));
    }

    function test_upgradeBeacon_revertsWhenSenderIsNotOwner() public {
        address pairImpl = address(deployUniPoolPair(address(deployUniPoolPairViews())));
        UpgradeableBeacon(beacon).transferOwnership(makeAddr("other"));

        Upgrade upgrade = Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", ""));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        upgrade.upgradeBeacon(beacon, pairImpl);
    }

    function test_deployRouter_pointsAtExistingFactory() public {
        DeployRouter script = DeployRouter(deployArtifact("script/04_DeployRouter.s.sol:DeployRouter", ""));
        IUniPoolRouter newRouter =
            script.run(address(this), address(weth), factory, address(enso), address(0), address(0), address(kyber));
        assertEq(address(newRouter.getFactory()), address(factory));
        assertEq(newRouter.getKyber(), address(kyber), "the proxy's initializer wired kyber");
        assertTrue(address(newRouter) != address(router));
    }

    function test_deployRouter_wiresNonZeroMorphoAndNordstern() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();

        DeployRouter script = DeployRouter(deployArtifact("script/04_DeployRouter.s.sol:DeployRouter", ""));
        IUniPoolRouter newRouter = script.run(
            address(this), address(weth), factory, address(enso), address(morpho), address(nordstern), address(kyber)
        );

        assertEq(address(newRouter.getMorpho()), address(morpho));
        assertEq(newRouter.getNordstern(), address(nordstern));
        assertEq(newRouter.getKyber(), address(kyber));
    }

    function test_deployRouterImpl_producesUpgradeableImplementation() public {
        DeployRouterImpl script =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        address routerImpl = script.run(router, factory, "", "");

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeUups(address(router), routerImpl);

        assertEq(_erc1967Implementation(address(router)), routerImpl);
        assertEq(address(router.getFactory()), address(factory));
        assertEq(address(router.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(address(router.getWeth9()), address(weth));
        assertEq(router.getEnso(), address(enso));
        assertEq(UniPoolRouter(payable(address(router))).owner(), address(this));
    }

    function test_deployRouter_withoutAFactory_thenDeployRouterImpl_wiresTheFactoryOnTheUpgrade() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();
        DeployRouter deployScript = DeployRouter(deployArtifact("script/04_DeployRouter.s.sol:DeployRouter", ""));
        IUniPoolRouter bare = deployScript.run(
            address(this),
            address(weth),
            IUniPoolFactory(address(0)),
            address(enso),
            address(morpho),
            address(nordstern),
            address(kyber)
        );
        assertEq(address(bare.getFactory()), address(0), "the router runs without a factory");
        assertEq(bare.getKyber(), address(kyber), "kyber is wired from the deploy");

        DeployRouterImpl implScript =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        address routerImpl = implScript.run(bare, factory, "", "");
        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeUups(address(bare), routerImpl);

        assertEq(_erc1967Implementation(address(bare)), routerImpl);
        assertEq(address(bare.getFactory()), address(factory), "the upgrade wired the factory");
        assertEq(address(bare.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(address(bare.getWeth9()), address(weth));
        assertEq(bare.getEnso(), address(enso));
        assertEq(address(bare.getMorpho()), address(morpho));
        assertEq(bare.getNordstern(), address(nordstern));
        assertEq(bare.getKyber(), address(kyber), "the upgrade kept kyber");
        assertEq(UniPoolRouter(payable(address(bare))).owner(), address(this));
    }

    function test_upgradeUupsAndCall_switchesARouterWithoutKyber_andWiresKyberInTheSameCall() public {
        MockMorpho morpho = new MockMorpho();
        MockAggregator nordstern = new MockAggregator();
        IUniPoolRouter live = IUniPoolRouter(
            address(
                deployRouter(
                    address(this),
                    address(factory),
                    0x000000000022D473030F116dDEE9F6B43aC78BA3,
                    address(weth),
                    address(enso),
                    address(morpho),
                    address(nordstern)
                )
            )
        );
        assertEq(live.getKyber(), address(0), "the live router has no kyber");

        DeployRouterImpl implScript =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        address routerImpl = implScript.run(live, factory, "", "");
        Upgrade upgrade = Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", ""));
        vm.expectEmit(address(live));
        emit IUniPoolRouter.KyberUpdated(address(kyber));
        upgrade.upgradeUupsAndCall(address(live), routerImpl, abi.encodeCall(IUniPoolRouter.setKyber, (address(kyber))));

        assertEq(_erc1967Implementation(address(live)), routerImpl);
        assertEq(live.getKyber(), address(kyber), "the switch wired kyber");
        assertEq(address(live.getFactory()), address(factory), "the same factory");
        assertEq(address(live.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(address(live.getWeth9()), address(weth));
        assertEq(live.getEnso(), address(enso));
        assertEq(address(live.getMorpho()), address(morpho));
        assertEq(live.getNordstern(), address(nordstern));
        assertEq(UniPoolRouter(payable(address(live))).owner(), address(this));
    }

    function test_upgradeUupsAndCall_revertsWhenSenderIsNotOwner_andWiresNothing() public {
        IUniPoolRouter live = IUniPoolRouter(
            address(
                deployRouter(
                    makeAddr("other"),
                    address(factory),
                    0x000000000022D473030F116dDEE9F6B43aC78BA3,
                    address(weth),
                    address(enso),
                    address(0),
                    address(0)
                )
            )
        );
        address previous = _erc1967Implementation(address(live));
        DeployRouterImpl implScript =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        address routerImpl = implScript.run(live, factory, "", "");

        Upgrade upgrade = Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", ""));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(this)));
        upgrade.upgradeUupsAndCall(address(live), routerImpl, abi.encodeCall(IUniPoolRouter.setKyber, (address(kyber))));

        assertEq(_erc1967Implementation(address(live)), previous, "a refused switch leaves the implementation");
        assertEq(live.getKyber(), address(0), "a refused switch leaves kyber unwired");
    }

    function test_deployRouterImpl_revertsWhenItWouldRepointAWiredRouter() public {
        DeployRouterImpl script =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        IUniPoolFactory other = IUniPoolFactory(makeAddr("other factory"));

        vm.expectRevert(
            abi.encodeWithSelector(DeployRouterImpl.RouterFactoryRepointed.selector, address(factory), address(other))
        );
        script.run(router, other, "", "");
    }

    function test_deployRouterImpl_refusesAFactoryWithoutCode_orThatDoesNotAnswerAsOne() public {
        IUniPoolRouter bare = IUniPoolRouter(
            address(
                deployRouter(
                    address(this),
                    address(0),
                    0x000000000022D473030F116dDEE9F6B43aC78BA3,
                    address(weth),
                    address(enso),
                    address(0),
                    address(0)
                )
            )
        );
        DeployRouterImpl script =
            DeployRouterImpl(deployArtifact("script/10_DeployRouterImpl.s.sol:DeployRouterImpl", ""));
        address noCode = makeAddr("no code");

        vm.expectRevert(abi.encodeWithSelector(DeployRouterImpl.RouterFactoryNotAFactory.selector, noCode));
        script.run(bare, IUniPoolFactory(noCode), "", "");

        vm.expectRevert(abi.encodeWithSelector(DeployRouterImpl.RouterFactoryNotAFactory.selector, address(weth)));
        script.run(bare, IUniPoolFactory(address(weth)), "", "");
    }

    function test_run_keepsAGivenRouterWithoutAFactory_andDeploysNoOther() public {
        IUniPoolRouter bare = IUniPoolRouter(
            address(
                deployRouter(
                    address(this),
                    address(0),
                    0x000000000022D473030F116dDEE9F6B43aC78BA3,
                    address(weth),
                    address(enso),
                    address(0),
                    address(0)
                )
            )
        );
        Deploy.Inputs memory inputs = _inputs(address(0), address(0), IMorphoVaultV2Factory(address(0)), 0);
        inputs.router = bare;

        Deploy script = Deploy(deployArtifact("script/01_Deploy.s.sol:Deploy", ""));
        (, IUniPoolFactory newFactory, IUniPoolRouter keptRouter, IUniPoolQuoter newQuoter,,,,) = script.run(inputs);

        assertEq(address(keptRouter), address(bare), "the given router is kept");
        assertEq(address(keptRouter.getFactory()), address(0), "it waits for its upgrade");
        assertEq(address(newQuoter.getFactory()), address(newFactory), "the rest runs against the new factory");
    }

    function test_deployQuoter_pointsAtExistingFactory() public {
        DeployQuoter script = DeployQuoter(deployArtifact("script/05_DeployQuoter.s.sol:DeployQuoter", ""));
        IUniPoolQuoter newQuoter = script.run(address(this), factory);
        assertEq(address(newQuoter.getFactory()), address(factory));
        assertTrue(address(newQuoter) != address(quoter));
    }

    function test_deployQuoterImpl_producesUpgradeableImplementation() public {
        (IUniPoolPair pair,, MockERC20 tokenA,) = _createPair();
        uint128 before = quoter.getAmountOut(address(pair), address(tokenA), 1e18);

        DeployQuoterImpl script =
            DeployQuoterImpl(deployArtifact("script/11_DeployQuoterImpl.s.sol:DeployQuoterImpl", ""));
        address quoterImpl = script.run("", "");

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeUups(address(quoter), quoterImpl);

        assertEq(_erc1967Implementation(address(quoter)), quoterImpl);
        assertEq(address(quoter.getFactory()), address(factory));
        assertEq(quoter.getAmountOut(address(pair), address(tokenA), 1e18), before);
    }

    function test_deployLiquidityPositionManager_pointsAtExistingFactoryAndPermit2() public {
        DeployLiquidityPositionManager script = DeployLiquidityPositionManager(
            deployArtifact("script/15_DeployLiquidityPositionManager.s.sol:DeployLiquidityPositionManager", "")
        );
        IUniPoolLiquidityPositionManager manager = script.run(address(this), factory);
        assertEq(address(manager.getFactory()), address(factory));
        assertEq(address(manager.getPermit2()), 0x000000000022D473030F116dDEE9F6B43aC78BA3);
        assertEq(UniPoolLiquidityPositionManager(address(manager)).owner(), address(this));
        assertEq(manager.symbol(), "evPOS");
    }

    function test_deployLiquidityPositionManagerImpl_producesUpgradeableImplementation() public {
        IUniPoolLiquidityPositionManager manager = DeployLiquidityPositionManager(
                deployArtifact("script/15_DeployLiquidityPositionManager.s.sol:DeployLiquidityPositionManager", "")
            ).run(address(this), factory);

        DeployLiquidityPositionManagerImpl script = DeployLiquidityPositionManagerImpl(
            deployArtifact("script/16_DeployLiquidityPositionManagerImpl.s.sol:DeployLiquidityPositionManagerImpl", "")
        );
        address managerImpl = script.run("", "");

        Upgrade(deployArtifact("script/08_Upgrade.s.sol:Upgrade", "")).upgradeUups(address(manager), managerImpl);

        assertEq(_erc1967Implementation(address(manager)), managerImpl);
        assertEq(address(manager.getFactory()), address(factory));
        assertEq(UniPoolLiquidityPositionManager(address(manager)).owner(), address(this));
    }

    function test_deployMorphoSupplyAdapterFactory_bindsTheLiveFactoryTheVaultFactoryAndTheFloor() public {
        VaultV2Factory vaultFactory = new VaultV2Factory();

        DeployMorphoSupplyAdapterFactory script = DeployMorphoSupplyAdapterFactory(
            deployArtifact("script/14_DeployMorphoSupplyAdapterFactory.s.sol:DeployMorphoSupplyAdapterFactory", "")
        );
        IUniPoolMorphoSupplyAdapterFactory adapterFactory =
            script.run(factory, IMorphoVaultV2Factory(address(vaultFactory)), 3 days);

        assertEq(address(adapterFactory.getUniPoolFactory()), address(factory));
        assertEq(address(adapterFactory.getVaultFactory()), address(vaultFactory));
        assertEq(adapterFactory.getMinTimelock(), 3 days);

        (IMorphoVaultV2 vault, IUniPoolMorphoSupplyAdapter adapter) =
            adapterFactory.createVault(address(weth), bytes32(0), address(this), address(this), new bytes[](0));
        assertTrue(vaultFactory.isVaultV2(address(vault)));
        assertEq(address(adapter.getParentVault()), address(vault));
    }

    function test_deployTestTokens_mintsTheWholeSupplyToTheSender() public {
        (TestERC20 token6, TestERC20 token8) = _deployTestTokens();

        assertEq(token6.name(), "TUC6");
        assertEq(token6.symbol(), "TUC6");
        assertEq(token6.decimals(), 6);
        assertEq(token6.totalSupply(), 10_000_000_000e6);
        assertEq(token6.balanceOf(address(this)), token6.totalSupply());
        assertEq(token6.owner(), address(this));

        assertEq(token8.name(), "TEC8");
        assertEq(token8.decimals(), 8);
        assertEq(token8.totalSupply(), 10_000_000_000e8);
        assertEq(token8.balanceOf(address(this)), token8.totalSupply());
        assertEq(token8.owner(), address(this));
    }

    function test_deployTestTokens_revertsOnLengthMismatch() public {
        string[] memory symbols = new string[](2);
        symbols[0] = "TUC6";
        symbols[1] = "TOC6";
        uint8[] memory decimals = new uint8[](1);
        decimals[0] = 6;

        DeployTestTokens script =
            DeployTestTokens(deployArtifact("script/13_DeployTestTokens.s.sol:DeployTestTokens", ""));
        vm.expectRevert(abi.encodeWithSelector(DeployTestTokens.LengthMismatch.selector, 2, 1));
        script.run(symbols, decimals);
    }

    function test_mint_addsToTheSupplyForTheOwner() public {
        (TestERC20 token6,) = _deployTestTokens();
        address other = makeAddr("other");

        token6.mint(other, 5e6);

        assertEq(token6.balanceOf(other), 5e6);
        assertEq(token6.totalSupply(), 10_000_000_000e6 + 5e6);
    }

    function test_mint_revertsWhenSenderIsNotOwner() public {
        (TestERC20 token6,) = _deployTestTokens();
        address other = makeAddr("other");

        vm.prank(other);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, other));
        token6.mint(other, 1);
    }

    function test_createPairWithConfig_onMixedDecimalsTestTokens() public {
        (TestERC20 token6, TestERC20 token8) = _deployTestTokens();

        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        (IUniPoolPair pair, uint256 lpAmount) = script.run(
            factory, token6, token8, ONE_PERCENT, 1_000_000e6, 1_000_000e8, address(this), defaultPairCreationConfig()
        );

        assertTrue(lpAmount > 0);
        assertEq(factory.getPairBySalt(address(token6), address(token8), 0), address(pair));
        assertTrue(quoter.getAmountOut(address(pair), address(token6), 1e6) > 0);
        assertTrue(quoter.getAmountOut(address(pair), address(token8), 1e8) > 0);
    }

    function _deployTestTokens() internal returns (TestERC20 token6_, TestERC20 token8_) {
        string[] memory symbols = new string[](2);
        symbols[0] = "TUC6";
        symbols[1] = "TEC8";
        uint8[] memory decimals = new uint8[](2);
        decimals[0] = 6;
        decimals[1] = 8;

        address[] memory tokens = DeployTestTokens(
                deployArtifact("script/13_DeployTestTokens.s.sol:DeployTestTokens", "")
            ).run(symbols, decimals);
        token6_ = TestERC20(tokens[0]);
        token8_ = TestERC20(tokens[1]);
    }

    function _createPair()
        internal
        returns (IUniPoolPair pair_, uint256 lpAmount_, MockERC20 tokenA_, MockERC20 tokenB_)
    {
        (pair_, lpAmount_, tokenA_, tokenB_) = _createClosedPair();
        OpenPair(deployArtifact("script/17_OpenPair.s.sol:OpenPair", "")).run(factory, pair_);
    }

    function _createClosedPair()
        internal
        returns (IUniPoolPair pair_, uint256 lpAmount_, MockERC20 tokenA_, MockERC20 tokenB_)
    {
        tokenA_ = new MockERC20("Mock A", "MCKA");
        tokenB_ = new MockERC20("Mock B", "MCKB");
        uint128 amountA = 2_000_000e18;
        uint128 amountB = 1_000_000e18;
        tokenA_.mint(address(this), amountA);
        tokenB_.mint(address(this), amountB);

        CreatePair script = CreatePair(deployArtifact("script/06_CreatePair.s.sol:CreatePair", ""));
        (pair_, lpAmount_) = script.run(
            factory, tokenA_, tokenB_, ONE_PERCENT, amountA, amountB, address(this), defaultPairCreationConfig()
        );
    }

    function _erc1967Implementation(address proxy) internal view returns (address impl_) {
        impl_ = address(uint160(uint256(vm.load(proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }
}
