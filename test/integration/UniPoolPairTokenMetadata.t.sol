// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.38;

import { UpgradeableBeacon } from "@openzeppelin-contracts-5/proxy/beacon/UpgradeableBeacon.sol";
import { IERC20Metadata } from "@openzeppelin-contracts-5/token/ERC20/extensions/IERC20Metadata.sol";
import { Test } from "forge-std/Test.sol";

import { UniPoolFactory } from "../../src/UniPoolFactory.sol";
import { UniPoolPair } from "../../src/UniPoolPair.sol";
import { IUniPoolPair } from "../../src/interfaces/IUniPoolPair.sol";
import { IUniPoolPairCore } from "../../src/interfaces/IUniPoolPairCore.sol";
import {
    deployERC1967Proxy,
    deployUniPoolCapacityModelCurve,
    deployUniPoolFactory,
    deployUniPoolPair,
    deployUniPoolPairViews,
    deployUpgradeableBeacon
} from "../utils/DeployArtifact.sol";
import { deployLPTokenBeacon } from "../utils/LPToken.sol";
import { openPair } from "../utils/OpenPair.sol";
import { DefaultPairConfig, defaultPairCreationConfig } from "../utils/PairCreationConfig.sol";
import { deploySupplyTokenBeacon } from "../utils/SupplyTokenBeacon.sol";
import { DecimalMockERC20 } from "./UniPoolPairMixedDecimalFill.t.sol";

contract UniPoolPairTokenMetadataTest is Test {
    uint128 internal constant AMOUNT0 = 1_000_000e18;
    uint128 internal constant AMOUNT1 = 1_000_000e6;

    address internal owner = address(this);
    address internal feeCollector = address(0xFEE);
    address internal lp = address(0xA11CE);

    UniPoolFactory internal factory;
    DecimalMockERC20 internal token0;
    DecimalMockERC20 internal token1;

    function setUp() public {
        UniPoolPair impl = deployUniPoolPair(address(deployUniPoolPairViews()));
        UpgradeableBeacon beacon = deployUpgradeableBeacon(address(impl), owner);
        UniPoolFactory fi = deployUniPoolFactory();
        factory = UniPoolFactory(
            address(
                deployERC1967Proxy(
                    address(fi),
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

        token0 = new DecimalMockERC20();
        token1 = new DecimalMockERC20();
        token0.setDecimals(18);
        token1.setDecimals(6);
        token0.mint(owner, AMOUNT0);
        token1.mint(owner, AMOUNT1);
        token0.approve(address(factory), type(uint256).max);
        token1.approve(address(factory), type(uint256).max);
    }

    function _create() internal returns (IUniPoolPair pair_) {
        pair_ = _createPaused();
        openPair(factory, pair_);
    }

    function _createPaused() internal returns (IUniPoolPair pair_) {
        (pair_,) = factory.createPairWithConfig(
            address(token0), address(token1), 10_000, AMOUNT0, AMOUNT1, lp, defaultPairCreationConfig()
        );
    }

    function _precisions(IUniPoolPair pair) internal view returns (uint64 precision0_, uint64 precision1_) {
        (,,,, precision0_, precision1_) = pair.getCurveParams();
    }

    function _lpName(IUniPoolPair pair) internal view returns (string memory name_) {
        name_ = IERC20Metadata(pair.getLPToken()).name();
    }

    function _domainName(IUniPoolPair pair) internal view returns (string memory name_) {
        (, name_,,,,,) = pair.eip712Domain();
    }

    function test_createPairWithConfig_refusesATokenWithoutDecimals() public {
        vm.mockCallRevert(address(token1), abi.encodeCall(IERC20Metadata.decimals, ()), "");
        vm.expectRevert(IUniPoolPairCore.UniPoolPairTokenDecimalsOutOfBand.selector);
        _createPaused();
    }

    function test_createPairWithConfig_refusesDecimalsAboveUint8() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint256(262)));
        vm.expectRevert(IUniPoolPairCore.UniPoolPairTokenDecimalsOutOfBand.selector);
        _createPaused();
    }

    function test_createPairWithConfig_scalesByTheDecimalsWordOfALongerReturn() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.decimals, ()), abi.encode(uint256(6), uint256(0)));
        IUniPoolPair pair = _create();
        (, uint64 precision1) = _precisions(pair);
        assertEq(precision1, 1e12);
        (, address supply1) = pair.getSupplyTokens();
        assertEq(IERC20Metadata(supply1).decimals(), 6);
    }

    function _expectSymbolRefusal() internal {
        vm.expectRevert(IUniPoolPairCore.UniPoolPairTokenSymbolUnreadable.selector);
        _createPaused();
    }

    function test_createPairWithConfig_refusesATokenWithoutSymbol() public {
        vm.mockCallRevert(address(token0), abi.encodeCall(IERC20Metadata.symbol, ()), "");
        _expectSymbolRefusal();
    }

    function test_createPairWithConfig_refusesAnEmptySymbol() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode(""));
        _expectSymbolRefusal();
    }

    function test_createPairWithConfig_refusesAMalformedSymbol() public {
        vm.mockCall(
            address(token0), abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode(uint256(0x20), uint256(1000))
        );
        _expectSymbolRefusal();
    }

    function test_createPairWithConfig_refusesANonTextSymbol() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode(bytes32(hex"deadbeef")));
        _expectSymbolRefusal();
    }

    function test_createPairWithConfig_refusesASymbolWithAControlCharacter() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode("US\nDC"));
        _expectSymbolRefusal();
    }

    function test_createPairWithConfig_namesWithASymbolShorterThanAWord() public {
        vm.mockCall(address(token0), abi.encodeCall(IERC20Metadata.symbol, ()), bytes("ABC"));
        IUniPoolPair pair = _create();
        assertEq(_lpName(pair), "Everything LP (ABC/MCK)");
        assertEq(_domainName(pair), "Everything LP (ABC/MCK)");
        (address supply0,) = pair.getSupplyTokens();
        assertEq(IERC20Metadata(supply0).symbol(), "evABC");
    }

    function test_createPairWithConfig_namesWithABytes32SymbolFollowedByMoreBytes() public {
        vm.mockCall(
            address(token1),
            abi.encodeCall(IERC20Metadata.symbol, ()),
            abi.encodePacked(bytes32("MKR"), bytes8(0xdeadbeefdeadbeef))
        );
        IUniPoolPair pair = _create();
        assertEq(_lpName(pair), "Everything LP (MCK/MKR)");
        (, address supply1) = pair.getSupplyTokens();
        assertEq(IERC20Metadata(supply1).symbol(), "evMKR");
    }

    function test_createPairWithConfig_namesWithAUnicodeSymbol() public {
        vm.mockCall(address(token1), abi.encodeCall(IERC20Metadata.symbol, ()), abi.encode(unicode"USD₮0"));
        IUniPoolPair pair = _create();
        assertEq(_lpName(pair), unicode"Everything LP (MCK/USD₮0)");
        (, address supply1) = pair.getSupplyTokens();
        assertEq(IERC20Metadata(supply1).symbol(), unicode"evUSD₮0");
    }
}
