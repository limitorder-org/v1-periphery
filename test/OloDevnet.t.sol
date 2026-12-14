// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {OloDevnet} from "../script/OloDevnet.s.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOloBookExt} from "olobook/src/interfaces/IOloBookExt.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {IBrokerFactory} from "../src/broker/IBrokerFactory.sol";
import {IFlipStrategyFactory} from "../src/hosting/IFlipStrategyFactory.sol";
import {Artifacts} from "../script/olo/Artifacts.sol";

/// OloDevnet's deploy step alone (no anvil, no scenario): the book (born with the devnet's global fee floor), its
/// extension, the mock tokens, the router (no owner) and the Broker's and FlipStrategy's factories, every artifact
/// checked first, the sentinel's too (the scenario deploys it last).
contract DevnetDeploy is OloDevnet {
    function deployContracts(string memory routerArt) external returns (address, address, address) {
        return deployWith(routerArt, Artifacts.SENTINEL_ART);
    }

    function deployWith(string memory routerArt, string memory sentinelArt) public returns (address, address, address) {
        _keys();
        _deployContracts(Artifacts.CORE_OUT, routerArt, sentinelArt);
        return (address(book), router, address(weth));
    }

    /// The scenario's first listing, WETH/USDC, then the router from `routerArt` (`_deployRouter`).
    function listWethAndDeployRouter(string memory routerArt) external returns (address) {
        _as(D);
        book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 0);
        _deployRouter(routerArt);
        return router;
    }

    function deployer() external view returns (address) {
        return a[D];
    }

    function tokens() external view returns (address, address) {
        return (address(weth), address(usdc));
    }

    function factories() external view returns (address, address) {
        return (brokerFactory, flipFactory);
    }

    /// The JSON's `ftm` member as the deploy phase writes it, in an object of its own.
    function ftmJson() external returns (string memory) {
        return string.concat("{", _ftmJson(), "}");
    }
}

/// script/OloDevnet.s.sol's router artifact (ROUTER_ARTIFACT; devnet.sh maps `none` to empty): empty deploys the
/// book without a router, the shipping build's `.json` artifact deploys it, and the deploy script's refusals
/// (Artifacts.requireRouter: not a `.json` artifact, missing, stale) hold before anything is sent; so do the sentinel
/// artifact's (Artifacts.requireSentinel: missing, stale against any of the core's sources it names). The extension it
/// deploys, called directly, has no owner (OLO_INDEXING 4). The Broker's and FlipStrategy's factories come from the
/// shipping build (out-broker/), and the deploy phase's JSON names them (`ftm`).
contract OloDevnetTest is Test {
    string internal constant ROUTER_ART = Artifacts.ROUTER_ART;

    function setUp() public {
        vm.createDir("deployments", true); // the tests' files go there; a checkout need not have the directory
    }

    /// The devnet deploys the shipping artifacts only (script/build.sh: the core's builds and the router's); a missing
    /// one is an error, never a skip.
    modifier withArtifacts() {
        require(
            vm.exists(string.concat(Artifacts.CORE_OUT, "/OloBook.sol/OloBook.json")) && vm.exists(ROUTER_ART)
                && vm.exists(Artifacts.SENTINEL_ART) && vm.exists(Artifacts.BROKER_FACTORY_ART)
                && vm.exists(Artifacts.FLIP_FACTORY_ART),
            "shipping artifacts missing: run `script/build.sh` first"
        );
        _;
    }

    function test_no_router() public withArtifacts {
        vm.recordLogs();
        (address book, address router,) = new DevnetDeploy().deployContracts("");
        assertGt(book.code.length, 0, "book");
        assertGt(IOloBook(book).ext().code.length, 0, "extension");
        assertEq(router, address(0), "no router");
        // born with the devnet's global fee floor, 50 ppm, which its constructor logs
        (, uint24 globalFloor,,,,) = IOloBook(book).pairDefaultsOf(address(0), address(1));
        assertEq(globalFloor, 50, "the floor the devnet's book is born with");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 floorLogs;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IOloBookBase.GlobalFeeFloorSet.selector) continue;
            assertEq(logs[i].emitter, book);
            assertEq(abi.decode(logs[i].data, (uint24)), 50);
            ++floorLogs;
        }
        assertEq(floorLogs, 1, "one GlobalFeeFloorSet, the constructor's");
    }

    /// The extension called directly (OLO_INDEXING 4, the devnet's decoys): its own owner is zero, so its admin
    /// entries revert, the book's owner's too, and its own listing fee stays 0: a listing on it sending a wei is
    /// BadListingFee, one sending none passes.
    function test_the_extension_s_own_owner_is_zero() public withArtifacts {
        DevnetDeploy devnet = new DevnetDeploy();
        (address book,,) = devnet.deployContracts("");
        (address weth, address usdc) = devnet.tokens();
        address ext = IOloBook(book).ext();
        address deployer = devnet.deployer();
        assertEq(IOloBook(book).owner(), deployer, "the book's owner: the deployer");
        assertEq(IOwned2Step(ext).owner(), address(0), "the extension's own owner");
        assertEq(IOwned2Step(ext).pendingOwner(), address(0), "and none pending");
        vm.deal(deployer, 1);
        vm.startPrank(deployer);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        IOloBookExt(ext).setCurrentListingFee(1);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        IOloBookExt(ext).setFeeRecipient(deployer);
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        IOwned2Step(ext).transferOwnership(deployer);
        vm.expectRevert(IOwned2Step.NotPendingOwner.selector);
        IOwned2Step(ext).acceptOwnership();
        vm.expectRevert(IOloBookBase.BadListingFee.selector);
        IOloBookExt(ext).listMarketQuote{value: 1}(weth, usdc, 300, 6, 1e6, 0);
        assertEq(IOloBookExt(ext).listMarketQuote(weth, usdc, 300, 6, 1e6, 0), 1, "its own registry's first market");
        vm.stopPrank();
        assertEq(ext.balance, 0, "paid nothing");
    }

    /// The deploy phase deploys no router (it would read WETH's registry id before any listing gave it one): the
    /// scenario does, right after WETH's first listing.
    function test_router_from_the_shipping_artifact() public withArtifacts {
        DevnetDeploy devnet = new DevnetDeploy();
        (address book, address none, address weth) = devnet.deployContracts(ROUTER_ART);
        assertEq(none, address(0), "no router in the deploy phase");
        address router = devnet.listWethAndDeployRouter(ROUTER_ART);
        assertEq(IOloRouter(router).book(), book, "book");
        assertEq(IOloRouter(router).weth(), weth, "weth");
        (bool ok,) = router.call(abi.encodeWithSignature("owner()"));
        assertFalse(ok, "the router has no owner");
    }

    /// The Broker's and FlipStrategy's factories of the book, from the shipping build: the bytecode of its artifacts
    /// (each factory makes its implementation, so its runtime is the artifact's with the book and the implementation
    /// in its immutables), and the `ftm` member of the deploy phase's JSON naming both, with no clone yet.
    function test_broker_and_flip_factories_from_the_shipping_artifacts() public withArtifacts {
        DevnetDeploy devnet = new DevnetDeploy();
        (address book,,) = devnet.deployContracts(ROUTER_ART);
        (address brokers, address flips) = devnet.factories();
        assertEq(IBrokerFactory(brokers).book(), book, "BrokerFactory.book()");
        assertEq(IFlipStrategyFactory(flips).book(), book, "FlipStrategyFactory.book()");
        assertGt(IBrokerFactory(brokers).implementation().code.length, 0, "the Broker implementation");
        assertGt(IFlipStrategyFactory(flips).implementation().code.length, 0, "the FlipStrategy implementation");
        assertEq(
            brokers.code.length,
            vm.parseJsonBytes(vm.readFile(Artifacts.BROKER_FACTORY_ART), ".deployedBytecode.object").length,
            "BrokerFactory: the shipping runtime"
        );
        assertEq(
            flips.code.length,
            vm.parseJsonBytes(vm.readFile(Artifacts.FLIP_FACTORY_ART), ".deployedBytecode.object").length,
            "FlipStrategyFactory: the shipping runtime"
        );
        string memory json = devnet.ftmJson();
        assertEq(vm.parseJsonAddress(json, ".ftm.brokerFactory"), brokers, "ftm.brokerFactory");
        assertEq(vm.parseJsonAddress(json, ".ftm.flipStrategyFactory"), flips, "ftm.flipStrategyFactory");
        assertEq(vm.parseJsonUint(json, ".ftm.flips"), 0, "ftm.flips");
        assertEq(vm.parseJsonUint(json, ".ftm.flipSwaps"), 0, "ftm.flipSwaps");
        assertTrue(vm.keyExistsJson(json, ".ftm.clones"), "ftm.clones");
        assertFalse(vm.keyExistsJson(json, ".ftm.clones[0]"), "no clone before the FTM phase");
    }

    function test_refuses_what_the_deploy_script_refuses() public withArtifacts {
        DevnetDeploy devnet = new DevnetDeploy();
        // `File.sol:Name` would deploy the scripts' own build (the default profile's), not the shipping bytecode
        vm.expectRevert(
            bytes(
                "router artifact OloRouter.sol:OloRouter: a .json artifact of the shipping build (out-hirun/), not this run's own build"
            )
        );
        devnet.deployContracts("OloRouter.sol:OloRouter");
        vm.expectRevert(bytes("router artifact out-hirun/missing/OloRouter.json missing: run `script/build.sh` first"));
        devnet.deployContracts("out-hirun/missing/OloRouter.json");
        // a copy of the router's artifact that records another hash for its source
        string memory stale = "deployments/test-devnet-stale-router.json";
        string memory json = vm.readFile(ROUTER_ART);
        bytes32 h = vm.parseJsonBytes32(json, ".metadata.sources['src/router/OloRouter.sol'].keccak256");
        vm.writeFile(stale, vm.replace(json, vm.toString(h), vm.toString(bytes32(uint256(h) ^ 1))));
        vm.expectRevert(
            bytes(string.concat(stale, " is stale (src/router/OloRouter.sol changed): run `script/build.sh`"))
        );
        devnet.deployContracts(stale);
        vm.removeFile(stale);
    }

    function test_refuses_a_missing_or_stale_sentinel_artifact() public withArtifacts {
        DevnetDeploy devnet = new DevnetDeploy();
        string memory missing = "deployments/missing/OloSentinel.json";
        vm.expectRevert(bytes(string.concat("OloSentinel artifact ", missing, " missing: run `script/build.sh` first")));
        devnet.deployWith("", missing);
        // a copy of the sentinel's artifact recording another hash for each source it names: the sentinel's two and the
        // book's two interfaces it imports (a change to any changes its bytecode)
        string[4] memory sources = [
            "sentinel/IOloSentinel.sol",
            "sentinel/OloSentinel.sol",
            "src/interfaces/IOloBookExt.sol",
            "src/interfaces/IOwned2Step.sol"
        ];
        string memory json = vm.readFile(Artifacts.SENTINEL_ART);
        string memory stale = "deployments/test-devnet-stale-sentinel.json";
        for (uint256 i; i < sources.length; ++i) {
            string memory key = string.concat(".metadata.sources['", sources[i], "'].keccak256");
            bytes32 h = vm.parseJsonBytes32(json, key);
            vm.writeFile(stale, vm.replace(json, vm.toString(h), vm.toString(bytes32(uint256(h) ^ 1))));
            vm.expectRevert(
                bytes(string.concat(stale, " is stale (lib/v1-core/", sources[i], " changed): run `script/build.sh`"))
            );
            devnet.deployWith("", stale);
        }
        vm.removeFile(stale);
        // the shipping one passes
        (address book,,) = devnet.deployWith("", Artifacts.SENTINEL_ART);
        assertGt(book.code.length, 0, "book");
    }
}
