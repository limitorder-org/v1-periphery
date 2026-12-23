// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {DeployOlo} from "../script/DeployOlo.s.sol";
import {Config, Deployed, MarketSpec} from "../script/deploy/DeployTypes.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOloBookBase} from "olobook/src/interfaces/IOloBookBase.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {IOloSentinel} from "olobook/sentinel/IOloSentinel.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {IBrokerFactory} from "../src/broker/IBrokerFactory.sol";
import {IFlipStrategyFactory} from "../src/hosting/IFlipStrategyFactory.sol";
import {IBroker} from "../src/broker/IBroker.sol";
import {IFlipStrategy} from "../src/hosting/IFlipStrategy.sol";
import {OloJson} from "../script/olo/OloJson.sol";
import {Artifacts} from "../script/olo/Artifacts.sol";
import {MockERC20} from "olobook/test/utils/MockERC20.sol";
import {C_KEY_MASK, Market, MarketLib, MarketWord} from "olobook/src/types/Market.sol";
import {OloSlots} from "olobook/src/OloTypes.sol";
import {PriceGrid} from "olobook/src/libraries/PriceGrid.sol";
import {OloOps} from "olobook/test/OloOps.sol";

using MarketLib for MarketWord;

/// A token whose symbol() returns `ret` byte for byte, or reverts (mode 1), or burns all the gas it is given (mode 2);
/// its decimals() is 6.
contract OddSymbol {
    bytes internal ret;
    uint8 internal mode;

    constructor(uint8 m, bytes memory r) {
        mode = m;
        ret = r;
    }

    function decimals() external pure returns (uint8) {
        return 6;
    }

    fallback(bytes calldata) external returns (bytes memory) {
        if (mode == 1) revert("no symbol");
        if (mode == 2) {
            for (uint256 i;; ++i) {}
        }
        return ret;
    }
}

/// script/DeployOlo.s.sol: the wiring it deploys (the shipping bytecode, the book's owner, fee recipient, its handover
/// to NEW_OWNER or to a sentinel; the router, which has no owner), the global
/// fee floor the book is born with (moved by one step on a resume, every listing checked against the floor it lists
/// under), the chains it runs on, the markets it lists (one pair at two minQuotes, one of 4 significant figures, one of
/// minQuote 0 among them) and warms (more than a listing's and a warmPool's worth), the C it predicts for each before
/// sending anything (the share and version 1 in its tag), the markets it finds by their listing word and K (a fee or a
/// share changed since included) and the versions a share change makes and it warms, the look-alikes it stops at, the
/// sentinel it deploys, finds, accepts or stops at, the listing fee it pays and sets, what it refuses (each refusal of a
/// market also refused by the book's own listMarketQuote), the inputs it parses (a MARKETS_FILE among them) and the
/// deployments JSON it writes (throwaway test key, not a real account).
contract DeployOloTest is Test {
    uint256 internal constant PK = 0xA11CE;
    uint256 internal constant PK2 = 0xB0B; // a later run's lister
    string internal constant ART = Artifacts.CORE_OUT; // the core's shipping build
    string internal constant ROUTER_ART = Artifacts.ROUTER_ART;
    address internal constant SAFE = address(0x5AFE); // a sentinel's admin
    address internal constant GUARD = address(0x6A2D); // its guardian
    uint256 internal constant USED = 1 << 94; // a pool position's word once written (warmed)
    DeployOlo script;
    MockERC20 weth;
    MockERC20 usdc;
    MockERC20 wbtc;

    function setUp() public {
        vm.createDir("deployments", true); // the tests' files go there; a checkout need not have the directory
        script = new DeployOlo();
        weth = new MockERC20("Wrapped Ether", "WETH", 18);
        usdc = new MockERC20("USD Coin", "USDC", 6);
        wbtc = new MockERC20("Wrapped BTC", "WBTC", 8);
    }

    /// The script deploys the shipping artifacts only (script/build.sh: the core's builds and the router's); a missing
    /// one is an error, never a skip.
    modifier withArtifacts() {
        require(
            vm.exists(string.concat(ART, "/OloBook.sol/OloBook.json")) && vm.exists(ROUTER_ART)
                && vm.exists(Artifacts.SENTINEL_ART),
            "shipping artifacts missing: run `script/build.sh` first"
        );
        _;
    }

    function _spec(address b, address q, uint256 feePpm, uint256 sigFigs, uint256 minQuote, uint256 warm)
        internal
        pure
        returns (MarketSpec memory)
    {
        return MarketSpec(b, q, feePpm, sigFigs, minQuote, warm);
    }

    function _cfg(string memory out) internal view returns (Config memory cfg) {
        cfg.pk = PK;
        cfg.feeRecipient = address(0xFEE);
        cfg.setGlobalShare = true; // GLOBAL_MAKER_BPS, required for a new book
        cfg.globalShareBps = 10_000;
        cfg.setGlobalFloor = true; // GLOBAL_FEE_FLOOR, required for a new book: none, so the bounds list at fee 0
        cfg.globalFloorPpm = 0;
        cfg.artifacts = ART;
        cfg.out = out;
        cfg.rpcUrl = "http://127.0.0.1:8545";
        cfg.markets = new MarketSpec[](4);
        cfg.markets[0] = _spec(address(weth), address(usdc), 300, 6, 1e6, 512); // the most a listing warms
        cfg.markets[1] = _spec(address(wbtc), address(usdc), 500, 6, 1e6, 0);
        cfg.markets[2] = _spec(address(weth), address(usdc), 50, 6, 0, 32); // the pair at another minQuote, 0
        cfg.markets[3] = _spec(address(weth), address(usdc), 300, 4, 1e6, 0); // 4 figures: spacing 100
    }

    /// `cfg` with a sentinel: SENTINEL_ADMIN SAFE, SENTINEL_GUARDIAN GUARD, SENTINEL_DELAY 2 days.
    function _withSentinel(Config memory cfg) internal pure returns (Config memory) {
        cfg.sentinelAdmin = SAFE;
        cfg.sentinelGuardianGiven = true;
        cfg.sentinelGuardian = GUARD;
        cfg.sentinelDelayGiven = true;
        cfg.sentinelDelay = 2 days;
        return cfg;
    }

    /// A router with WETH is deployed after the run's listings, since it reads WETH's registry id at its construction:
    /// a run whose WETH is in no market it lists (and, with BOOK, not on the book yet) stops before anything is sent.
    function test_a_router_with_weth_needs_a_market_of_it() public withArtifacts {
        Config memory cfg = _cfg("deployments/test-deploy-olo-weth.json");
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = _spec(address(wbtc), address(usdc), 500, 6, 1e6, 0);
        vm.expectRevert(
            bytes(
                "WETH has no registry id and no market this run lists has it: a router with WETH is deployed after a market of WETH is listed (configure one in MARKETS, or WETH=0)"
            )
        );
        script.deploy(cfg);
        // the same run without WETH deploys a router that takes no native ETH
        cfg.weth = address(0);
        Deployed memory d = script.deploy(cfg);
        assertEq(IOloRouter(d.router).weth(), address(0));
        vm.removeFile(cfg.out);
    }

    function test_deploy_wires_lists_and_writes_json() public withArtifacts {
        string memory out = "deployments/test-deploy-olo.json";
        Config memory cfg = _cfg(out);
        cfg.newOwner = address(0x0E);
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        cfg.setGlobalShare = true;
        cfg.globalShareBps = 8_000;
        cfg.setListingFee = true;
        cfg.listingFee = 0.05 ether;
        Deployed memory d = script.deploy(cfg);
        address deployer = vm.addr(PK);
        IOloBook book = IOloBook(d.book);
        assertEq(book.listingFeeCurrent(), 0.05 ether, "set after the run's own listings");
        assertEq(d.book.balance, 0, "which paid the fee of a new book: 0");

        // wiring: the book and its extension, handed over to NEW_OWNER (pending), and the router, which has no owner
        assertEq(book.ext(), d.ext, "book.ext()");
        assertEq(book.owner(), deployer, "the deployer owns the book until the handover is accepted");
        assertEq(book.pendingOwner(), address(0x0E), "handover proposed");
        assertEq(book.feeRecipient(), address(0xFEE));
        assertEq(_globalBps(book), 8_000);
        IOloRouter router = IOloRouter(d.router);
        assertEq(router.book(), d.book, "router.book()");
        assertEq(router.weth(), address(weth), "router.weth()");
        (bool hasOwner,) = address(router).call(abi.encodeWithSignature("owner()"));
        assertFalse(hasOwner, "the router has no owner");
        // the shipping bytecode: the extension byte for byte (it has no immutables), the book and router in size
        assertEq(
            keccak256(d.ext.code), keccak256(vm.getDeployedCode(string.concat(ART, "/OloBookExt.sol/OloBookExt.json")))
        );
        assertEq(d.book.code.length, vm.getDeployedCode(string.concat(ART, "/OloBook.sol/OloBook.json")).length);
        assertEq(d.router.code.length, vm.getDeployedCode(ROUTER_ART).length);

        // markets: listed at the global share, version 1; the first one's 512 positions warmed by its listing
        assertEq(d.marketIds.length, 4);
        assertEq(d.marketIds[0], 1);
        assertEq(d.marketIds[2], 3);
        MarketWord c1 = book.configOf(1);
        assertEq(MarketWord.unwrap(c1), d.configs[0], "the C predicted before listing");
        assertEq(c1.marketId(), 1, "C's top 4 bytes: the id the listing assigned");
        assertEq(d.configs[2] >> 224, 3, "the third listing's id, predicted");
        assertEq(c1.feePpm(), 300, "feePpm");
        assertEq(c1.minQuote(), 1e6, "minQuote");
        assertEq(c1.baseId(), 1, "baseId");
        assertEq(c1.quoteId(), 2, "quoteId");
        assertEq(uint256(c1.spacing()), 1);
        assertEq(c1.makerBps(), 8_000, "the share predicted: GLOBAL_MAKER_BPS, set before the listings");
        assertEq(c1.version(), 1, "version 1 predicted");
        (uint16 bps, bool listed, bool current) = book.makerShareOf(c1);
        assertTrue(listed && current);
        assertEq(bps, 8_000);
        for (uint32 pos; pos < 512; pos += 37) {
            assertEq(book.orderWord(c1, pos), USED, "warmed");
        }
        assertEq(book.orderWord(c1, 511), USED, "the listing's last");
        assertEq(book.orderWord(c1, 512), 0, "not warmed");
        MarketWord c3 = book.configOf(3);
        assertEq(c3.minQuote(), 0, "minQuote 0: any order of one unit");
        assertEq(c3.feePpm(), 50, "the pair at another fee: another market");
        assertEq(book.orderWord(c3, 31), USED);
        assertEq(book.orderWord(c3, 32), 0);
        MarketWord c4 = book.configOf(4);
        assertEq(MarketWord.unwrap(c4), d.configs[3], "a 4-figure market predicted");
        assertEq(uint256(c4.spacing()), 100, "spacing");

        // the JSON
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonUint(json, ".chainId"), block.chainid);
        assertEq(vm.parseJsonString(json, ".rpcUrl"), "http://127.0.0.1:8545");
        assertEq(vm.parseJsonAddress(json, ".book"), d.book);
        assertEq(vm.parseJsonAddress(json, ".ext"), d.ext);
        assertEq(_jsonAddr(json, ".sentinel"), address(0), "no sentinel: null");
        assertEq(vm.parseJsonAddress(json, ".router"), d.router);
        assertEq(vm.parseJsonAddress(json, ".weth"), address(weth));
        assertEq(abi.decode(vm.parseJson(json, ".multicall3"), (address)), address(0), "no Multicall3 here: null");
        assertLe(vm.parseJsonUint(json, ".startBlock"), vm.parseJsonUint(json, ".endBlock"));
        assertEq(vm.parseJsonString(json, ".listingFee"), "50000000000000000", "listingFeeCurrent, a decimal string");
        assertEq(vm.parseJsonAddress(json, ".accounts.deployer"), deployer);
        assertEq(vm.parseJsonAddress(json, ".accounts.feeRecipient"), address(0xFEE));
        assertEq(vm.parseJsonAddress(json, ".accounts.pendingOwner"), address(0x0E));
        assertFalse(vm.keyExistsJson(json, ".privateKeys"), "no keys in a deployment file");
        assertEq(vm.parseJsonString(json, ".tokens[0].symbol"), "WETH");
        assertEq(vm.parseJsonUint(json, ".tokens[0].decimals"), 18);
        assertEq(vm.parseJsonUint(json, ".tokens[2].tokenId"), 3);
        assertEq(vm.parseJsonAddress(json, ".tokens[2].address"), address(wbtc));
        assertFalse(vm.keyExistsJson(json, ".tokens[3]"));
        assertEq(vm.parseJsonUint(json, ".markets[0].marketId"), 1);
        assertEq(uint256(vm.parseJsonBytes32(json, ".markets[0].config")), MarketWord.unwrap(c1));
        assertEq(uint256(vm.parseJsonBytes32(json, ".markets[0].key")), MarketWord.unwrap(c1) & C_KEY_MASK, "K");
        assertEq(vm.parseJsonUint(json, ".markets[0].version"), 1);
        assertEq(vm.parseJsonUint(json, ".markets[0].makerBps"), 8_000);
        assertEq(vm.parseJsonUint(json, ".markets[0].feePpm"), 300);
        assertEq(vm.parseJsonUint(json, ".markets[0].listedFeePpm"), 300, "listed at its current fee");
        assertEq(vm.parseJsonUint(json, ".markets[0].spacing"), 1);
        assertEq(vm.parseJsonUint(json, ".markets[0].sigFigs"), 6);
        assertEq(vm.parseJsonString(json, ".markets[0].minQuote"), "1000000", "minQuote, a decimal string");
        assertEq(vm.parseJsonAddress(json, ".markets[1].base"), address(wbtc));
        assertEq(vm.parseJsonAddress(json, ".markets[1].quote"), address(usdc));
        assertEq(vm.parseJsonUint(json, ".markets[1].feePpm"), 500);
        assertEq(vm.parseJsonString(json, ".markets[2].minQuote"), "0");
        assertEq(uint256(vm.parseJsonBytes32(json, ".markets[2].config")), MarketWord.unwrap(c3));
        assertEq(vm.parseJsonUint(json, ".markets[3].spacing"), 100);
        assertEq(vm.parseJsonUint(json, ".markets[3].sigFigs"), 4);
        assertFalse(vm.keyExistsJson(json, ".markets[4]"));
        string[] memory keys = vm.parseJsonKeys(json, ".markets[0]");
        assertEq(
            keys.length,
            12,
            "marketId, config, key, version, base, quote, feePpm, listedFeePpm, makerBps, spacing, sigFigs, minQuote"
        );
        vm.removeFile(out);
    }

    /// With BOOK and EXT set the script deploys no book: it lists on that book (token ids continue the book's
    /// registry, so its prediction of C holds), finds a market the book lists already by its listing parameters (not
    /// listed again, no id taken), and deploys a router for it unless the record's serves this book and WETH. A market
    /// of a listed one's pair, spacing and minQuote at another fee (a look-alike) stops it before any transaction, and
    /// lists with ALLOW_LOOKALIKE. It rewrites the
    /// deployment's own file with every market the book holds and keeps that record's startBlock (a later run's head
    /// would make an indexer skip the book's first events), its router and WETH (unless the run deploys a router: then
    /// that one, with this run's WETH), its deployer (the book's first owner, not this run's lister) and its rpcUrl.
    /// Its listings pay the fee the book's owner set; a lister that is not the owner passes with no owner step left.
    function test_reuse_book_lists_markets() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-reuse.json";
        Config memory first = _cfg(out);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        first.setListingFee = true;
        first.listingFee = 0.01 ether;
        vm.deal(vm.addr(PK2), 1 ether);
        uint256 deployedAt = vm.getBlockNumber(); // not block.number: via-IR may read it after the roll
        Deployed memory d = script.deploy(first);
        vm.roll(deployedAt + 50);
        Config memory cfg = _cfg(out);
        cfg.pk = PK2;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.rpcUrl = "";
        MockERC20 usdt = new MockERC20("Tether USD", "USDT", 6);
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _spec(address(weth), address(usdc), 1_000, 6, 1e6, 8); // another fee: a look-alike of 1
        cfg.markets[1] = _spec(address(usdt), address(usdc), 50, 6, 1, 0); // a new token: id 4
        vm.expectRevert(
            bytes(
                "market 0: no market has these listing parameters, but market 1 has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)"
            )
        );
        script.deploy(cfg);
        assertEq(IOloBook(d.book).marketCount(), 4, "nothing listed");
        cfg.allowLookAlike = true;
        Deployed memory d2 = script.deploy(cfg);
        assertEq(d2.book, d.book);
        assertEq(d2.ext, d.ext);
        assertEq(d2.router, address(0), "no router this run");
        assertEq(d2.marketIds[0], 5);
        assertEq(d2.marketIds[1], 6);
        assertEq(MarketWord.wrap(d2.configs[1]).baseId(), 4, "the new token's id predicted");
        assertEq(d2.configs[0] >> 224, 5, "the id predicted: marketCount + 1");
        assertEq(MarketWord.unwrap(IOloBook(d.book).configOf(6)), d2.configs[1], "and the next");
        assertEq(d.book.balance, 0.02 ether, "each listing paid the fee in force");
        assertEq(vm.addr(PK2).balance, 1 ether - 0.02 ether);
        assertEq(IOloBook(d.book).listingFeeCurrent(), 0.01 ether, "no LISTING_FEE: left as it is");
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonUint(json, ".startBlock"), deployedAt, "the deployment's start, not this run's head");
        assertEq(vm.parseJsonUint(json, ".endBlock"), deployedAt + 50);
        assertEq(vm.parseJsonAddress(json, ".router"), d.router, "the deployment's router");
        assertEq(vm.parseJsonAddress(json, ".weth"), address(weth));
        assertEq(vm.parseJsonAddress(json, ".accounts.deployer"), vm.addr(PK), "the first owner, not the lister");
        assertEq(vm.parseJsonString(json, ".rpcUrl"), "http://127.0.0.1:8545", "the record's");
        assertEq(vm.parseJsonUint(json, ".markets[4].feePpm"), 1_000);
        assertEq(vm.parseJsonUint(json, ".markets[4].listedFeePpm"), 1_000);
        assertEq(vm.parseJsonAddress(json, ".tokens[3].address"), address(usdt));
        assertEq(vm.parseJsonString(json, ".listingFee"), "10000000000000000");
        assertFalse(vm.keyExistsJson(json, ".markets[6]"));
        // a router this run deploys replaces the record's, with this run's WETH (none)
        cfg.routerArtifact = ROUTER_ART;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d3 = script.deploy(cfg);
        assertTrue(d3.router != d.router);
        assertEq(IOloRouter(d3.router).book(), d.book);
        assertEq(IOloRouter(d3.router).weth(), address(0), "no WETH: no native ETH");
        json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".router"), d3.router);
        assertEq(_jsonAddr(json, ".weth"), address(0), "null");
        assertEq(vm.parseJsonUint(json, ".startBlock"), deployedAt);
        assertEq(vm.parseJsonAddress(json, ".accounts.deployer"), vm.addr(PK));
        // a set of parameters the book holds already is found, not listed again (the book would refuse it), and a
        // new one after it takes the next id; the record's router serves this book and WETH: no second one
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _cfg("").markets[2];
        cfg.markets[1] = _spec(address(usdt), address(weth), 50, 6, 1, 0);
        Deployed memory d4 = script.deploy(cfg);
        assertTrue(d4.found[0], "found by its listing parameters");
        assertEq(d4.marketIds[0], 3, "as the book has it");
        assertEq(d4.configs[0], MarketWord.unwrap(IOloBook(d.book).configOf(3)));
        assertFalse(d4.found[1]);
        assertEq(d4.marketIds[1], 7, "marketCount + 1: the found market takes no id");
        assertEq(d4.configs[1] >> 224, 7);
        assertEq(IOloBook(d.book).marketCount(), 7);
        assertTrue(d4.routerFound);
        assertEq(d4.router, d3.router, "the record's router kept");
        assertEq(vm.parseJsonAddress(vm.readFile(out), ".router"), d3.router);
        vm.removeFile(out);
        vm.expectRevert(IOloBookBase.MarketExists.selector);
        IOloBook(d.book).listMarketQuote{value: 0.01 ether}(address(weth), address(usdc), 50, 6, 0, 0);
    }

    /// The record's router is kept only with this build's runtime code. One of another build that answers the same
    /// `book()` and `weth()` (its entries differ) is replaced, and the record names the new router and its code hash.
    function test_reuse_replaces_a_router_of_another_build() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-router-build.json";
        Config memory first = _cfg(out);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        Deployed memory d = script.deploy(first);
        assertEq(vm.parseJsonBytes32(vm.readFile(out), ".routerCodeHash"), d.router.codehash, "the code hash recorded");
        OtherBuildRouter other = new OtherBuildRouter(d.book, address(weth));
        vm.writeJson(string.concat('"', vm.toString(address(other)), '"'), out, ".router");
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory again = script.deploy(cfg);
        assertFalse(again.routerFound, "another build's router is not kept");
        assertTrue(again.router != address(other) && again.router != d.router);
        assertEq(again.router.codehash, d.router.codehash, "this build's code");
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".router"), again.router);
        assertEq(vm.parseJsonBytes32(json, ".routerCodeHash"), again.router.codehash);
        // this build's router is kept on the next run
        Deployed memory third = script.deploy(cfg);
        assertTrue(third.routerFound);
        assertEq(third.router, again.router);
        vm.removeFile(out);
    }

    /// No getter of the record's router is called: an address whose code answers `book()` with nothing (a decode of
    /// it would revert the run) is replaced like any other code that is not this build's.
    function test_reuse_replaces_a_router_whose_getters_return_nothing() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-router-silent.json";
        Config memory first = _cfg(out);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        Deployed memory d = script.deploy(first);
        SilentRouter silent = new SilentRouter();
        vm.writeJson(string.concat('"', vm.toString(address(silent)), '"'), out, ".router");
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory again = script.deploy(cfg);
        assertFalse(again.routerFound);
        assertEq(again.router.codehash, d.router.codehash, "this build's router");
        vm.removeFile(out);
    }

    /// FACTORIES: the BrokerFactory and FlipStrategyFactory of the book, from the shipping artifacts, recorded with
    /// their code hashes (`ftm`). A rerun with BOOK, EXT and the flag keeps them (this build's, of this book: nothing
    /// deployed); a rerun without it carries them over as recorded. UNCROSS is refused (OloFlashUncross is retired: an
    /// uncross is the book's multicall), and a record's OloFlashUncross is carried over as recorded.
    function test_factories_are_deployed_recorded_and_kept_and_uncross_refused() public withArtifacts {
        Config memory refused = _cfg("");
        refused.uncross = true;
        vm.expectRevert(bytes(script.UNCROSS_RETIRED()));
        script.deploy(refused);
        string memory out = "deployments/test-deploy-olo-periphery.json";
        Config memory first = _cfg(out);
        first.factories = true;
        Deployed memory d = script.deploy(first);
        assertFalse(d.brokerFactoryFound || d.flipFactoryFound);
        assertEq(IBrokerFactory(d.brokerFactory).book(), d.book);
        assertEq(IFlipStrategyFactory(d.flipFactory).book(), d.book);
        address brokerImpl = IBrokerFactory(d.brokerFactory).implementation();
        address flipImpl = IFlipStrategyFactory(d.flipFactory).implementation();
        assertEq(IBroker(brokerImpl).book(), d.book);
        assertEq(IFlipStrategy(flipImpl).book(), d.book);
        assertEq(brokerImpl.code.length, 19_836, "the shipping Broker");
        // an OloFlashUncross of an earlier deployment in the record (here any contract with code)
        address recorded = address(new SilentRouter());
        vm.writeJson(string.concat('"', vm.toString(recorded), '"'), out, ".uncross");
        vm.writeJson(string.concat('"', vm.toString(recorded.codehash), '"'), out, ".uncrossCodeHash");
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".ftm.brokerFactory"), d.brokerFactory);
        assertEq(vm.parseJsonBytes32(json, ".ftm.brokerFactoryCodeHash"), d.brokerFactory.codehash);
        assertEq(vm.parseJsonAddress(json, ".ftm.flipStrategyFactory"), d.flipFactory);
        assertEq(vm.parseJsonBytes32(json, ".ftm.flipStrategyFactoryCodeHash"), d.flipFactory.codehash);
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.factories = true;
        uint256 nonce = vm.getNonce(vm.addr(PK));
        Deployed memory again = script.deploy(cfg);
        assertTrue(again.brokerFactoryFound && again.flipFactoryFound, "the record's kept");
        assertEq(again.brokerFactory, d.brokerFactory);
        assertEq(again.flipFactory, d.flipFactory);
        assertEq(vm.getNonce(vm.addr(PK)), nonce, "nothing sent");
        json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".uncross"), recorded, "the record's OloFlashUncross carried over");
        assertEq(vm.parseJsonBytes32(json, ".uncrossCodeHash"), recorded.codehash);
        cfg.factories = false;
        Deployed memory plain = script.deploy(cfg);
        assertEq(plain.brokerFactory, address(0), "nothing deployed or kept by this run");
        assertEq(vm.readFile(out), json, "the record carried over as it was");
        vm.removeFile(out);
    }

    /// A factory the record names that is not this build's of this book (here another book's) is replaced, and the
    /// new one kept by the next run. A factory is compared with its implementation, by code alone (their addresses are
    /// in each other's code): a contract that is no factory is replaced, nothing of it called.
    function test_reuse_replaces_factories_of_another_book() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-periphery-other.json";
        Config memory first = _cfg(out);
        first.factories = true;
        Deployed memory d = script.deploy(first);
        Config memory second = _cfg("");
        second.markets = new MarketSpec[](0);
        second.factories = true;
        Deployed memory other = script.deploy(second);
        vm.writeJson(string.concat('"', vm.toString(other.brokerFactory), '"'), out, ".ftm.brokerFactory");
        vm.writeJson(string.concat('"', vm.toString(address(new SilentRouter())), '"'), out, ".ftm.flipStrategyFactory");
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.factories = true;
        Deployed memory again = script.deploy(cfg);
        assertFalse(again.brokerFactoryFound || again.flipFactoryFound, "none kept");
        assertTrue(again.brokerFactory != other.brokerFactory);
        assertEq(IBrokerFactory(again.brokerFactory).book(), d.book);
        assertEq(IFlipStrategyFactory(again.flipFactory).book(), d.book);
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".ftm.brokerFactory"), again.brokerFactory);
        assertEq(vm.parseJsonBytes32(json, ".ftm.brokerFactoryCodeHash"), again.brokerFactory.codehash);
        Deployed memory third = script.deploy(cfg);
        assertTrue(third.brokerFactoryFound && third.flipFactoryFound);
        assertEq(third.brokerFactory, again.brokerFactory);
        assertEq(third.flipFactory, again.flipFactory);
        vm.removeFile(out);
    }

    /// A first live run whose FlipStrategyFactory never landed: promote() refuses the candidate, naming it; a resumed
    /// run with the flag deploys it again, and promote() takes that one.
    function test_promote_checks_the_factories() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-periphery-promote.json";
        string memory pending = script.pendingPath(record);
        Config memory first = _cfg(pending);
        first.factories = true;
        Deployed memory d = script.deploy(first);
        vm.etch(d.flipFactory, "");
        vm.expectRevert(
            bytes(
                "the FlipStrategyFactory on chain is not the candidate's (no code, or other code): its deployment has not landed (rerun with BOOK, EXT and FACTORIES)"
            )
        );
        script.promote(record);
        assertFalse(vm.exists(record));
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        cfg.factories = true;
        Deployed memory again = script.deploy(cfg);
        assertTrue(again.brokerFactoryFound, "the candidate's, landed");
        assertFalse(again.flipFactoryFound, "no code there: a new one");
        script.promote(record);
        string memory json = vm.readFile(record);
        assertEq(vm.parseJsonAddress(json, ".ftm.flipStrategyFactory"), again.flipFactory);
        vm.removeFile(record);
    }

    /// DEPLOYER in place of DEPLOYER_PRIVATE_KEY: a dry run whose transactions forge records as that account's, for a
    /// wallet to sign, never a live run; with both, DEPLOYER is the key's address. The book's owner is the deployer
    /// (its constructor's msg.sender), and every transaction is the deployer's.
    function test_a_keyless_run_is_the_deployers_dry_run() public withArtifacts {
        address account = address(0xD3E9);
        (uint256 pk, address deployer) = script.signer("", vm.toString(account), false);
        assertEq(pk, 0);
        assertEq(deployer, account);
        (pk, deployer) = script.signer(vm.toString(PK), vm.toString(vm.addr(PK)), true);
        assertEq(pk, PK);
        assertEq(deployer, vm.addr(PK));
        vm.expectRevert(
            bytes(
                "DEPLOYER without DEPLOYER_PRIVATE_KEY is a dry run only (no --broadcast): a wallet sends its transactions (docs/DEPLOY_OLO.md, section 3)"
            )
        );
        script.signer("", vm.toString(account), true);
        vm.expectRevert(bytes("DEPLOYER is not DEPLOYER_PRIVATE_KEY's address"));
        script.signer(vm.toString(PK), vm.toString(account), false);
        vm.expectRevert(
            bytes(
                "DEPLOYER_PRIVATE_KEY or DEPLOYER is required (DEPLOYER: a dry run whose transactions a wallet signs)"
            )
        );
        script.signer("", "", false);
        vm.expectRevert(bytes("DEPLOYER is the zero address"));
        script.signer("", vm.toString(address(0)), false);
        Config memory cfg = _cfg("");
        cfg.pk = 0;
        cfg.deployer = account;
        cfg.factories = true;
        Deployed memory d = script.deploy(cfg);
        assertEq(IOwned2Step(d.book).owner(), account);
        // the extension, the book, the global share, four listings and the two factories
        assertEq(vm.getNonce(account), 9, "every transaction the deployer's");
        assertEq(vm.getNonce(vm.addr(PK)), 0);
    }

    string internal constant ROUTER_NOT_LANDED =
        "the router on chain is not the candidate's (no code, or other code): its deployment has not landed (rerun with BOOK, EXT and ROUTER)";

    /// A first live run whose router never landed: a resumed run without ROUTER carries the candidate's router over
    /// with the code hash it was expected to have, never the empty one the address has now, so promote() refuses it
    /// (it also requires code); a resumed run with ROUTER deploys it, and promote() takes that one.
    function test_resume_keeps_the_router_hash_the_candidate_expected() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-unlanded.json";
        string memory pending = script.pendingPath(record);
        Config memory first = _cfg(pending);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        Deployed memory d = script.deploy(first);
        bytes32 expected = d.router.codehash;
        vm.etch(d.router, ""); // its deployment never landed
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        script.deploy(cfg); // no ROUTER: the candidate's router carried over
        string memory json = vm.readFile(pending);
        assertEq(vm.parseJsonAddress(json, ".router"), d.router);
        assertEq(vm.parseJsonBytes32(json, ".routerCodeHash"), expected, "the hash it was expected to have");
        vm.expectRevert(bytes(ROUTER_NOT_LANDED));
        script.promote(record);
        assertFalse(vm.exists(record));
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory again = script.deploy(cfg); // with ROUTER: no code there, so a new one
        assertFalse(again.routerFound);
        assertTrue(again.router != d.router);
        assertEq(vm.parseJsonBytes32(vm.readFile(pending), ".routerCodeHash"), again.router.codehash);
        script.promote(record);
        assertEq(vm.parseJsonAddress(vm.readFile(record), ".router"), again.router);
        vm.removeFile(record);
    }

    /// C holds token ids, not addresses: a candidate whose market names other tokens under the same C, or whose token
    /// sits at another registry id, is refused; so is one whose listing fee or pending owner the chain does not have
    /// (a setCurrentListingFee or a transferOwnership that never landed).
    function test_promote_checks_tokens_fee_and_pending_owner() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-promote-values.json";
        string memory pending = script.pendingPath(record);
        script.deploy(_cfg(pending));
        string memory good = vm.readFile(pending);
        // market 2 (WBTC/USDC) naming another base under the same C
        vm.writeFile(
            pending,
            vm.replace(
                good,
                string.concat('"base": "', vm.toString(address(wbtc)), '"'),
                string.concat('"base": "', vm.toString(address(0xBEEF)), '"')
            )
        );
        vm.expectRevert(bytes("market 2 is not on chain as the candidate records: rerun with BOOK and EXT"));
        script.promote(record);
        // WBTC recorded at another address
        vm.writeFile(
            pending,
            vm.replace(
                good,
                string.concat('"address": "', vm.toString(address(wbtc)), '"'),
                string.concat('"address": "', vm.toString(address(0xBEEF)), '"')
            )
        );
        vm.expectRevert(bytes("token 3 is another address on chain: rerun with BOOK and EXT"));
        script.promote(record);
        // a listing fee the chain does not have
        vm.writeFile(pending, good);
        vm.writeJson('"10000000000000000"', pending, ".listingFee");
        vm.expectRevert(
            bytes(
                "the listing fee on chain is not the candidate's: its setCurrentListingFee has not landed (rerun with BOOK and EXT)"
            )
        );
        script.promote(record);
        // a pending owner the chain does not have
        vm.writeFile(pending, good);
        vm.writeJson(string.concat('"', vm.toString(address(0x0E)), '"'), pending, ".accounts.pendingOwner");
        vm.expectRevert(
            bytes(
                "the pending owner on chain is not the candidate's: its transferOwnership has not landed (rerun with BOOK and EXT)"
            )
        );
        script.promote(record);
        assertFalse(vm.exists(record), "nothing promoted");
        vm.writeFile(pending, good);
        script.promote(record);
        assertEq(vm.readFile(record), good);
        vm.removeFile(record);
    }

    /// A record without `routerCodeHash` whose router address holds another contract (an address recorded before its
    /// deployment landed, with something else deployed there): a run without ROUTER would
    /// vouch for it by the code it holds now, so it stops before sending anything; a run with ROUTER finds other code
    /// there, deploys this build's router, and promote() takes it.
    function test_a_record_without_the_router_hash_needs_router() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-hashless.json";
        string memory pending = script.pendingPath(record);
        Config memory first = _cfg(record);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        Deployed memory d = script.deploy(first);
        OtherBuildRouter other = new OtherBuildRouter(d.book, address(weth));
        string memory json = vm.readFile(record);
        json = vm.replace(json, string.concat(',\n  "routerCodeHash": "', vm.toString(d.router.codehash), '"'), "");
        json = vm.replace(json, vm.toString(d.router), vm.toString(address(other)));
        vm.writeFile(record, json);
        assertFalse(vm.keyExistsJson(vm.readFile(record), ".routerCodeHash"), "a record without the field");
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        // the message names the record's WETH: ROUTER=1 alone would build the expected code with WETH 0
        vm.expectRevert(
            bytes(
                string.concat(
                    "the record names a router but no routerCodeHash: set ROUTER=1 and WETH=",
                    vm.toString(address(weth)),
                    " (the record's: WETH defaults to 0, and a router built with 0 takes no native ETH; 0 only to drop it), which keeps that router when its code is this build's with that WETH and deploys this build's otherwise"
                )
            )
        );
        script.deploy(cfg);
        assertFalse(vm.exists(pending), "nothing written");
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory again = script.deploy(cfg);
        assertFalse(again.routerFound, "other code: not kept");
        assertEq(again.router.codehash, d.router.codehash, "this build's router");
        script.promote(record);
        assertEq(vm.parseJsonAddress(vm.readFile(record), ".router"), again.router);
        vm.removeFile(record);
    }

    /// A router upgrade that landed but is not promoted yet: a run without ROUTER carries the candidate's router over
    /// (its WETH and hash) instead of writing the record's back over it, so a later run with ROUTER keeps it rather
    /// than deploying a second one. A candidate's router that never landed is not carried: the record's is.
    function test_a_run_without_router_keeps_a_landed_candidate_router() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-carry.json";
        string memory pending = script.pendingPath(record);
        Deployed memory d = script.deploy(_cfg(record)); // the record: no router
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory upgrade = script.deploy(cfg); // the candidate's router, landed
        Config memory plain = _cfg(pending);
        plain.book = d.book;
        plain.ext = d.ext;
        plain.prior = record;
        script.deploy(plain); // no ROUTER
        string memory json = vm.readFile(pending);
        assertEq(vm.parseJsonAddress(json, ".router"), upgrade.router, "the landed candidate's router carried over");
        assertEq(vm.parseJsonAddress(json, ".weth"), address(weth));
        assertEq(vm.parseJsonBytes32(json, ".routerCodeHash"), upgrade.router.codehash);
        Deployed memory again = script.deploy(cfg);
        assertTrue(again.routerFound, "kept, not deployed again");
        assertEq(again.router, upgrade.router);
        // a candidate's router that never landed is not carried over: the record's (none) is
        vm.etch(upgrade.router, "");
        script.deploy(plain);
        assertEq(_jsonAddr(vm.readFile(pending), ".router"), address(0), "the record's router");
        vm.removeFile(pending);
        vm.removeFile(record);
    }

    /// A router upgrade whose router landed while the rest of its run did not: with the record still naming the old
    /// router (here none), a resumed run with ROUTER finds the candidate's router, this build's code, and keeps it: no
    /// second deployment. The record's startBlock is kept.
    function test_resume_reuses_the_candidates_landed_router() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-upgrade.json";
        string memory pending = script.pendingPath(record);
        uint256 deployedAt = vm.getBlockNumber();
        Deployed memory d = script.deploy(_cfg(record)); // the record: no router
        vm.roll(deployedAt + 10);
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory upgrade = script.deploy(cfg); // the candidate: a new router, which landed
        assertFalse(upgrade.routerFound);
        assertEq(_jsonAddr(vm.readFile(record), ".router"), address(0), "the record still names none");
        Deployed memory again = script.deploy(cfg);
        assertTrue(again.routerFound, "the candidate's router, not a second one");
        assertEq(again.router, upgrade.router);
        assertEq(vm.parseJsonUint(vm.readFile(pending), ".startBlock"), deployedAt, "the record's start");
        vm.removeFile(pending);
        vm.removeFile(record);
    }

    /// A live run's candidate replaces the record only once the chain shows it: `promote` checks the book and its
    /// extension, the router's code hash, the sentinel and every market's C, then moves the candidate over the record.
    /// A candidate whose router never landed is refused and the record left as it was. A resumed run with no record
    /// yet continues the candidate.
    function test_promote_moves_a_checked_candidate_over_the_record() public withArtifacts {
        string memory record = "deployments/test-deploy-olo-promote.json";
        string memory pending = script.pendingPath(record);
        Config memory first = _cfg(pending);
        first.routerArtifact = ROUTER_ART;
        first.weth = address(weth);
        uint256 deployedAt = vm.getBlockNumber();
        Deployed memory d = script.deploy(first);
        assertFalse(vm.exists(record), "a live run leaves the record alone");
        // a resumed run with no record yet continues the candidate: its startBlock, router and WETH
        Config memory cfg = _cfg(pending);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = record;
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        Deployed memory again = script.deploy(cfg);
        assertTrue(again.routerFound, "the candidate's router, on chain");
        assertEq(vm.parseJsonUint(vm.readFile(pending), ".startBlock"), deployedAt, "the candidate's start");
        // a router that never landed: refused, nothing moved
        string memory good = vm.readFile(pending);
        vm.writeJson(string.concat('"', vm.toString(address(0xDEAD)), '"'), pending, ".router");
        vm.expectRevert(bytes(ROUTER_NOT_LANDED));
        script.promote(record);
        assertFalse(vm.exists(record));
        // as the chain has it: moved over the record
        vm.writeFile(pending, good);
        script.promote(record);
        assertEq(vm.readFile(record), good, "the candidate, as written");
        assertFalse(vm.exists(pending), "the candidate removed");
        assertEq(vm.parseJsonBytes32(good, ".routerCodeHash"), d.router.codehash);
        vm.expectRevert(bytes(string.concat("no candidate at ", pending, ": a live run writes one")));
        script.promote(record);
        // a later run's candidate, then a market the chain moves to another C (its share, a new version): refused,
        // the record left as promoted
        cfg.prior = record;
        script.deploy(cfg);
        vm.prank(vm.addr(PK));
        IOloBook(d.book).setMarketMakerShare(1, 5_000);
        vm.expectRevert(bytes("market 1 is not on chain as the candidate records: rerun with BOOK and EXT"));
        script.promote(record);
        assertEq(vm.readFile(record), good, "the record as promoted");
        vm.removeFile(pending);
        vm.removeFile(record);
    }

    /// Without a record of the book's deployment a BOOK run cannot know where an indexer must start: it needs
    /// START_BLOCK, at most the chain head, and records no router and no deployer. With a record, the least of the
    /// two starts is kept. A record of another book is never overwritten, and START_BLOCK without BOOK is refused.
    function test_reuse_book_needs_a_record_or_a_start_block() public withArtifacts {
        Deployed memory d = script.deploy(_cfg(""));
        string memory out = "deployments/test-deploy-olo-start.json";
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.markets = new MarketSpec[](0);
        string memory e = "): set START_BLOCK to a block at or before it";
        vm.expectRevert(bytes(string.concat("BOOK: no record of the book's deployment (none given", e)));
        script.deploy(cfg);
        cfg.prior = out; // no such file yet
        vm.expectRevert(bytes(string.concat("BOOK: no record of the book's deployment (", out, e)));
        script.deploy(cfg);
        vm.roll(vm.getBlockNumber() + 10);
        cfg.startGiven = true;
        cfg.startBlock = vm.getBlockNumber() + 1;
        vm.expectRevert(bytes("START_BLOCK after the chain head"));
        script.deploy(cfg);
        cfg.startBlock = 8;
        script.deploy(cfg);
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonUint(json, ".startBlock"), 8);
        assertEq(_jsonAddr(json, ".router"), address(0), "unknown: null");
        assertEq(_jsonAddr(json, ".accounts.deployer"), address(0), "unknown: null");
        assertEq(vm.parseJsonAddress(json, ".accounts.feeRecipient"), address(0xFEE), "read from the book");
        cfg.startBlock = 3;
        script.deploy(cfg);
        assertEq(vm.parseJsonUint(vm.readFile(out), ".startBlock"), 3, "lowered");
        cfg.startBlock = 6;
        script.deploy(cfg);
        assertEq(vm.parseJsonUint(vm.readFile(out), ".startBlock"), 3, "the least kept");
        cfg.startGiven = false;
        script.deploy(cfg);
        assertEq(vm.parseJsonUint(vm.readFile(out), ".startBlock"), 3, "from the record");
        // another book's run onto this record
        Deployed memory other = script.deploy(_cfg(""));
        cfg.book = other.book;
        cfg.ext = other.ext;
        vm.expectRevert(
            bytes(string.concat(out, " records another deployment: set DEPLOYMENTS_OUT for this book's record"))
        );
        script.deploy(cfg);
        assertEq(vm.parseJsonAddress(vm.readFile(out), ".book"), d.book, "not overwritten");
        vm.removeFile(out);
        Config memory fresh = _cfg("");
        fresh.startGiven = true;
        vm.expectRevert(bytes("START_BLOCK is for a run with BOOK (a book deployed before)"));
        script.deploy(fresh);
    }

    /// A second run on the book the first deployed (BOOK and EXT, the same configuration and record) sends nothing:
    /// no listing, no warming, no share, fee or handover, no second router; it reports the markets as found, with the
    /// ids the chain has.
    function test_a_second_run_changes_nothing() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-again.json";
        Config memory cfg = _cfg(out);
        cfg.newOwner = address(0x0E);
        cfg.routerArtifact = ROUTER_ART;
        cfg.weth = address(weth);
        cfg.setGlobalShare = true;
        cfg.globalShareBps = 8_000;
        cfg.setListingFee = true;
        cfg.listingFee = 0.05 ether;
        Deployed memory d = script.deploy(cfg);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        vm.recordLogs();
        Deployed memory again = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing sent");
        assertEq(again.router, d.router, "the record's router");
        assertTrue(again.routerFound);
        for (uint256 i; i < 4; ++i) {
            assertTrue(again.found[i], "found by its parameters");
            assertEq(again.marketIds[i], d.marketIds[i], "the chain's id");
            assertEq(again.configs[i], d.configs[i]);
        }
        IOloBook book = IOloBook(d.book);
        assertEq(book.marketCount(), 4);
        assertEq(book.pendingOwner(), address(0x0E), "proposed once");
        assertEq(vm.parseJsonUint(vm.readFile(out), ".markets[3].marketId"), 4);
        vm.removeFile(out);
    }

    /// Someone else listed first: a junk market, then the run's first market with its exact parameters (at the
    /// book's global share, 10,000). The resumed run finds that market by its listing word and K (id 2, not 1), brings
    /// its share to GLOBAL_MAKER_BPS (its pair has none of its own): the market's version 2, which it warms; it lists
    /// the other three after it (ids 3 to 5, version 1) and leaves the junk market as it is.
    function test_a_market_listed_first_by_someone_else_is_found_and_its_share_set() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        MockERC20 junk = new MockERC20("Junk", "J", 18);
        vm.startPrank(address(0x41A1));
        book.listMarketQuote(address(junk), address(usdc), 100, 6, 0, 0);
        uint32 taken = book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 0);
        vm.stopPrank();
        assertEq(taken, 2);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setGlobalShare = true;
        cfg.globalShareBps = 8_000;
        Deployed memory r = script.deploy(cfg);
        assertTrue(r.found[0]);
        assertEq(r.marketIds[0], 2, "found by its parameters");
        assertEq(r.marketIds[1], 3, "the others listed after it");
        assertEq(r.marketIds[3], 5);
        assertEq(r.configs[1] >> 224, 3, "predicted from marketCount, the found market taking no id");
        assertEq(book.marketCount(), 5);
        for (uint32 id = 2; id <= 5; ++id) {
            (uint16 share,,) = book.makerShareOf(book.configOf(id));
            assertEq(share, 8_000, "the configured share");
        }
        MarketWord c2 = book.configOf(2);
        assertEq(c2.version(), 2, "the share change: the found market's next version");
        assertEq(r.configs[0], MarketWord.unwrap(c2), "as the run leaves it");
        assertEq(book.configOf(3).version(), 1);
        (uint16 junkShare,,) = book.makerShareOf(book.configOf(1));
        assertEq(junkShare, 10_000, "a market the run does not list keeps its share");
        assertEq(book.configOf(1).version(), 1, "and its version");
        assertEq(book.orderWord(c2, 511), USED, "the new version warmed to its 512 positions");
        assertEq(book.orderWord(c2, 512), 0);
    }

    /// A new book deploys at a global maker share of 0 (the protocol takes the whole fee of every market), so the
    /// script deploys one only with GLOBAL_MAKER_BPS given, 0 included: unset, it is refused before anything is sent;
    /// given as 0, no setGlobalMakerShare is sent and the markets list at 0.
    function test_a_new_book_needs_the_global_share() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.setGlobalShare = false;
        vm.expectRevert(
            bytes("GLOBAL_MAKER_BPS is required for a new book (it deploys at 0: the protocol takes the whole fee)")
        );
        script.deploy(cfg);
        cfg.setGlobalShare = true;
        cfg.globalShareBps = 0;
        vm.recordLogs();
        Deployed memory d = script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != IOloBookBase.GlobalMakerShareSet.selector, "0 as deployed: nothing sent");
        }
        IOloBook book = IOloBook(d.book);
        assertEq(_globalBps(book), 0);
        for (uint32 id = 1; id <= 4; ++id) {
            (uint16 share, bool listed, bool current) = book.makerShareOf(book.configOf(id));
            assertTrue(listed && current);
            assertEq(share, 0, "listed at the global share, 0");
        }
    }

    /// A new book is born with its global fee floor (the constructor's third argument), so the script deploys one only
    /// with GLOBAL_FEE_FLOOR given, 0 included: unset, it is refused before anything is sent; given, the book logs it
    /// at its birth, GlobalFeeFloorSet right after FeeRecipientSet (its first two logs, 0 included), no
    /// setGlobalFeeFloor is sent, and the markets list at or above it (market 2 at 50 over a floor of 40).
    function test_a_new_book_needs_the_global_fee_floor() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.setGlobalFloor = false;
        vm.expectRevert(
            bytes("GLOBAL_FEE_FLOOR is required for a new book (the global fee floor it is born with; 0: none)")
        );
        script.deploy(cfg);
        cfg.setGlobalFloor = true;
        uint24[2] memory floors = [uint24(0), 40];
        for (uint256 k; k < 2; ++k) {
            cfg.globalFloorPpm = floors[k];
            vm.recordLogs();
            Deployed memory d = script.deploy(cfg);
            Vm.Log[] memory logs = vm.getRecordedLogs();
            assertEq(logs[0].emitter, d.book);
            assertEq(logs[0].topics[0], IOloBookBase.FeeRecipientSet.selector, "the book's first log");
            assertEq(abi.decode(logs[0].data, (address)), address(0xFEE));
            assertEq(logs[1].emitter, d.book);
            assertEq(
                logs[1].topics[0], IOloBookBase.GlobalFeeFloorSet.selector, "its second: the floor it is born with"
            );
            assertEq(abi.decode(logs[1].data, (uint24)), floors[k]);
            uint256 floorLogs;
            for (uint256 i; i < logs.length; ++i) {
                if (logs[i].topics[0] == IOloBookBase.GlobalFeeFloorSet.selector) ++floorLogs;
            }
            assertEq(floorLogs, 1, "set once, by the constructor");
            IOloBook book = IOloBook(d.book);
            assertEq(_globalFloor(book), floors[k]);
            assertEq(book.marketCount(), 4);
            assertEq(book.configOf(3).feePpm(), 50);
        }
    }

    /// A rerun leaves the global fee floor alone with GLOBAL_FEE_FLOOR unset, and sets it when it is given and differs
    /// (setGlobalFeeFloor, a step of the owner's); once the new owner accepted, a rerun whose floor is in place passes
    /// without the owner, and one whose floor differs is refused naming the owner.
    function test_a_rerun_leaves_or_sets_the_floor() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.globalFloorPpm = 40;
        cfg.newOwner = address(0x0E);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setGlobalFloor = false;
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "unset: nothing sent");
        assertEq(_globalFloor(book), 40, "the book's");
        cfg.setGlobalFloor = true;
        cfg.globalFloorPpm = 30;
        vm.recordLogs();
        script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one setGlobalFeeFloor");
        assertEq(logs[0].topics[0], IOloBookBase.GlobalFeeFloorSet.selector);
        assertEq(abi.decode(logs[0].data, (uint24)), 30);
        assertEq(_globalFloor(book), 30, "given: brought to it");
        vm.prank(address(0x0E));
        book.acceptOwnership();
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "in place: nothing to do, no owner needed");
        cfg.globalFloorPpm = 20;
        vm.expectRevert(bytes("a step needs the owner, and the deployer is not BOOK's owner"));
        script.deploy(cfg);
    }

    /// A rerun that moves the floor and lists too checks each market against the floor the run leaves, and moves the
    /// floor first: on a book born at 400, above markets 0, 2 and 3, a GLOBAL_FEE_FLOOR of 60 (above market 2's 50) is
    /// refused before any transaction, as is the book's own 400 when it is unset, and neither the floor nor any listing
    /// moves; one of 50 drops the floor before the listings and all four list under it.
    function test_a_rerun_moves_the_floor_before_it_lists() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        cfg.globalFloorPpm = 400;
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.globalFloorPpm = 60;
        vm.expectRevert(bytes("market 2: feePpm 50 below the global fee floor 60 (listMarketQuote reverts FeeTooLow)"));
        script.deploy(cfg);
        cfg.setGlobalFloor = false;
        vm.expectRevert(
            bytes("market 0: feePpm 300 below the global fee floor 400 (listMarketQuote reverts FeeTooLow)")
        );
        script.deploy(cfg);
        assertEq(_globalFloor(book), 400, "the floor not moved");
        assertEq(book.marketCount(), 0, "nothing listed");
        cfg.setGlobalFloor = true;
        cfg.globalFloorPpm = 50;
        vm.recordLogs();
        script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs[0].topics[0], IOloBookBase.GlobalFeeFloorSet.selector, "the floor first");
        assertEq(_globalFloor(book), 50);
        assertEq(book.marketCount(), 4, "every market listed, under the floor the run set");
    }

    /// A rerun that sets the global floor checks a market whose pair has its own floor against the pair's, not the
    /// global one the run leaves: on a book born at 100 whose owner set WBTC/USDC's floor to 30 and WETH/USDC's to 300,
    /// a GLOBAL_FEE_FLOOR of 200 refuses WETH/USDC at 250 under its pair's 300 before any transaction, and lists
    /// WBTC/USDC at 30 and WETH/USDC at 300 with the global floor at 200.
    function test_a_rerun_lists_under_a_pairs_own_floor() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](0);
        cfg.globalFloorPpm = 100;
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.startPrank(vm.addr(PK));
        book.setPairFeeFloor(address(wbtc), address(usdc), 30, true);
        book.setPairFeeFloor(address(weth), address(usdc), 300, true);
        vm.stopPrank();
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.globalFloorPpm = 200;
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _spec(address(wbtc), address(usdc), 30, 6, 1e6, 0);
        cfg.markets[1] = _spec(address(weth), address(usdc), 250, 6, 1e6, 0);
        vm.expectRevert(
            bytes("market 1: feePpm 250 below the pair's fee floor 300 (listMarketQuote reverts FeeTooLow)")
        );
        script.deploy(cfg);
        assertEq(_globalFloor(book), 100, "the floor not moved");
        assertEq(book.marketCount(), 0, "nothing listed");
        cfg.markets[1].feePpm = 300;
        Deployed memory r = script.deploy(cfg);
        assertEq(_globalFloor(book), 200);
        assertEq(book.marketCount(), 2);
        assertEq(MarketWord.wrap(r.configs[0]).feePpm(), 30, "at its pair's floor, under the global one");
        assertEq(MarketWord.wrap(r.configs[1]).feePpm(), 300, "at its pair's floor, above the global one");
    }

    /// A rerun moves the floor by one owner call, so by at most 10,000 ppm (FeeStepTooLarge past it): a book born at
    /// 10,051 run with GLOBAL_FEE_FLOOR 50 is refused before any transaction, naming the step, and nothing moves (the
    /// book refuses that step too); one born at 10,050 drops to 50 and lists all four markets.
    function test_a_rerun_moves_the_floor_one_step() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        cfg.globalFloorPpm = 10_051;
        Deployed memory far = script.deploy(cfg);
        cfg.globalFloorPpm = 10_050;
        Deployed memory near = script.deploy(cfg);
        cfg.markets = specs;
        cfg.globalFloorPpm = 50;
        cfg.book = far.book;
        cfg.ext = far.ext;
        vm.expectRevert(
            bytes(
                "GLOBAL_FEE_FLOOR is more than 10,000 ppm from BOOK's floor, the most one call moves it (setGlobalFeeFloor reverts FeeStepTooLarge)"
            )
        );
        script.deploy(cfg);
        assertEq(_globalFloor(IOloBook(far.book)), 10_051, "the floor not moved");
        assertEq(IOloBook(far.book).marketCount(), 0, "nothing listed");
        vm.prank(vm.addr(PK));
        vm.expectRevert(IOloBookBase.FeeStepTooLarge.selector);
        IOloBook(far.book).setGlobalFeeFloor(50);
        cfg.book = near.book;
        cfg.ext = near.ext;
        script.deploy(cfg);
        assertEq(_globalFloor(IOloBook(near.book)), 50);
        assertEq(IOloBook(near.book).marketCount(), 4);
    }

    /// DEPLOY_ENV names the environment whose record a run writes and continues (docs/DEPLOY_OLO.md, section 2): on a
    /// real chain `deployments/<env>/<chainId>.json`, staging or production, and nothing else; a real chain's run with
    /// neither DEPLOY_ENV nor DEPLOYMENTS_OUT is refused, so that no record lands outside both environments; with
    /// DEPLOY_ENV a DEPLOYMENTS_OUT lies in that environment's directory; a local chain keeps `deployments/<chainId>.json`
    /// (the devnet and the tests). Read as `recordPathOf`, the environment left as the other tests set it.
    function test_deploy_env_names_the_record() public {
        assertEq(script.recordPathOf("", "", 31337), "deployments/31337.json");
        assertEq(script.recordPathOf("staging", "", 31337), "deployments/staging/31337.json");
        assertEq(script.recordPathOf("staging", "", 42161), "deployments/staging/42161.json");
        assertEq(script.recordPathOf("production", "", 10), "deployments/production/10.json");
        assertEq(script.recordPathOf("production", "", 421614), "deployments/production/421614.json");
        // DEPLOYMENTS_OUT names the record (config takes it over this default); in the environment's directory
        assertEq(script.recordPathOf("", "deployments/x.json", 42161), "deployments/42161.json");
        assertEq(
            script.recordPathOf("production", "deployments/production/10.json", 10), "deployments/production/10.json"
        );
        vm.expectRevert(
            bytes(
                "chain 42161: set DEPLOY_ENV (staging or production), the environment whose record this is (deployments/<env>/42161.json)"
            )
        );
        script.recordPathOf("", "", 42161);
        vm.expectRevert(bytes("DEPLOY_ENV is staging or production"));
        script.recordPathOf("prod", "", 10);
        vm.expectRevert(bytes("DEPLOY_ENV is staging or production"));
        script.recordPathOf("Staging", "", 10);
        vm.expectRevert(
            bytes(
                "DEPLOYMENTS_OUT is not in deployments/production/: DEPLOY_ENV names the environment whose record it is"
            )
        );
        script.recordPathOf("production", "deployments/staging/10.json", 10);
        vm.expectRevert(
            bytes("DEPLOYMENTS_OUT is not in deployments/staging/: DEPLOY_ENV names the environment whose record it is")
        );
        script.recordPathOf("staging", "deployments/10.json", 10);
    }

    /// A record's directory is made when it is missing, however deep (OloJson.write): a checkout without
    /// `deployments/`, or a first run in an environment, writes its record. The directory is `dirOf` the path.
    function test_a_record_makes_its_missing_directories() public withArtifacts {
        string memory top = "deployments/test-json-env";
        if (vm.exists(top)) vm.removeDir(top, true);
        assertFalse(vm.exists(top));
        Config memory cfg = _cfg(string.concat(top, "/nested/31337.json"));
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = _spec(address(weth), address(usdc), 300, 6, 1e6, 0);
        Deployed memory d = script.deploy(cfg);
        assertTrue(vm.exists(cfg.out), "the record written");
        assertEq(vm.parseJsonAddress(vm.readFile(cfg.out), ".book"), d.book);
        vm.removeDir(top, true);
        assertFalse(vm.exists(top));
    }

    function test_dir_of() public pure {
        assertEq(OloJson.dirOf("deployments/production/10.json"), "deployments/production");
        assertEq(OloJson.dirOf("deployments/x.json"), "deployments");
        assertEq(OloJson.dirOf("deployments/"), "deployments");
        assertEq(OloJson.dirOf("a/b"), "a");
        assertEq(OloJson.dirOf("x.json"), "");
        assertEq(OloJson.dirOf("/x.json"), "");
        assertEq(OloJson.dirOf(""), "");
    }

    /// The script runs on Ethereum, BSC, Base and Arbitrum (each with its testnet) and a local chain. On any other it
    /// is refused before anything is sent, a run with BOOK too, until NATIVE_TOKEN_CHECKED names that chain (the book is never deployed where the native currency is also an ERC-20 token: collectFees(address(0))
    /// would pay its deposits out); a NATIVE_TOKEN_CHECKED naming another chain does not pass.
    function test_runs_only_where_the_native_token_is_checked() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](0);
        uint256[9] memory known = [uint256(1), 11155111, 56, 97, 8453, 84532, 42161, 421614, 31337];
        for (uint256 i; i < 9; ++i) {
            vm.chainId(known[i]);
            script.deploy(cfg);
        }
        uint256[3] memory other = [uint256(42220), 1088, 10]; // Celo, Metis, OP Mainnet
        Deployed memory d;
        for (uint256 i; i < 3; ++i) {
            vm.chainId(other[i]);
            string memory why = string.concat(
                "chain ",
                vm.toString(other[i]),
                ": its native currency may also be an ERC-20 token (collectFees(address(0)) would pay its deposits out): check it (docs/DEPLOY_OLO.md), then set NATIVE_TOKEN_CHECKED=",
                vm.toString(other[i])
            );
            cfg.book = address(0);
            cfg.ext = address(0);
            cfg.nativeTokenChecked = 0;
            vm.expectRevert(bytes(why));
            script.deploy(cfg);
            cfg.nativeTokenChecked = 56;
            vm.expectRevert(bytes(why));
            script.deploy(cfg);
            cfg.nativeTokenChecked = other[i];
            d = script.deploy(cfg);
            cfg.book = d.book;
            cfg.ext = d.ext;
            cfg.nativeTokenChecked = 0;
            vm.expectRevert(bytes(why));
            script.deploy(cfg);
            cfg.nativeTokenChecked = other[i];
            script.deploy(cfg);
        }
        vm.chainId(31337);
    }

    /// A found market is brought to the share a listing of its pair gets: its pair's own when the owner set one (0
    /// included), else GLOBAL_MAKER_BPS; each change makes the market's next version, which the run warms. A market
    /// whose fee the owner changed (its version 2) is still found by its listing word and K and brought by the same
    /// rule (version 3). Without GLOBAL_MAKER_BPS a resumed run touches no share, and warms the cold version an owner's
    /// share change made.
    function test_a_found_market_takes_its_pairs_share() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.startPrank(address(0x41A1));
        book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 0); // specs[0]: id 1
        book.listMarketQuote(address(wbtc), address(usdc), 500, 6, 1e6, 0); // specs[1]: id 2
        book.listMarketQuote(address(weth), address(usdc), 50, 6, 0, 0); // specs[2]: id 3
        vm.stopPrank();
        address owner = vm.addr(PK);
        vm.startPrank(owner);
        book.setPairMakerShare(address(usdc), address(wbtc), 0, true); // the pair's own share, 0, named quote first
        book.setMarketFee(3, 60, 0); // market 3's version 2, at 60 ppm
        vm.stopPrank();
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.globalShareBps = 7_000;
        Deployed memory r = script.deploy(cfg);
        assertTrue(r.found[0] && r.found[1] && r.found[2] && !r.found[3]);
        assertEq(r.marketIds[2], 3, "found by the fee it was listed at, and its K");
        assertEq(r.marketIds[3], 4, "the next id: a fee change lists nothing");
        MarketWord c1 = book.configOf(1);
        MarketWord c2 = book.configOf(2);
        MarketWord c3 = book.configOf(3);
        MarketWord c4 = book.configOf(4);
        assertEq(c1.makerBps(), 7_000, "GLOBAL_MAKER_BPS: its pair has none");
        assertEq(c1.version(), 2);
        assertEq(c2.makerBps(), 0, "its pair's share, 0 set");
        assertEq(c2.version(), 2);
        assertEq(c3.makerBps(), 7_000, "its fee changed: its share by the same rule");
        assertEq(c3.version(), 3, "the version after the fee's");
        assertEq(c3.feePpm(), 60, "the fee as the owner left it");
        assertEq(c4.makerBps(), 7_000, "listed at the global share");
        assertEq(c4.version(), 1);
        for (uint32 id = 1; id <= 4; ++id) {
            (, bool listed, bool current) = book.makerShareOf(book.configOf(id));
            assertTrue(listed && current);
            assertEq(r.configs[id - 1], MarketWord.unwrap(book.configOf(id)), "as the run leaves it");
        }
        assertEq(book.orderWord(c1, 511), USED, "a found market's new version warmed");
        assertEq(book.orderWord(c3, 31), USED, "to its positionsToWarm");
        assertEq(book.orderWord(c3, 32), 0);
        // without GLOBAL_MAKER_BPS: no share touched; the owner's share change made market 1's version 3, cold, which
        // the run warms
        vm.prank(owner);
        book.setMarketMakerShare(1, 1_234);
        cfg.setGlobalShare = false;
        vm.recordLogs();
        script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one warmPool");
        assertEq(logs[0].topics[0], IOloBookBase.PoolWarmed.selector);
        assertEq(uint256(logs[0].topics[1]), (1 << 16) | 3, "market 1's version 3: its market key");
        assertEq(book.configOf(1).makerBps(), 1_234, "its share untouched");
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "then nothing");
    }

    /// A market to list meets the floor it lists under: on a new book the global floor it is born with; on a book
    /// with fee floors its pair's when the owner set one, else the global floor. Below it the script refuses the market
    /// before anything is sent (FeeTooLow), as the book does, and a pair's own floor under the global one lets it list.
    /// A found market is not checked: floors bind listings only.
    function test_refuses_a_fee_below_the_floor() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.globalFloorPpm = 51;
        vm.expectRevert(bytes("market 2: feePpm 50 below the global fee floor 51 (listMarketQuote reverts FeeTooLow)"));
        script.deploy(cfg);
        cfg.globalFloorPpm = 50; // market 2 at it
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(vm.addr(PK));
        book.setGlobalFeeFloor(100);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setGlobalFloor = false; // GLOBAL_FEE_FLOOR unset: the book's 100
        MockERC20 usdt = new MockERC20("Tether USD", "USDT", 6);
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _cfg("").markets[2]; // listed at 50 already: found, not checked
        cfg.markets[1] = _spec(address(usdt), address(usdc), 99, 6, 1, 0);
        vm.expectRevert(bytes("market 1: feePpm 99 below the global fee floor 100 (listMarketQuote reverts FeeTooLow)"));
        script.deploy(cfg);
        vm.expectRevert(IOloBookBase.FeeTooLow.selector);
        book.listMarketQuote(address(usdt), address(usdc), 99, 6, 1, 0);
        vm.prank(vm.addr(PK));
        book.setPairFeeFloor(address(usdc), address(usdt), 120, true);
        cfg.markets[1].feePpm = 110;
        vm.expectRevert(
            bytes("market 1: feePpm 110 below the pair's fee floor 120 (listMarketQuote reverts FeeTooLow)")
        );
        script.deploy(cfg);
        vm.prank(vm.addr(PK));
        book.setPairFeeFloor(address(usdt), address(usdc), 30, true);
        cfg.markets[1].feePpm = 30;
        Deployed memory r = script.deploy(cfg);
        assertTrue(r.found[0]);
        assertEq(r.marketIds[0], 3);
        assertEq(MarketWord.wrap(r.configs[1]).feePpm(), 30, "at its pair's floor, under the global one");
    }

    /// A market with more than one fault is refused for the first the book meets, in its order: a fee under the floor
    /// (FeeTooLow) before the tokens (one without code, a full registry) and before base == quote; then the base's
    /// registration before the quote's, and both before base == quote. The book refuses each the same.
    function test_refuses_in_the_books_order() public withArtifacts {
        Config memory cfg = _cfg("");
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(vm.addr(PK));
        book.setGlobalFeeFloor(100);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setGlobalFloor = false; // GLOBAL_FEE_FLOOR unset: the book's 100
        cfg.markets = new MarketSpec[](1);
        string memory low = "market 0: feePpm 99 below the global fee floor 100 (listMarketQuote reverts FeeTooLow)";
        address code = address(0xC0DE);
        address[2][3] memory faulty = [[address(usdc), address(usdc)], [code, address(usdc)], [address(usdc), code]];
        for (uint256 k; k < 3; ++k) {
            _refusedAs(cfg, faulty[k][0], faulty[k][1], 99, low, IOloBookBase.FeeTooLow.selector);
        }
        // a full registry: the floor first, then the base's registration before the quote's, then base == quote
        vm.store(d.book, bytes32(uint256(3)), bytes32(uint256(2 ** 32 - 1))); // tokenCount (slot 3): no id left
        MockERC20 x = new MockERC20("X", "X", 18);
        _refusedAs(cfg, address(x), address(usdc), 99, low, IOloBookBase.FeeTooLow.selector);
        string memory full = "market 0: the token registry is full (listMarketQuote reverts TokenRegistryFull)";
        _refusedAs(cfg, address(x), address(usdc), 100, full, IOloBookBase.TokenRegistryFull.selector);
        _refusedAs(cfg, address(x), address(x), 100, full, IOloBookBase.TokenRegistryFull.selector);
        _refusedAs(cfg, address(x), code, 100, full, IOloBookBase.TokenRegistryFull.selector);
        string memory e = " (listMarketQuote reverts BadMarketConfig)";
        _refusedAs(cfg, code, address(x), 100, string.concat("market 0: base has no code", e), BAD_CONFIG);
        _refusedAs(cfg, address(usdc), code, 100, string.concat("market 0: quote has no code", e), BAD_CONFIG);
        _refusedAs(cfg, address(usdc), address(usdc), 100, string.concat("market 0: base is quote", e), BAD_CONFIG);
    }

    bytes4 internal constant BAD_CONFIG = IOloBookBase.BadMarketConfig.selector;

    /// The script refuses one market (base, quote, feePpm) with `why`, and the book's listMarketQuote reverts `err`.
    function _refusedAs(Config memory cfg, address base, address quote, uint256 feePpm, string memory why, bytes4 err)
        internal
    {
        cfg.markets[0] = _spec(base, quote, feePpm, 6, 1, 0);
        vm.expectRevert(bytes(why));
        script.deploy(cfg);
        vm.expectRevert(err);
        IOloBook(cfg.book).listMarketQuote(base, quote, uint24(feePpm), 6, 1, 0);
    }

    /// A run stopped after the fee was set (a dropped listing): the resumed run's listings pay the fee they meet.
    function test_a_resumed_run_pays_the_listing_fee_it_meets() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        cfg.setListingFee = true;
        cfg.listingFee = 1e15;
        Deployed memory d = script.deploy(cfg);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.deal(vm.addr(PK), 1 ether);
        Deployed memory r = script.deploy(cfg);
        assertEq(r.marketIds[3], 4);
        assertEq(d.book.balance, 4e15, "four listings' fees in the book");
        assertEq(vm.addr(PK).balance, 1 ether - 4e15);
    }

    /// A resumed run is refused before any transaction when EXT is not BOOK's extension, when one of BOOK and EXT is
    /// set alone, and when a step of the owner's is left and the deployer is not the book's owner. The router has no
    /// owner, so it leaves no step of an owner's.
    function test_resume_refuses_a_wrong_book() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-refuse.json";
        Config memory cfg = _cfg(out);
        cfg.routerArtifact = ROUTER_ART;
        Deployed memory d = script.deploy(cfg);
        cfg.book = d.book;
        cfg.prior = out;
        cfg.ext = address(0xBAD);
        vm.expectRevert(bytes("EXT is not BOOK's extension"));
        script.deploy(cfg);
        cfg.ext = address(0);
        vm.expectRevert(bytes("set BOOK and EXT together, or neither"));
        script.deploy(cfg);
        cfg.book = address(0);
        cfg.ext = d.ext;
        vm.expectRevert(bytes("set BOOK and EXT together, or neither"));
        script.deploy(cfg);
        cfg.book = d.book;
        cfg.pk = PK2;
        cfg.setListingFee = true;
        cfg.listingFee = 1;
        vm.expectRevert(bytes("a step needs the owner, and the deployer is not BOOK's owner"));
        script.deploy(cfg);
        cfg.setListingFee = false;
        cfg.newOwner = address(0x0E);
        vm.expectRevert(bytes("a step needs the owner, and the deployer is not BOOK's owner"));
        script.deploy(cfg);
        // the book handed over already: nothing of the owner's is left, the record's router included
        vm.prank(vm.addr(PK));
        IOloBook(d.book).transferOwnership(address(0x0E));
        script.deploy(cfg);
        vm.removeFile(out);
    }

    /// Once the new owner accepted the book, a rerun by the deployer passes when nothing is left, and
    /// is refused naming the owner when a step of the owner's is left (another share).
    function test_a_rerun_after_the_owner_accepted_passes_when_nothing_is_left() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-accepted.json";
        Config memory cfg = _cfg(out);
        cfg.newOwner = address(0x0E);
        cfg.routerArtifact = ROUTER_ART;
        cfg.setGlobalShare = true;
        cfg.globalShareBps = 8_000;
        Deployed memory d = script.deploy(cfg);
        vm.prank(address(0x0E));
        IOloBook(d.book).acceptOwnership();
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        vm.recordLogs();
        Deployed memory again = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing to do: passes without the owner");
        assertEq(again.router, d.router);
        assertEq(IOloBook(d.book).owner(), address(0x0E));
        cfg.globalShareBps = 7_000;
        vm.expectRevert(bytes("a step needs the owner, and the deployer is not BOOK's owner"));
        script.deploy(cfg);
        vm.removeFile(out);
    }

    /// A market someone else listed without warming is warmed by the run to its positionsToWarm (warmPool, anyone
    /// may pay), a chunk of 512 only where a position in it was never written; a second run sends no warming.
    function test_a_market_listed_without_warming_is_warmed() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec memory m = cfg.markets[0];
        m.positionsToWarm = 1_000; // chunks 0-511 and 512-999
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.startPrank(address(0x41A1));
        uint32 id = book.listMarketQuote(m.base, m.quote, uint24(m.feePpm), uint8(m.sigFigs), uint96(m.minQuote), 0);
        book.warmPool(id, 0, 512); // the first chunk warm already
        vm.stopPrank();
        MarketWord c = book.configOf(id);
        assertEq(book.orderWord(c, 512), 0);
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = m;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.pk = PK2; // anyone
        vm.recordLogs();
        script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1, "one warmPool: the cold chunk alone");
        assertEq(logs[0].topics[0], IOloBookBase.PoolWarmed.selector);
        (uint256 from, uint256 n) = abi.decode(logs[0].data, (uint256, uint256));
        assertEq(from, 512, "from 512");
        assertEq(n, 488, "to 999");
        assertEq(book.orderWord(c, 512), USED, "warmed by the run");
        assertEq(book.orderWord(c, 999), USED, "up to positionsToWarm");
        assertEq(book.orderWord(c, 1_000), 0, "and no further");
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing cold: no warming");
    }

    /// A listing warms at most 512 positions in its own transaction and the run sends nothing more by the listed
    /// market's id (the simulation's: a listing by someone else first would shift it); a rerun with BOOK and EXT finds
    /// the market by its listing word and K and warms the rest by the chain's id, and a third run sends nothing.
    function test_a_listing_warms_512_and_a_rerun_the_rest() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec memory m = cfg.markets[0];
        m.positionsToWarm = 1_000;
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = m;
        vm.recordLogs();
        Deployed memory d = script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        uint256 warmed;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] != IOloBookBase.PoolWarmed.selector) continue;
            (uint256 from, uint256 n) = abi.decode(logs[i].data, (uint256, uint256));
            assertEq(from, 0, "the listing's own warming");
            warmed += n;
        }
        assertEq(warmed, 512, "512 positions, by the listing alone");
        IOloBook book = IOloBook(d.book);
        MarketWord c = book.configOf(d.marketIds[0]);
        assertEq(book.orderWord(c, 511), USED);
        assertEq(book.orderWord(c, 512), 0, "the rest left to a rerun");
        // someone lists another market before the rerun: the rerun warms the run's market by the id the chain has
        vm.prank(address(0x41A1));
        book.listMarketQuote(address(wbtc), address(usdc), 100, 6, 0, 0);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.pk = PK2; // anyone
        vm.recordLogs();
        Deployed memory r = script.deploy(cfg);
        logs = vm.getRecordedLogs();
        assertTrue(r.found[0]);
        assertEq(logs.length, 1, "one warmPool");
        assertEq(logs[0].topics[0], IOloBookBase.PoolWarmed.selector);
        assertEq(uint256(logs[0].topics[1]), (uint256(d.marketIds[0]) << 16) | 1, "by the chain's id: its version 1");
        (uint256 f, uint256 k) = abi.decode(logs[0].data, (uint256, uint256));
        assertEq(f, 512);
        assertEq(k, 488);
        assertEq(book.orderWord(c, 999), USED, "up to positionsToWarm");
        assertEq(book.orderWord(book.configOf(2), 0), 0, "the other market untouched");
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing left");
    }

    /// Listings are permissionless, so the file lists whatever token anyone listed. A symbol() that reverts, burns its
    /// gas, returns nothing or neither a string nor a bytes32, or an ABI string whose length or offset runs past the
    /// data (abi.decode would revert and stop every later run on the book) is null; a bytes32 symbol and a string at
    /// another in-range offset are read; quotes are escaped.
    function test_odd_symbols_are_null_not_a_stop() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-symbols.json";
        Deployed memory d = script.deploy(_cfg(out));
        OddSymbol[10] memory t;
        t[0] = new OddSymbol(0, abi.encode(uint256(0x20), uint256(2 ** 64))); // a length past any memory
        t[1] = new OddSymbol(0, bytes.concat(abi.encode(uint256(0x20), uint256(100)), new bytes(32))); // past the data
        t[2] = new OddSymbol(0, abi.encode(uint256(0x1000), uint256(3))); // an offset past the data
        t[3] = new OddSymbol(0, new bytes(33)); // neither
        t[4] = new OddSymbol(0, new bytes(0));
        t[5] = new OddSymbol(1, "");
        t[6] = new OddSymbol(2, "");
        t[7] = new OddSymbol(0, abi.encode(bytes32("MKR")));
        t[8] = new OddSymbol(0, bytes.concat(abi.encode(uint256(0x40), uint256(0), uint256(3)), bytes32("ODD")));
        t[9] = new OddSymbol(0, abi.encode(string('Q"\\')));
        vm.startPrank(address(0xBAD));
        for (uint256 i; i < 10; ++i) {
            IOloBook(d.book).listMarketQuote(address(t[i]), address(usdc), 300, 6, 1e6, 0);
        }
        // a token without code is refused by the book
        vm.expectRevert(IOloBookBase.BadMarketConfig.selector);
        IOloBook(d.book).listMarketQuote(address(0xC0DE), address(usdc), 300, 6, 1e6, 0);
        // one with code but neither symbol() nor decimals(): the script itself
        IOloBook(d.book).listMarketQuote(address(script), address(usdc), 300, 6, 1e6, 0);
        vm.stopPrank();
        Config memory cfg = _cfg(out);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        cfg.markets = new MarketSpec[](0);
        script.deploy(cfg);
        string memory json = vm.readFile(out);
        for (uint256 i; i < 7; ++i) {
            assertTrue(vm.contains(json, _nullSymbol(address(t[i]))), "null");
            assertEq(vm.parseJsonUint(json, string.concat(".tokens[", vm.toString(3 + i), "].decimals")), 6);
        }
        assertEq(vm.parseJsonString(json, ".tokens[10].symbol"), "MKR");
        assertEq(vm.parseJsonString(json, ".tokens[11].symbol"), "ODD");
        assertEq(vm.parseJsonString(json, ".tokens[12].symbol"), 'Q"\\');
        assertEq(vm.parseJsonAddress(json, ".tokens[13].address"), address(script));
        assertTrue(vm.contains(json, _nullSymbol(address(script))), "no symbol(): null");
        assertTrue(vm.contains(json, '"decimals": null, "tokenId": 14'), "and no decimals");
        assertEq(vm.parseJsonString(json, ".tokens[1].symbol"), "USDC");
        vm.removeFile(out);
    }

    function _nullSymbol(address a) internal pure returns (string memory) {
        return string.concat('{ "symbol": null, "address": "', vm.toString(a), '"');
    }

    /// The gas a token's symbol() may burn is bounded.
    function test_symbol_gas_is_bounded() public {
        OddSymbol burner = new OddSymbol(2, "");
        (bool ok, uint256 used) = this.symbolGas{gas: 5_000_000}(address(burner));
        assertFalse(ok);
        assertLt(used, OloJson.META_GAS + 20_000, "bounded");
    }

    function symbolGas(address t) external view returns (bool ok, uint256 used) {
        uint256 g = gasleft();
        (ok,) = OloJson.symbolOf(t);
        used = g - gasleft();
    }

    /// The book's global maker share (`pairDefaultsOf` of any pair).
    function _globalBps(IOloBook book) internal view returns (uint256 bps) {
        (,,,, bps,) = book.pairDefaultsOf(address(0), address(1));
    }

    /// The book's global fee floor (`pairDefaultsOf` of any pair).
    function _globalFloor(IOloBook book) internal view returns (uint256 ppm) {
        (, ppm,,,,) = book.pairDefaultsOf(address(0), address(1));
    }

    /// An address member, address(0) when it is null.
    function _jsonAddr(string memory json, string memory key) internal pure returns (address) {
        return abi.decode(vm.parseJson(json, key), (address));
    }

    function test_missing_artifacts_revert_with_the_build_command() public {
        Config memory cfg = _cfg("");
        cfg.artifacts = "out-hirun/missing";
        vm.expectRevert(bytes("OloBook artifacts missing in out-hirun/missing/: run `script/build.sh` first"));
        script.deploy(cfg);
        cfg = _cfg("");
        cfg.routerArtifact = "out-hirun/missing/OloRouter.sol/OloRouter.json";
        vm.expectRevert(
            bytes("router artifact out-hirun/missing/OloRouter.sol/OloRouter.json missing: run `script/build.sh` first")
        );
        script.deploy(cfg);
        // `File.sol:Name` would deploy this run's own build (the default profile's), not the shipping bytecode
        cfg.routerArtifact = "OloRouter.sol:OloRouter";
        vm.expectRevert(
            bytes(
                "router artifact OloRouter.sol:OloRouter: a .json artifact of the shipping build (out-hirun/), not this run's own build"
            )
        );
        script.deploy(cfg);
    }

    /// An artifact whose sources changed since it was built is refused before anything is sent (OloBase's check):
    /// here a copy of the core's shipping artifacts whose extension records another hash for one of its sources (its
    /// paths relative to the core, so the one read is the core's).
    function test_refuses_a_stale_artifact() public withArtifacts {
        string memory dir = "deployments/test-stale-artifacts";
        string memory ext = string.concat(ART, "/OloBookExt.sol/OloBookExt.json");
        string memory json = vm.readFile(ext);
        bytes32 h = vm.parseJsonBytes32(json, ".metadata.sources['src/OloBookExt.sol'].keccak256");
        vm.createDir(string.concat(dir, "/OloBook.sol"), true);
        vm.createDir(string.concat(dir, "/OloBookExt.sol"), true);
        vm.copyFile(string.concat(ART, "/OloBook.sol/OloBook.json"), string.concat(dir, "/OloBook.sol/OloBook.json"));
        vm.writeFile(
            string.concat(dir, "/OloBookExt.sol/OloBookExt.json"),
            vm.replace(json, vm.toString(h), vm.toString(bytes32(uint256(h) ^ 1)))
        );
        Config memory cfg = _cfg("");
        cfg.artifacts = dir;
        vm.expectRevert(
            bytes(
                string.concat(
                    dir,
                    "/OloBookExt.sol/OloBookExt.json is stale (lib/v1-core/src/OloBookExt.sol changed): run `script/build.sh`"
                )
            )
        );
        script.deploy(cfg);
        vm.removeDir(dir, true);
    }

    /// Every parameter listMarketQuote refuses is refused by the script first, with the market and the reason, before
    /// anything is sent (before the artifacts check too); and the book's own listMarketQuote refuses each. What the
    /// call's types cannot carry (minQuote past 2^96 - 1) is refused by the script alone.
    function test_refuses_what_listMarketQuote_refuses() public withArtifacts {
        IOloBook book = IOloBook(script.deploy(_cfg("")).book);
        MarketSpec memory ok = _spec(address(wbtc), address(weth), 300, 6, 1e6, 0);
        string memory e = " (listMarketQuote reverts BadMarketConfig)";

        MarketSpec memory m = _copy(ok);
        m.sigFigs = 2;
        _refused(m, string.concat("market 1: sigFigs 2 outside 3 .. 6", e), book);
        m.sigFigs = 7;
        _refused(m, string.concat("market 1: sigFigs 7 outside 3 .. 6", e), book);
        m = _copy(ok);
        m.feePpm = 1_000_001;
        _refused(m, string.concat("market 1: feePpm 1000001 above 1000000", e), book);
        // two tokens with code
        m = _copy(ok);
        m.quote = address(0);
        _refused(m, string.concat("market 1: quote has no code", e), book);
        m = _copy(ok);
        m.base = address(0xC0DE);
        _refused(m, string.concat("market 1: base has no code", e), book);
        m = _copy(ok);
        m.quote = m.base;
        _refused(m, string.concat("market 1: base is quote", e), book);
        // not representable in listMarketQuote's uint96: refused by the script alone
        m = _copy(ok);
        m.minQuote = 1 << 96;
        _refused(m, "market 1: minQuote 79228162514264337593543950336 above 2^96 - 1", IOloBook(address(0)));
        // the same parameters twice in the input (positionsToWarm is not one of them); another minQuote is another set
        Config memory cfg = _cfg("");
        cfg.markets[2] = _copy(cfg.markets[0]);
        cfg.markets[2].positionsToWarm = 0;
        vm.expectRevert(bytes("market 2: the same parameters as market 0 (listMarketQuote reverts MarketExists)"));
        script.deploy(cfg);
        cfg.markets[2].minQuote = 1e6 + 1;
        assertEq(script.deploy(cfg).marketIds.length, 4, "the pair at another minQuote: another market");
        // checked first: before the artifacts
        cfg = _cfg("");
        cfg.artifacts = "out-hirun/missing";
        cfg.markets[0].sigFigs = 0;
        vm.expectRevert(bytes(string.concat("market 0: sigFigs 0 outside 3 .. 6", e)));
        script.deploy(cfg);
    }

    /// A listing whose new tokens would take an id past the registry's last (2^32 - 1) is refused first
    /// (TokenRegistryFull), as the book refuses it; a listing with one new token takes the last id.
    function test_refuses_a_full_registry() public withArtifacts {
        Deployed memory first = script.deploy(_cfg(""));
        address book = first.book;
        vm.store(book, bytes32(uint256(3)), bytes32(uint256(2 ** 32 - 2))); // tokenCount (slot 3): one id left
        Config memory cfg = _cfg("");
        cfg.book = book;
        cfg.ext = first.ext;
        cfg.markets = new MarketSpec[](1);
        MockERC20 x = new MockERC20("X", "X", 18);
        MockERC20 y = new MockERC20("Y", "Y", 18);
        cfg.markets[0] = _spec(address(x), address(y), 300, 6, 1e6, 0);
        vm.expectRevert(bytes("market 0: the token registry is full (listMarketQuote reverts TokenRegistryFull)"));
        script.deploy(cfg);
        vm.expectRevert(IOloBookBase.TokenRegistryFull.selector);
        IOloBook(book).listMarketQuote(address(x), address(y), 300, 6, 1e6, 0);
        cfg.markets[0] = _spec(address(x), address(usdc), 300, 6, 1e6, 0);
        Deployed memory d = script.deploy(cfg);
        assertEq(MarketWord.wrap(d.configs[0]).baseId(), 2 ** 32 - 1, "the last id");
        assertEq(IOloBook(book).tokenId(address(x)), 2 ** 32 - 1);
        assertEq(IOloBook(book).balanceOf(2 ** 32 - 1, address(this)), 0, "the last id's account reads");
        vm.expectRevert(IOloBookBase.UnknownToken.selector);
        IOloBook(book).balanceOf(2 ** 32, address(this));
    }

    /// The bounds themselves pass the script's checks and the book lists them: the fee maximum, 3 and 6 significant
    /// figures, minQuote 0 and 2^96 - 1, on a book born with no fee floor; and a book born with the highest, 500,000,
    /// which a market at the fee maximum meets.
    function test_accepts_the_bounds() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](4);
        cfg.markets[0] = _spec(address(weth), address(usdc), 500_000, 6, type(uint96).max, 0);
        cfg.markets[1] = _spec(address(weth), address(usdc), 0, 3, 0, 1);
        cfg.markets[2] = _spec(address(wbtc), address(usdc), 0, 6, 0, 0);
        cfg.markets[3] = _spec(address(wbtc), address(usdc), 0, 3, 0, 0);
        Deployed memory d = script.deploy(cfg);
        assertEq(d.marketIds.length, 4);
        for (uint32 i; i < 4; ++i) {
            assertEq(MarketWord.unwrap(IOloBook(d.book).configOf(i + 1)), d.configs[i], "the C predicted");
            assertEq(MarketWord.wrap(d.configs[i]).makerBps(), 10_000, "with the share it lists at");
            assertEq(MarketWord.wrap(d.configs[i]).version(), 1, "and version 1");
        }
        MarketWord c1 = IOloBook(d.book).configOf(1);
        assertEq(c1.minQuote(), type(uint96).max);
        assertEq(c1.feePpm(), 500_000);
        assertEq(uint256(IOloBook(d.book).configOf(2).spacing()), 1_000);
        cfg = _cfg("");
        cfg.globalFloorPpm = 500_000;
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = _spec(address(weth), address(usdc), 500_000, 6, 1, 0);
        d = script.deploy(cfg);
        assertEq(_globalFloor(IOloBook(d.book)), 500_000);
        assertEq(IOloBook(d.book).configOf(1).feePpm(), 500_000);
    }

    /// The example market set (docs/DEPLOY_OLO.md, section 4: tA/tB, tA/tC, tD/tC, tD/tB), as a MARKETS_FILE gives it:
    /// through the script's parser and its listing, on mocks of the four tokens with their decimals, on a book born with
    /// a global fee floor of 20 bps (2,000 ppm), which the fees, 25 and 30 bps, meet (26 bps refuses tA/tB's 25). At
    /// each market's example price (tA at 100,000, tD at 0.0001) a bid worth exactly minQuote rests and escrows exactly
    /// that; a wei less, stored a unit less (9 or 10 significant figures), is worth less and refused (SizeOutOfRange).
    function test_the_example_market_set() public withArtifacts {
        MarketSpec[] memory ms = script.marketsFromJson(_exampleSet());
        assertEq(ms.length, 4);
        uint8[4] memory figures = [5, 6, 4, 6];
        uint256[4] memory minQuote = [uint256(5e6), 5e18, 5e18, 5e6];
        uint8[4] memory baseDec = [8, 8, 18, 18];
        uint8[4] memory quoteDec = [6, 18, 18, 6];
        // P = price x 10^(quoteDecimals - baseDecimals): 100,000e-2, 100,000e10, 100,000e-9, 100,000e-21
        int8[4] memory exp10 = [int8(-2), 10, -9, -21];
        uint256[4] memory tick = [uint256(36_900_000), 47_700_000, 30_600_000, 19_800_000];
        // the base worth minQuote there: 5,000 base wei of tA twice, then 50,000 tD twice
        uint256[4] memory amount = [uint256(5_000), 5_000, 5e22, 5e22];
        for (uint256 i; i < 4; ++i) {
            if (ms[i].base.code.length == 0) {
                deployCodeTo("MockERC20.sol:MockERC20", abi.encode("Base", "B", baseDec[i]), ms[i].base);
            }
            if (ms[i].quote.code.length == 0) {
                deployCodeTo("MockERC20.sol:MockERC20", abi.encode("Quote", "Q", quoteDec[i]), ms[i].quote);
            }
            assertEq(ms[i].sigFigs, figures[i]);
            assertEq(ms[i].minQuote, minQuote[i]);
            assertEq(ms[i].positionsToWarm, 128);
            assertEq(PriceGrid.tickAt(100_000, exp10[i]), tick[i], "the example's tick");
        }
        Config memory cfg = _cfg("");
        cfg.markets = ms;
        cfg.globalFloorPpm = 2_600;
        vm.expectRevert(
            bytes("market 0: feePpm 2500 below the global fee floor 2600 (listMarketQuote reverts FeeTooLow)")
        );
        script.deploy(cfg);
        cfg.globalFloorPpm = 2_000;
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        assertEq(_globalFloor(book), 2_000);
        assertEq(book.tokenId(ms[0].base), 1, "tA 1");
        assertEq(book.tokenId(ms[0].quote), 2, "tB 2");
        assertEq(book.tokenId(ms[1].quote), 3, "tC 3");
        assertEq(book.tokenId(ms[2].base), 4, "tD 4");
        uint24[4] memory fees = [uint24(2_500), 2_500, 3_000, 3_000];
        for (uint256 i; i < 4; ++i) {
            MarketWord cw = book.configOf(d.marketIds[i]);
            assertEq(MarketWord.unwrap(cw), d.configs[i]);
            assertEq(cw.feePpm(), fees[i], "25 and 30 bps");
            assertEq(uint256(cw.spacing()), PriceGrid.spacingOf(figures[i]));
            assertEq(cw.minQuote(), minQuote[i]);
            assertEq(book.orderWord(cw, 127), USED, "128 positions warmed");
            MockERC20 q = MockERC20(ms[i].quote);
            address a = address(uint160(0xD0 + i));
            q.mint(a, minQuote[i]);
            vm.startPrank(a);
            q.approve(address(book), minQuote[i]);
            book.deposit(address(q), minQuote[i]);
            vm.expectRevert(IOloBookBase.SizeOutOfRange.selector);
            book.place(OloOps.key(cw), OloOps.placeW(true, tick[i], amount[i] - 1, 300, 0));
            (, uint256 stored) = book.place(OloOps.key(cw), OloOps.placeW(true, tick[i], amount[i], 300, 0));
            vm.stopPrank();
            assertEq(stored, amount[i], "stored whole");
            assertEq(book.balanceOf(book.tokenId(address(q)), a), 0, "minQuote's worth escrowed exactly");
        }
    }

    /// A MARKETS_FILE of four markets (test_the_example_market_set): tA 0x…71001 (8 decimals), tB 0x…71002 (6), tC
    /// 0x…71003 (18) and tD 0x…71004 (18), each a mock the test deploys there.
    function _exampleSet() internal pure returns (string memory) {
        return string.concat(
            '{ "markets": [',
            '{ "base": "0x0000000000000000000000000000000000071001",',
            ' "quote": "0x0000000000000000000000000000000000071002",',
            ' "feePpm": 2500, "sigFigs": 5, "minQuote": "5000000", "positionsToWarm": 128 },',
            '{ "base": "0x0000000000000000000000000000000000071001",',
            ' "quote": "0x0000000000000000000000000000000000071003",',
            ' "feePpm": 2500, "sigFigs": 6, "minQuote": "5000000000000000000", "positionsToWarm": 128 },',
            '{ "base": "0x0000000000000000000000000000000000071004",',
            ' "quote": "0x0000000000000000000000000000000000071003",',
            ' "feePpm": 3000, "sigFigs": 4, "minQuote": "5000000000000000000", "positionsToWarm": 128 },',
            '{ "base": "0x0000000000000000000000000000000000071004",',
            ' "quote": "0x0000000000000000000000000000000000071002",',
            ' "feePpm": 3000, "sigFigs": 6, "minQuote": "5000000", "positionsToWarm": 128 }',
            "] }"
        );
    }

    function _copy(MarketSpec memory m) internal pure returns (MarketSpec memory) {
        return MarketSpec(m.base, m.quote, m.feePpm, m.sigFigs, m.minQuote, m.positionsToWarm);
    }

    /// `m` as the second market of a deploy is refused with `message`; the book (when given) refuses it too.
    function _refused(MarketSpec memory m, string memory message, IOloBook book) internal {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _cfg("").markets[0];
        cfg.markets[1] = m;
        vm.expectRevert(bytes(message));
        script.deploy(cfg);
        if (address(book) == address(0)) return;
        vm.expectRevert(IOloBookBase.BadMarketConfig.selector);
        book.listMarketQuote(m.base, m.quote, uint24(m.feePpm), uint8(m.sigFigs), uint96(m.minQuote), 0);
    }

    /// A dry run writes beside the record it continues, never over it: its listings were only simulated.
    function test_dry_run_never_writes_the_record() public view {
        assertEq(script.dryRunPath("deployments/42161.json"), "deployments/42161.dry-run.json");
        assertEq(script.dryRunPath("deployments/my-record.json"), "deployments/my-record.dry-run.json");
        assertEq(script.dryRunPath("records/42161"), "records/42161.dry-run.json");
    }

    /// A live run writes a candidate beside the record, never over it: `promote` moves it once the chain shows it.
    function test_live_run_writes_a_candidate() public view {
        assertEq(script.pendingPath("deployments/42161.json"), "deployments/42161.pending.json");
        assertEq(script.pendingPath("deployments/my-record.json"), "deployments/my-record.pending.json");
        assertEq(script.pendingPath("records/42161"), "records/42161.pending.json");
    }

    function test_market_inputs() public view {
        string memory json = string.concat(
            '{ "markets": [ { "base": "',
            vm.toString(address(weth)),
            '", "quote": "',
            vm.toString(address(usdc)),
            '", "feePpm": 300, "minQuote": 1000000 }, { "base": "',
            vm.toString(address(weth)),
            '", "quote": "',
            vm.toString(address(usdc)),
            '", "feePpm": 50, "sigFigs": 5, "minQuote": "79228162514264337593543950335", "positionsToWarm": 64 }, ',
            '{ "base": "',
            vm.toString(address(wbtc)),
            '", "quote": "',
            vm.toString(address(usdc)),
            '", "feePpm": 200, "sigFigs": 4, "minQuote": "0" } ] }'
        );
        MarketSpec[] memory ms = script.marketsFromJson(json);
        assertEq(ms.length, 3);
        assertEq(ms[0].base, address(weth));
        assertEq(ms[0].feePpm, 300);
        assertEq(ms[0].minQuote, 1e6, "a number");
        assertEq(ms[0].sigFigs, 6, "default sigFigs");
        assertEq(ms[0].positionsToWarm, 0, "default warming");
        assertEq(ms[1].sigFigs, 5);
        assertEq(ms[1].minQuote, type(uint96).max, "a decimal string, past a double's precision");
        assertEq(ms[1].positionsToWarm, 64);
        assertEq(ms[2].sigFigs, 4);
        assertEq(ms[2].minQuote, 0);
        string memory list = string.concat(
            vm.toString(address(weth)),
            ",",
            vm.toString(address(usdc)),
            ",300,6,1000000,32; ",
            vm.toString(address(wbtc)),
            ",",
            vm.toString(address(usdc)),
            ",50,3,0"
        );
        ms = script.marketsFromList(list);
        assertEq(ms.length, 2);
        assertEq(ms[0].feePpm, 300);
        assertEq(ms[0].sigFigs, 6);
        assertEq(ms[0].minQuote, 1e6);
        assertEq(ms[0].positionsToWarm, 32);
        assertEq(ms[1].base, address(wbtc));
        assertEq(ms[1].sigFigs, 3);
        assertEq(ms[1].minQuote, 0);
        assertEq(ms[1].positionsToWarm, 0, "five fields: no warming");
    }

    /// The MARKETS list takes five or six fields a market.
    function test_market_list_fields() public {
        vm.expectRevert(bytes("MARKETS: base,quote,feePpm,sigFigs,minQuote[,warm]"));
        script.marketsFromList(string.concat(vm.toString(address(weth)), ",", vm.toString(address(usdc)), ",300,6"));
    }

    // --------------------------------------------------------------- look-alikes

    /// A market of the same pair, spacing and minQuote listed first at another fee is not the run's: its key K has the
    /// same parameters, but the listing word of the run's parameters (the fee among them) does not name it. The run
    /// stops before any transaction, since listing would make a second market of them; with ALLOW_LOOKALIKE it lists
    /// its own and sends the other nothing.
    function test_a_look_alike_at_another_fee_stops_the_run() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(address(0x41A1));
        uint32 other = book.listMarketQuote(address(weth), address(usdc), 1_000, 6, 1e6, 0);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.expectRevert(
            bytes(
                "market 0: no market has these listing parameters, but market 1 has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)"
            )
        );
        script.deploy(cfg);
        assertEq(book.marketCount(), 1, "nothing listed");
        cfg.allowLookAlike = true;
        Deployed memory r = script.deploy(cfg);
        assertEq(book.marketCount(), 5, "the run lists all four, its WETH/USDC at 300 ppm among them");
        assertEq(r.marketIds[0], 2);
        assertEq(book.configOf(2).feePpm(), 300);
        assertEq(book.configOf(other).version(), 1, "the look-alike: nothing sent to it");
        assertEq(book.configOf(other).makerBps(), 10_000);
    }

    /// A market of the run's pair at another spacing or another minQuote is no look-alike: the run lists its own four
    /// without ALLOW_LOOKALIKE and sends the other two nothing.
    function test_another_spacing_or_min_quote_is_no_look_alike() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.startPrank(address(0x41A1));
        uint32 otherSpacing = book.listMarketQuote(address(weth), address(usdc), 1_000, 5, 1e6, 0);
        uint32 otherMin = book.listMarketQuote(address(weth), address(usdc), 1_000, 6, 2e6, 0);
        vm.stopPrank();
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(book.marketCount(), 6, "the run lists all four");
        assertEq(book.configOf(otherSpacing).version(), 1, "nothing sent to the other spacing's market");
        assertEq(book.configOf(otherMin).version(), 1, "nor to the other minQuote's");
        assertEq(book.configOf(3).feePpm(), 300, "the run's own WETH/USDC");
    }

    /// After the owner changed a market's fee, a configuration that followed the fee names listing parameters no
    /// listing has, while the market (the run's own, at its new fee) has their pair, spacing and minQuote: the run
    /// stops, where it would otherwise list a second WETH/USDC at 310 ppm (which ALLOW_LOOKALIKE shows it doing).
    function test_a_configuration_that_followed_a_fee_change_stops_the_run() public withArtifacts {
        Config memory cfg = _cfg("");
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(vm.addr(PK));
        book.setMarketFee(1, 310, 0);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.markets[0].feePpm = 310;
        vm.expectRevert(
            bytes(
                "market 0: no market has these listing parameters, but market 1 has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)"
            )
        );
        script.deploy(cfg);
        assertEq(book.marketCount(), 4, "nothing listed");
        cfg.allowLookAlike = true;
        script.deploy(cfg);
        assertEq(book.marketCount(), 5, "with the override: a second WETH/USDC");
        assertEq(book.configOf(5).feePpm(), 310);
        assertEq(book.configOf(1).feePpm(), 310, "beside the changed one");
    }

    /// A market whose fee the owner changed after the run listed it is still the run's, found by its listing
    /// parameters (the fee it was listed at among them) and its key, which the change keeps: a rerun lists nothing
    /// and, the change having warmed the new version, sends nothing. The JSON gives its current fee and version and the
    /// fee it was listed at, which a file written without the configuration cannot tell (null).
    function test_a_market_whose_fee_changed_is_still_found() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-fee-changed.json";
        Config memory cfg = _cfg(out);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(vm.addr(PK));
        book.setMarketFee(1, 310, 512);
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        vm.recordLogs();
        Deployed memory r = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing listed, nothing sent");
        assertTrue(r.found[0]);
        assertEq(r.configs[0], MarketWord.unwrap(book.configOf(1)), "its version 2");
        assertEq(book.marketCount(), 4);
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonUint(json, ".markets[0].feePpm"), 310);
        assertEq(vm.parseJsonUint(json, ".markets[0].version"), 2);
        assertEq(vm.parseJsonUint(json, ".markets[0].listedFeePpm"), 300, "the configuration's fee, its listing word");
        assertEq(
            uint256(vm.parseJsonBytes32(json, ".markets[0].key")),
            d.configs[0] & C_KEY_MASK,
            "K: the same as the listing's"
        );
        cfg.markets = new MarketSpec[](0);
        script.deploy(cfg);
        json = vm.readFile(out);
        assertEq(vm.parseJsonUint(json, ".markets[1].listedFeePpm"), 500, "listed at its current fee");
        assertTrue(vm.contains(json, '"feePpm": 310, "listedFeePpm": null'), "not configured: null");
        vm.removeFile(out);
    }

    /// A run that lists one pair at two fees and stopped after the first listing resumes: the second's look-alike is
    /// the first, which the run's own configuration finds by its listing word, so it is no stop.
    function test_a_stopped_run_listing_a_pair_at_two_fees_resumes() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(vm.addr(PK));
        book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 0); // the run's first listing, then a stop
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.markets = new MarketSpec[](2);
        cfg.markets[0] = _spec(address(weth), address(usdc), 300, 6, 1e6, 0);
        cfg.markets[1] = _spec(address(weth), address(usdc), 1_000, 6, 1e6, 0);
        Deployed memory r = script.deploy(cfg);
        assertTrue(r.found[0] && !r.found[1]);
        assertEq(r.marketIds[1], 2, "the pair's second fee listed");
        assertEq(book.configOf(2).feePpm(), 1_000);
    }

    /// The id a listing word gives is checked against the market's key: a word naming a market of another key (written
    /// here straight into storage, which the book never does: WETH/USDC's listing word at 300 ppm and minQuote 1e6
    /// naming a market of the pair at minQuote 2e6) stops the run before any transaction rather than treating that
    /// market as the run's.
    function test_a_listing_word_naming_another_key_stops_the_run() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(address(0x41A1));
        uint32 other = book.listMarketQuote(address(weth), address(usdc), 300, 6, 2e6, 0);
        MarketWord params = Market({
            baseId: uint32(book.tokenId(address(weth))),
            quoteId: uint32(book.tokenId(address(usdc))),
            feePpm: 300,
            spacing: PriceGrid.spacingOf(6),
            minQuote: 1e6
        }).encode();
        vm.store(d.book, bytes32(OloSlots.listingSlot(params)), bytes32(uint256(other)));
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.expectRevert(bytes("market 0: its listing word names market 1, of another key"));
        script.deploy(cfg);
    }

    /// A market someone else listed and warmed at another share: the run's share change makes its next version, cold
    /// in every position, and the run warms that one after it (MarketConfigSet, then PoolWarmed of version 2), the
    /// warming decided on the new version, not on the one before, which was warm.
    function test_the_run_s_share_change_warms_the_new_version() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        vm.prank(address(0x41A1));
        book.listMarketQuote(address(weth), address(usdc), 300, 6, 1e6, 8); // at the global share, 10,000
        MarketWord listed = book.configOf(1);
        assertEq(book.orderWord(listed, 7), USED, "warmed by its lister");
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.globalShareBps = 8_000;
        cfg.markets = new MarketSpec[](1);
        cfg.markets[0] = _spec(address(weth), address(usdc), 300, 6, 1e6, 8);
        vm.recordLogs();
        script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 3, "setGlobalMakerShare, setMarketMakerShare, warmPool");
        assertEq(logs[1].topics[0], IOloBookBase.MarketConfigSet.selector);
        assertEq(logs[2].topics[0], IOloBookBase.PoolWarmed.selector);
        assertEq(uint256(logs[2].topics[1]), (1 << 16) | 2, "version 2's market key");
        MarketWord next = book.configOf(1);
        assertEq(next.version(), 2);
        assertEq(next.makerBps(), 8_000);
        assertEq(book.orderWord(next, 0), USED, "the new version warmed");
        assertEq(book.orderWord(next, 7), USED, "up to positionsToWarm");
        assertEq(book.orderWord(next, 8), 0, "and no further");
        assertEq(book.orderWord(listed, 7), USED, "version 1's positions as they were");
    }

    // --------------------------------------------------------------- the sentinel

    /// SENTINEL_ADMIN on a new book: the run does every owner step as the deployer (the global share, the listings, the
    /// listing fee), then hands the book to a new sentinel, last (the book proposes it, it accepts): the book's owner is a sentinel of
    /// this book, the core's build, with the admin, guardian and delay configured, nothing is pending and the deployer
    /// is out. The JSON names it. A rerun on the record finds the sentinel and the router and sends nothing.
    function test_a_new_book_is_handed_to_a_sentinel() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-sentinel.json";
        Config memory cfg = _withSentinel(_cfg(out));
        cfg.routerArtifact = ROUTER_ART;
        cfg.setListingFee = true;
        cfg.listingFee = 1e15;
        vm.recordLogs();
        Deployed memory d = script.deploy(cfg);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        IOloBook book = IOloBook(d.book);
        address s = book.owner();
        assertEq(d.sentinel, s);
        assertEq(IOloSentinel(s).book(), d.book);
        assertEq(IOloSentinel(s).admin(), SAFE);
        assertEq(IOloSentinel(s).guardian(), GUARD);
        assertEq(IOloSentinel(s).delay(), 2 days);
        assertEq(s.code.length, vm.getDeployedCode(Artifacts.SENTINEL_ART).length, "the core's sentinel build");
        assertEq(book.pendingOwner(), address(0), "nothing pending");
        assertEq(book.marketCount(), 4);
        assertEq(_globalBps(book), 10_000);
        assertEq(book.listingFeeCurrent(), 1e15);
        // the handover, the book's last two logs: it proposes the sentinel, which accepts
        uint256 n = logs.length;
        assertEq(logs[n - 2].emitter, d.book);
        assertEq(logs[n - 2].topics[0], IOwned2Step.OwnerProposed.selector);
        assertEq(logs[n - 2].topics[1], bytes32(uint256(uint160(s))));
        assertEq(logs[n - 1].emitter, d.book);
        assertEq(logs[n - 1].topics[0], IOwned2Step.OwnerSet.selector);
        assertEq(logs[n - 1].topics[1], bytes32(uint256(uint160(s))));
        // the router: no owner, so nothing of it to hand over
        (bool hasOwner,) = d.router.call(abi.encodeWithSignature("owner()"));
        assertFalse(hasOwner);
        vm.prank(vm.addr(PK));
        vm.expectRevert(IOwned2Step.NotOwner.selector);
        book.setGlobalMakerShare(1);
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".sentinel"), s);
        assertEq(_jsonAddr(json, ".accounts.pendingOwner"), address(0));
        // a rerun on the record: the sentinel and the router found, nothing sent
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.prior = out;
        vm.recordLogs();
        Deployed memory again = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing sent");
        assertTrue(again.routerFound);
        assertEq(again.sentinel, s);
        vm.removeFile(out);
    }

    /// A rerun on a book its sentinel owns, configured as it is, sends nothing (no second sentinel). An owner step left
    /// stops it before any transaction, naming the owner calls the sentinel's admin would schedule: the shares (the
    /// global one and each found market's, by the rule), the global fee floor, the listing fee, NEW_OWNER's proposal
    /// (a run without SENTINEL_ADMIN on that book). With nothing left a run without SENTINEL_ADMIN passes.
    function test_a_rerun_after_the_handover() public withArtifacts {
        Config memory cfg = _withSentinel(_cfg(""));
        Deployed memory d = script.deploy(cfg);
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.recordLogs();
        Deployed memory again = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing sent");
        assertEq(again.sentinel, d.sentinel);
        cfg.globalShareBps = 7_000;
        vm.expectRevert(
            bytes(
                "a step needs the owner, and BOOK's owner is its sentinel: the step is an op of the sentinel's now (setGlobalMakerShare(7000), setMarketMakerShare(1, 7000), setMarketMakerShare(2, 7000), setMarketMakerShare(3, 7000), setMarketMakerShare(4, 7000))"
            )
        );
        script.deploy(cfg);
        cfg.globalShareBps = 10_000;
        cfg.globalFloorPpm = 100; // the book's floor is 0
        vm.recordLogs();
        vm.expectRevert(
            bytes(
                "a step needs the owner, and BOOK's owner is its sentinel: the step is an op of the sentinel's now (setGlobalFeeFloor(100))"
            )
        );
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing sent");
        cfg = _cfg("");
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setListingFee = true;
        cfg.listingFee = 1;
        cfg.newOwner = address(0x0E);
        vm.expectRevert(
            bytes(
                string.concat(
                    "a step needs the owner, and BOOK's owner is its sentinel: the step is an op of the sentinel's now (setCurrentListingFee(1), transferOwnership(",
                    vm.toString(address(0x0E)),
                    "))"
                )
            )
        );
        script.deploy(cfg);
        cfg.setListingFee = false;
        cfg.newOwner = address(0);
        vm.recordLogs();
        Deployed memory plain = script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "nothing left: passes");
        assertEq(plain.sentinel, d.sentinel, "the sentinel reported");
    }

    /// A rerun on a book its sentinel owns stops before any transaction when the sentinel is not the one configured:
    /// its admin, its guardian or its delay, each named with the op that changes it now.
    function test_a_rerun_checks_the_sentinel_it_finds() public withArtifacts {
        Config memory cfg = _withSentinel(_cfg(""));
        Deployed memory d = script.deploy(cfg);
        cfg.book = d.book;
        cfg.ext = d.ext;
        Config memory other = _withSentinel(_cfg(""));
        other.book = d.book;
        other.ext = d.ext;
        other.sentinelAdmin = address(0x07E4);
        vm.expectRevert(
            bytes(
                "BOOK's sentinel has another admin than SENTINEL_ADMIN: a change is the sentinel's op (transferAdmin)"
            )
        );
        script.deploy(other);
        other.sentinelAdmin = SAFE;
        other.sentinelGuardian = address(0);
        vm.expectRevert(
            bytes(
                "BOOK's sentinel has another guardian than SENTINEL_GUARDIAN: a change is the sentinel's op (setGuardian)"
            )
        );
        script.deploy(other);
        other.sentinelGuardian = GUARD;
        other.sentinelDelay = 1 days;
        vm.expectRevert(
            bytes("BOOK's sentinel has another delay than SENTINEL_DELAY: a change is the sentinel's op (setDelay)")
        );
        script.deploy(other);
        vm.recordLogs();
        script.deploy(cfg);
        assertEq(vm.getRecordedLogs().length, 0, "as configured: nothing sent");
        assertEq(IOloBook(d.book).owner(), d.sentinel);
    }

    /// A run that stopped after proposing its sentinel: the rerun accepts that sentinel only as configured (its admin,
    /// guardian and delay), deploys none, and stops before any transaction otherwise.
    function test_a_proposed_sentinel_is_accepted_as_configured() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        IOloBook book = IOloBook(d.book);
        address s = vm.deployCode(Artifacts.SENTINEL_ART, abi.encode(d.book, SAFE, address(0x6A2E), 1 days));
        vm.prank(vm.addr(PK));
        book.transferOwnership(s);
        cfg = _withSentinel(cfg);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.expectRevert(bytes("BOOK's proposed owner is a sentinel with another guardian than SENTINEL_GUARDIAN"));
        script.deploy(cfg);
        cfg.sentinelGuardian = address(0x6A2E);
        vm.expectRevert(bytes("BOOK's proposed owner is a sentinel with another delay than SENTINEL_DELAY"));
        script.deploy(cfg);
        cfg.sentinelDelay = 1 days;
        cfg.sentinelAdmin = address(0x07E4);
        vm.expectRevert(bytes("BOOK's proposed owner is a sentinel with another admin than SENTINEL_ADMIN"));
        script.deploy(cfg);
        assertEq(book.owner(), vm.addr(PK), "not accepted");
        assertEq(book.marketCount(), 0, "nothing listed");
        cfg.sentinelAdmin = SAFE;
        Deployed memory r = script.deploy(cfg);
        assertEq(book.owner(), s, "accepted: no second sentinel");
        assertEq(r.sentinel, s);
        assertEq(book.marketCount(), 4, "listed before the handover");
    }

    /// A sentinel of another book is no sentinel of this one: proposed by the book, it is not accepted, and the run
    /// deploys its own.
    function test_a_proposed_sentinel_of_another_book_is_not_this_one() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        address other = vm.deployCode(Artifacts.SENTINEL_ART, abi.encode(address(0xB00C), SAFE, GUARD, 2 days));
        vm.prank(vm.addr(PK));
        IOloBook(d.book).transferOwnership(other);
        cfg = _withSentinel(cfg);
        cfg.book = d.book;
        cfg.ext = d.ext;
        Deployed memory r = script.deploy(cfg);
        address s = IOloBook(d.book).owner();
        assertTrue(s != other && s != vm.addr(PK));
        assertEq(r.sentinel, s);
        assertEq(IOloSentinel(s).book(), d.book);
    }

    /// The handover is an owner step: on a book the deployer does not own (and no sentinel owns), a run with
    /// SENTINEL_ADMIN stops before any transaction, not at the proposal after listing, warming and deploying a
    /// sentinel.
    function test_a_handover_needs_the_owner_before_any_transaction() public withArtifacts {
        Config memory cfg = _cfg("");
        MarketSpec[] memory specs = cfg.markets;
        cfg.markets = new MarketSpec[](0);
        Deployed memory d = script.deploy(cfg);
        address next = address(0x0E0E);
        vm.prank(vm.addr(PK));
        IOloBook(d.book).transferOwnership(next);
        vm.prank(next);
        IOloBook(d.book).acceptOwnership();
        cfg = _withSentinel(cfg);
        cfg.markets = specs;
        cfg.book = d.book;
        cfg.ext = d.ext;
        cfg.setGlobalShare = false; // the handover is the only owner step left
        cfg.setGlobalFloor = false;
        vm.expectRevert(bytes("a step needs the owner, and the deployer is not BOOK's owner"));
        script.deploy(cfg);
        assertEq(IOloBook(d.book).marketCount(), 0, "nothing listed");
    }

    /// The sentinel's configuration is checked before anything is sent: SENTINEL_GUARDIAN or SENTINEL_DELAY without
    /// SENTINEL_ADMIN (no sentinel, silently), NEW_OWNER with it, SENTINEL_ADMIN without either of the two given (no
    /// protection set by omission), a delay outside 1 to 30 days (0 included: no default), the guardian equal to the
    /// admin (on a local chain too).
    function test_the_sentinel_configuration_is_checked() public withArtifacts {
        Config memory cfg = _cfg("");
        cfg.sentinelGuardianGiven = true; // the zero address, given
        vm.expectRevert(bytes("SENTINEL_GUARDIAN is set, SENTINEL_ADMIN is not"));
        script.deploy(cfg);
        cfg.sentinelGuardianGiven = false;
        cfg.sentinelDelayGiven = true;
        cfg.sentinelDelay = 2 days;
        vm.expectRevert(bytes("SENTINEL_DELAY is set, SENTINEL_ADMIN is not"));
        script.deploy(cfg);
        cfg = _withSentinel(_cfg(""));
        cfg.newOwner = address(0xA11CE);
        vm.expectRevert(bytes("set SENTINEL_ADMIN or NEW_OWNER, not both"));
        script.deploy(cfg);
        cfg.newOwner = address(0);
        cfg.sentinelGuardianGiven = false;
        vm.expectRevert(bytes("SENTINEL_GUARDIAN is required with SENTINEL_ADMIN (the zero address: no guardian)"));
        script.deploy(cfg);
        cfg.sentinelGuardianGiven = true;
        cfg.sentinelDelayGiven = false;
        vm.expectRevert(bytes("SENTINEL_DELAY is required with SENTINEL_ADMIN (seconds, 1 to 30 days)"));
        script.deploy(cfg);
        cfg.sentinelDelayGiven = true;
        uint256[3] memory bad = [uint256(0), 1 days - 1, 30 days + 1];
        for (uint256 i; i < 3; ++i) {
            cfg.sentinelDelay = bad[i];
            vm.expectRevert(bytes("SENTINEL_DELAY is 1 to 30 days"));
            script.deploy(cfg);
        }
        cfg.sentinelDelay = 30 days;
        cfg.sentinelGuardian = SAFE;
        vm.expectRevert(
            bytes(
                "SENTINEL_GUARDIAN is SENTINEL_ADMIN: the guardian cancels the admin's ops, so it is another multisig"
            )
        );
        script.deploy(cfg);
        cfg.sentinelGuardian = address(0); // none
        Deployed memory d = script.deploy(cfg);
        assertEq(IOloSentinel(d.sentinel).guardian(), address(0));
        assertEq(IOloSentinel(d.sentinel).delay(), 30 days);
    }

    /// On any chain but a local one (31337) SENTINEL_ADMIN, and a guardian other than none, must have code there,
    /// checked before anything is sent (a mistyped address or a multisig of another chain has none, and a wrong admin
    /// could not be undone), unless SENTINEL_EOA names the chain (the next test). Here on BSC (56).
    function test_sentinel_addresses_need_code_off_the_local_chain() public withArtifacts {
        Config memory cfg = _withSentinel(_cfg(""));
        cfg.markets = new MarketSpec[](0);
        vm.chainId(56);
        vm.expectRevert(
            bytes(
                "SENTINEL_ADMIN has no code on chain 56: the admin is a multisig on this chain; the deployer's own account only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)"
            )
        );
        script.deploy(cfg);
        vm.etch(SAFE, hex"00");
        vm.expectRevert(
            bytes(
                "SENTINEL_GUARDIAN has no code on chain 56: the guardian is a multisig on this chain, or the zero address for none; an account without code only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)"
            )
        );
        script.deploy(cfg);
        vm.etch(GUARD, hex"00");
        Deployed memory d = script.deploy(cfg);
        assertEq(IOloSentinel(d.sentinel).guardian(), GUARD);
        cfg.sentinelGuardian = address(0); // none: no code needed
        d = script.deploy(cfg);
        assertEq(IOloSentinel(d.sentinel).guardian(), address(0));
        // a rerun is checked the same
        cfg.book = d.book;
        cfg.ext = d.ext;
        vm.etch(SAFE, "");
        vm.expectRevert(
            bytes(
                "SENTINEL_ADMIN has no code on chain 56: the admin is a multisig on this chain; the deployer's own account only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)"
            )
        );
        script.deploy(cfg);
        vm.etch(GUARD, "");
        vm.chainId(31337);
        cfg = _withSentinel(_cfg(""));
        script.deploy(cfg); // a local chain: no code needed
    }

    /// SENTINEL_EOA naming the chain takes an admin without code when it is the deployer (the key that signs the run),
    /// and a guardian without code. Another admin without code is refused still, and so are both when SENTINEL_EOA names
    /// another chain. The sentinel is then handed over to a multisig by its own ops, the sentinel and the book as they
    /// are: one schedule of the guardian's and the admin's change, its execute a delay later, the new admin's accept.
    function test_sentinel_eoa_takes_the_deployer_and_a_key_guardian() public withArtifacts {
        Config memory cfg = _withSentinel(_cfg(""));
        cfg.markets = new MarketSpec[](0);
        address deployer = vm.addr(PK);
        vm.chainId(56);
        // the deployer too needs SENTINEL_EOA, and it names this chain
        cfg.sentinelAdmin = deployer;
        for (uint256 i; i < 2; ++i) {
            cfg.sentinelEoa = i == 0 ? 0 : 1;
            vm.expectRevert(
                bytes(
                    "SENTINEL_ADMIN has no code on chain 56: the admin is a multisig on this chain; the deployer's own account only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)"
                )
            );
            script.deploy(cfg);
        }
        // another account without code is no admin, SENTINEL_EOA or not
        cfg.sentinelEoa = 56;
        cfg.sentinelAdmin = SAFE;
        vm.expectRevert(
            bytes(
                "SENTINEL_ADMIN has no code on chain 56 and is not the deployer: with SENTINEL_EOA an admin without code is the deployer's own account (docs/DEPLOY_OLO.md)"
            )
        );
        script.deploy(cfg);
        // the terms every sentinel has hold with it: the guardian is another account
        cfg.sentinelAdmin = deployer;
        cfg.sentinelGuardian = deployer;
        vm.expectRevert(
            bytes(
                "SENTINEL_GUARDIAN is SENTINEL_ADMIN: the guardian cancels the admin's ops, so it is another multisig"
            )
        );
        script.deploy(cfg);
        cfg.sentinelGuardian = GUARD;
        cfg.sentinelDelay = 1 days;
        Deployed memory d = script.deploy(cfg);
        IOloSentinel s = IOloSentinel(d.sentinel);
        assertEq(IOloBook(d.book).owner(), d.sentinel);
        assertEq(s.admin(), deployer);
        assertEq(s.guardian(), GUARD);
        assertEq(s.delay(), 1 days);
        // a keyless dry run (DEPLOYER, a wallet signs): the deployer is the admin too
        cfg.pk = 0;
        cfg.deployer = deployer;
        assertEq(IOloSentinel(script.deploy(cfg).sentinel).admin(), deployer);
        cfg.pk = PK;
        // a multisig admin beside a guardian without code, which another chain's id does not take
        vm.etch(SAFE, hex"00");
        cfg.sentinelAdmin = SAFE;
        cfg.sentinelEoa = 1;
        vm.expectRevert(
            bytes(
                "SENTINEL_GUARDIAN has no code on chain 56: the guardian is a multisig on this chain, or the zero address for none; an account without code only with SENTINEL_EOA=56 (docs/DEPLOY_OLO.md)"
            )
        );
        script.deploy(cfg);
        cfg.sentinelEoa = 56;
        assertEq(IOloSentinel(script.deploy(cfg).sentinel).guardian(), GUARD);
        // to multisigs, by the sentinel's own ops
        address guardSafe = address(0x6A2D5AFE);
        bytes[] memory ops = new bytes[](2);
        ops[0] = abi.encodeCall(IOloSentinel.setGuardian, (guardSafe));
        ops[1] = abi.encodeCall(IOloSentinel.transferAdmin, (SAFE));
        vm.prank(deployer);
        uint256 eta = s.schedule(ops);
        vm.warp(eta);
        vm.prank(deployer);
        s.execute(ops);
        vm.prank(SAFE);
        s.acceptAdmin();
        assertEq(s.admin(), SAFE);
        assertEq(s.guardian(), guardSafe);
        assertEq(IOloBook(d.book).owner(), d.sentinel, "the same sentinel");
    }

    /// The sentinel's artifact is checked like the book's (Artifacts.requireSentinel): missing, or stale against any
    /// of the four core sources its metadata names (here a copy recording another hash of the sentinel's interface).
    function test_refuses_a_missing_or_stale_sentinel_artifact() public withArtifacts {
        string memory missing = "deployments/test-missing/OloSentinel.json";
        vm.expectRevert(bytes(string.concat("OloSentinel artifact ", missing, " missing: run `script/build.sh` first")));
        this.requireSentinel(missing);
        string memory stale = "deployments/test-stale-sentinel.json";
        string memory json = vm.readFile(Artifacts.SENTINEL_ART);
        bytes32 h = vm.parseJsonBytes32(json, ".metadata.sources['sentinel/IOloSentinel.sol'].keccak256");
        vm.writeFile(stale, vm.replace(json, vm.toString(h), vm.toString(bytes32(uint256(h) ^ 1))));
        vm.expectRevert(
            bytes(
                string.concat(stale, " is stale (lib/v1-core/sentinel/IOloSentinel.sol changed): run `script/build.sh`")
            )
        );
        this.requireSentinel(stale);
        vm.removeFile(stale);
        this.requireSentinel(Artifacts.SENTINEL_ART);
    }

    function requireSentinel(string memory path) external view {
        Artifacts.requireSentinel(path);
    }

    /// `run()` from the environment. forge loads the project's .env into the test process, and DEPLOY_OLO keeps the
    /// script's variables there, so the test sets every variable `config()` reads (an absent one would come from
    /// .env): `_env` sets each to the value that means "not given". RPC_URL, which forge's own `--rpc-url` takes and
    /// may carry a key, is never recorded: only PUBLIC_RPC_URL is.
    function test_run_from_env() public withArtifacts {
        string memory out = "deployments/test-deploy-olo-env.json";
        _env();
        vm.setEnv("ROUTER", "1");
        vm.setEnv("WETH", vm.toString(address(weth)));
        vm.setEnv("DEPLOYMENTS_OUT", out);
        vm.setEnv("MARKETS", string.concat(vm.toString(address(weth)), ",", vm.toString(address(usdc)), ",50,5,1000,4"));
        vm.setEnv("LISTING_FEE", "1000");
        vm.setEnv("GLOBAL_MAKER_BPS", "6000");
        vm.setEnv("RPC_URL", "https://rpc.example/rpc/SECRETKEY");
        vm.expectRevert(
            bytes("GLOBAL_FEE_FLOOR is required for a new book (the global fee floor it is born with; 0: none)")
        );
        script.run();
        vm.setEnv("GLOBAL_FEE_FLOOR", "40");
        Deployed memory d = script.run();
        assertTrue(d.router != address(0), "ROUTER=1: the shipping router");
        assertEq(IOloRouter(d.router).weth(), address(weth));
        assertEq(d.marketIds.length, 1);
        MarketWord c = IOloBook(d.book).configOf(1);
        assertEq(uint256(c.spacing()), 10, "5 figures");
        assertEq(c.minQuote(), 1_000);
        assertEq(IOloBook(d.book).orderWord(c, 3), USED);
        assertEq(IOloBook(d.book).orderWord(c, 4), 0);
        assertEq(IOloBook(d.book).feeRecipient(), vm.addr(PK), "FEE_RECIPIENT: the deployer");
        assertEq(IOloBook(d.book).pendingOwner(), address(0));
        assertEq(_globalBps(IOloBook(d.book)), 6_000, "GLOBAL_MAKER_BPS");
        assertEq(_globalFloor(IOloBook(d.book)), 40, "GLOBAL_FEE_FLOOR: born with it");
        assertEq(IOloBook(d.book).listingFeeCurrent(), 1_000, "LISTING_FEE");
        string memory json = vm.readFile(out);
        assertEq(vm.parseJsonAddress(json, ".book"), d.book);
        assertEq(vm.parseJsonAddress(json, ".router"), d.router);
        assertEq(vm.parseJsonAddress(json, ".accounts.deployer"), IOloBook(d.book).owner());
        assertEq(vm.parseJsonString(json, ".markets[0].minQuote"), "1000");
        assertTrue(vm.contains(json, '"rpcUrl": null'), "no PUBLIC_RPC_URL: null");
        assertFalse(vm.contains(json, "SECRETKEY"), "RPC_URL is not recorded");
        // resumed with BOOK and EXT: the market found, the floor in place, the record's router kept, nothing sent
        vm.setEnv("BOOK", vm.toString(d.book));
        vm.setEnv("EXT", vm.toString(d.ext));
        vm.recordLogs();
        Deployed memory again = script.run();
        assertEq(vm.getRecordedLogs().length, 0, "nothing sent");
        assertTrue(again.found[0]);
        assertEq(again.marketIds[0], 1);
        assertEq(again.router, d.router, "the record's router");
        // the pair, spacing and minQuote at another fee: a look-alike, listed with ALLOW_LOOKALIKE alone
        vm.setEnv("MARKETS", string.concat(vm.toString(address(weth)), ",", vm.toString(address(usdc)), ",60,5,1000"));
        vm.expectRevert(
            bytes(
                "market 0: no market has these listing parameters, but market 1 has its pair, spacing and minQuote at another fee (set ALLOW_LOOKALIKE=true to list anyway)"
            )
        );
        script.run();
        vm.setEnv("ALLOW_LOOKALIKE", "true");
        vm.deal(vm.addr(PK), 1 ether); // the listing fee, 1,000 wei
        assertEq(script.run().marketIds[0], 2, "listed beside it");
        vm.setEnv("ALLOW_LOOKALIKE", "false");
        vm.setEnv("BOOK", vm.toString(address(0)));
        vm.setEnv("EXT", vm.toString(address(0)));
        vm.removeFile(out);
        vm.setEnv("PUBLIC_RPC_URL", "https://rpc.example/public");
        vm.setEnv("DEPLOYMENTS_OUT", out);
        vm.setEnv("ROUTER", "0");
        vm.setEnv("MARKETS", "");
        vm.setEnv("LISTING_FEE", vm.toString(uint256(type(uint80).max) + 1));
        vm.expectRevert(bytes("LISTING_FEE above 2^80 - 1"));
        script.run();
        vm.setEnv("GLOBAL_MAKER_BPS", "10001");
        vm.expectRevert(bytes("GLOBAL_MAKER_BPS above 10000"));
        script.run();
        vm.setEnv("GLOBAL_MAKER_BPS", "0");
        vm.setEnv("GLOBAL_FEE_FLOOR", "1000001");
        vm.expectRevert(bytes("GLOBAL_FEE_FLOOR above 1000000"));
        script.run();
        vm.setEnv("GLOBAL_FEE_FLOOR", "0");
        vm.setEnv("LISTING_FEE", vm.toString(type(uint256).max));
        script.run();
        assertEq(vm.parseJsonString(vm.readFile(out), ".rpcUrl"), "https://rpc.example/public");
        // SENTINEL_ADMIN: SENTINEL_GUARDIAN and SENTINEL_DELAY given with it (the zero address: no guardian), and
        // neither without it
        vm.setEnv("SENTINEL_ADMIN", vm.toString(SAFE));
        vm.expectRevert(bytes("SENTINEL_GUARDIAN is required with SENTINEL_ADMIN (the zero address: no guardian)"));
        script.run();
        vm.setEnv("SENTINEL_GUARDIAN", vm.toString(address(0)));
        vm.expectRevert(bytes("SENTINEL_DELAY is required with SENTINEL_ADMIN (seconds, 1 to 30 days)"));
        script.run();
        vm.setEnv("SENTINEL_DELAY", "86400");
        Deployed memory h = script.run();
        assertEq(IOloBook(h.book).owner(), h.sentinel, "handed to the sentinel");
        assertEq(IOloSentinel(h.sentinel).admin(), SAFE);
        assertEq(IOloSentinel(h.sentinel).guardian(), address(0), "no guardian");
        assertEq(IOloSentinel(h.sentinel).delay(), 1 days);
        assertEq(vm.parseJsonAddress(vm.readFile(out), ".sentinel"), h.sentinel);
        // SENTINEL_EOA: the deployer as the admin, off the local chain
        vm.setEnv("SENTINEL_ADMIN", vm.toString(vm.addr(PK)));
        vm.setEnv("SENTINEL_EOA", "56");
        vm.chainId(56);
        h = script.run();
        assertEq(IOloSentinel(h.sentinel).admin(), vm.addr(PK), "SENTINEL_EOA");
        vm.chainId(31337);
        vm.setEnv("SENTINEL_EOA", "0");
        vm.setEnv("SENTINEL_ADMIN", vm.toString(address(0)));
        vm.expectRevert(bytes("SENTINEL_GUARDIAN is set, SENTINEL_ADMIN is not"));
        script.run();
        vm.setEnv("SENTINEL_GUARDIAN", "");
        vm.expectRevert(bytes("SENTINEL_DELAY is set, SENTINEL_ADMIN is not"));
        script.run();
        vm.setEnv("SENTINEL_DELAY", "");
        vm.removeFile(out);
        // a chain off the list: NATIVE_TOKEN_CHECKED names it, checked after the environment's bounds
        vm.chainId(10);
        vm.setEnv("GLOBAL_FEE_FLOOR", "1000001");
        vm.expectRevert(bytes("GLOBAL_FEE_FLOOR above 1000000"));
        script.run();
        vm.setEnv("GLOBAL_FEE_FLOOR", "0");
        vm.expectRevert(
            bytes(
                "chain 10: its native currency may also be an ERC-20 token (collectFees(address(0)) would pay its deposits out): check it (docs/DEPLOY_OLO.md), then set NATIVE_TOKEN_CHECKED=10"
            )
        );
        script.run();
        vm.setEnv("NATIVE_TOKEN_CHECKED", "10");
        script.run();
        vm.removeFile(out);
        vm.chainId(31337);
        _env();
        vm.setEnv("RPC_URL", "");
    }

    /// Every variable `config()` reads, set to what means "not given" (DEPLOYER_PRIVATE_KEY: this test's key;
    /// SENTINEL_GUARDIAN and SENTINEL_DELAY empty).
    function _env() internal {
        vm.setEnv("DEPLOYER_PRIVATE_KEY", vm.toString(PK));
        vm.setEnv("DEPLOYER", "");
        vm.setEnv("UNCROSS", "0");
        vm.setEnv("FACTORIES", "0");
        vm.setEnv("FEE_RECIPIENT", vm.toString(vm.addr(PK)));
        vm.setEnv("NEW_OWNER", vm.toString(address(0)));
        vm.setEnv("OLO_ARTIFACTS", ART);
        vm.setEnv("ROUTER_ARTIFACT", "");
        vm.setEnv("ROUTER", "0");
        vm.setEnv("WETH", vm.toString(address(0)));
        vm.setEnv("BOOK", vm.toString(address(0)));
        vm.setEnv("EXT", vm.toString(address(0)));
        vm.setEnv("START_BLOCK", vm.toString(type(uint256).max));
        vm.setEnv("GLOBAL_MAKER_BPS", vm.toString(type(uint256).max));
        vm.setEnv("GLOBAL_FEE_FLOOR", vm.toString(type(uint256).max));
        vm.setEnv("NATIVE_TOKEN_CHECKED", "0");
        vm.setEnv("LISTING_FEE", vm.toString(type(uint256).max));
        vm.setEnv("ALLOW_LOOKALIKE", "false");
        vm.setEnv("SENTINEL_ADMIN", vm.toString(address(0)));
        vm.setEnv("SENTINEL_GUARDIAN", "");
        vm.setEnv("SENTINEL_DELAY", "");
        vm.setEnv("SENTINEL_EOA", "0");
        vm.setEnv("PUBLIC_RPC_URL", "");
        vm.setEnv("MARKETS_FILE", "");
        vm.setEnv("MARKETS", "");
        vm.setEnv("DEPLOYMENTS_OUT", "");
    }
}

/// A router of another build: the same `book()` and `weth()` as this build's, other entries, so other runtime code.
contract OtherBuildRouter {
    address public immutable book;
    address public immutable weth;

    constructor(address book_, address weth_) {
        book = book_;
        weth = weth_;
    }

    function swap(bytes calldata) external pure {}
}

/// A contract whose every call returns nothing: `book()` succeeds with no data, which a decode would revert on.
contract SilentRouter {
    fallback() external {}
}
