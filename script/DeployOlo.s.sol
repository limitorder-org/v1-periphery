// SPDX-License-Identifier: MIT
// Copyright (c) 2026 Limitorder Technology Pte. Ltd.
pragma solidity 0.8.38;

import {console2} from "forge-std/Script.sol";
import {IOloBook} from "olobook/src/interfaces/IOloBook.sol";
import {IOwned2Step} from "olobook/src/interfaces/IOwned2Step.sol";
import {IOloSentinel} from "olobook/sentinel/IOloSentinel.sol";
import {IOloRouter} from "../src/router/IOloRouter.sol";
import {OloJson} from "./olo/OloJson.sol";
import {Artifacts} from "./olo/Artifacts.sol";
import {DeployPlan} from "./deploy/DeployPlan.sol";
import {Config, Deployed, MarketSpec, Prior, Recorded, Todo} from "./deploy/DeployTypes.sol";
import {ICloneFactory} from "../src/interfaces/ICloneFactory.sol";
import {IFlipStrategyFactory} from "../src/hosting/IFlipStrategyFactory.sol";
import {C_MARKET_ID, MarketLib, MarketWord} from "olobook/src/types/Market.sol";

using MarketLib for MarketWord;

/// The `book()` getter of the factories and their implementations.
interface IBookOf {
    function book() external view returns (address);
}

/// @notice Deploys OloBook (v1-core's src): OloBookExt, then OloBook(feeRecipient, ext, globalFeeFloor), both from
///         the core's own shipping build (lib/v1-core/out-hirun); optionally OloRouter(book, weth) from this
///         repo's (out-hirun), which has no owner, and the BrokerFactory and FlipStrategyFactory of the book
///         (out-broker, FACTORIES), which have none either (OloFlashUncross is retired, an uncross being the book's
///         multicall: UNCROSS is refused, a record's carried over); optionally lists markets (with warmed pool
///         positions, each paying the book's listing fee), sets the listing fee, and either proposes a new owner of
///         the book or hands the book to a new OloSentinel (the core's out-sentinel build).
///         Every market is checked against what `listMarketQuote` refuses, and every artifact against the sources it
///         was built from, before anything is sent. Writes deployments/<env>/<chainId>.json, the record of the
///         environment DEPLOY_ENV names (staging or production: docs/DEPLOY_OLO.md, section 7). It runs
///         on Ethereum, BSC, Base, Arbitrum and a local chain; any other needs NATIVE_TOKEN_CHECKED, as the book is never
///         deployed where the native currency is also an ERC-20 token.
///
///         The steps are separate transactions and listing is permissionless, so a run can stop half way, or someone
///         else can list a market first. A run with BOOK and EXT resumes: every step reads the book and is skipped
///         when it is done; a market is found by its listing parameters (its listing word, the fee it was listed at
///         among them) and its key K rather than listed again, so a market whose fee or share the owner changed since
///         is still found; its share and its current version's warmed positions are brought to the configuration (a
///         share change makes the market's next version, which the run then warms; orders resting in the version
///         before stay there). A configuration no listing has, beside a listed market of the same pair, spacing and
///         minQuote at another fee (a look-alike), stops the run before any transaction unless ALLOW_LOOKALIKE. The
///         record's router is kept when its runtime code is this build's with this book and WETH (any other code is
///         replaced), and so are its factories (each with this book, their implementations too); a live run writes its JSON as a candidate (<record>.pending.json), which promote() moves over the
///         record once the chain shows it; the record of the book's deployment is
///         continued (its startBlock, router, weth and deployer). The ids a run prints for the markets it lists are
///         the simulation's, so a run sends nothing by a listed market's id: its listing warms up to 512 positions,
///         and a market to warm further is warmed by a rerun with BOOK and EXT, which finds it, prints the ids as the
///         chain has them and sends nothing once all is in place. Guide: docs/DEPLOY_OLO.md.
///
///         The environment it reads (DEPLOYER_PRIVATE_KEY, read and never logged, or DEPLOYER in its place for a dry run
///         a wallet signs, and the rest, each with its default) is docs/DEPLOY_OLO.md's section 2. DeployConfig (script/deploy/) reads and checks it; DeployPlan decides,
///         before anything is sent, what the run lists, finds and has left to do; this contract sends it, reads the
///         wiring back, writes the record and reports.
///
///         script/build.sh
///         forge script script/DeployOlo.s.sol --rpc-url $RPC_URL --broadcast --slow
contract DeployOlo is DeployPlan {
    /// UNCROSS's refusal (an uncross is the book's multicall).
    string public constant UNCROSS_RETIRED =
        "UNCROSS: OloFlashUncross is retired: an uncross is the book's multicall, two TAKE ops settled to the wallet (docs/OLO_UNCROSS.md); a recorded one is carried over";

    /// The most positions a listing warms in its own transaction (about 11.5M gas, under a transaction's 2^24 cap);
    /// past it, a rerun with BOOK and EXT warms a found market (warmPool by the chain's id).
    uint256 internal constant WARM_LISTING = 512;
    /// The most positions one warmPool warms (BadWarmRange past it).
    uint256 internal constant WARM_CHUNK = 512;

    function run() external returns (Deployed memory) {
        return deploy(config());
    }

    /// @notice After a live run's broadcast, with the same RPC and no `--broadcast`: `promote` for the record at
    /// DEPLOYMENTS_OUT, else the environment's (`recordPath`: deployments/<DEPLOY_ENV>/<chainId>.json).
    function promote() external {
        promote(vm.envOr("DEPLOYMENTS_OUT", recordPath()));
    }

    /// @notice Puts the candidate a live run wrote (`<record>.pending.json`) in place of `record` once the chain shows
    /// what it records, and removes it. forge runs a script before it broadcasts, so the candidate is the simulation's:
    /// a transaction that never landed would leave the record naming an address with no code in place of one that
    /// worked, a fee or a pending owner the chain does not have, or a market's tokens as the simulation registered
    /// them. Checked against the chain: the book and its extension have code and are wired (`ext()`); a recorded router
    /// has code, and its code hash is the recorded one (the hash it was expected to have, carried over by a resumed run
    /// that kept it); a recorded sentinel owns the book; the listing fee, the pending owner and the fee recipient are
    /// the recorded ones; every token is at its recorded registry id; and every market's C, base and quote are the
    /// recorded ones (C holds token ids, so a listing order that changed could give other tokens the same C). A
    /// listing someone else landed first shifts the ids: a rerun with BOOK and EXT reads them from the chain. The record
    /// is left as it was unless every check passes.
    function promote(string memory record) public {
        string memory pending = pendingPath(record);
        require(vm.exists(pending), string.concat("no candidate at ", pending, ": a live run writes one"));
        string memory json = vm.readFile(pending);
        require(vm.parseJsonUint(json, ".chainId") == block.chainid, string.concat(pending, " is another chain's"));
        IOloBook book = IOloBook(vm.parseJsonAddress(json, ".book"));
        _onChainWiring(json, book);
        _onChainPeriphery(json);
        _onChainMarkets(json, book);
        vm.writeFile(record, json);
        vm.removeFile(pending);
        console2.log("promoted", pending, "to", record);
    }

    /// `promote`'s first part: the book, its extension, the router, the sentinel and the book's own values as the
    /// candidate records them.
    function _onChainWiring(string memory json, IOloBook book) internal view {
        address ext = vm.parseJsonAddress(json, ".ext");
        require(
            address(book).code.length != 0 && ext.code.length != 0 && book.ext() == ext,
            "the book and its extension are not on chain as the candidate records: the broadcast has not landed"
        );
        address router = _jsonAddr(json, ".router");
        if (router != address(0)) {
            bytes32 want;
            try vm.parseJsonBytes32(json, ".routerCodeHash") returns (bytes32 h) {
                want = h;
            } catch {}
            require(
                want != bytes32(0),
                "the candidate names a router but no routerCodeHash: rerun with BOOK, EXT and ROUTER"
            );
            require(
                router.code.length != 0 && router.codehash == want,
                "the router on chain is not the candidate's (no code, or other code): its deployment has not landed (rerun with BOOK, EXT and ROUTER)"
            );
        }
        address sentinel = _jsonAddr(json, ".sentinel");
        if (sentinel != address(0)) {
            require(
                IOwned2Step(address(book)).owner() == sentinel,
                "the candidate's sentinel does not own the book on chain"
            );
        }
        require(
            vm.parseJsonUint(json, ".listingFee") == book.listingFeeCurrent(),
            "the listing fee on chain is not the candidate's: its setCurrentListingFee has not landed (rerun with BOOK and EXT)"
        );
        require(
            _jsonAddr(json, ".accounts.pendingOwner") == IOwned2Step(address(book)).pendingOwner(),
            "the pending owner on chain is not the candidate's: its transferOwnership has not landed (rerun with BOOK and EXT)"
        );
        require(
            _jsonAddr(json, ".accounts.feeRecipient") == book.feeRecipient(),
            "the fee recipient on chain is not the candidate's"
        );
    }

    /// `promote`'s OloFlashUncross and factories: each the candidate names has code there with its recorded hash (the
    /// code it was found or deployed with: a factory's holds its implementation's address).
    function _onChainPeriphery(string memory json) internal view {
        (Recorded memory u, Recorded memory bf, Recorded memory ff) = _periphery(json);
        _landed(u, "OloFlashUncross", "UNCROSS");
        _landed(bf, "BrokerFactory", "FACTORIES");
        _landed(ff, "FlipStrategyFactory", "FACTORIES");
    }

    function _landed(Recorded memory r, string memory name, string memory env) internal view {
        if (r.addr == address(0)) return;
        require(
            r.codeHash != bytes32(0),
            string.concat("the candidate names a ", name, " but no code hash: rerun with BOOK, EXT and ", env)
        );
        require(
            r.addr.code.length != 0 && r.addr.codehash == r.codeHash,
            string.concat(
                "the ",
                name,
                " on chain is not the candidate's (no code, or other code): its deployment has not landed (rerun with BOOK, EXT and ",
                env,
                ")"
            )
        );
    }

    /// `promote`'s second part: every token at its registry id, and every market's C, base and quote, as the candidate
    /// records them.
    function _onChainMarkets(string memory json, IOloBook book) internal view {
        for (uint256 i; vm.keyExistsJson(json, string.concat(".tokens[", vm.toString(i), "]")); ++i) {
            string memory k = string.concat(".tokens[", vm.toString(i), "].");
            uint256 id = vm.parseJsonUint(json, string.concat(k, "tokenId"));
            require(
                book.tokenAddr(id) == vm.parseJsonAddress(json, string.concat(k, "address")),
                string.concat("token ", vm.toString(id), " is another address on chain: rerun with BOOK and EXT")
            );
        }
        for (uint256 i; vm.keyExistsJson(json, string.concat(".markets[", vm.toString(i), "]")); ++i) {
            string memory k = string.concat(".markets[", vm.toString(i), "].");
            uint256 id = vm.parseJsonUint(json, string.concat(k, "marketId"));
            MarketWord c = book.configOf(uint32(id));
            require(
                MarketWord.unwrap(c) == vm.parseJsonUint(json, string.concat(k, "config"))
                    && book.tokenAddr(c.baseId()) == vm.parseJsonAddress(json, string.concat(k, "base"))
                    && book.tokenAddr(c.quoteId()) == vm.parseJsonAddress(json, string.concat(k, "quote")),
                string.concat(
                    "market ", vm.toString(id), " is not on chain as the candidate records: rerun with BOOK and EXT"
                )
            );
        }
    }

    function deploy(Config memory cfg) public returns (Deployed memory d) {
        _requireNativeTokenChecked(cfg.nativeTokenChecked);
        bool fresh = cfg.book == address(0);
        require(fresh == (cfg.ext == address(0)), "set BOOK and EXT together, or neither");
        require(
            !fresh || cfg.setGlobalShare,
            "GLOBAL_MAKER_BPS is required for a new book (it deploys at 0: the protocol takes the whole fee)"
        );
        require(
            !fresh || cfg.setGlobalFloor,
            "GLOBAL_FEE_FLOOR is required for a new book (the global fee floor it is born with; 0: none)"
        );
        _checkSentinel(cfg);
        if (!fresh) {
            require(cfg.book.code.length != 0, "BOOK has no code");
            require(IOloBook(cfg.book).ext() == cfg.ext, "EXT is not BOOK's extension");
            // one setGlobalFeeFloor moves the floor by at most 10,000 ppm (FeeStepTooLarge past it): a GLOBAL_FEE_FLOOR
            // further from the book's is refused here, not half way
            if (cfg.setGlobalFloor) {
                uint256 floor = _globalFeeFloor(IOloBook(cfg.book));
                uint256 apart = cfg.globalFloorPpm > floor ? cfg.globalFloorPpm - floor : floor - cfg.globalFloorPpm;
                require(
                    apart <= MarketLib.MAX_FEE_STEP_PPM,
                    "GLOBAL_FEE_FLOOR is more than 10,000 ppm from BOOK's floor, the most one call moves it (setGlobalFeeFloor reverts FeeStepTooLarge)"
                );
            }
        }
        // before anything is sent: every market as listMarketQuote would take it, found on the book by its listing
        // word and K or its C predicted, and no look-alike unless ALLOW_LOOKALIKE
        (d.configs, d.found) = predictConfigs(cfg);
        address deployer = _deployerOf(cfg);
        string memory bookArt;
        string memory extArt;
        if (fresh) (bookArt, extArt) = Artifacts.requireBook(cfg.artifacts);
        bytes memory routerArt = bytes(cfg.routerArtifact);
        if (routerArt.length != 0) Artifacts.requireRouter(cfg.routerArtifact);
        if (cfg.sentinelAdmin != address(0)) Artifacts.requireSentinel(Artifacts.SENTINEL_ART);
        // OloFlashUncross is retired: an uncross is the book's own multicall (two TAKE ops settled to the caller's
        // wallet, docs/OLO_UNCROSS.md). A record's is carried over as recorded; none is deployed.
        require(!cfg.uncross, UNCROSS_RETIRED);
        if (cfg.factories) Artifacts.requireFactories();
        require(!fresh || !cfg.startGiven, "START_BLOCK is for a run with BOOK (a book deployed before)");
        // the chain's own block number (on a Nitro chain block.number is the L1 block's): a fresh book's startBlock,
        // START_BLOCK's bound and the record's endBlock
        uint256 head = _chainHead();
        Prior memory prior = _prior(cfg, head);
        uint256 startBlock = head;
        // the record's router, or this book's candidate's, when it is this build's with this book and WETH: no second one
        if (routerArt.length != 0) {
            d.router = _routerOf(prior, cfg);
            d.routerFound = d.router != address(0);
            // a router with WETH reads WETH's registry id at its construction (WethNotListed without one): it is
            // deployed after the listings, so WETH must be on the book already or in a market this run lists
            require(
                d.routerFound || cfg.weth == address(0) || _wethListedBy(cfg, d.found),
                "WETH has no registry id and no market this run lists has it: a router with WETH is deployed after a market of WETH is listed (configure one in MARKETS, or WETH=0)"
            );
        } else {
            // without ROUTER the router is carried over, as recorded: never one with no recorded hash, which only the
            // code at its address would vouch for (a recorded address whose deployment never landed may hold another
            // contract)
            (address carried, address carriedWeth, bytes32 carriedHash) = _carried(prior);
            require(
                carried == address(0) || carriedHash != bytes32(0),
                string.concat(
                    "the record names a router but no routerCodeHash: set ROUTER=1 and WETH=",
                    vm.toString(carriedWeth),
                    " (the record's: WETH defaults to 0, and a router built with 0 takes no native ETH; 0 only to drop it), which keeps that router when its code is this build's with that WETH and deploys this build's otherwise"
                )
            );
        }
        // the record's factories, or this book's candidate's, when they are this build's with this book: no second one
        if (cfg.factories) {
            d.brokerFactory = _factoryOf(
                prior.brokerFactory, prior.pendingBrokerFactory, Artifacts.BROKER_FACTORY_ART, abi.encode(cfg.book)
            );
            d.brokerFactoryFound = d.brokerFactory != address(0);
            // the FlipStrategyFactory is pinned to its BrokerFactory: one found only beside a BrokerFactory found
            if (d.brokerFactoryFound) {
                d.flipFactory = _factoryOf(
                    prior.flipFactory,
                    prior.pendingFlipFactory,
                    Artifacts.FLIP_FACTORY_ART,
                    abi.encode(cfg.book, d.brokerFactory)
                );
            }
            d.flipFactoryFound = d.flipFactory != address(0);
        }
        Todo memory todo;
        if (!fresh) {
            // a resumed run: what is left, read before any transaction. The owner's steps (the shares, the global fee
            // floor, the listing fee, a handover) need the deployer to be the owner; a listing and a warming anyone may
            // do, so a rerun that finds everything in place passes whoever owns the book now
            todo = _todo(IOloBook(cfg.book), d, cfg);
            address owner = IOwned2Step(cfg.book).owner();
            if (todo.ownerWrites && owner != deployer) {
                // a book its sentinel owns takes each step as an op of the sentinel's, scheduled a delay ahead
                require(
                    !_isSentinelOf(cfg.book, owner),
                    string.concat(
                        "a step needs the owner, and BOOK's owner is its sentinel: the step is an op of the sentinel's now (",
                        _ownerCalls(cfg, d, todo),
                        ")"
                    )
                );
                revert("a step needs the owner, and the deployer is not BOOK's owner");
            }
        }

        // a keyless dry run (DEPLOYER) records the transactions as the deployer's, for a wallet to sign
        if (cfg.pk != 0) vm.startBroadcast(cfg.pk);
        else vm.startBroadcast(deployer);
        if (fresh) {
            d.ext = vm.deployCode(extArt);
            d.book = vm.deployCode(bookArt, abi.encode(cfg.feeRecipient, d.ext, uint256(cfg.globalFloorPpm)));
        } else {
            d.book = cfg.book;
            d.ext = cfg.ext;
        }
        IOloBook book = IOloBook(d.book);
        if (fresh) todo = _todo(book, d, cfg);
        if (todo.setGlobal) book.setGlobalMakerShare(cfg.globalShareBps);
        // before the listings, which meet the floor the run leaves
        if (todo.setFloor) book.setGlobalFeeFloor(cfg.globalFloorPpm);
        d.marketIds = new uint32[](cfg.markets.length);
        for (uint256 i; i < cfg.markets.length; ++i) {
            if (!d.found[i]) {
                d.marketIds[i] = _list(book, cfg.markets[i]);
                continue;
            }
            // listed before this run (a run that stopped, or someone else first): its share brought to the rule a
            // listing applies and its current version's warmed positions to the configuration. A share change makes
            // the market's next version, whose positions nobody wrote, and warmPool warms the current version: so the
            // warming comes after it
            d.marketIds[i] = uint32(d.configs[i] >> C_MARKET_ID);
            if (todo.setShare[i]) {
                book.setMarketMakerShare(d.marketIds[i], todo.shares[i]);
                d.configs[i] = _nextVersion(d.configs[i], todo.shares[i]);
            }
            _warmCold(book, d.marketIds[i], book.configOf(d.marketIds[i]), cfg.markets[i].positionsToWarm);
        }
        // after the listings: a router with WETH reads the registry id a listing of WETH gave it
        if (routerArt.length != 0 && !d.routerFound) {
            d.router = vm.deployCode(cfg.routerArtifact, abi.encode(d.book, cfg.weth));
        }
        // the book's factories: the BrokerFactory needs the book alone (a factory makes its implementation), the
        // FlipStrategyFactory the book and that BrokerFactory (it makes strategies for its clones only)
        if (cfg.factories && !d.brokerFactoryFound) {
            d.brokerFactory = vm.deployCode(Artifacts.BROKER_FACTORY_ART, abi.encode(d.book));
        }
        if (cfg.factories && !d.flipFactoryFound) {
            d.flipFactory = vm.deployCode(Artifacts.FLIP_FACTORY_ART, abi.encode(d.book, d.brokerFactory));
        }
        if (todo.setFee) book.setCurrentListingFee(cfg.listingFee);
        if (todo.propose) book.transferOwnership(cfg.newOwner);
        // the handover, last: every owner step above is the deployer's, every later one an op of the sentinel's
        if (todo.deploySentinel) {
            todo.acceptSentinel = vm.deployCode(
                Artifacts.SENTINEL_ART, abi.encode(d.book, cfg.sentinelAdmin, cfg.sentinelGuardian, cfg.sentinelDelay)
            );
            book.transferOwnership(todo.acceptSentinel);
        }
        if (todo.acceptSentinel != address(0)) IOloSentinel(todo.acceptSentinel).acceptBookOwnership();
        vm.stopBroadcast();
        if (_isSentinelOf(d.book, book.owner())) d.sentinel = book.owner();

        _check(cfg, d);
        if (bytes(cfg.out).length != 0) {
            OloJson.write(cfg.out, _json(cfg, d, fresh ? _fresh(cfg, deployer, startBlock) : prior, head));
            console2.log("wrote", cfg.out);
            if (Artifacts.endsWith(cfg.out, ".pending.json")) {
                console2.log(
                    "the candidate record: once the broadcast lands, run promote() (docs/DEPLOY_OLO.md, section 3)"
                );
            }
            if (cfg.pk == 0) {
                console2.log(
                    string.concat(
                        "a keyless dry run: its transactions are broadcast/DeployOlo.s.sol/",
                        vm.toString(block.chainid),
                        "/dry-run/run-latest.json, for the deployer's wallet to send in order (docs/DEPLOY_OLO.md, section 3)"
                    )
                );
            }
        }
        _report(cfg, d, todo);
    }

    /// The report, from the book as the simulation leaves it. A market this run listed has the id the simulation gave
    /// it: a listing by someone else between the simulation and the inclusion shifts it, so the chain's id is the
    /// receipt's MarketListed, or a rerun with BOOK and EXT (which sends nothing once all is in place) finds every
    /// market by its listing word and K and prints the ids as the chain has them.
    function _report(Config memory cfg, Deployed memory d, Todo memory todo) internal view {
        IOloBook book = IOloBook(d.book);
        console2.log("OloBookExt", d.ext);
        console2.log("OloBook", d.book);
        console2.log("owner", book.owner());
        if (d.router != address(0)) {
            console2.log(d.routerFound ? "OloRouter (the record's)" : "OloRouter", d.router);
        }
        if (d.brokerFactory != address(0)) {
            console2.log(d.brokerFactoryFound ? "BrokerFactory (the record's)" : "BrokerFactory", d.brokerFactory);
            console2.log("  its Broker implementation", ICloneFactory(d.brokerFactory).implementation());
        }
        if (d.flipFactory != address(0)) {
            console2.log(
                d.flipFactoryFound ? "FlipStrategyFactory (the record's)" : "FlipStrategyFactory", d.flipFactory
            );
            console2.log("  its FlipStrategy implementation", ICloneFactory(d.flipFactory).implementation());
        }
        for (uint256 i; i < d.marketIds.length; ++i) {
            MarketWord c = MarketWord.wrap(d.configs[i]);
            console2.log(
                string.concat(
                    "marketId ",
                    vm.toString(uint256(d.marketIds[i])),
                    d.found[i]
                        ? " (listed before this run)"
                        : " (listed by this run: the simulation's id; the receipt's MarketListed, or a rerun, has the chain's)",
                    ": version ",
                    vm.toString(uint256(c.version())),
                    ", feePpm ",
                    vm.toString(uint256(c.feePpm())),
                    ", makerBps ",
                    vm.toString(uint256(c.makerBps()))
                )
            );
            if (d.found[i] && todo.setShare[i]) {
                console2.log(
                    string.concat(
                        "  version ",
                        vm.toString(uint256(c.version())),
                        " made by this run's share change: orders resting in version ",
                        vm.toString(uint256(c.version()) - 1),
                        " stay there"
                    )
                );
            }
            if (!d.found[i] && cfg.markets[i].positionsToWarm > WARM_LISTING) {
                console2.log(
                    string.concat(
                        "  ",
                        vm.toString(WARM_LISTING),
                        " of its ",
                        vm.toString(cfg.markets[i].positionsToWarm),
                        " positions warmed by the listing: a rerun with BOOK and EXT warms the rest"
                    )
                );
            }
        }
        console2.log("globalMakerBps", _globalMakerBps(book));
        console2.log("globalFeeFloor (ppm)", _globalFeeFloor(book));
        console2.log("listingFee (wei)", uint256(book.listingFeeCurrent()));
        if (book.pendingOwner() != address(0)) console2.log("pending owner (must accept)", book.pendingOwner());
        if (d.sentinel != address(0)) {
            IOloSentinel s = IOloSentinel(d.sentinel);
            console2.log("OloSentinel (the book's owner)", d.sentinel);
            console2.log("sentinel admin", s.admin());
            console2.log("sentinel guardian", s.guardian());
            console2.log("sentinel delay (s)", s.delay());
        }
    }

    // ---------------------------------------------------------------- listing

    /// Lists one market, paying the listing fee in force (exactly: BadListingFee otherwise), with its first
    /// `positionsToWarm` positions warmed, at most WARM_LISTING. Nothing more is sent by its id: that is the
    /// simulation's, and a listing by someone else between the simulation and the inclusion shifts it (a warmPool by it
    /// would warm that market); a rerun with BOOK and EXT warms the rest by the chain's id (`_warmCold`).
    function _list(IOloBook book, MarketSpec memory m) internal returns (uint32 id) {
        uint256 warm = m.positionsToWarm < WARM_LISTING ? m.positionsToWarm : WARM_LISTING;
        id = book.listMarketQuote{value: book.listingFeeCurrent()}(
            m.base, m.quote, uint24(m.feePpm), uint8(m.sigFigs), uint96(m.minQuote), uint16(warm)
        );
    }

    /// A found market's positions below `warm` in its current version `c`: warmPool (which warms the current
    /// version), WARM_CHUNK a call, for each chunk with a position never written (`orderWord` 0: what warmPool writes,
    /// and it alone). Anyone may pay.
    function _warmCold(IOloBook book, uint32 id, MarketWord c, uint256 warm) internal {
        for (uint256 from; from < warm; from += WARM_CHUNK) {
            uint256 n = warm - from < WARM_CHUNK ? warm - from : WARM_CHUNK;
            for (uint256 pos = from; pos < from + n; ++pos) {
                if (book.orderWord(c, uint32(pos)) == 0) {
                    book.warmPool(id, uint32(from), n);
                    break;
                }
            }
        }
    }

    // ------------------------------------------------------------------ record

    /// The deployment's wiring, read back.
    function _check(Config memory cfg, Deployed memory d) internal view {
        IOloBook book = IOloBook(d.book);
        address deployer = _deployerOf(cfg);
        require(book.ext() == d.ext, "book.ext()");
        if (cfg.book == address(0)) {
            require(book.feeRecipient() == cfg.feeRecipient, "book.feeRecipient()");
            if (cfg.sentinelAdmin == address(0)) require(book.owner() == deployer, "book.owner()");
        }
        if (cfg.newOwner != address(0)) {
            require(book.owner() == cfg.newOwner || book.pendingOwner() == cfg.newOwner, "book.pendingOwner()");
        }
        if (cfg.sentinelAdmin != address(0)) {
            IOloSentinel s = IOloSentinel(d.sentinel);
            require(d.sentinel != address(0) && s.book() == d.book, "book.owner(): a sentinel of the book");
            require(s.admin() == cfg.sentinelAdmin, "sentinel.admin()");
            require(s.guardian() == cfg.sentinelGuardian, "sentinel.guardian()");
            require(s.delay() == cfg.sentinelDelay, "sentinel.delay()");
            require(book.pendingOwner() == address(0), "book.pendingOwner(): none");
        }
        if (cfg.setGlobalShare) {
            require(_globalMakerBps(book) == cfg.globalShareBps, "pairDefaultsOf: the global share set");
        }
        if (cfg.setGlobalFloor) {
            require(_globalFeeFloor(book) == cfg.globalFloorPpm, "pairDefaultsOf: the global fee floor set");
        }
        if (cfg.setListingFee) require(book.listingFeeCurrent() == cfg.listingFee, "book.listingFeeCurrent()");
        for (uint256 i; i < d.marketIds.length; ++i) {
            uint256 c = MarketWord.unwrap(book.configOf(d.marketIds[i]));
            // a found market's C as the book had it before this run (its next version when the run set its share), a
            // listed one's as predicted
            require(c == d.configs[i], d.found[i] ? "configOf(id): the C found" : "configOf(id): the C predicted");
            require(c >> C_MARKET_ID == d.marketIds[i], "configOf(id): its id in its top 4 bytes");
            (uint16 share, bool listed, bool current) = book.makerShareOf(MarketWord.wrap(c));
            require(listed && current, "makerShareOf(configOf(id)): listed, current");
            require(share == MarketWord.wrap(c).makerBps(), "makerShareOf(configOf(id)): C's share");
            if (d.found[i] && cfg.setGlobalShare) {
                require(share == _shareTarget(book, cfg.markets[i], cfg.globalShareBps), "makerShareOf: the share set");
            }
        }
        if (d.router != address(0)) {
            IOloRouter r = IOloRouter(d.router);
            require(r.book() == d.book, "router.book()");
            require(r.weth() == cfg.weth, "router.weth()");
        }
        _checkFactory(d.brokerFactory, d.book, "BrokerFactory");
        _checkFactory(d.flipFactory, d.book, "FlipStrategyFactory");
        if (d.flipFactory != address(0)) {
            require(
                IFlipStrategyFactory(d.flipFactory).brokerFactory() == d.brokerFactory,
                "FlipStrategyFactory.brokerFactory()"
            );
        }
    }

    /// A factory of the book, and its implementation (with code) of the book too.
    function _checkFactory(address f, address book, string memory name) internal view {
        if (f == address(0)) return;
        require(IBookOf(f).book() == book, string.concat(name, ".book()"));
        address impl = ICloneFactory(f).implementation();
        require(impl.code.length != 0 && IBookOf(impl).book() == book, string.concat(name, ".implementation().book()"));
    }

    /// The record of a book this run deploys: the chain head the script ran at (the deployment lands after it, so an
    /// indexer starting there misses nothing), this run's router, WETH and deployer.
    function _fresh(Config memory cfg, address deployer, uint256 startBlock) internal pure returns (Prior memory p) {
        p.startBlock = startBlock;
        p.deployer = deployer;
        p.weth = cfg.weth;
    }

    /// The deployments JSON: the book's tokens and markets as it holds them now (each market's fee it was listed at
    /// among the configured markets' fees, checked by its listing word), the record `r`, with a router this run
    /// deployed (and its WETH) in place of the record's; `head` the chain's block number at the run (its endBlock).
    function _json(Config memory cfg, Deployed memory d, Prior memory r, uint256 head)
        internal
        view
        returns (OloJson.Deployment memory j)
    {
        j.chainId = block.chainid;
        j.rpcUrl = bytes(cfg.rpcUrl).length != 0 ? cfg.rpcUrl : r.rpcUrl;
        j.book = d.book;
        j.ext = d.ext;
        // this run's router, with the code it was found or deployed with (this build's); else the router carried over,
        // with the hash it was recorded with, never re-read (one whose deployment never landed keeps the hash it was
        // expected to have, and promote() finds no such code): a landed candidate's over the record's (`_carried`)
        if (d.router != address(0)) (j.router, j.weth, j.routerCodeHash) = (d.router, cfg.weth, d.router.codehash);
        else (j.router, j.weth, j.routerCodeHash) = _carried(r);
        j.multicall3 = OloJson.MULTICALL3.code.length != 0 ? OloJson.MULTICALL3 : address(0);
        j.startBlock = r.startBlock; // where an indexer starts: at or before the book's deployment
        j.endBlock = head;
        j.listedFees = new uint256[](cfg.markets.length);
        for (uint256 i; i < cfg.markets.length; ++i) {
            j.listedFees[i] = cfg.markets[i].feePpm;
        }
        j.extra = _peripheryJson(d, r);
        j.accounts = string.concat(
            '{ "deployer": ',
            OloJson.addr(r.deployer),
            ', "feeRecipient": ',
            OloJson.addr(IOloBook(d.book).feeRecipient()),
            ', "pendingOwner": ',
            OloJson.addr(IOloBook(d.book).pendingOwner()),
            " }"
        );
    }

    /// The JSON's OloFlashUncross and factories (`uncross` with `uncrossCodeHash`; `ftm` with each factory and its
    /// code hash, null with neither): this run's factories, with the code they were found or deployed with; else the
    /// record's carried over as recorded, never re-read (a landed candidate's over the record's: `_carriedOf`). No run
    /// deploys an OloFlashUncross (UNCROSS_RETIRED): the record's, if any, is carried over.
    function _peripheryJson(Deployed memory d, Prior memory r) internal view returns (string memory) {
        Recorded memory u = _carriedOf(r.uncross, r.pendingUncross);
        Recorded memory bf = d.brokerFactory != address(0)
            ? Recorded(d.brokerFactory, d.brokerFactory.codehash)
            : _carriedOf(r.brokerFactory, r.pendingBrokerFactory);
        Recorded memory ff = d.flipFactory != address(0)
            ? Recorded(d.flipFactory, d.flipFactory.codehash)
            : _carriedOf(r.flipFactory, r.pendingFlipFactory);
        string memory ftm = bf.addr == address(0) && ff.addr == address(0)
            ? "null"
            : string.concat(
                '{ "brokerFactory": ',
                OloJson.addr(bf.addr),
                ', "brokerFactoryCodeHash": ',
                _hashOf(bf),
                ', "flipStrategyFactory": ',
                OloJson.addr(ff.addr),
                ', "flipStrategyFactoryCodeHash": ',
                _hashOf(ff),
                " }"
            );
        return
            string.concat(
                '"uncross": ', OloJson.addr(u.addr), ',\n  "uncrossCodeHash": ', _hashOf(u), ',\n  "ftm": ', ftm
            );
    }

    /// A recorded code hash as JSON: null with no contract.
    function _hashOf(Recorded memory r) internal pure returns (string memory) {
        return r.addr == address(0) ? "null" : string.concat('"', vm.toString(r.codeHash), '"');
    }
}
